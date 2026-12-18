// Shared C ABI contract between Rust (`src/allowlist_fsm.rs`, `src/live_sweep_fsm.rs`)
// and Objective-C (`src/macos_bridge.m`). Layout sizes and offsets are verified at
// compile time on both sides so ABI drift is a hard compile error.

#ifndef NOLIVE_FSM_FFI_H
#define NOLIVE_FSM_FFI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// ---------------------------------------------------------------------------
// Stage 2: Control Center Allowlist FSM
// ---------------------------------------------------------------------------

typedef enum {
    kFsmEvStartup = 0,
    kFsmEvScreenLocked = 1,
    kFsmEvScreenUnlocked = 2,
    kFsmEvWake = 3,
    kFsmEvScreensWake = 4,
    kFsmEvSessionActive = 5,
    kFsmEvAppLaunched = 6,
    kFsmEvLiveActivitiesHidden = 7,
    kFsmEvEventTapAdded = 8,
    kFsmEvVnodeChanged = 9,
    kFsmEvPeriodicTick = 10,
    kFsmEvScheduledCheckFired = 11,
    kFsmEvFlipDwellCompleted = 12,
    kFsmEvVerifyAfterFlipFired = 13,
    kFsmEvWriteFailed = 14,
    kFsmEvStop = 15,
    kFsmEvScreenSaverStarted = 16,
    kFsmEvScreenSaverStopped = 17,
    kFsmEvHiddenClientsChanged = 18,
    kFsmEvWillSleep = 19,
    kFsmEvScreensDidSleep = 20,
} NoLiveFsmEventKind;

typedef enum {
    kFsmReasonStartup = 0,
    kFsmReasonScreenUnlocked = 1,
    kFsmReasonWake = 2,
    kFsmReasonScreensWake = 3,
    kFsmReasonSessionActive = 4,
    kFsmReasonAppLaunch = 5,
    kFsmReasonLiveHidden = 6,
    kFsmReasonEventTapAdded = 7,
    kFsmReasonVnode = 8,
    kFsmReasonPeriodic = 9,
    kFsmReasonPendingRetry = 10,
    kFsmReasonFlipDwell = 11,
    kFsmReasonStop = 12,
    kFsmReasonScreenSaverStopped = 13,
    kFsmReasonHiddenClientsChanged = 14,
} NoLiveFsmReason;

typedef enum {
    kFsmWriteNone = 0,
    kFsmWritePreArmAllow = 1,
    kFsmWriteLiveFlipAllow = 2,
    kFsmWriteDisallow = 3,
} NoLiveFsmWriteOp;

typedef enum {
    kFsmTimerKeep = 0,
    kFsmTimerCancel = 1,
    kFsmTimerSchedule = 2,
} NoLiveFsmTimerOp;

typedef enum {
    kFsmPeriodicKeep = 0,
    kFsmPeriodicPause = 1,
    kFsmPeriodicResume = 2,
} NoLiveFsmPeriodicOp;

typedef enum {
    kFsmLogNone = 0,
    kFsmLogAccessDenied = 1,
    kFsmLogVerifiedHidden = 2,
    kFsmLogRestartingMenuBarAgent = 3,
    kFsmLogCooldownSkipped = 4,
} NoLiveFsmLogNote;

enum {
    kFsmEvFlagAllowLiveFlip = 1u << 0,
    kFsmEvFlagCcGranted = 1u << 1,
    kFsmEvFlagScreenLocked = 1u << 2,
    kFsmEvFlagPlistChanged = 1u << 3,
    kFsmEvFlagAxIconVisible = 1u << 4,
    kFsmEvFlagFailedPreArmed = 1u << 5,
};

enum {
    kFsmActFlagRestartMenuBarAgent = 1u << 0,
    kFsmActFlagCheckAllowLiveFlip = 1u << 1,
    kFsmActFlagWritePreArmed = 1u << 2,
};

typedef struct {
    uint64_t now_ms;
    uint64_t token;
    uint8_t kind;
    uint8_t reason;
    uint8_t flags;
    uint8_t failed_op;
    uint32_t _pad;
} NoLiveFsmEvent;

_Static_assert(sizeof(NoLiveFsmEvent) == 24, "NoLiveFsmEvent size mismatch");
_Static_assert(offsetof(NoLiveFsmEvent, token) == 8, "NoLiveFsmEvent.token offset");
_Static_assert(offsetof(NoLiveFsmEvent, kind) == 16, "NoLiveFsmEvent.kind offset");
_Static_assert(offsetof(NoLiveFsmEvent, failed_op) == 19, "NoLiveFsmEvent.failed_op offset");

