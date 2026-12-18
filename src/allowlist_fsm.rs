//! Pure, deterministic Sans-I/O state machine for Control Center allowlist
//! transitions (startup, screen lock/unlock pre-arming, wake/session resume,
//! live flips, timer coalescing, closed-loop write failure recovery, and
//! optional AX backoff escalation).
//!
//! Platform-independent so every timing, race, and fuzz invariant compiles and
//! runs in milliseconds on both Linux and macOS CI with a fake monotonic clock.

pub const STARTUP_FLIP_DELAY_MS: u64 = 600;
pub const UNLOCK_PROBE_DELAY_MS: u64 = 80;
pub const UNLOCK_COMMIT_MARGIN_MS: u64 = 60;
pub const UNLOCK_SETTLE_MAX_PROBES: u8 = 5;
pub const WAKE_DELAY_MS: u64 = 1_000;
pub const SCREENS_WAKE_DELAY_MS: u64 = 600;
pub const SESSION_ACTIVE_DELAY_MS: u64 = 600;
pub const APP_LAUNCH_DELAY_MS: u64 = 2_000;
pub const LIVE_HIDDEN_DELAY_MS: u64 = 2_000;
pub const EVENT_TAP_DELAY_MS: u64 = 2_000;
pub const HIDDEN_CLIENTS_DELAY_MS: u64 = 600;
pub const PENDING_RETRY_DELAY_MS: u64 = 1_000;
pub const FLIP_DWELL_MS: u64 = 300;
pub const AX_VERIFY_DELAY_MS: u64 = 2_500;

const LIVE_FLIP_COOLDOWN_MS: u64 = 2_000;
const PASSIVE_FLIP_COOLDOWN_MS: u64 = 8_000;
const MIN_RESTART_BACKOFF_MS: u64 = 30_000;
const MAX_RESTART_BACKOFF_MS: u64 = 900_000;

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reason {
    Startup = 0,
    ScreenUnlocked = 1,
    Wake = 2,
    ScreensWake = 3,
    SessionActive = 4,
    AppLaunch = 5,
    LiveHidden = 6,
    EventTapAdded = 7,
    Vnode = 8,
    Periodic = 9,
    PendingRetry = 10,
    FlipDwell = 11,
    Stop = 12,
    ScreenSaverStopped = 13,
    HiddenClientsChanged = 14,
}

impl Reason {
    #[cfg(target_os = "macos")]
    fn from_u8(val: u8) -> Self {
        match val {
            0 => Self::Startup,
            1 => Self::ScreenUnlocked,
            2 => Self::Wake,
            3 => Self::ScreensWake,
            4 => Self::SessionActive,
            5 => Self::AppLaunch,
            6 => Self::LiveHidden,
            7 => Self::EventTapAdded,
            8 => Self::Vnode,
            9 => Self::Periodic,
            10 => Self::PendingRetry,
            11 => Self::FlipDwell,
            13 => Self::ScreenSaverStopped,
            14 => Self::HiddenClientsChanged,
            _ => Self::Stop,
        }
    }

