//! Pure Sans-I/O debouncer & scheduler for Stage 1 Protection Override Live
//! Activity sweeps (`com.apple.universalaccess`).
//!
//! Coalesces burst triggers (`eventTapAdded`, `appLaunch`, duplicate BSD + DNC
//! unlock notifications, wake storms) into at most two clean sweeps (+500ms and
//! +2000ms) using a single reusable timer, runs an immediate sweep when
//! `DisplayInUseState` updates (`ClientState`), and pauses sweeps while the
//! screen is locked.

pub const SWEEP_FAST_DELAY_MS: u64 = 500;
pub const SWEEP_FOLLOWUP_DELAY_MS: u64 = 2_000;

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SweepReason {
    Startup = 0,
    EventTapAdded = 1,
    AppLaunch = 2,
    Wake = 3,
    ScreensWake = 4,
    SessionActive = 5,
    ScreenUnlocked = 6,
    Vnode = 7,
    Periodic = 8,
    HiddenClientsChanged = 9,
    ClientState = 10,
}

impl SweepReason {
    #[cfg(target_os = "macos")]
    fn from_u8(val: u8) -> Self {
        match val {
            0 => Self::Startup,
            1 => Self::EventTapAdded,
            2 => Self::AppLaunch,
            3 => Self::Wake,
            4 => Self::ScreensWake,
            5 => Self::SessionActive,
            6 => Self::ScreenUnlocked,
            7 => Self::Vnode,
            9 => Self::HiddenClientsChanged,
            10 => Self::ClientState,
            _ => Self::Periodic,
        }
    }