typedef struct {
    uint64_t check_gen;
    uint64_t session_id;
    uint32_t check_delay_ms;
    uint32_t dwell_delay_ms;
    uint32_t verify_delay_ms;
    uint8_t write_op;
    uint8_t write_reason;
    uint8_t check_timer_op;
    uint8_t check_reason;
    uint8_t dwell_timer_op;
    uint8_t verify_timer_op;
    uint8_t periodic_op;
    uint8_t log_note;
    uint8_t log_reason;
    uint8_t flags;
    uint16_t _pad;
} NoLiveFsmActions;

_Static_assert(sizeof(NoLiveFsmActions) == 40, "NoLiveFsmActions size mismatch");
_Static_assert(offsetof(NoLiveFsmActions, session_id) == 8, "NoLiveFsmActions.session_id offset");
_Static_assert(offsetof(NoLiveFsmActions, check_delay_ms) == 16, "NoLiveFsmActions.check_delay_ms offset");
_Static_assert(offsetof(NoLiveFsmActions, write_op) == 28, "NoLiveFsmActions.write_op offset");
_Static_assert(offsetof(NoLiveFsmActions, flags) == 37, "NoLiveFsmActions.flags offset");

typedef struct NoLiveAllowlistFsm NoLiveAllowlistFsm;

NoLiveAllowlistFsm *nolive_allowlist_fsm_new(void);
void nolive_allowlist_fsm_free(NoLiveAllowlistFsm *fsm);
bool nolive_allowlist_fsm_wants_vnode_io(const NoLiveAllowlistFsm *fsm);
bool nolive_allowlist_fsm_wants_periodic_io(const NoLiveAllowlistFsm *fsm);
bool nolive_allowlist_fsm_is_check_gen_live(const NoLiveAllowlistFsm *fsm, uint64_t generation);
bool nolive_allowlist_fsm_is_unlock_probing(const NoLiveAllowlistFsm *fsm);
bool nolive_allowlist_fsm_needs_ax_for_check(const NoLiveAllowlistFsm *fsm, bool allow_live_flip);
bool nolive_allowlist_fsm_is_session_live(const NoLiveAllowlistFsm *fsm, uint64_t session_id);
NoLiveFsmActions nolive_allowlist_fsm_step(NoLiveAllowlistFsm *fsm, NoLiveFsmEvent ev);
const char *nolive_fsm_reason_name(uint8_t reason);

// ---------------------------------------------------------------------------
// Stage 1: Live Activity Debounced Sweep FSM
// ---------------------------------------------------------------------------

typedef enum {
    kSweepReasonStartup = 0,
    kSweepReasonEventTapAdded = 1,
    kSweepReasonAppLaunch = 2,
    kSweepReasonWake = 3,
    kSweepReasonScreensWake = 4,
    kSweepReasonSessionActive = 5,
    kSweepReasonScreenUnlocked = 6,
    kSweepReasonVnode = 7,
    kSweepReasonPeriodic = 8,
    kSweepReasonHiddenClientsChanged = 9,
    kSweepReasonClientState = 10,
} NoLiveSweepReason;

typedef struct {
    uint64_t schedule_delay_ms;
    uint8_t run_now;
    uint8_t run_reason;
    uint8_t timer_op;
    uint8_t periodic_op;
    uint32_t _pad;
} NoLiveSweepAction;

_Static_assert(sizeof(NoLiveSweepAction) == 16, "NoLiveSweepAction size mismatch");
_Static_assert(offsetof(NoLiveSweepAction, run_now) == 8, "NoLiveSweepAction.run_now offset");
_Static_assert(offsetof(NoLiveSweepAction, periodic_op) == 11, "NoLiveSweepAction.periodic_op offset");

typedef struct NoLiveSweepFsm NoLiveSweepFsm;

NoLiveSweepFsm *nolive_sweep_fsm_new(void);
void nolive_sweep_fsm_free(NoLiveSweepFsm *fsm);
bool nolive_sweep_fsm_is_locked(const NoLiveSweepFsm *fsm);
NoLiveSweepAction nolive_sweep_fsm_screen_locked(NoLiveSweepFsm *fsm);
NoLiveSweepAction nolive_sweep_fsm_screen_unlocked(NoLiveSweepFsm *fsm, uint64_t now_ms);
NoLiveSweepAction nolive_sweep_fsm_trigger(NoLiveSweepFsm *fsm, uint8_t reason, uint64_t now_ms);
NoLiveSweepAction nolive_sweep_fsm_timer_fired(NoLiveSweepFsm *fsm, uint64_t now_ms);
const char *nolive_sweep_reason_name(uint8_t reason);

#endif // NOLIVE_FSM_FFI_H