    #[cfg(target_os = "macos")]
    pub const fn as_cstr(self) -> &'static std::ffi::CStr {
        match self {
            Self::Startup => c"startup",
            Self::ScreenUnlocked => c"screenUnlocked",
            Self::Wake => c"wake",
            Self::ScreensWake => c"screensWake",
            Self::SessionActive => c"sessionActive",
            Self::AppLaunch => c"appLaunch",
            Self::LiveHidden => c"liveHidden",
            Self::EventTapAdded => c"eventTapAdded",
            Self::Vnode => c"vnode",
            Self::Periodic => c"periodic",
            Self::PendingRetry => c"pendingRetry",
            Self::FlipDwell => c"flipDwell",
            Self::Stop => c"stop",
            Self::ScreenSaverStopped => c"screenSaverStopped",
            Self::HiddenClientsChanged => c"hiddenClientsChanged",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WriteOp {
    /// Pre-arm `isAllowed = true` while locked for zero-dwell unlock.
    PreArmAllow,
    /// Step 1 of a 2-step live `true -> false` transition.
    LiveFlipAllow { reason: Reason },
    /// Write `isAllowed = false`.
    Disallow { reason: Reason, pre_armed: bool },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TimerOp<T> {
    Keep,
    Cancel,
    Schedule(T),
}

impl<T> Default for TimerOp<T> {
    fn default() -> Self {
        Self::Keep
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScheduledCheck {
    pub delay_ms: u64,
    pub generation: u64,
    pub reason: Reason,
    pub allow_live_flip: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FlipDwell {
    pub delay_ms: u64,
    pub session_id: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AxVerify {
    pub delay_ms: u64,
    pub session_id: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogNote {
    AccessDenied,
    VerifiedHidden,
    RestartingMenuBarAgent,
    CooldownSkipped { reason: Reason },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    Startup {
        cc_granted: bool,
        screen_locked: bool,
    },
    ScreenLocked {
        cc_granted: bool,
    },
    ScreenUnlocked,
    ScreenSaverStarted {
        cc_granted: bool,
    },
    ScreenSaverStopped {
        screen_locked: bool,
    },
    WillSleep {
        cc_granted: bool,
    },
    ScreensDidSleep {
        cc_granted: bool,
    },
    Wake {
        screen_locked: bool,
    },
    ScreensWake {
        screen_locked: bool,
    },
    SessionActive {
        screen_locked: bool,
    },
    AppLaunched {
        screen_locked: bool,
    },
    LiveActivitiesHidden {
        screen_locked: bool,
    },
    EventTapAdded {
        screen_locked: bool,
    },
    HiddenClientsChanged {
        screen_locked: bool,
    },
    VnodeChanged {
        cc_granted: bool,
        screen_locked: bool,
    },
    PeriodicTick {
        cc_granted: bool,
        screen_locked: bool,
        plist_changed: bool,
        ax_icon_visible: bool,
    },
    ScheduledCheckFired {
        generation: u64,
        reason: Reason,
        allow_live_flip: bool,
        cc_granted: bool,
        screen_locked: bool,
        ax_icon_visible: bool,
    },
    FlipDwellCompleted {
        session_id: u64,
        screen_locked: bool,
    },
    VerifyAfterFlipFired {
        session_id: u64,
        screen_locked: bool,
        ax_icon_visible: bool,
    },
    /// Closed-loop feedback when a `WriteOp` fails at the I/O layer so internal
    /// FSM state never diverges from on-disk preferences.
    WriteFailed {
        op: WriteOp,
    },
    Stop {
        cc_granted: bool,
    },
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Actions {
    pub write: Option<WriteOp>,
    pub check_timer: TimerOp<ScheduledCheck>,
    pub dwell_timer: TimerOp<FlipDwell>,
    pub ax_verify_timer: TimerOp<AxVerify>,
    /// `Some(true)` suspends background periodic timers (screen locked);
    /// `Some(false)` resumes them (screen unlocked / startup unlocked).
    pub periodic_paused: Option<bool>,
    pub restart_menubar_agent: bool,
    pub log_note: Option<LogNote>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum UnlockPhase {
    /// Adaptive probing for `AXVisualSupportAgent`'s `AnyHost` recreation signal
    /// (`attempt` in `1..=UNLOCK_SETTLE_MAX_PROBES`, capping at 400ms total).
    Probing { attempt: u8 },
    /// Recreation signal observed; waiting `UNLOCK_COMMIT_MARGIN_MS` for `MenuBarAgent`
    /// to finish registering its new status-item scene before committing Disallow.
    Committing,
}

/// Core lifecycle state. Illegal flag combinations (e.g. simultaneously flipping
/// and pre-armed, or wedged `unlock_pending` after a superseded generation) are
/// unrepresentable by construction.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum Mode {
    #[default]
    Idle,
    /// Pre-armed with `isAllowed = true` while locked, sleeping, or covered by Screen Saver.
    ArmedForUnlock,
    /// Adaptively settling after unlock / wake / screen-saver stop.
    UnlockSettling {
        generation: u64,
        pre_armed: bool,
        phase: UnlockPhase,
    },
    /// Mid-flight 2-step `true -> false` live flip waiting for dwell completion.
    Flipping {
        session_id: u64,
        retry_pending: bool,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct PendingCheck {
    generation: u64,
    allow_live_flip: bool,
}

#[derive(Debug, Default)]
pub struct AllowlistFsm {
    mode: Mode,
    pending_check: Option<PendingCheck>,
    logged_denied: bool,
    schedule_gen: u64,
    session_id: u64,
    last_flip_ms: Option<u64>,
    restart_escalations: u32,
    last_restart_ms: Option<u64>,
}

impl AllowlistFsm {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_armed_for_unlock(&self) -> bool {
        matches!(
            self.mode,
            Mode::ArmedForUnlock | Mode::UnlockSettling { pre_armed: true, .. }
        )
    }

    /// Cheap pre-I/O query: returns `false` if a VNODE change should be ignored
    /// without running `stat`/`sandbox_check`/`CGSession`.
    pub fn wants_vnode_io(&self) -> bool {
        matches!(self.mode, Mode::Idle)
    }

    /// Cheap pre-I/O query: returns `false` while locked/settling/flipping so
    /// periodic ticks do zero syscalls or IPCs when the FSM will ignore them.
    pub fn wants_periodic_io(&self) -> bool {
        matches!(self.mode, Mode::Idle)
    }

    /// Cheap pre-I/O query: returns `false` if a scheduled check timer token is
    /// already stale, avoiding unnecessary `CGSession`/`AX` IPCs.
    pub fn is_check_gen_live(&self, generation: u64) -> bool {
        match self.mode {
            Mode::UnlockSettling { generation: active, .. } => generation == active,
            _ => self.pending_check.is_some_and(|p| p.generation == generation),
        }
    }

    /// Cheap pre-I/O query: returns `true` during adaptive unlock/wake probing so the
    /// bridge can perform the ~1us `CFPreferences` recreate check without AX IPC.
    pub fn is_unlock_probing(&self) -> bool {
        matches!(
            self.mode,
            Mode::UnlockSettling {
                phase: UnlockPhase::Probing { .. },
                ..
            }
        )
    }

    /// Returns `true` only when AX icon visibility can actually change the
    /// scheduled check decision (i.e. passive checks when not pre-armed).
    pub fn needs_ax_for_check(&self, allow_live_flip: bool) -> bool {
        if allow_live_flip {
            return false;
        }
        !matches!(
            self.mode,
            Mode::ArmedForUnlock
                | Mode::UnlockSettling {
                    pre_armed: true,
                    ..
                }
                | Mode::Flipping { .. }
        )
    }

    /// Cheap pre-I/O query for `FlipDwellCompleted` and `VerifyAfterFlipFired`.
    pub fn is_session_live(&self, session_id: u64) -> bool {
        session_id == self.session_id
    }

    pub fn step(&mut self, ev: Event, now_ms: u64) -> Actions {
        let mut out = Actions::default();

        match ev {
            Event::Startup {
                cc_granted,
                screen_locked,
            } => {
                if !cc_granted {
                    if !self.logged_denied {
                        self.logged_denied = true;
                        out.log_note = Some(LogNote::AccessDenied);
                    }
                    out.periodic_paused = Some(screen_locked);
                } else {
                    self.logged_denied = false;
                    if screen_locked {
                        // Started while locked (e.g., kickstart over SSH or fast-user-switch):
                        // pre-arm immediately so the very first unlock clears the icon in one write.
                        self.mode = Mode::ArmedForUnlock;
                        out.write = Some(WriteOp::PreArmAllow);
                        out.periodic_paused = Some(true);
                    } else {
                        out.write = Some(WriteOp::Disallow {
                            reason: Reason::Startup,
                            pre_armed: false,
                        });
                        self.schedule_check(
                            &mut out,
                            STARTUP_FLIP_DELAY_MS,
                            Reason::Startup,
                            true,
                        );
                        out.periodic_paused = Some(false);
                    }
                }
            }

            Event::ScreenLocked { cc_granted }
            | Event::ScreenSaverStarted { cc_granted }
            | Event::WillSleep { cc_granted }
            | Event::ScreensDidSleep { cc_granted } => {
                // Cancel any pending unlock/check/dwell/verify timers so nothing can
                // disarm or write isAllowed=false while the screen is locked, sleeping,
                // or covered by Screen Saver (where AXVisualSupportAgent tears down its menu extra).
                self.schedule_gen = self.schedule_gen.wrapping_add(1);
                self.session_id = self.session_id.wrapping_add(1);
                self.pending_check = None;
                out.check_timer = TimerOp::Cancel;
                out.dwell_timer = TimerOp::Cancel;
                out.ax_verify_timer = TimerOp::Cancel;
                out.periodic_paused = Some(true);

                let already_pre_armed = self.is_armed_for_unlock();
                if already_pre_armed {
                    self.mode = Mode::ArmedForUnlock;
                } else if cc_granted {
                    self.mode = Mode::ArmedForUnlock;
                    out.write = Some(WriteOp::PreArmAllow);
                } else {
                    self.mode = Mode::Idle;
                }
            }

            Event::ScreenUnlocked => {
                self.enter_unlock_settling(&mut out, Reason::ScreenUnlocked);
            }

            Event::ScreenSaverStopped { screen_locked } => {
                // Moving the mouse during a locked Screen Saver dismisses the Screen Saver
                // to reveal the Lock Screen password prompt while still locked; stay armed
                // until ScreenUnlocked arrives.
                if !screen_locked {
                    self.enter_unlock_settling(&mut out, Reason::ScreenSaverStopped);
                }
            }

            Event::Wake { screen_locked } => {
                if !screen_locked && matches!(self.mode, Mode::ArmedForUnlock) {
                    self.enter_unlock_settling(&mut out, Reason::Wake);
                } else {
                    self.schedule_if_idle(&mut out, screen_locked, WAKE_DELAY_MS, Reason::Wake, true);
                }
            }
            Event::ScreensWake { screen_locked } => {
                if !screen_locked && matches!(self.mode, Mode::ArmedForUnlock) {
                    self.enter_unlock_settling(&mut out, Reason::ScreensWake);
                } else {
                    self.schedule_if_idle(
                        &mut out,
                        screen_locked,
                        SCREENS_WAKE_DELAY_MS,
                        Reason::ScreensWake,
                        true,
                    );
                }
            }
            Event::SessionActive { screen_locked } => {
                if !screen_locked && matches!(self.mode, Mode::ArmedForUnlock) {
                    self.enter_unlock_settling(&mut out, Reason::SessionActive);
                } else {
                    self.schedule_if_idle(
                        &mut out,
                        screen_locked,
                        SESSION_ACTIVE_DELAY_MS,
                        Reason::SessionActive,
                        true,
                    );
                }
            }
            Event::AppLaunched { screen_locked } => {
                self.schedule_if_idle(
                    &mut out,
                    screen_locked,
                    APP_LAUNCH_DELAY_MS,
                    Reason::AppLaunch,
                    true,
                );
            }
            Event::LiveActivitiesHidden { screen_locked } => {
                self.schedule_if_idle(
                    &mut out,
                    screen_locked,
                    LIVE_HIDDEN_DELAY_MS,
                    Reason::LiveHidden,
                    true,
                );
            }
            Event::EventTapAdded { screen_locked } => {
                self.schedule_if_idle(
                    &mut out,
                    screen_locked,
                    EVENT_TAP_DELAY_MS,
                    Reason::EventTapAdded,
                    false,
                );
            }
            Event::HiddenClientsChanged { screen_locked } => {
                self.schedule_if_idle(
                    &mut out,
                    screen_locked,
                    HIDDEN_CLIENTS_DELAY_MS,
                    Reason::HiddenClientsChanged,
                    false,
                );
            }

            Event::VnodeChanged {
                cc_granted,
                screen_locked,
            } => {
                if matches!(self.mode, Mode::Idle) {
                    self.apply_check(
                        &mut out,
                        Reason::Vnode,
                        false,
                        cc_granted,
                        screen_locked,
                        false,
                        now_ms,
                    );
                }
            }

            Event::PeriodicTick {
                cc_granted,
                screen_locked,
                plist_changed,
                ax_icon_visible,
            } => {
                if !matches!(self.mode, Mode::Idle) {
                    return out;
                }
                let was_denied = self.logged_denied;
                if !cc_granted {
                    if !self.logged_denied {
                        self.logged_denied = true;
                        out.log_note = Some(LogNote::AccessDenied);
                    }
                } else if was_denied || plist_changed || ax_icon_visible {
                    let reason = if was_denied {
                        Reason::Startup
                    } else {
                        Reason::Periodic
                    };
                    self.apply_check(
                        &mut out,
                        reason,
                        was_denied || ax_icon_visible,
                        cc_granted,
                        screen_locked,
                        ax_icon_visible,
                        now_ms,
                    );
                }
            }

            Event::ScheduledCheckFired {
                generation,
                reason,
                allow_live_flip,
                cc_granted,
                screen_locked,
                ax_icon_visible,
            } => {
                if !self.is_check_gen_live(generation) {
                    return out;
                }
                self.pending_check = None;

                // If we were settling after unlock/wake/screensaver-stop, run adaptive
                // probing before committing Disallow.
                if let Mode::UnlockSettling {
                    pre_armed, phase, ..
                } = self.mode
                {
                    if screen_locked {
                        // Locked again before the settle timer fired (even if ScreenLocked hasn't arrived yet).
                        self.mode = if pre_armed {
                            Mode::ArmedForUnlock
                        } else {
                            Mode::Idle
                        };
                        return out;
                    }
                    match phase {
                        UnlockPhase::Probing { attempt } => {
                            if ax_icon_visible {
                                // AXVisualSupportAgent has already recreated its menu extra
                                // (`AnyHost == 1`); wait only `UNLOCK_COMMIT_MARGIN_MS` for
                                // MenuBarAgent to finish registering the new status-item scene.
                                let next_gen = self.schedule_check(
                                    &mut out,
                                    UNLOCK_COMMIT_MARGIN_MS,
                                    reason,
                                    true,
                                );
                                self.mode = Mode::UnlockSettling {
                                    generation: next_gen,
                                    pre_armed,
                                    phase: UnlockPhase::Committing,
                                };
                                return out;
                            }
                            if attempt < UNLOCK_SETTLE_MAX_PROBES {
                                let next_gen = self.schedule_check(
                                    &mut out,
                                    UNLOCK_PROBE_DELAY_MS,
                                    reason,
                                    true,
                                );
                                self.mode = Mode::UnlockSettling {
                                    generation: next_gen,
                                    pre_armed,
                                    phase: UnlockPhase::Probing {
                                        attempt: attempt + 1,
                                    },
                                };
                                return out;
                            }
                        }
                        UnlockPhase::Committing => {}
                    }
                    if pre_armed {
                        if !cc_granted {
                            self.mode = Mode::ArmedForUnlock;
                            if !self.logged_denied {
                                self.logged_denied = true;
                                out.log_note = Some(LogNote::AccessDenied);
                            }
                            return out;
                        }
                        self.logged_denied = false;
                        self.mode = Mode::Idle;
                        self.last_flip_ms = Some(now_ms);
                        self.session_id = self.session_id.wrapping_add(1);
                        out.write = Some(WriteOp::Disallow {
                            reason,
                            pre_armed: true,
                        });
                        out.ax_verify_timer = TimerOp::Schedule(AxVerify {
                            delay_ms: AX_VERIFY_DELAY_MS,
                            session_id: self.session_id,
                        });
                        return out;
                    }
                    self.mode = Mode::Idle;
                }

                self.apply_check(
                    &mut out,
                    reason,
                    allow_live_flip || ax_icon_visible,
                    cc_granted,
                    screen_locked,
                    ax_icon_visible,
                    now_ms,
                );
            }

            Event::FlipDwellCompleted {
                session_id,
                screen_locked,
            } => {
                let Mode::Flipping {
                    session_id: active_sid,
                    retry_pending,
                } = self.mode
                else {
                    return out;
                };
                if session_id != active_sid {
                    return out;
                }
                self.mode = Mode::Idle;
                if screen_locked {
                    return out;
                }

                out.write = Some(WriteOp::Disallow {
                    reason: Reason::FlipDwell,
                    pre_armed: false,
                });
                if retry_pending {
                    self.schedule_check(
                        &mut out,
                        PENDING_RETRY_DELAY_MS,
                        Reason::PendingRetry,
                        true,
                    );
                } else {
                    out.ax_verify_timer = TimerOp::Schedule(AxVerify {
                        delay_ms: AX_VERIFY_DELAY_MS,
                        session_id: self.session_id,
                    });
                }
            }

            Event::VerifyAfterFlipFired {
                session_id,
                screen_locked,
                ax_icon_visible,
            } => {
                if session_id != self.session_id || screen_locked {
                    return out;
                }
                if !ax_icon_visible {
                    self.restart_escalations = 0;
                    out.log_note = Some(LogNote::VerifiedHidden);
                } else {
                    let shift = self.restart_escalations.min(5);
                    let backoff_ms = (MIN_RESTART_BACKOFF_MS << shift).min(MAX_RESTART_BACKOFF_MS);
                    let due = self
                        .last_restart_ms
                        .is_none_or(|t| now_ms.saturating_sub(t) >= backoff_ms);
                    if due {
                        self.last_restart_ms = Some(now_ms);
                        self.restart_escalations = self.restart_escalations.saturating_add(1);
                        out.restart_menubar_agent = true;
                        out.log_note = Some(LogNote::RestartingMenuBarAgent);
                    }
                }
            }

            Event::WriteFailed { op } => match op {
                WriteOp::PreArmAllow => {
                    // Failed to write isAllowed=true while locked: revert to Idle so unlock
                    // runs a full 2-step live flip instead of an ineffective single write.
                    match self.mode {
                        Mode::ArmedForUnlock => self.mode = Mode::Idle,
                        Mode::UnlockSettling {
                            generation, phase, ..
                        } => {
                            self.mode = Mode::UnlockSettling {
                                generation,
                                pre_armed: false,
                                phase,
                            };
                        }
                        _ => {}
                    }
                }
                WriteOp::LiveFlipAllow { .. } => {
                    // Failed Step 1 of live flip: abort dwell timer and return to Idle.
                    if matches!(self.mode, Mode::Flipping { .. }) {
                        self.mode = Mode::Idle;
                        self.session_id = self.session_id.wrapping_add(1);
                        out.dwell_timer = TimerOp::Cancel;
                    }
                }
                WriteOp::Disallow { .. } => {}
            },

            Event::Stop { cc_granted } => {
                let was_armed = self.is_armed_for_unlock();
                self.mode = Mode::Idle;
                self.pending_check = None;
                self.session_id = self.session_id.wrapping_add(1);
                self.schedule_gen = self.schedule_gen.wrapping_add(1);
                out.check_timer = TimerOp::Cancel;
                out.dwell_timer = TimerOp::Cancel;
                out.ax_verify_timer = TimerOp::Cancel;
                out.periodic_paused = Some(true);
                if was_armed && cc_granted {
                    out.write = Some(WriteOp::Disallow {
                        reason: Reason::Stop,
                        pre_armed: true,
                    });
                }
            }
        }

        out
    }

    fn enter_unlock_settling(&mut self, out: &mut Actions, reason: Reason) {
        out.periodic_paused = Some(false);

        // Leading-edge coalesce duplicate BSD + Distributed unlock/screensaver notifications
        // so the earliest +400ms settle deadline fires without extra delay.
        if matches!(self.mode, Mode::UnlockSettling { .. }) {
            return;
        }

        let pre_armed = matches!(self.mode, Mode::ArmedForUnlock);
        if matches!(self.mode, Mode::Flipping { .. }) {
            self.session_id = self.session_id.wrapping_add(1);
            out.dwell_timer = TimerOp::Cancel;
            out.ax_verify_timer = TimerOp::Cancel;
        }

        let generation = self.schedule_check(out, UNLOCK_PROBE_DELAY_MS, reason, true);
        self.mode = Mode::UnlockSettling {
            generation,
            pre_armed,
            phase: UnlockPhase::Probing { attempt: 1 },
        };
    }

    fn schedule_if_idle(
        &mut self,
        out: &mut Actions,
        screen_locked: bool,
        delay_ms: u64,
        reason: Reason,
        allow_live_flip: bool,
    ) {
        if screen_locked {
            return;
        }
        match self.mode {
            Mode::Idle => {
                // Never let a passive check (EventTapAdded) downgrade an already-pending
                // active live-flip check (e.g. Startup / Wake / AppLaunched).
                if !allow_live_flip && self.pending_check.is_some_and(|p| p.allow_live_flip) {
                    return;
                }
                self.schedule_check(out, delay_ms, reason, allow_live_flip);
            }
            Mode::Flipping {
                session_id,
                retry_pending,
            } => {
                if allow_live_flip && !retry_pending {
                    self.mode = Mode::Flipping {
                        session_id,
                        retry_pending: true,
                    };
                }
            }
            Mode::ArmedForUnlock | Mode::UnlockSettling { .. } => {}
        }
    }

    fn schedule_check(
        &mut self,
        out: &mut Actions,
        delay_ms: u64,
        reason: Reason,
        allow_live_flip: bool,
    ) -> u64 {
        self.schedule_gen = self.schedule_gen.wrapping_add(1);
        let generation = self.schedule_gen;
        self.pending_check = Some(PendingCheck {
            generation,
            allow_live_flip,
        });
        out.check_timer = TimerOp::Schedule(ScheduledCheck {
            delay_ms,
            generation,
            reason,
            allow_live_flip,
        });
        generation
    }

    #[allow(clippy::too_many_arguments)]
    fn apply_check(
        &mut self,
        out: &mut Actions,
        reason: Reason,
        allow_live_flip: bool,
        cc_granted: bool,
        screen_locked: bool,
        ax_icon_visible: bool,
        now_ms: u64,
    ) {
        if screen_locked {
            return;
        }
        match self.mode {
            Mode::ArmedForUnlock | Mode::UnlockSettling { .. } => return,
            Mode::Flipping {
                session_id,
                retry_pending,
            } => {
                if allow_live_flip && !retry_pending {
                    self.mode = Mode::Flipping {
                        session_id,
                        retry_pending: true,
                    };
                }
                return;
            }
            Mode::Idle => {}
        }

        if !cc_granted {
            if !self.logged_denied {
                self.logged_denied = true;
                out.log_note = Some(LogNote::AccessDenied);
            }
            return;
        }
        self.logged_denied = false;

        let should_flip = ax_icon_visible || allow_live_flip;
        if !should_flip {
            out.write = Some(WriteOp::Disallow {
                reason,
                pre_armed: false,
            });
            self.restart_escalations = 0;
            return;
        }

        // Explicit unlock/screensaver-stop events are coalesced via Mode::UnlockSettling;
        // never drop a genuine rapid lock->unlock->lock->unlock cycle via cooldown.
        if reason != Reason::ScreenUnlocked && reason != Reason::ScreenSaverStopped {
            let cooldown_ms = if allow_live_flip {
                LIVE_FLIP_COOLDOWN_MS
            } else {
                PASSIVE_FLIP_COOLDOWN_MS
            };
            if self
                .last_flip_ms
                .is_some_and(|t| now_ms.saturating_sub(t) < cooldown_ms)
            {
                out.write = Some(WriteOp::Disallow {
                    reason,
                    pre_armed: false,
                });
                out.log_note = Some(LogNote::CooldownSkipped { reason });
                return;
            }
        }

        // Start 2-step live flip: write isAllowed=true now, then isAllowed=false after 300ms.
        self.last_flip_ms = Some(now_ms);
        self.session_id = self.session_id.wrapping_add(1);
        self.mode = Mode::Flipping {
            session_id: self.session_id,
            retry_pending: false,
        };
        out.write = Some(WriteOp::LiveFlipAllow { reason });
        out.dwell_timer = TimerOp::Schedule(FlipDwell {
            delay_ms: FLIP_DWELL_MS,
            session_id: self.session_id,
        });
        out.ax_verify_timer = TimerOp::Cancel;
    }
}

#[cfg(target_os = "macos")]
mod ffi {
    use std::ffi::c_char;
    use std::mem::{offset_of, size_of};

    use super::{AllowlistFsm, Event, LogNote, Reason, TimerOp, WriteOp};

    const EV_FLAG_ALLOW_LIVE_FLIP: u8 = 1 << 0;
    const EV_FLAG_CC_GRANTED: u8 = 1 << 1;
    const EV_FLAG_SCREEN_LOCKED: u8 = 1 << 2;
    const EV_FLAG_PLIST_CHANGED: u8 = 1 << 3;
    const EV_FLAG_AX_ICON_VISIBLE: u8 = 1 << 4;
    const EV_FLAG_FAILED_PRE_ARMED: u8 = 1 << 5;

    const ACT_FLAG_RESTART_MENUBAR: u8 = 1 << 0;
    const ACT_FLAG_CHECK_ALLOW_FLIP: u8 = 1 << 1;
    const ACT_FLAG_WRITE_PRE_ARMED: u8 = 1 << 2;

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct RawFsmEvent {
        pub now_ms: u64,
        pub token: u64,
        pub kind: u8,
        pub reason: u8,
        pub flags: u8,
        pub failed_op: u8,
        pub _pad: u32,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    pub struct RawFsmActions {
        pub check_gen: u64,
        pub session_id: u64,
        pub check_delay_ms: u32,
        pub dwell_delay_ms: u32,
        pub verify_delay_ms: u32,
        pub write_op: u8,
        pub write_reason: u8,
        pub check_timer_op: u8,
        pub check_reason: u8,
        pub dwell_timer_op: u8,
        pub verify_timer_op: u8,
        pub periodic_op: u8,
        pub log_note: u8,
        pub log_reason: u8,
        pub flags: u8,
        pub _pad: u16,
    }

    // Compile-time layout assertions mirroring `_Static_assert`s in `src/fsm_ffi.h`.
    const _: () = {
        assert!(size_of::<RawFsmEvent>() == 24);
        assert!(offset_of!(RawFsmEvent, token) == 8);
        assert!(offset_of!(RawFsmEvent, kind) == 16);
        assert!(offset_of!(RawFsmEvent, failed_op) == 19);

        assert!(size_of::<RawFsmActions>() == 40);
        assert!(offset_of!(RawFsmActions, session_id) == 8);
        assert!(offset_of!(RawFsmActions, check_delay_ms) == 16);
        assert!(offset_of!(RawFsmActions, write_op) == 28);
        assert!(offset_of!(RawFsmActions, flags) == 37);
    };

    fn decode_event(raw: RawFsmEvent) -> Option<Event> {
        let allow_live_flip = (raw.flags & EV_FLAG_ALLOW_LIVE_FLIP) != 0;
        let cc_granted = (raw.flags & EV_FLAG_CC_GRANTED) != 0;
        let screen_locked = (raw.flags & EV_FLAG_SCREEN_LOCKED) != 0;
        let plist_changed = (raw.flags & EV_FLAG_PLIST_CHANGED) != 0;
        let ax_icon_visible = (raw.flags & EV_FLAG_AX_ICON_VISIBLE) != 0;
        let failed_pre_armed = (raw.flags & EV_FLAG_FAILED_PRE_ARMED) != 0;
        let reason = Reason::from_u8(raw.reason);

        Some(match raw.kind {
            0 => Event::Startup {
                cc_granted,
                screen_locked,
            },
            1 => Event::ScreenLocked { cc_granted },
            2 => Event::ScreenUnlocked,
            3 => Event::Wake { screen_locked },
            4 => Event::ScreensWake { screen_locked },
            5 => Event::SessionActive { screen_locked },
            6 => Event::AppLaunched { screen_locked },
            7 => Event::LiveActivitiesHidden { screen_locked },
            8 => Event::EventTapAdded { screen_locked },
            9 => Event::VnodeChanged {
                cc_granted,
                screen_locked,
            },
            10 => Event::PeriodicTick {
                cc_granted,
                screen_locked,
                plist_changed,
                ax_icon_visible,
            },
            11 => Event::ScheduledCheckFired {
                generation: raw.token,
                reason,
                allow_live_flip,
                cc_granted,
                screen_locked,
                ax_icon_visible,
            },
            12 => Event::FlipDwellCompleted {
                session_id: raw.token,
                screen_locked,
            },
            13 => Event::VerifyAfterFlipFired {
                session_id: raw.token,
                screen_locked,
                ax_icon_visible,
            },
            14 => {
                let op = match raw.failed_op {
                    1 => WriteOp::PreArmAllow,
                    2 => WriteOp::LiveFlipAllow { reason },
                    3 => WriteOp::Disallow {
                        reason,
                        pre_armed: failed_pre_armed,
                    },
                    _ => return None,
                };
                Event::WriteFailed { op }
            }
            15 => Event::Stop { cc_granted },
            16 => Event::ScreenSaverStarted { cc_granted },
            17 => Event::ScreenSaverStopped { screen_locked },
            18 => Event::HiddenClientsChanged { screen_locked },
            19 => Event::WillSleep { cc_granted },
            20 => Event::ScreensDidSleep { cc_granted },
            _ => return None,
        })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_new() -> *mut AllowlistFsm {
        Box::into_raw(Box::new(AllowlistFsm::new()))
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_free(fsm: *mut AllowlistFsm) {
        if !fsm.is_null() {
            unsafe {
                drop(Box::from_raw(fsm));
            }
        }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_wants_vnode_io(fsm: *const AllowlistFsm) -> bool {
        !fsm.is_null() && unsafe { (*fsm).wants_vnode_io() }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_wants_periodic_io(fsm: *const AllowlistFsm) -> bool {
        !fsm.is_null() && unsafe { (*fsm).wants_periodic_io() }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_is_check_gen_live(
        fsm: *const AllowlistFsm,
        generation: u64,
    ) -> bool {
        !fsm.is_null() && unsafe { (*fsm).is_check_gen_live(generation) }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_is_unlock_probing(fsm: *const AllowlistFsm) -> bool {
        !fsm.is_null() && unsafe { (*fsm).is_unlock_probing() }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_needs_ax_for_check(
        fsm: *const AllowlistFsm,
        allow_live_flip: bool,
    ) -> bool {
        !fsm.is_null() && unsafe { (*fsm).needs_ax_for_check(allow_live_flip) }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_is_session_live(
        fsm: *const AllowlistFsm,
        session_id: u64,
    ) -> bool {
        !fsm.is_null() && unsafe { (*fsm).is_session_live(session_id) }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_fsm_reason_name(reason: u8) -> *const c_char {
        Reason::from_u8(reason).as_cstr().as_ptr()
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn nolive_allowlist_fsm_step(
        fsm: *mut AllowlistFsm,
        raw_ev: RawFsmEvent,
    ) -> RawFsmActions {
        let mut out = RawFsmActions::default();
        if fsm.is_null() {
            return out;
        }
        let Some(ev) = decode_event(raw_ev) else {
            return out;
        };

        let a = unsafe { (*fsm).step(ev, raw_ev.now_ms) };

        if let Some(write) = a.write {
            match write {
                WriteOp::PreArmAllow => out.write_op = 1,
                WriteOp::LiveFlipAllow { reason } => {
                    out.write_op = 2;
                    out.write_reason = reason as u8;
                }
                WriteOp::Disallow { reason, pre_armed } => {
                    out.write_op = 3;
                    out.write_reason = reason as u8;
                    if pre_armed {
                        out.flags |= ACT_FLAG_WRITE_PRE_ARMED;
                    }
                }
            }
        }

        match a.check_timer {
            TimerOp::Keep => {}
            TimerOp::Cancel => out.check_timer_op = 1,
            TimerOp::Schedule(s) => {
                out.check_timer_op = 2;
                out.check_delay_ms = s.delay_ms.min(u32::MAX as u64) as u32;
                out.check_gen = s.generation;
                out.check_reason = s.reason as u8;
                if s.allow_live_flip {
                    out.flags |= ACT_FLAG_CHECK_ALLOW_FLIP;
                }
            }
        }

        match a.dwell_timer {
            TimerOp::Keep => {}
            TimerOp::Cancel => out.dwell_timer_op = 1,
            TimerOp::Schedule(d) => {
                out.dwell_timer_op = 2;
                out.dwell_delay_ms = d.delay_ms.min(u32::MAX as u64) as u32;
                out.session_id = d.session_id;
            }
        }

        match a.ax_verify_timer {
            TimerOp::Keep => {}
            TimerOp::Cancel => out.verify_timer_op = 1,
            TimerOp::Schedule(v) => {
                out.verify_timer_op = 2;
                out.verify_delay_ms = v.delay_ms.min(u32::MAX as u64) as u32;
                out.session_id = v.session_id;
            }
        }

        out.periodic_op = match a.periodic_paused {
            None => 0,
            Some(true) => 1,
            Some(false) => 2,
        };

        if let Some(note) = a.log_note {
            match note {
                LogNote::AccessDenied => out.log_note = 1,
                LogNote::VerifiedHidden => out.log_note = 2,
                LogNote::RestartingMenuBarAgent => out.log_note = 3,
                LogNote::CooldownSkipped { reason } => {
                    out.log_note = 4;
                    out.log_reason = reason as u8;
                }
            }
        }

        if a.restart_menubar_agent {
            out.flags |= ACT_FLAG_RESTART_MENUBAR;
        }

        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scheduled(a: Actions) -> ScheduledCheck {
        match a.check_timer {
            TimerOp::Schedule(s) => s,
            other => panic!("expected TimerOp::Schedule(check), got {other:?}"),
        }
    }

    /// Drives the adaptive unlock/wake probing loop until the final commit action.
    /// If `recreate_on_probe` is `Some(k)` (1-based), simulates `AnyHost == 1` on
    /// probe `k`, transitioning to `Committing` (+60ms) and then returning `(action, elapsed_ms)`.
    /// If `None`, simulates `AnyHost == 0` on all probes until the 400ms max-probe cap.
    fn drive_unlock_settle(
        fsm: &mut AllowlistFsm,
        mut cur: ScheduledCheck,
        start_ms: u64,
        recreate_on_probe: Option<u8>,
    ) -> (Actions, u64) {
        let mut elapsed = 0u64;
        let mut probe = 0u8;
        loop {
            elapsed += cur.delay_ms;
            let probing = fsm.is_unlock_probing();
            let ax_visible = if probing {
                probe += 1;
                recreate_on_probe == Some(probe)
            } else {
                false
            };
            let act = fsm.step(
                Event::ScheduledCheckFired {
                    generation: cur.generation,
                    reason: cur.reason,
                    allow_live_flip: cur.allow_live_flip,
                    cc_granted: true,
                    screen_locked: false,
                    ax_icon_visible: ax_visible,
                },
                start_ms + elapsed,
            );
            if act.write.is_some() {
                return (act, elapsed);
            }
            cur = scheduled(act);
        }
    }

    fn dwell(a: Actions) -> FlipDwell {
        match a.dwell_timer {
            TimerOp::Schedule(d) => d,
            other => panic!("expected dwell timer, got {other:?}"),
        }
    }

    fn verify(a: Actions) -> AxVerify {
        match a.ax_verify_timer {
            TimerOp::Schedule(v) => v,
            other => panic!("expected ax verify timer, got {other:?}"),
        }
    }

    #[test]
    fn startup_writes_disallow_and_schedules_fast_flip() {
        let mut fsm = AllowlistFsm::new();
        let a1 = fsm.step(
            Event::Startup {
                cc_granted: true,
                screen_locked: false,
            },
            10_000,
        );
        assert_eq!(
            a1.write,
            Some(WriteOp::Disallow {
                reason: Reason::Startup,
                pre_armed: false,
            })
        );
        let s1 = scheduled(a1);
        assert_eq!(s1.delay_ms, STARTUP_FLIP_DELAY_MS);
        assert!(s1.allow_live_flip);

        let a2 = fsm.step(
            Event::ScheduledCheckFired {
                generation: s1.generation,
                reason: s1.reason,
                allow_live_flip: s1.allow_live_flip,
                cc_granted: true,
                screen_locked: false,
                ax_icon_visible: false,
            },
            10_600,
        );
        assert_eq!(
            a2.write,
            Some(WriteOp::LiveFlipAllow {
                reason: Reason::Startup
            })
        );
        let d = dwell(a2);
        assert_eq!(d.delay_ms, FLIP_DWELL_MS);

        let a3 = fsm.step(
            Event::FlipDwellCompleted {
                session_id: d.session_id,
                screen_locked: false,
            },
            10_900,
        );
        assert_eq!(
            a3.write,
            Some(WriteOp::Disallow {
                reason: Reason::FlipDwell,
                pre_armed: false,
            })
        );
        let _ = verify(a3);
    }

    #[test]
    fn startup_while_locked_pre_arms_immediately() {
        let mut fsm = AllowlistFsm::new();
        let a1 = fsm.step(
            Event::Startup {
                cc_granted: true,
                screen_locked: true,
            },
            1_000,
        );
        assert_eq!(a1.write, Some(WriteOp::PreArmAllow));
        assert_eq!(a1.periodic_paused, Some(true));
        assert!(fsm.is_armed_for_unlock());
        assert!(!fsm.wants_periodic_io());
        assert!(!fsm.wants_vnode_io());
    }

    #[test]
    fn lock_unlock_pre_arms_for_single_write_zero_dwell() {
        let mut fsm = AllowlistFsm::new();

        let lock = fsm.step(Event::ScreenLocked { cc_granted: true }, 100_000);
        assert_eq!(lock.write, Some(WriteOp::PreArmAllow));
        assert_eq!(lock.periodic_paused, Some(true));
        assert!(fsm.is_armed_for_unlock());

        // Duplicate lock notification (BSD + Distributed) is a no-op.
        let lock2 = fsm.step(Event::ScreenLocked { cc_granted: true }, 100_002);
        assert_eq!(lock2.write, None);
        assert!(fsm.is_armed_for_unlock());

        // Unlock starts adaptive probing (+80ms).
        let unlock = fsm.step(Event::ScreenUnlocked, 110_000);
        assert_eq!(unlock.periodic_paused, Some(false));
        let su = scheduled(unlock);
        assert_eq!(su.delay_ms, UNLOCK_PROBE_DELAY_MS);
        assert!(fsm.is_unlock_probing());

        // When AnyHost flips on probe 1 (+80ms), commits +60ms later (140ms total, zero dwell)!
        let (apply, elapsed) = drive_unlock_settle(&mut fsm, su, 110_000, Some(1));
        assert_eq!(elapsed, UNLOCK_PROBE_DELAY_MS + UNLOCK_COMMIT_MARGIN_MS);
        assert_eq!(
            apply.write,
            Some(WriteOp::Disallow {
                reason: Reason::ScreenUnlocked,
                pre_armed: true,
            })
        );
        assert_eq!(apply.dwell_timer, TimerOp::Keep);
        assert!(!fsm.is_armed_for_unlock());
    }

    #[test]
    fn duplicate_unlock_uses_leading_edge_coalescing() {
        let mut fsm = AllowlistFsm::new();
        fsm.step(Event::ScreenLocked { cc_granted: true }, 50_000);

        // Both BSD + Distributed unlock fire 50ms apart.
        let u_bsd = fsm.step(Event::ScreenUnlocked, 60_000);
        let s1 = scheduled(u_bsd);

        let u_dnc = fsm.step(Event::ScreenUnlocked, 60_050);
        // Leading-edge coalesce: duplicate does NOT reset the timer or delay hiding!
        assert_eq!(u_dnc.check_timer, TimerOp::Keep);
        assert!(fsm.is_check_gen_live(s1.generation));

        let (apply, elapsed) = drive_unlock_settle(&mut fsm, s1, 60_000, None);
        assert_eq!(
            elapsed,
            UNLOCK_PROBE_DELAY_MS * u64::from(UNLOCK_SETTLE_MAX_PROBES)
        );
        assert_eq!(
            apply.write,
            Some(WriteOp::Disallow {
                reason: Reason::ScreenUnlocked,
                pre_armed: true,
            })
        );
        assert!(!fsm.is_armed_for_unlock());
    }

    #[test]
    fn lock_screen_event_tap_and_vnode_cannot_disarm_or_poison_unlock() {
        let mut fsm = AllowlistFsm::new();

        let lock = fsm.step(Event::ScreenLocked { cc_granted: true }, 100_000);
        assert_eq!(lock.write, Some(WriteOp::PreArmAllow));
        assert!(fsm.is_armed_for_unlock());

        let tap = fsm.step(
            Event::EventTapAdded {
                screen_locked: true,
            },
            100_200,
        );
        assert_eq!(tap.check_timer, TimerOp::Keep);

        // Even a stale pre-lock EventTapAdded timer is rejected.
        let stale_tap = fsm.step(
            Event::ScheduledCheckFired {
                generation: 0,
                reason: Reason::EventTapAdded,
                allow_live_flip: false,
                cc_granted: true,
                screen_locked: true,
                ax_icon_visible: false,
            },
            102_200,
        );
        assert_eq!(stale_tap.write, None);
        assert!(fsm.is_armed_for_unlock());

        let vnode = fsm.step(
            Event::VnodeChanged {
                cc_granted: true,
                screen_locked: true,
            },
            102_300,
        );
        assert_eq!(vnode.write, None);
        assert!(fsm.is_armed_for_unlock());

        let wake = fsm.step(
            Event::ScreensWake {
                screen_locked: true,
            },
            102_500,
        );
        assert_eq!(wake.check_timer, TimerOp::Keep);
        assert!(fsm.is_armed_for_unlock());

        // Real unlock 0.5s later succeeds cleanly with pre-armed single write.
        let su = scheduled(fsm.step(Event::ScreenUnlocked, 103_000));
        let (apply, _) = drive_unlock_settle(&mut fsm, su, 103_000, Some(1));
        assert_eq!(
            apply.write,
            Some(WriteOp::Disallow {
                reason: Reason::ScreenUnlocked,
                pre_armed: true,
            })
        );
        assert!(!fsm.is_armed_for_unlock());
    }

    #[test]
    fn rapid_lock_unlock_lock_unlock_never_drops_second_unlock() {
        let mut fsm = AllowlistFsm::new();

        assert_eq!(
            fsm.step(Event::ScreenLocked { cc_granted: true }, 10_000)
                .write,
            Some(WriteOp::PreArmAllow)
        );
        let u1 = scheduled(fsm.step(Event::ScreenUnlocked, 11_000));

        // Immediately lock again BEFORE u1's probe timer fires!
        let lock2 = fsm.step(Event::ScreenLocked { cc_granted: true }, 11_040);
        assert_eq!(lock2.write, None); // still pre-armed
        assert_eq!(lock2.check_timer, TimerOp::Cancel);
        assert!(fsm.is_armed_for_unlock());

        // Stale u1 timer fires -> ignored!
        assert!(!fsm.is_check_gen_live(u1.generation));
        let stale_u1 = fsm.step(
            Event::ScheduledCheckFired {
                generation: u1.generation,
                reason: u1.reason,
                allow_live_flip: u1.allow_live_flip,
                cc_granted: true,
                screen_locked: false,
                ax_icon_visible: false,
            },
            11_080,
        );
        assert_eq!(stale_u1.write, None);
        assert!(fsm.is_armed_for_unlock());

        // Cycle 2: unlock at 11.8s -> must apply cleanly.
        let u2 = scheduled(fsm.step(Event::ScreenUnlocked, 11_800));
        let (apply2, _) = drive_unlock_settle(&mut fsm, u2, 11_800, Some(1));
        assert_eq!(
            apply2.write,
            Some(WriteOp::Disallow {
                reason: Reason::ScreenUnlocked,
                pre_armed: true,
            })
        );
        assert!(!fsm.is_armed_for_unlock());

        // Immediate third unlock without prior lock (within 1s) is NOT dropped.
        let u3 = scheduled(fsm.step(Event::ScreenUnlocked, 12_500));
        let (apply3, _) = drive_unlock_settle(&mut fsm, u3, 12_500, Some(1));
        assert_eq!(
            apply3.write,
            Some(WriteOp::LiveFlipAllow {
                reason: Reason::ScreenUnlocked
            })
        );
        let _ = dwell(apply3);
    }

    #[test]
    fn unlock_during_mid_flight_flip_never_wedges_mode() {
        // Regression test for the old `unlock_pending` permanent wedge bug:
        // a flip with pending retry interrupted by ScreenUnlocked must never wedge.
        let mut fsm = AllowlistFsm::new();
        let s1 = scheduled(fsm.step(
            Event::Startup {
                cc_granted: true,
                screen_locked: false,
            },
            0,
        ));
        let flip = dwell(fsm.step(
            Event::ScheduledCheckFired {
                generation: s1.generation,
                reason: s1.reason,
                allow_live_flip: true,
                cc_granted: true,
                screen_locked: false,
                ax_icon_visible: false,
            },
            600,
        ));
        // App launch sets retry_pending while flipping.
        fsm.step(
            Event::AppLaunched {
                screen_locked: false,
            },
            700,
        );
        // ScreenUnlocked arrives mid-flip -> cancels flip dwell cleanly.
        let u = fsm.step(Event::ScreenUnlocked, 800);
        assert_eq!(u.dwell_timer, TimerOp::Cancel);
        let su = scheduled(u);

        // Stale FlipDwellCompleted arrives -> ignored!
        let stale_dwell = fsm.step(
            Event::FlipDwellCompleted {
                session_id: flip.session_id,
                screen_locked: false,
            },
            900,
        );
        assert_eq!(stale_dwell.write, None);
        assert_eq!(stale_dwell.check_timer, TimerOp::Keep);

        // Unlock settle timer fires -> proceeds cleanly and returns to Idle after dwell.
        let (apply, _) = drive_unlock_settle(&mut fsm, su, 800, Some(1));
        let d2 = dwell(apply);
        fsm.step(
            Event::FlipDwellCompleted {
                session_id: d2.session_id,
                screen_locked: false,
            },
            1_500,
        );

        // Subsequent AppLaunched is NOT dropped!
        let app = fsm.step(
            Event::AppLaunched {
                screen_locked: false,
            },
            5_000,
        );
        let _ = scheduled(app);
    }

    #[test]
    fn write_failed_rolls_back_pre_arm_and_flip() {
        let mut fsm = AllowlistFsm::new();

        // Pre-arm write fails while locked -> unlock must fall back to full 2-step flip.
        let lock = fsm.step(Event::ScreenLocked { cc_granted: true }, 10_000);
        assert_eq!(lock.write, Some(WriteOp::PreArmAllow));
        fsm.step(
            Event::WriteFailed {
                op: WriteOp::PreArmAllow,
            },
            10_001,
        );
        assert!(!fsm.is_armed_for_unlock());

        let su = scheduled(fsm.step(Event::ScreenUnlocked, 20_000));
        let (apply, _) = drive_unlock_settle(&mut fsm, su, 20_000, Some(1));
        assert_eq!(
            apply.write,
            Some(WriteOp::LiveFlipAllow {
                reason: Reason::ScreenUnlocked
            })
        );
        let _ = dwell(apply);

        // If Step 1 LiveFlipAllow also fails -> dwell is cancelled and mode returns to Idle.
        let rb = fsm.step(
            Event::WriteFailed {
                op: WriteOp::LiveFlipAllow {
                    reason: Reason::ScreenUnlocked,
                },
            },
            20_401,
        );
        assert_eq!(rb.dwell_timer, TimerOp::Cancel);
        assert!(fsm.wants_periodic_io());
    }

    #[test]
    fn passive_event_tap_coalesces_and_never_downgrades_active_check() {
        let mut fsm = AllowlistFsm::new();

        // Burst of EventTapAdded coalesces via monotonic generation.
        let t1 = scheduled(fsm.step(
            Event::EventTapAdded {
                screen_locked: false,
            },
            1_000,
        ));
        let t2 = scheduled(fsm.step(
            Event::EventTapAdded {
                screen_locked: false,
            },
            1_050,
        ));
        assert!(!fsm.is_check_gen_live(t1.generation));
        assert!(fsm.is_check_gen_live(t2.generation));

        // Active Wake overrides passive EventTapAdded...
        let wake = scheduled(fsm.step(
            Event::Wake {
                screen_locked: false,
            },
            1_100,
        ));
        assert!(wake.allow_live_flip);

        // ...and a subsequent passive EventTapAdded must NOT downgrade active Wake!
        let tap_after = fsm.step(
            Event::EventTapAdded {
                screen_locked: false,
            },
            1_150,
        );
        assert_eq!(tap_after.check_timer, TimerOp::Keep);
        assert!(fsm.is_check_gen_live(wake.generation));
    }

    #[test]
    fn ax_verify_exponential_backoff_and_reset() {
        let mut fsm = AllowlistFsm::new();
        let s1 = scheduled(fsm.step(
            Event::Startup {
                cc_granted: true,
                screen_locked: false,
            },
            0,
        ));
        let d = dwell(fsm.step(
            Event::ScheduledCheckFired {
                generation: s1.generation,
                reason: s1.reason,
                allow_live_flip: true,
                cc_granted: true,
                screen_locked: false,
                ax_icon_visible: false,
            },
            1_000,
        ));
        let v = verify(fsm.step(
            Event::FlipDwellCompleted {
                session_id: d.session_id,
                screen_locked: false,
            },
            1_300,
        ));

        // 1st escalation fires immediately.
        let v1 = fsm.step(
            Event::VerifyAfterFlipFired {
                session_id: v.session_id,
                screen_locked: false,
                ax_icon_visible: true,
            },
            4_000,
        );
        assert!(v1.restart_menubar_agent);

        // Within 60s backoff (30s << 1 = 60s), suppressed.
        let v2_early = fsm.step(
            Event::VerifyAfterFlipFired {
                session_id: v.session_id,
                screen_locked: false,
                ax_icon_visible: true,
            },
            50_000,
        );
        assert!(!v2_early.restart_menubar_agent);

        // After 60s, escalates again.
        let v2_due = fsm.step(
            Event::VerifyAfterFlipFired {
                session_id: v.session_id,
                screen_locked: false,
                ax_icon_visible: true,
            },
            65_000,
        );
        assert!(v2_due.restart_menubar_agent);

        // When icon disappears, escalation counter resets.
        let v_clear = fsm.step(
            Event::VerifyAfterFlipFired {
                session_id: v.session_id,
                screen_locked: false,
                ax_icon_visible: false,
            },
            70_000,
        );
        assert!(!v_clear.restart_menubar_agent);
        assert_eq!(v_clear.log_note, Some(LogNote::VerifiedHidden));
        assert_eq!(fsm.restart_escalations, 0);
    }

    #[test]
    fn stop_while_armed_restores_disallow() {
        let mut fsm = AllowlistFsm::new();
        fsm.step(Event::ScreenLocked { cc_granted: true }, 10_000);
        assert!(fsm.is_armed_for_unlock());

        let stop = fsm.step(Event::Stop { cc_granted: true }, 20_000);
        assert_eq!(
            stop.write,
            Some(WriteOp::Disallow {
                reason: Reason::Stop,
                pre_armed: true,
            })
        );
        assert!(!fsm.is_armed_for_unlock());
    }

    #[test]
    fn periodic_recovers_after_late_grant() {
        let mut fsm = AllowlistFsm::new();
        let s = fsm.step(
            Event::Startup {
                cc_granted: false,
                screen_locked: false,
            },
            0,
        );
        assert_eq!(s.log_note, Some(LogNote::AccessDenied));
        assert_eq!(s.write, None);

        let p1 = fsm.step(
            Event::PeriodicTick {
                cc_granted: false,
                screen_locked: false,
                plist_changed: false,
                ax_icon_visible: false,
            },
            30_000,
        );
        assert_eq!(p1.log_note, None);

        let p2 = fsm.step(
            Event::PeriodicTick {
                cc_granted: true,
                screen_locked: false,
                plist_changed: false,
                ax_icon_visible: false,
            },
            60_000,
        );
        assert_eq!(
            p2.write,
            Some(WriteOp::LiveFlipAllow {
                reason: Reason::Startup
            })
        );
        let _ = dwell(p2);
    }

    #[test]
    fn screensaver_without_lock_pre_arms_and_flips_on_stop() {
        let mut fsm = AllowlistFsm::new();

        let start = fsm.step(Event::ScreenSaverStarted { cc_granted: true }, 10_000);
        assert_eq!(start.write, Some(WriteOp::PreArmAllow));
        assert_eq!(start.periodic_paused, Some(true));
        assert!(fsm.is_armed_for_unlock());

        // Dismiss screen saver without password lock -> adaptive probe -> single Disallow write.
        let stop = fsm.step(
            Event::ScreenSaverStopped {
                screen_locked: false,
            },
            12_000,
        );
        assert_eq!(stop.periodic_paused, Some(false));
        let sc = scheduled(stop);
        assert_eq!(sc.delay_ms, UNLOCK_PROBE_DELAY_MS);
        assert_eq!(sc.reason, Reason::ScreenSaverStopped);
        assert!(sc.allow_live_flip);

        let (done, elapsed) = drive_unlock_settle(&mut fsm, sc, 12_000, Some(1));
        assert_eq!(elapsed, UNLOCK_PROBE_DELAY_MS + UNLOCK_COMMIT_MARGIN_MS);
        assert_eq!(
            done.write,
            Some(WriteOp::Disallow {
                reason: Reason::ScreenSaverStopped,
                pre_armed: true,
            })
        );
        assert_eq!(done.dwell_timer, TimerOp::Keep);
        assert!(fsm.wants_periodic_io());
    }

    #[test]
    fn screensaver_stop_while_still_locked_preserves_pre_arm_until_unlock() {
        let mut fsm = AllowlistFsm::new();

        let s1 = fsm.step(Event::ScreenSaverStarted { cc_granted: true }, 10_000);
        assert_eq!(s1.write, Some(WriteOp::PreArmAllow));
        // Lock notification arrives right after screensaver -> idempotent no-op.
        let s2 = fsm.step(Event::ScreenLocked { cc_granted: true }, 10_020);
        assert_eq!(s2.write, None);
        assert!(fsm.is_armed_for_unlock());

        // Moving mouse dismisses screen saver to show lock screen password prompt (still locked).
        let stop_locked = fsm.step(
            Event::ScreenSaverStopped {
                screen_locked: true,
            },
            15_000,
        );
        assert_eq!(stop_locked.write, None);
        assert_eq!(stop_locked.check_timer, TimerOp::Keep);
        assert!(fsm.is_armed_for_unlock());

        // Actual unlock completes the pre-armed single-write transition.
        let u = fsm.step(Event::ScreenUnlocked, 18_000);
        let sc = scheduled(u);
        let (done, _) = drive_unlock_settle(&mut fsm, sc, 18_000, Some(1));
        assert_eq!(
            done.write,
            Some(WriteOp::Disallow {
                reason: Reason::ScreenUnlocked,
                pre_armed: true,
            })
        );
    }

    #[test]
    fn sleep_without_lock_pre_arms_and_adapts_on_wake() {
        let mut fsm = AllowlistFsm::new();

        let sleep = fsm.step(Event::WillSleep { cc_granted: true }, 10_000);
        assert_eq!(sleep.write, Some(WriteOp::PreArmAllow));
        assert_eq!(sleep.periodic_paused, Some(true));
        assert!(fsm.is_armed_for_unlock());

        // Duplicate ScreensDidSleep while already pre-armed is a no-op.
        let ds = fsm.step(Event::ScreensDidSleep { cc_granted: true }, 10_010);
        assert_eq!(ds.write, None);

        // Wake while still locked must keep pre-arm intact.
        let wake_locked = fsm.step(Event::Wake { screen_locked: true }, 20_000);
        assert_eq!(wake_locked.check_timer, TimerOp::Keep);
        assert!(fsm.is_armed_for_unlock());

        // Unlocked wake triggers adaptive probing; slow wake sees AnyHost==1 on probe 3 (+240ms),
        // then commits +60ms later (300ms total, single write, zero 300ms live-flip dwell).
        let wake = fsm.step(
            Event::Wake {
                screen_locked: false,
            },
            21_000,
        );
        assert_eq!(wake.periodic_paused, Some(false));
        let sc = scheduled(wake);
        assert_eq!(sc.delay_ms, UNLOCK_PROBE_DELAY_MS);
        assert_eq!(sc.reason, Reason::Wake);

        // Duplicate ScreensWake right after Wake leading-edge coalesces without resetting timer.
        let sw = fsm.step(
            Event::ScreensWake {
                screen_locked: false,
            },
            21_020,
        );
        assert_eq!(sw.check_timer, TimerOp::Keep);

        let (done, elapsed) = drive_unlock_settle(&mut fsm, sc, 21_000, Some(3));
        assert_eq!(elapsed, UNLOCK_PROBE_DELAY_MS * 3 + UNLOCK_COMMIT_MARGIN_MS);
        assert_eq!(
            done.write,
            Some(WriteOp::Disallow {
                reason: Reason::Wake,
                pre_armed: true,
            })
        );
        assert_eq!(done.dwell_timer, TimerOp::Keep);
        assert!(fsm.wants_periodic_io());
    }

    #[test]
    fn hidden_clients_changed_flips_when_recreated_and_never_downgrades_active() {
        let mut fsm = AllowlistFsm::new();

        // Passive hidden-clients notification schedules a 600ms check.
        let hc = fsm.step(
            Event::HiddenClientsChanged {
                screen_locked: false,
            },
            20_000,
        );
        let sc = scheduled(hc);
        assert_eq!(sc.delay_ms, HIDDEN_CLIENTS_DELAY_MS);
        assert_eq!(sc.reason, Reason::HiddenClientsChanged);
        assert!(!sc.allow_live_flip);
        assert!(fsm.needs_ax_for_check(sc.allow_live_flip));

        // When universal menu_extra_recreated (passed as ax_icon_visible) is true -> live flip!
        let fired = fsm.step(
            Event::ScheduledCheckFired {
                generation: sc.generation,
                reason: sc.reason,
                allow_live_flip: sc.allow_live_flip,
                cc_granted: true,
                screen_locked: false,
                ax_icon_visible: true,
            },
            20_600,
        );
        assert_eq!(
            fired.write,
            Some(WriteOp::LiveFlipAllow {
                reason: Reason::HiddenClientsChanged,
            })
        );
        let d = dwell(fired);
        let finish = fsm.step(
            Event::FlipDwellCompleted {
                session_id: d.session_id,
                screen_locked: false,
            },
            20_900,
        );
        assert_eq!(
            finish.write,
            Some(WriteOp::Disallow {
                reason: Reason::FlipDwell,
                pre_armed: false,
            })
        );

        // Must never downgrade an already-pending active check (e.g. LiveActivitiesHidden).
        let active = fsm.step(
            Event::LiveActivitiesHidden {
                screen_locked: false,
            },
            30_000,
        );
        let active_sc = scheduled(active);
        assert!(active_sc.allow_live_flip);
        let passive = fsm.step(
            Event::HiddenClientsChanged {
                screen_locked: false,
            },
            30_100,
        );
        assert_eq!(passive.check_timer, TimerOp::Keep);
        assert!(fsm.is_check_gen_live(active_sc.generation));
    }

    #[test]
    fn fuzz_100k_random_interleavings_preserve_all_invariants() {
        // Deterministic xorshift64* PRNG (zero external crates).
        let mut rng: u64 = 0x5EED_CAFE_BABE_1234;
        let mut next = || -> u64 {
            rng ^= rng >> 12;
            rng ^= rng << 25;
            rng ^= rng >> 27;
            rng.wrapping_mul(0x2545_F491_4F6C_DD1D)
        };

        let mut fsm = AllowlistFsm::new();
        let mut now_ms: u64 = 1_000;
        let mut locked = false;
        let mut cc_granted = true;
        let mut check_slot: Option<(u64, ScheduledCheck)> = None;
        let mut dwell_slot: Option<(u64, FlipDwell)> = None;
        let mut verify_slot: Option<(u64, AxVerify)> = None;

        let apply_timers = |a: Actions,
                            now: u64,
                            check: &mut Option<(u64, ScheduledCheck)>,
                            dwell: &mut Option<(u64, FlipDwell)>,
                            verify: &mut Option<(u64, AxVerify)>| {
            match a.check_timer {
                TimerOp::Keep => {}
                TimerOp::Cancel => *check = None,
                TimerOp::Schedule(s) => *check = Some((now + s.delay_ms, s)),
            }
            match a.dwell_timer {
                TimerOp::Keep => {}
                TimerOp::Cancel => *dwell = None,
                TimerOp::Schedule(d) => *dwell = Some((now + d.delay_ms, d)),
            }
            match a.ax_verify_timer {
                TimerOp::Keep => {}
                TimerOp::Cancel => *verify = None,
                TimerOp::Schedule(v) => *verify = Some((now + v.delay_ms, v)),
            }
        };

        let a0 = fsm.step(
            Event::Startup {
                cc_granted,
                screen_locked: locked,
            },
            now_ms,
        );
        apply_timers(
            a0,
            now_ms,
            &mut check_slot,
            &mut dwell_slot,
            &mut verify_slot,
        );

        for _ in 0..100_000 {
            now_ms += (next() % 500) + 1;

            // Fire any due simulated timers first (just like a real runloop).
            if let Some((due, d)) = dwell_slot
                && now_ms >= due
            {
                dwell_slot = None;
                let a = fsm.step(
                    Event::FlipDwellCompleted {
                        session_id: d.session_id,
                        screen_locked: locked,
                    },
                    now_ms,
                );
                if locked {
                    assert!(!matches!(a.write, Some(WriteOp::Disallow { .. })));
                }
                apply_timers(
                    a,
                    now_ms,
                    &mut check_slot,
                    &mut dwell_slot,
                    &mut verify_slot,
                );
            }
            if let Some((due, s)) = check_slot
                && now_ms >= due
            {
                check_slot = None;
                let a = fsm.step(
                    Event::ScheduledCheckFired {
                        generation: s.generation,
                        reason: s.reason,
                        allow_live_flip: s.allow_live_flip,
                        cc_granted,
                        screen_locked: locked,
                        ax_icon_visible: (next() % 10) == 0,
                    },
                    now_ms,
                );
                if locked {
                    assert!(!matches!(a.write, Some(WriteOp::Disallow { .. })));
                }
                apply_timers(
                    a,
                    now_ms,
                    &mut check_slot,
                    &mut dwell_slot,
                    &mut verify_slot,
                );
            }
            if let Some((due, v)) = verify_slot
                && now_ms >= due
            {
                verify_slot = None;
                let a = fsm.step(
                    Event::VerifyAfterFlipFired {
                        session_id: v.session_id,
                        screen_locked: locked,
                        ax_icon_visible: (next() % 8) == 0,
                    },
                    now_ms,
                );
                apply_timers(
                    a,
                    now_ms,
                    &mut check_slot,
                    &mut dwell_slot,
                    &mut verify_slot,
                );
            }

            let roll = next() % 100;
            let ev = match roll {
                0..=11 => {
                    locked = true;
                    Event::ScreenLocked { cc_granted }
                }
                12..=23 => {
                    locked = false;
                    Event::ScreenUnlocked
                }
                24..=26 => Event::ScreenSaverStarted { cc_granted },
                27..=29 => Event::ScreenSaverStopped {
                    screen_locked: locked,
                },
                30..=31 => Event::WillSleep { cc_granted },
                32..=33 => Event::ScreensDidSleep { cc_granted },
                34..=37 => Event::Wake {
                    screen_locked: locked,
                },
                38..=43 => Event::ScreensWake {
                    screen_locked: locked,
                },
                44..=49 => Event::SessionActive {
                    screen_locked: locked,
                },
                50..=57 => Event::AppLaunched {
                    screen_locked: locked,
                },
                58..=63 => Event::LiveActivitiesHidden {
                    screen_locked: locked,
                },
                64..=71 => Event::EventTapAdded {
                    screen_locked: locked,
                },
                72..=76 => Event::HiddenClientsChanged {
                    screen_locked: locked,
                },
                77..=83 => Event::VnodeChanged {
                    cc_granted,
                    screen_locked: locked,
                },
                84..=92 => Event::PeriodicTick {
                    cc_granted,
                    screen_locked: locked,
                    plist_changed: (next() % 4) == 0,
                    ax_icon_visible: (next() % 6) == 0,
                },
                93..=96 => {
                    cc_granted = !cc_granted;
                    Event::PeriodicTick {
                        cc_granted,
                        screen_locked: locked,
                        plist_changed: false,
                        ax_icon_visible: false,
                    }
                }
                _ => {
                    // Inject a stale/out-of-order timer callback!
                    Event::ScheduledCheckFired {
                        generation: next() % 5,
                        reason: Reason::EventTapAdded,
                        allow_live_flip: (next() % 2) == 0,
                        cc_granted,
                        screen_locked: locked,
                        ax_icon_visible: false,
                    }
                }
            };

            let a = fsm.step(ev, now_ms);
            // Hard invariant: never write Disallow while screen is locked (except Stop).
            if locked {
                assert!(
                    !matches!(a.write, Some(WriteOp::Disallow { .. })),
                    "wrote Disallow while locked on {ev:?}"
                );
            }
            apply_timers(
                a,
                now_ms,
                &mut check_slot,
                &mut dwell_slot,
                &mut verify_slot,
            );

            // Simulate occasional write failure (~2%).
            if let Some(op) = a.write
                && (next() % 50) == 0
            {
                let rb = fsm.step(Event::WriteFailed { op }, now_ms);
                apply_timers(
                    rb,
                    now_ms,
                    &mut check_slot,
                    &mut dwell_slot,
                    &mut verify_slot,
                );
            }
        }

        // Quiescence invariant: unlock with access granted, drain all timers,
        // and assert the FSM settles cleanly back to Idle (never wedged!).
        now_ms += 100;
        let u = fsm.step(Event::ScreenUnlocked, now_ms);
        apply_timers(
            u,
            now_ms,
            &mut check_slot,
            &mut dwell_slot,
            &mut verify_slot,
        );

        for _ in 0..20 {
            let next_due = [
                check_slot.map(|(t, _)| t),
                dwell_slot.map(|(t, _)| t),
                verify_slot.map(|(t, _)| t),
            ]
            .into_iter()
            .flatten()
            .min();
            let Some(due) = next_due else {
                break;
            };
            now_ms = due.max(now_ms + 1);
            if let Some((t, d)) = dwell_slot
                && now_ms >= t
            {
                dwell_slot = None;
                let a = fsm.step(
                    Event::FlipDwellCompleted {
                        session_id: d.session_id,
                        screen_locked: false,
                    },
                    now_ms,
                );
                apply_timers(
                    a,
                    now_ms,
                    &mut check_slot,
                    &mut dwell_slot,
                    &mut verify_slot,
                );
            }
            if let Some((t, s)) = check_slot
                && now_ms >= t
            {
                check_slot = None;
                let a = fsm.step(
                    Event::ScheduledCheckFired {
                        generation: s.generation,
                        reason: s.reason,
                        allow_live_flip: s.allow_live_flip,
                        cc_granted: true,
                        screen_locked: false,
                        ax_icon_visible: false,
                    },
                    now_ms,
                );
                apply_timers(
                    a,
                    now_ms,
                    &mut check_slot,
                    &mut dwell_slot,
                    &mut verify_slot,
                );
            }
            if let Some((t, v)) = verify_slot
                && now_ms >= t
            {
                verify_slot = None;
                let a = fsm.step(
                    Event::VerifyAfterFlipFired {
                        session_id: v.session_id,
                        screen_locked: false,
                        ax_icon_visible: false,
                    },
                    now_ms,
                );
                apply_timers(
                    a,
                    now_ms,
                    &mut check_slot,
                    &mut dwell_slot,
                    &mut verify_slot,
                );
            }
        }

        assert!(
            fsm.wants_periodic_io() && !fsm.is_armed_for_unlock(),
            "FSM wedged after quiescence: {fsm:?}"
        );
    }
}
