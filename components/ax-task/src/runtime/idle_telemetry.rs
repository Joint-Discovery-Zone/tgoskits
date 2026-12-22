//! Dev-only idle instrumentation (mm-ab task): bounded-rate counters for the
//! idle loop, answering why the guest burns ~1 CPU while idle (busy-poll vs.
//! WFI, and which condition blocks the wait). Not for commit.

use core::sync::atomic::{AtomicU64, Ordering};

static ITERS: AtomicU64 = AtomicU64::new(0);
static MAY_WAIT: AtomicU64 = AtomicU64::new(0);
static WFI: AtomicU64 = AtomicU64::new(0);
static WFI_CYC: AtomicU64 = AtomicU64::new(0);
static BLOCK_REQ: AtomicU64 = AtomicU64::new(0);
static BLOCK_RESCHED: AtomicU64 = AtomicU64::new(0);
static BLOCK_REMOTE: AtomicU64 = AtomicU64::new(0);
static BLOCK_QUEUE: AtomicU64 = AtomicU64::new(0);
static NEXT_REPORT: AtomicU64 = AtomicU64::new(1 << 20);
static SPIN_STREAK: AtomicU64 = AtomicU64::new(0);
static FORCED_HALTS: AtomicU64 = AtomicU64::new(0);

/// Consecutive blocked idle iterations before one forced recovery halt.
const FORCED_HALT_SPIN_STREAK: u64 = 1024;

/// Reads the timestamp counter (0 on non-x86_64).
pub fn rdtsc() -> u64 {
    #[cfg(target_arch = "x86_64")]
    unsafe {
        core::arch::x86_64::_rdtsc()
    }
    #[cfg(not(target_arch = "x86_64"))]
    0
}

fn report() {
    let wfi = WFI.load(Ordering::Relaxed);
    log::info!(
        "idletelemetry: iters={} may_wait={} wfi={} wfi_avg_cyc={} blocked(req,resched,remote,queue)=({},{},{},{}) forced_halt={}",
        ITERS.load(Ordering::Relaxed),
        MAY_WAIT.load(Ordering::Relaxed),
        wfi,
        WFI_CYC.load(Ordering::Relaxed) / wfi.max(1),
        BLOCK_REQ.load(Ordering::Relaxed),
        BLOCK_RESCHED.load(Ordering::Relaxed),
        BLOCK_REMOTE.load(Ordering::Relaxed),
        BLOCK_QUEUE.load(Ordering::Relaxed),
        FORCED_HALTS.load(Ordering::Relaxed),
    );
}

/// Counts one idle iteration and whether it may enter WFI this round.
pub fn count_idle(may_wait: bool) {
    let iters = ITERS.fetch_add(1, Ordering::Relaxed) + 1;
    if may_wait {
        MAY_WAIT.fetch_add(1, Ordering::Relaxed);
    }
    let next = NEXT_REPORT.load(Ordering::Relaxed);
    if iters >= next
        && NEXT_REPORT
            .compare_exchange(next, next + (1 << 20), Ordering::Relaxed, Ordering::Relaxed)
            .is_ok()
    {
        report();
    }
}

/// Counts one completed WFI wait of `cyc` timestamp-counter ticks.
pub fn count_wfi(cyc: u64) {
    WFI.fetch_add(1, Ordering::Relaxed);
    WFI_CYC.fetch_add(cyc, Ordering::Relaxed);
}

/// Counts one idle iteration that was blocked from waiting, by reason.
pub fn count_block(req: bool, resched: bool, remote: bool, queue: bool) {
    if req {
        BLOCK_REQ.fetch_add(1, Ordering::Relaxed);
    }
    if resched {
        BLOCK_RESCHED.fetch_add(1, Ordering::Relaxed);
    }
    if remote {
        BLOCK_REMOTE.fetch_add(1, Ordering::Relaxed);
    }
    if queue {
        BLOCK_QUEUE.fetch_add(1, Ordering::Relaxed);
    }
}

/// Tracks consecutive blocked idle iterations and reports whether the idle
/// loop should take one forced recovery halt now.
///
/// Sticky `req`/`resched` never force a halt: they promise immediate runnable
/// work. A sticky `remote`/`queued` spin finds no pickable work, so one
/// sti;hlt beats burning the vCPU: the polling bit is already cleared at that
/// point, so wakers ring the physical doorbell and no wakeup can be lost,
/// while a timer tick re-drives local pulls.
pub fn record_spin(may_wait: bool, req: bool, resched: bool) -> bool {
    if may_wait {
        SPIN_STREAK.store(0, Ordering::Relaxed);
        return false;
    }
    let streak = SPIN_STREAK.fetch_add(1, Ordering::Relaxed) + 1;
    let force = streak >= FORCED_HALT_SPIN_STREAK && !req && !resched;
    if force {
        SPIN_STREAK.store(0, Ordering::Relaxed);
    }
    force
}

/// Counts one forced recovery halt of `cyc` timestamp-counter ticks.
pub fn count_forced_halt(cyc: u64) {
    let _ = cyc;
    FORCED_HALTS.fetch_add(1, Ordering::Relaxed);
}