    #[cfg(target_os = "macos")]
    pub const fn as_cstr(self) -> &'static std::ffi::CStr {
        match self {
            Self::Startup => c"startup",
            Self::EventTapAdded => c"eventTapAdded",
            Self::AppLaunch => c"appLaunch",
            Self::Wake => c"wake",
            Self::ScreensWake => c"screensWake",
            Self::SessionActive => c"sessionActive",
            Self::ScreenUnlocked => c"screenUnlocked",
            Self::Vnode => c"vnode",
            Self::Periodic => c"periodic",
            Self::HiddenClientsChanged => c"hiddenClientsChanged",
            Self::ClientState => c"clientState",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SweepTimerOp {
    Keep,
    Cancel,
    ScheduleMs(u64),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SweepAction {
    pub run_now: Option<SweepReason>,
    pub timer: SweepTimerOp,
    pub periodic_paused: Option<bool>,
}

impl Default for SweepAction {
    fn default() -> Self {
        Self {
            run_now: None,
            timer: SweepTimerOp::Keep,
            periodic_paused: None,
        }
    }
}

#[derive(Debug, Default)]
pub struct LiveSweepFsm {
    locked: bool,
    /// Deadline of an immediate next-turn sweep (armed only on `ClientState`), if pending.
    immediate_due_ms: Option<u64>,
    /// Deadline of the fast (+500ms) sweep, if armed.
    fast_due_ms: Option<u64>,
    /// Deadline of the follow-up (+2000ms) sweep, if armed.
    followup_due_ms: Option<u64>,
    pending_reason: Option<SweepReason>,
}

impl LiveSweepFsm {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_locked(&self) -> bool {
        self.locked
    }

    pub fn on_screen_locked(&mut self) -> SweepAction {
        self.locked = true;
        self.immediate_due_ms = None;
        self.fast_due_ms = None;
        self.followup_due_ms = None;
        self.pending_reason = None;
        SweepAction {
            run_now: None,
            timer: SweepTimerOp::Cancel,
            periodic_paused: Some(true),
        }
    }

    pub fn on_screen_unlocked(&mut self, now_ms: u64) -> SweepAction {
        self.locked = false;
        let mut act = self.trigger(SweepReason::ScreenUnlocked, now_ms);
        act.periodic_paused = Some(false);
        act
    }

    /// Triggers a debounced dual-pass sweep (+500ms, +2000ms), or an immediate
    /// next-turn sweep (+1ms) plus retries when `DisplayInUseState` changes
    /// (`SweepReason::ClientState`).
    /// Leading-edge coalesces earlier passes and trailing-edge extends the
    /// +2000ms follow-up pass.
    pub fn trigger(&mut self, reason: SweepReason, now_ms: u64) -> SweepAction {
        if self.locked {
            return SweepAction::default();
        }
        let previous_due = self.next_due_ms();
        if reason == SweepReason::ClientState {
            self.immediate_due_ms.get_or_insert(now_ms);
        }
        let fast_target = now_ms.saturating_add(SWEEP_FAST_DELAY_MS);
        let followup_target = now_ms.saturating_add(SWEEP_FOLLOWUP_DELAY_MS);

        let had_earlier_fast = self.fast_due_ms.is_some_and(|due| due <= fast_target);
        if !had_earlier_fast {
            self.fast_due_ms = Some(fast_target);
        }
        self.followup_due_ms = Some(
            self.followup_due_ms
                .map_or(followup_target, |cur| cur.max(followup_target)),
        );
        self.pending_reason = Some(reason);

        let next_due = self.next_due_ms().unwrap_or(fast_target);
        SweepAction {
            run_now: None,
            timer: if previous_due == Some(next_due) {
                SweepTimerOp::Keep
            } else {
                SweepTimerOp::ScheduleMs(next_due.saturating_sub(now_ms).max(1))
            },
            periodic_paused: None,
        }
    }

    /// Called when the single reusable sweep timer fires at `now_ms`.
    pub fn on_timer_fired(&mut self, now_ms: u64) -> SweepAction {
        if self.locked {
            self.immediate_due_ms = None;
            self.fast_due_ms = None;
            self.followup_due_ms = None;
            self.pending_reason = None;
            return SweepAction {
                run_now: None,
                timer: SweepTimerOp::Cancel,
                periodic_paused: None,
            };
        }

        let mut fired = false;
        if self.immediate_due_ms.is_some_and(|due| now_ms >= due) {
            self.immediate_due_ms = None;
            fired = true;
        }
        if self.fast_due_ms.is_some_and(|due| now_ms >= due) {
            self.fast_due_ms = None;
            fired = true;
        }
        if self.followup_due_ms.is_some_and(|due| now_ms >= due) {
            self.followup_due_ms = None;
            fired = true;
        }

        let reason = if fired {
            self.pending_reason.or(Some(SweepReason::Periodic))
        } else {
            None
        };

        let timer = match self.next_due_ms() {
            Some(due) => SweepTimerOp::ScheduleMs(due.saturating_sub(now_ms).max(1)),
            None => {
                self.pending_reason = None;
                SweepTimerOp::Cancel
            }
        };

        SweepAction {
            run_now: reason,
            timer,
            periodic_paused: None,
        }
    }

    fn next_due_ms(&self) -> Option<u64> {
        [
            self.immediate_due_ms,
            self.fast_due_ms,
            self.followup_due_ms,
        ]
        .into_iter()
        .flatten()
        .min()
    }
}

#[cfg(target_os = "macos")]
mod ffi {
    use std::ffi::c_char;
    use std::mem::{offset_of, size_of};

    use super::{LiveSweepFsm, SweepAction, SweepReason, SweepTimerOp};

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    pub struct RawSweepAction {
        pub schedule_delay_ms: u64,
        pub run_now: u8,
        pub run_reason: u8,
        pub timer_op: u8,
        pub periodic_op: u8,
        pub _pad: u32,
    }

    // Compile-time layout assertions mirroring `_Static_assert`s in `src/fsm_ffi.h`.
    const _: () = {
        assert!(size_of::<RawSweepAction>() == 16);
        assert!(offset_of!(RawSweepAction, run_now) == 8);
        assert!(offset_of!(RawSweepAction, periodic_op) == 11);
    };

    fn encode(act: SweepAction) -> RawSweepAction {
        let mut out = RawSweepAction::default();
        if let Some(reason) = act.run_now {
            out.run_now = 1;
            out.run_reason = reason as u8;
        }
        match act.timer {
            SweepTimerOp::Keep => {}
            SweepTimerOp::Cancel => out.timer_op = 1,
            SweepTimerOp::ScheduleMs(ms) => {
                out.timer_op = 2;
                out.schedule_delay_ms = ms;
            }
        }
        out.periodic_op = match act.periodic_paused {
            None => 0,
            Some(true) => 1,
            Some(false) => 2,
        };
        out
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_fsm_new() -> *mut LiveSweepFsm {
        Box::into_raw(Box::new(LiveSweepFsm::new()))
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_fsm_free(fsm: *mut LiveSweepFsm) {
        if !fsm.is_null() {
            unsafe {
                drop(Box::from_raw(fsm));
            }
        }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_fsm_is_locked(fsm: *const LiveSweepFsm) -> bool {
        !fsm.is_null() && unsafe { (*fsm).is_locked() }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_fsm_screen_locked(fsm: *mut LiveSweepFsm) -> RawSweepAction {
        if fsm.is_null() {
            return RawSweepAction::default();
        }
        encode(unsafe { (*fsm).on_screen_locked() })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_fsm_screen_unlocked(
        fsm: *mut LiveSweepFsm,
        now_ms: u64,
    ) -> RawSweepAction {
        if fsm.is_null() {
            return RawSweepAction::default();
        }
        encode(unsafe { (*fsm).on_screen_unlocked(now_ms) })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_fsm_trigger(
        fsm: *mut LiveSweepFsm,
        reason: u8,
        now_ms: u64,
    ) -> RawSweepAction {
        if fsm.is_null() {
            return RawSweepAction::default();
        }
        encode(unsafe { (*fsm).trigger(SweepReason::from_u8(reason), now_ms) })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_fsm_timer_fired(
        fsm: *mut LiveSweepFsm,
        now_ms: u64,
    ) -> RawSweepAction {
        if fsm.is_null() {
            return RawSweepAction::default();
        }
        encode(unsafe { (*fsm).on_timer_fired(now_ms) })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_sweep_reason_name(reason: u8) -> *const c_char {
        SweepReason::from_u8(reason).as_cstr().as_ptr()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coalesces_burst_into_two_sweeps() {
        let mut fsm = LiveSweepFsm::new();

        // Duplicate BSD + DNC unlock + wake + eventTap within 100ms.
        let a1 = fsm.on_screen_unlocked(10_000);
        assert_eq!(a1.timer, SweepTimerOp::ScheduleMs(500));
        assert_eq!(a1.periodic_paused, Some(false));

        let a2 = fsm.on_screen_unlocked(10_010);
        assert_eq!(a2.timer, SweepTimerOp::Keep); // leading-edge coalesced!

        let a3 = fsm.trigger(SweepReason::Wake, 10_050);
        assert_eq!(a3.timer, SweepTimerOp::Keep);

        let a4 = fsm.trigger(SweepReason::EventTapAdded, 10_100);
        assert_eq!(a4.timer, SweepTimerOp::Keep);

        // First timer fires at +500ms -> runs sweep, schedules single follow-up at 12_100ms.
        let f1 = fsm.on_timer_fired(10_500);
        assert_eq!(f1.run_now, Some(SweepReason::EventTapAdded));
        assert_eq!(f1.timer, SweepTimerOp::ScheduleMs(1_600));

        // Follow-up fires at 12_100ms -> runs sweep and cancels timer.
        let f2 = fsm.on_timer_fired(12_100);
        assert_eq!(f2.run_now, Some(SweepReason::EventTapAdded));
        assert_eq!(f2.timer, SweepTimerOp::Cancel);
    }

    #[test]
    fn client_state_preempts_pending_retry_and_coalesces_duplicates() {
        let mut fsm = LiveSweepFsm::new();

        // Ordinary AppLaunch stays on the debounced +500ms / +2000ms path.
        assert_eq!(
            fsm.trigger(SweepReason::AppLaunch, 0).timer,
            SweepTimerOp::ScheduleMs(500)
        );

        // DisplayInUseState KVO update preempts pending +500ms retry immediately.
        assert_eq!(
            fsm.trigger(SweepReason::ClientState, 100).timer,
            SweepTimerOp::ScheduleMs(1)
        );
        // Duplicate KVO burst before the 1ms timer fires coalesces cleanly.
        assert_eq!(
            fsm.trigger(SweepReason::ClientState, 101).timer,
            SweepTimerOp::Keep
        );

        let immediate = fsm.on_timer_fired(102);
        assert_eq!(immediate.run_now, Some(SweepReason::ClientState));
        assert_eq!(immediate.timer, SweepTimerOp::ScheduleMs(398));

        let fast = fsm.on_timer_fired(500);
        assert_eq!(fast.run_now, Some(SweepReason::ClientState));
        assert_eq!(fast.timer, SweepTimerOp::ScheduleMs(1_601));

        let followup = fsm.on_timer_fired(2_101);
        assert_eq!(followup.run_now, Some(SweepReason::ClientState));
        assert_eq!(followup.timer, SweepTimerOp::Cancel);
    }

    #[test]
    fn late_client_state_after_launch_retries_runs_immediately_unless_locked() {
        let mut fsm = LiveSweepFsm::new();
        fsm.trigger(SweepReason::AppLaunch, 0);
        for now in [500, 2_000] {
            fsm.on_timer_fired(now);
        }

        // Apple's ~10s delayed DisplayInUseState flush arrives well after +2s retries.
        let act = fsm.trigger(SweepReason::ClientState, 10_200);
        assert_eq!(act.timer, SweepTimerOp::ScheduleMs(1));
        let fired = fsm.on_timer_fired(10_201);
        assert_eq!(fired.run_now, Some(SweepReason::ClientState));
        assert_eq!(fired.timer, SweepTimerOp::ScheduleMs(499));

        // Locking clears pending immediate/fast/followup deadlines and suppresses new ones.
        let lock = fsm.on_screen_locked();
        assert_eq!(lock.timer, SweepTimerOp::Cancel);
        assert_eq!(
            fsm.trigger(SweepReason::ClientState, 10_300),
            SweepAction::default()
        );
        // Late timer fire while locked also cancels cleanly.
        let stale = fsm.on_timer_fired(10_301);
        assert_eq!(stale.run_now, None);
        assert_eq!(stale.timer, SweepTimerOp::Cancel);
    }

    #[test]
    fn late_timer_coalesces_immediate_and_fast_passes() {
        let mut fsm = LiveSweepFsm::new();
        assert_eq!(
            fsm.trigger(SweepReason::ClientState, 1_000).timer,
            SweepTimerOp::ScheduleMs(1)
        );
        // If timer delivery is delayed past +500ms, both immediate and fast passes coalesce.
        let late = fsm.on_timer_fired(1_600);
        assert_eq!(late.run_now, Some(SweepReason::ClientState));
        assert_eq!(late.timer, SweepTimerOp::ScheduleMs(1_400));

        let followup = fsm.on_timer_fired(3_000);
        assert_eq!(followup.run_now, Some(SweepReason::ClientState));
        assert_eq!(followup.timer, SweepTimerOp::Cancel);
    }

    #[test]
    fn suppresses_sweeps_while_locked() {
        let mut fsm = LiveSweepFsm::new();
        fsm.trigger(SweepReason::AppLaunch, 1_000);
        let lock = fsm.on_screen_locked();
        assert_eq!(lock.timer, SweepTimerOp::Cancel);
        assert_eq!(lock.periodic_paused, Some(true));

        let tap = fsm.trigger(SweepReason::EventTapAdded, 1_200);
        assert_eq!(tap.timer, SweepTimerOp::Keep);
        assert_eq!(tap.run_now, None);
    }
}
