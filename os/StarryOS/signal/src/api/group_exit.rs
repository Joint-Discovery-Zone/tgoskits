//! The single thread-group exit decision shared with process teardown.

use ax_runtime::task::sync::RawSpinLock;
use core::sync::atomic::{AtomicUsize, Ordering};

/// [PROBE8][SHADOW] marker for a legitimately-destroyed (revoked) shadow slot.
const SHADOW_REVOKED: usize = usize::MAX;

/// Irrevocable Linux `SIGNAL_GROUP_EXIT` decision and its original wait status.
///
/// Signal publication can commit this state while holding its disposition lock.
/// The guard protects only the status: no allocation, task lookup, callback or
/// sleeping lock acquisition takes place here. Process teardown observes the
/// same decision instead of replacing the original signal with a wakeup SIGKILL.
#[derive(Default)]
pub struct GroupExit {
    status: RawSpinLock<Option<i32>>,
    /// [PROBE8][SHADOW] D6 victim-slot shadow: fingerprint of the last LEGITIMATE
    /// status write (written in the SAME critical section as `*current = ..` in
    /// `begin`, never by a foreign cross-domain writer). A foreign write to `status`
    /// that bypasses `begin` leaves this stale => read-point mismatch in `status()`
    /// => conviction. Lives in its OWN field, so a point-write to `status` cannot
    /// reach it. `SHADOW_REVOKED` after Drop so a stale read of reused memory cannot
    /// false-alarm (D4 destroy-revocation; signal slots live in an Arc, not a tree
    /// Node that dies naturally, so revocation is explicit).
    shadow_status: AtomicUsize,
}

impl GroupExit {
    /// Publishes the first exit decision; later callers cannot change its code.
    pub fn begin(&self, status: i32) -> bool {
        let mut current = self.status.lock_irqsave();
        if current.is_some() {
            return false;
        }
        *current = Some(status);
        // [PROBE8][SHADOW] sync shadow with the legitimate publish (same critical section).
        self.shadow_status
            .store(status_fp(Some(status)), Ordering::Relaxed);
        true
    }

    /// Returns the committed Linux wait status, or `None` for a live group.
    pub fn status(&self) -> Option<i32> {
        let live = *self.status.lock_irqsave();
        // [PROBE8][SHADOW] read-point compare: live vs last-legitimate shadow.
        let shadow = self.shadow_status.load(Ordering::Relaxed);
        let live_fp = status_fp(live);
        if shadow != SHADOW_REVOKED && live_fp != shadow {
            log::warn!(
                "[SHADOW] MISMATCH group_exit live_fp={:#x} shadow={:#x}",
                live_fp,
                shadow
            );
        }
        live
    }
}

impl Drop for GroupExit {
    fn drop(&mut self) {
        // [PROBE8][SHADOW] D4 destroy-revocation: revoke the shadow on legitimate
        // teardown so a stale reader of reused memory sees SHADOW_REVOKED (skip)
        // instead of a stale legitimate fingerprint (false mismatch).
        self.shadow_status.store(SHADOW_REVOKED, Ordering::Relaxed);
    }
}

// [PROBE8][SHADOW] safe fingerprint of the status value (NO raw enum reinterpret,
// so a foreign-corrupted `Option<i32>` adds no UB beyond the existing `*guard` copy).
// `None` -> 0; `Some(s)` -> high-bit | s; never equals SHADOW_REVOKED. The derived
// `Default` leaves shadow = 0 = status_fp(None), so a fresh GroupExit never alarms.
fn status_fp(v: Option<i32>) -> usize {
    match v {
        None => 0,
        Some(s) => (1usize << 63) | (s as u32 as usize),
    }
}
