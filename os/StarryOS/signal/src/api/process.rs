use alloc::{
    sync::{Arc, Weak},
    vec::Vec,
};
use core::{
    array,
    mem::{offset_of, size_of},
    ops::{Index, IndexMut},
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
};

use ax_runtime::task::sync::RawSpinLock;
use linux_raw_sys::general::kernel_sigaction;
use starry_vm::{VmIo, VmPtr, vm_write_slice};

use crate::{
    DefaultSignalAction, PendingSignals, SignalAction, SignalDisposition, SignalInfo, SignalResult,
    SignalSet, Signo,
    api::{GroupExit, ThreadSignalManager},
};

/// Signal actions for a process.
#[derive(Clone)]
pub struct SignalActions(pub(crate) [SignalAction; 64]);

impl Default for SignalActions {
    fn default() -> Self {
        Self(array::from_fn(|_| SignalAction::default()))
    }
}

impl Index<Signo> for SignalActions {
    type Output = SignalAction;

    fn index(&self, signo: Signo) -> &SignalAction {
        &self.0[signo as usize - 1]
    }
}

impl IndexMut<Signo> for SignalActions {
    fn index_mut(&mut self, signo: Signo) -> &mut SignalAction {
        &mut self.0[signo as usize - 1]
    }
}

/// Process-level signal manager.
pub struct ProcessSignalManager {
    /// Global init rejects kernel-only signals throughout its lifetime.
    global_init: bool,
    /// Cleared only by a forced synchronous fault with default disposition.
    /// The disposition lock orders this flag with handler changes and publication.
    init_unkillable: AtomicBool,
    /// Shared with process teardown; signal publication preserves the first code.
    pub(super) group_exit: Arc<GroupExit>,
    /// The process-level shared pending signals
    pending: RawSpinLock<PendingSignals>,

    /// The signal actions. Held in a swappable slot because `CLONE_SIGHAND`
    /// hands the inner `Arc` to a peer process; `execve` must be able to
    /// detach this manager from that shared inner table (to reset handlers
    /// for the new image) without mutating the table the peer still uses.
    /// Outside of exec, callers should obtain the current table via
    /// [`Self::actions`] which clones the strong reference under the slot
    /// lock for the duration of one operation.
    actions_slot: RawSpinLock<Arc<RawSpinLock<SignalActions>>>,
    // [PROBE8][SHADOW] C2b: last-legitimate-write shadow of the `actions_slot`
    // Arc (disposition identity) pointee address. Written ONLY by the legitimate
    // write points (init + reset_actions_for_exec) in the same critical section as
    // the slot mutation, never by a foreign cross-domain writer, so a read-point
    // live-vs-shadow mismatch proves a non-legitimate write. Own field => a
    // point-write to the Arc slot cannot reach it. SHADOW_REVOKED on Drop (D4).
    shadow_actions_slot: AtomicUsize,

    /// The default restorer function.
    pub(crate) default_restorer: usize,

    /// Thread-level signal managers.
    pub(crate) children: RawSpinLock<Vec<(u32, Weak<ThreadSignalManager>)>>,

    pub(crate) possibly_has_signal: AtomicBool,

    // [PROBE8][SHADOW] C3 victim-slot shadows: fingerprints of the last
    // LEGITIMATE `children` state (header and full), written ONLY inside the same
    // non-IRQ `children` critical section as the legitimate write points
    // (register_child / unregister_child / rename_child), never by a foreign
    // cross-domain writer. A read-point live-vs-shadow mismatch therefore proves
    // a non-legitimate write. Lives in its OWN fields, so a point-write to the
    // Vec slot cannot reach it. `SHADOW_REVOKED` after Drop so a stale read of
    // reused memory cannot false-alarm (D4 destroy-revocation: signal slots live
    // in an Arc, not a tree Node that dies naturally, so revocation is explicit).
    shadow_children_header: AtomicUsize,
    shadow_children: AtomicUsize,
}

/// [PROBE8][SLOTHANDLE] Pointer-layout invariant check for a kernel handle slot,
/// run BEFORE the slot is dereferenced (PROBE8-DESIGN 9.2, H6 deref-gate). `raw`
/// is the address a subsequent deref would touch (Arc::as_ptr/Weak::as_ptr),
/// read WITHOUT dereferencing the suspect value. Returns true if it may be deref'd.
///
/// Invariants: H1 8-aligned; H2 kernel-heap domain
/// 0xffff_8000_0000_0000..0xffff_c000_0000_0000; H3 small-int (0x1) rejected;
/// H4 user mmap-segment 0x4000_0000..0x8000_0000 flagged BAD-USERVAL (R30/R19).
/// Never dereferences `raw`: a BAD value bails out, it is not chased (no self-#PF).
#[inline]
pub(crate) fn slothandle_slot(slot: &str, raw: usize) -> bool {
    const DOM_LO: usize = 0xffff_8000_0000_0000;
    const DOM_HI: usize = 0xffff_c000_0000_0000;
    const USR_LO: usize = 0x4000_0000;
    const USR_HI: usize = 0x8000_0000;
    if (USR_LO..USR_HI).contains(&raw) {
        log::warn!("[SLOTHANDLE] BAD-USERVAL slot={} raw={:#x}", slot, raw);
        return false;
    }
    if raw == 0 {
        log::warn!("[SLOTHANDLE] BAD slot={} raw={:#x} (null)", slot, raw);
        return false;
    }
    let aligned = (raw & 7) == 0;
    // [SLOTHANDLE] H2 domain calibration: host unit-test allocations land in
    // the test process heap (0x55.. / 0x7f..), which no kernel KVA domain
    // models, so `indom` false-positives on every legitimate handle there and
    // the S2 actions() fallback table swallows force_signal's disposition
    // reset (regression: api::thread::tests::
    // forced_signal_unblocks_and_keeps_the_first_pending_record, introducing
    // commit 194ba8a78). P-SIG intent: a legitimate aligned handle must pass
    // the pure form check -- under cfg!(test) admit any allocator; kernel and
    // ktest builds keep the strict H2 range. Forged shapes (null / small-int /
    // BAD-USERVAL / unaligned) stay rejected in every build.
    let indom = cfg!(test) || (DOM_LO..DOM_HI).contains(&raw);
    if raw < 0x1000 {
        log::warn!("[SLOTHANDLE] BAD slot={} raw={:#x} (small-int)", slot, raw);
        return false;
    }
    if !aligned || !indom {
        log::warn!("[SLOTHANDLE] BAD slot={} raw={:#x} (aligned={} indom={})", slot, raw, aligned, indom);
        return false;
    }
    true
}

// [PROBE8][SHADOW] C3 children-slot shadow (victim slot = `children` Vec: header
// words plus every element's `tid`/`Weak` words). Same pattern as GroupExit's
// `status_fp` D6 shadow: fingerprints are written ONLY by the legitimate write
// points (register_child / unregister_child / rename_child) inside the SAME
// non-IRQ `children` critical section as the mutation, never by a foreign
// cross-domain writer, so a read-point live-vs-shadow mismatch proves a
// non-legitimate write.
//
// Fingerprints are computed from SAFE ACCESSORS only (Vec::as_ptr/len/capacity,
// u32, Weak::as_ptr): a foreign-corrupted word is read as a plain usize, never
// reinterpreted as a typed value and never dereferenced (H6 deref-gate: the
// element walk runs only after the header fingerprint matches the last
// legitimate sync, so a foreign-swapped/corrupt Vec header cannot self-trap the
// probe). Sync is whole-state recompute, which structurally covers the Top-N
// hazards: `mem::swap` buffer-identity swap (register_child), `swap_remove`'s
// delete-one-write-two (unregister_child) and the half-written `entry.0` u32
// (rename_child). Every point runs under `children.lock()` (non-irqsave) in
// process context only; there is no IRQ-context shadow sync. No raw offsets are
// used anywhere (repr(Rust) field order never assumed), so no offset anchoring
// is needed: the accessors read exactly the words a foreign writer would clobber.
const SHADOW_REVOKED: usize = usize::MAX; // same marker as group_exit.rs (D4)

/// [PROBE8][SHADOW] deterministic word mixer for the C3 fingerprints.
#[inline]
fn fp_mix(state: usize, word: usize) -> usize {
    state.rotate_left(5) ^ word.wrapping_mul(0x9E37_79B9_7F4A_7C15)
}

/// [PROBE8][SHADOW] keeps `SHADOW_REVOKED` unreachable as a legitimate
/// fingerprint (mirrors group_exit.rs status_fp "never equals REVOKED").
#[inline]
fn fp_finalize(state: usize) -> usize {
    if state == SHADOW_REVOKED {
        0
    } else {
        state
    }
}

/// [PROBE8][SHADOW] header-only fingerprint (buffer identity, len, capacity):
/// NO element dereference, safe on a foreign-swapped buffer.
fn children_header_fp(children: &Vec<(u32, Weak<ThreadSignalManager>)>) -> usize {
    let state = fp_mix(0, children.as_ptr() as usize);
    let state = fp_mix(state, children.len());
    fp_finalize(fp_mix(state, children.capacity()))
}

/// [PROBE8][SHADOW] full fingerprint: header plus every element's `tid` and
/// `Weak` pointer word (safe accessors only).
fn children_fp(children: &Vec<(u32, Weak<ThreadSignalManager>)>) -> usize {
    let mut state = children_header_fp(children);
    for (tid, child) in children.iter() {
        state = fp_mix(state, *tid as usize);
        state = fp_mix(state, Weak::as_ptr(child) as usize);
    }
    fp_finalize(state)
}

// [PROBE8][SHADOW] D4 destroy-revocation: signal slots live in an Arc whose
// memory can be reused after teardown, so unlike a tree Node (owner slot dies
// with its Node) the shadow must be explicitly revoked; a stale reader of reused
// memory then sees `SHADOW_REVOKED` (skip) instead of a stale legitimate
// fingerprint (false mismatch). Mirrors GroupExit's Drop.
impl Drop for ProcessSignalManager {
    fn drop(&mut self) {
        self.shadow_children_header
            .store(SHADOW_REVOKED, Ordering::Relaxed);
        self.shadow_children.store(SHADOW_REVOKED, Ordering::Relaxed);
        self.shadow_actions_slot
            .store(SHADOW_REVOKED, Ordering::Relaxed);
    }
}

impl ProcessSignalManager {
    /// Creates a new process signal manager.
    pub fn new(
        actions: Arc<RawSpinLock<SignalActions>>,
        default_restorer: usize,
        group_exit: Arc<GroupExit>,
    ) -> Self {
        let empty_children: Vec<(u32, Weak<ThreadSignalManager>)> = Vec::new();
        let shadow_children_header = AtomicUsize::new(children_header_fp(&empty_children));
        let shadow_children = AtomicUsize::new(children_fp(&empty_children));
        let actions_ptr = Arc::as_ptr(&actions) as usize;
        Self {
            global_init: false,
            init_unkillable: AtomicBool::new(false),
            group_exit,
            pending: RawSpinLock::new(PendingSignals::default()),
            actions_slot: RawSpinLock::new(actions),
            shadow_actions_slot: AtomicUsize::new(actions_ptr),
            default_restorer,
            children: RawSpinLock::new(empty_children),
            shadow_children_header,
            shadow_children,
            possibly_has_signal: AtomicBool::new(false),
        }
    }

    /// [PROBE8][SHADOW] C3 read-point compare: live `children` state vs the last
    /// legitimate shadow. Header first (no deref); the element walk runs only
    /// when the header matches. Warn-only: control flow is unchanged (D6).
    /// [PROBE8][SHADOW] C2b actions_slot read-point compare: live Arc pointee addr
    /// vs the last legitimate shadow. A foreign cross-domain write to the slot swaps
    /// the Arc to a forged address => live != shadow => MISMATCH. Warn-only (D6).
    fn check_actions_shadow(&self, live: usize) {
        let shadow = self.shadow_actions_slot.load(Ordering::Relaxed);
        if shadow == SHADOW_REVOKED {
            return; // legitimately destroyed (D4): skip, never false-alarm
        }
        if live != shadow {
            log::warn!("[SHADOW] MISMATCH actions_slot live={:#x} shadow={:#x}", live, shadow);
        }
    }

    fn check_children_shadow(&self, children: &Vec<(u32, Weak<ThreadSignalManager>)>) {
        let shadow_header = self.shadow_children_header.load(Ordering::Relaxed);
        if shadow_header == SHADOW_REVOKED {
            return; // legitimately destroyed (D4): skip, never false-alarm
        }
        let live_header = children_header_fp(children);
        if live_header != shadow_header {
            log::warn!(
                "[SHADOW] MISMATCH children header live={:#x} shadow={:#x}",
                live_header,
                shadow_header
            );
            return; // deref-gate: do not walk a foreign-swapped buffer
        }
        let shadow = self.shadow_children.load(Ordering::Relaxed);
        let live = children_fp(children);
        if live != shadow {
            log::warn!("[SHADOW] MISMATCH children live={:#x} shadow={:#x}", live, shadow);
        }
    }

    /// [PROBE8][SHADOW] C3 legitimate-write sync: called in the SAME `children`
    /// critical section as the mutation. Whole-state recompute covers both
    /// `swap_remove`'s delete-one-write-two and `mem::swap`'s buffer-identity
    /// swap in one derived value; the shadow follows the buffer identity.
    fn sync_children_shadow(&self, children: &Vec<(u32, Weak<ThreadSignalManager>)>) {
        self.shadow_children_header
            .store(children_header_fp(children), Ordering::Relaxed);
        self.shadow_children.store(children_fp(children), Ordering::Relaxed);
    }

    /// Designates the root PID namespace's init before any thread is registered.
    /// This property is process-owned and is not inherited through CLONE_SIGHAND.
    pub fn protect_global_init(mut self) -> Self {
        self.global_init = true;
        *self.init_unkillable.get_mut() = true;
        self
    }

    pub(super) fn rejects_kernel_only_signal(&self, signo: Signo) -> bool {
        self.global_init && matches!(signo, Signo::SIGKILL | Signo::SIGSTOP)
    }

    pub(super) fn ignores_init_default(&self, action: &SignalAction) -> bool {
        self.init_unkillable.load(Ordering::Relaxed)
            && matches!(action.disposition, SignalDisposition::Default)
    }

    /// Allows an unhandled synchronous fault to terminate init, as Linux's
    /// force_sig_info_to_task does. Call while holding this process's action lock,
    /// after normalizing the fault disposition and before publishing the signal.
    pub fn allow_init_fault_exit(&self) {
        self.init_unkillable.store(false, Ordering::Relaxed);
    }

    /// Returns a strong reference to the currently-installed signal action
    /// table. The slot lock is held only for the duration of the clone, so
    /// callers can freely lock the returned inner mutex without blocking
    /// concurrent `execve` swap.
    pub fn actions(&self) -> Arc<RawSpinLock<SignalActions>> {
        let guard = self.actions_slot.lock_irqsave();
        // [PROBE8][SLOTHANDLE] S2: validate inner Arc pointee BEFORE clone (H6 gate).
        if !slothandle_slot("actions_slot", Arc::as_ptr(&*guard) as usize) {
            drop(guard);
            return Arc::new(RawSpinLock::new(SignalActions::default()));
        }
        // [PROBE8][SHADOW] C2b read-point compare: live Arc pointee vs last legit shadow.
        self.check_actions_shadow(Arc::as_ptr(&*guard) as usize);
        guard.clone()
    }

    pub(crate) fn register_child(
        &self,
        tid: u32,
        child: Weak<ThreadSignalManager>,
    ) -> SignalResult<()> {
        let mut replacement = Vec::new();
        loop {
            let required = self.children.lock().len().saturating_add(1);
            #[cfg(axtest)]
            ax_runtime::task::thread::ThreadAllocationProbe::allocation_point()
                .map_err(|_| crate::SignalError::NoMemory)?;
            replacement
                .try_reserve_exact(required)
                .map_err(|_| crate::SignalError::NoMemory)?;

            let target = child
                .upgrade()
                .expect("registration retains the new signal owner");
            let actions_owner = self.actions();
            let actions = actions_owner.lock_irqsave();
            let mut children = self.children.lock();
            if replacement.capacity() < children.len().saturating_add(1) {
                drop(children);
                drop(actions);
                continue;
            }
            // [PROBE8][SHADOW] C3 pre-write compare: warn on a pre-existing
            // foreign clobber BEFORE the post-write sync below overwrites its
            // evidence (a sync alone would silently erase the mismatch).
            self.check_children_shadow(&children);
            replacement.append(&mut children);
            replacement.push((tid, child));
            core::mem::swap(&mut *children, &mut replacement);
            // [PROBE8][SHADOW] C3 legitimate-write sync (same critical section):
            // `mem::swap` changes buffer identity, the shadow follows the buffer.
            self.sync_children_shadow(&children);
            if self.group_exit.status().is_some() {
                target.publish_group_kill();
            }
            drop(children);
            drop(actions);
            // The replaced allocation is empty and is released after the
            // IRQ-disabled registry guard has gone away.
            drop(replacement);
            return Ok(());
        }
    }

    fn children_snapshot(&self) -> Vec<(u32, Arc<ThreadSignalManager>)> {
        let mut snapshot = Vec::new();
        loop {
            let child_count = self.children.lock().len();
            reserve_empty_child_slots(&mut snapshot, child_count);
            let children = self.children.lock();
            if snapshot.capacity() < children.len() {
                drop(children);
                continue;
            }
            // [PROBE8][SHADOW] C3 read-point compare (deref-gated walk).
            self.check_children_shadow(&children);
            snapshot.extend(children.iter().cloned());
            break;
        }
        // Retain live targets before taking the action lock. Upgrading a Weak
        // temporarily and dropping its last Arc while inspecting dispositions
        // could otherwise run the target destructor inside that critical section.
        let mut live = Vec::with_capacity(snapshot.len());
        for (tid, weak) in snapshot {
            if let Some(thread) = weak.upgrade() {
                live.push((tid, thread));
            } else {
                self.unregister_child(weak.as_ptr());
            }
        }
        live
    }

    pub(super) fn unregister_child(&self, identity: *const ThreadSignalManager) {
        let removed = {
            let mut children = self.children.lock();
            // [PROBE8][SHADOW] C3 pre-write compare: warn on a pre-existing
            // foreign clobber BEFORE the post-write sync below overwrites its
            // evidence.
            self.check_children_shadow(&children);
            // [PROBE8][SLOTHANDLE] S4: form-only Weak slot check (H5: no strong deref).
            for (_, child) in children.iter() {
                slothandle_slot("children.weak", Weak::as_ptr(child) as usize);
            }
            let removed = children
                .iter()
                // Exec may replace the TID. The caller's Weak or the Arc
                // destructor's implicit Weak keeps this allocation identity
                // from being reused until removal finishes.
                .position(|(_, child)| core::ptr::eq(child.as_ptr(), identity))
                .map(|index| children.swap_remove(index));
            if removed.is_some() {
                // [PROBE8][SHADOW] C3 legitimate-write sync (same critical
                // section): `swap_remove` is delete-one-write-two -- one
                // whole-state recompute covers both the vacated slot and the
                // moved tail element.
                self.sync_children_shadow(&children);
            }
            removed
        };
        // A final Weak drop may release the allocation. Keep it out of the
        // non-sleeping registry lock.
        drop(removed);
    }

    pub(crate) fn dequeue_signal(&self, mask: &SignalSet) -> Option<SignalInfo> {
        let mut guard = self.pending.lock_irqsave();
        let result = guard.dequeue_signal(mask);
        if guard.set.is_empty() {
            self.possibly_has_signal.store(false, Ordering::Release);
        }
        result
    }

    /// Dequeues a synchronous (instruction-generated) shared pending signal, if
    /// any. Mirrors [`PendingSignals::dequeue_synchronous_signal`]; used by the
    /// delivery path to give a process-directed fault priority over other
    /// pending signals.
    pub(crate) fn dequeue_synchronous_signal(&self, mask: &SignalSet) -> Option<SignalInfo> {
        let mut guard = self.pending.lock_irqsave();
        let result = guard.dequeue_synchronous_signal(mask);
        if guard.set.is_empty() {
            self.possibly_has_signal.store(false, Ordering::Release);
        }
        result
    }

    /// Publishes against one disposition-locked, fully retained target set.
    /// Registration and exec TID changes take the same action lock. A snapshot
    /// taken before that lock is revalidated, so a new child cannot miss a
    /// fatal broadcast. Retained owners and allocations drop after unlocking.
    pub(super) fn publish_with_targets<R>(
        &self,
        publish: impl FnOnce(&SignalActions, &[(u32, Arc<ThreadSignalManager>)]) -> R,
    ) -> (R, Vec<(u32, Arc<ThreadSignalManager>)>) {
        loop {
            let targets = self.children_snapshot();
            let actions_owner = self.actions();
            let actions = actions_owner.lock_irqsave();
            let matches = {
                let children = self.children.lock();
                // [PROBE8][SHADOW] C3 read-point compare (deref-gated walk).
                self.check_children_shadow(&children);
                children.len() == targets.len()
                    && children
                        .iter()
                        .zip(&targets)
                        .all(|((tid, weak), (id, owner))| {
                            tid == id && core::ptr::eq(weak.as_ptr(), Arc::as_ptr(owner))
                        })
            };
            if !matches {
                drop(actions);
                continue;
            }
            let result = publish(&actions, &targets);
            drop(actions);
            return (result, targets);
        }
    }

    /// Linux complete_signal's non-coredump fatal decision. The caller retains
    /// the disposition lock and has selected an unblocked target. Starry keeps
    /// sigtimedwait's waited set blocked, so it needs no temporary real_blocked
    /// mask to exclude that target here.
    pub(super) fn complete_fatal_signal(
        &self,
        signo: Signo,
        defer_fatal: bool,
        action: &SignalAction,
        targets: &[(u32, Arc<ThreadSignalManager>)],
    ) {
        if !self.ignores_init_default(action)
            && matches!(action.disposition, SignalDisposition::Default)
            && signo.default_action() == DefaultSignalAction::Terminate
            && (signo == Signo::SIGKILL || !defer_fatal)
        {
            self.group_exit.begin(signo as i32);
            for (_, target) in targets {
                target.publish_group_kill();
            }
        }
    }

    /// Sends a process-directed signal. `defer_fatal` keeps ptraced or stopped
    /// targets on the normal signal-delivery path; SIGKILL always overrides it.
    ///
    /// Returns the selected target. The OS must wake the whole group when its
    /// shared GroupExit decision is set, and must do so after publication.
    #[must_use]
    pub fn send_signal(&self, sig: SignalInfo, defer_fatal: bool) -> Option<u32> {
        let signo = sig.signo();
        let mut prepared = Some(crate::pending::PreparedSignalInfo::new(sig));
        let (result, children) = self.publish_with_targets(|actions, children| {
            if self.rejects_kernel_only_signal(signo) {
                return None;
            }
            let all_blocked = !children.is_empty()
                && children
                    .iter()
                    .all(|(_, thread)| thread.signal_blocked(signo));
            let any_sigwait = children
                .iter()
                .any(|(_, thread)| thread.is_sigwait_for(signo));
            if !all_blocked
                && !any_sigwait
                && (actions[signo].is_ignore(signo) || self.ignores_init_default(&actions[signo]))
            {
                return None;
            }
            prepared = self.pending.lock_irqsave().put_prepared(
                prepared
                    .take()
                    .expect("signal publication consumes its prepared info once"),
            );
            if prepared.is_none() {
                self.possibly_has_signal.store(true, Ordering::Release);
            }
            let target = children
                .iter()
                .find(|(_, thread)| thread.wants_signal(signo));
            if target.is_some() {
                self.complete_fatal_signal(signo, defer_fatal, &actions[signo], children);
            }
            target.map(|(tid, _)| *tid)
        });
        if result.is_none() {
            for (_, thread) in &children {
                thread.wake_sigwait(signo);
            }
        }
        result
    }

    /// Returns the original wait status of an irrevocable group-exit decision.
    pub fn group_exit_status(&self) -> Option<i32> {
        self.group_exit.status()
    }

    /// Gets currently pending signals.
    pub fn pending(&self) -> SignalSet {
        self.pending.lock_irqsave().set
    }

    /// Resets actions to empty.
    pub fn reset_actions(&self) {
        *self.actions().lock_irqsave() = Default::default();
    }

    /// Resets actions across `execve` per POSIX/Linux semantics.
    ///
    /// - Disposition `Handler(_)` → `SIG_DFL` (custom handlers point into
    ///   the old image and must not run in the new one).
    /// - Disposition `Ignore` (explicit `SIG_IGN`) is preserved, with
    ///   flags/mask/restorer cleared — POSIX requires that a parent which
    ///   set `signal(SIGCHLD, SIG_IGN)` keeps that behavior after exec.
    /// - Disposition `Default` is left as `SIG_DFL`; we deliberately do
    ///   *not* upgrade it to explicit `Ignore` even when the signal's
    ///   default action happens to be Ignore (e.g. `SIGCHLD`, `SIGURG`,
    ///   `SIGWINCH`), so a post-exec `sigaction` query observes the
    ///   real disposition the kernel installed.
    ///
    /// The actions slot is **detached** before reset: with `CLONE_SIGHAND`
    /// the inner `Arc<SignalActions>` is shared with one or more peer
    /// processes. Mirror Linux's `unshare_sighand()` — build a fresh
    /// private copy seeded from the current contents and atomically swap
    /// the slot, so the peer's table is left untouched.
    pub fn reset_actions_for_exec(&self) {
        let mut new_actions = {
            let current = self.actions();
            current.lock_irqsave().clone()
        };
        for signo_idx in 0..64u8 {
            let Some(signo) = Signo::from_repr(signo_idx + 1) else {
                continue;
            };
            let action = &mut new_actions[signo];
            if matches!(action.disposition, crate::SignalDisposition::Ignore) {
                *action = SignalAction {
                    disposition: crate::SignalDisposition::Ignore,
                    ..Default::default()
                };
            } else {
                *action = SignalAction::default();
            }
        }
        let replacement = Arc::new(RawSpinLock::new(new_actions));
        let new_ptr = Arc::as_ptr(&replacement) as usize;
        let previous = {
            let mut guard = self.actions_slot.lock_irqsave();
            // [PROBE8][SHADOW] C2b pre-write compare: warn on a pre-existing foreign
            // clobber BEFORE the post-write sync below overwrites its evidence.
            self.check_actions_shadow(Arc::as_ptr(&*guard) as usize);
            let prev = core::mem::replace(&mut *guard, replacement);
            // [PROBE8][SHADOW] C2b legitimate-write sync (same critical section).
            self.shadow_actions_slot.store(new_ptr, Ordering::Relaxed);
            prev
        };
        // The old Arc may own the final allocation reference.
        drop(previous);
    }

    /// Updates a thread's TID in the children registration. Called by
    /// `execve`'s de_thread step so signals targeting the inherited leader
    /// TID resolve to the (renamed) caller thread.
    pub fn rename_child(&self, old_tid: u32, new_tid: u32) {
        let actions_owner = self.actions();
        let _actions = actions_owner.lock_irqsave();
        let mut children = self.children.lock();
        // [PROBE8][SHADOW] C3 pre-write compare: warn on a pre-existing foreign
        // clobber BEFORE the post-write sync below overwrites its evidence.
        self.check_children_shadow(&children);
        let mut renamed = false;
        for entry in children.iter_mut() {
            if entry.0 == old_tid {
                entry.0 = new_tid;
                renamed = true;
                break;
            }
        }
        if renamed {
            // [PROBE8][SHADOW] C3 legitimate-write sync (same critical section):
            // the half-written `entry.0` u32 is covered by the recompute.
            self.sync_children_shadow(&children);
        }
    }

    /// Registers a new action and returns the old one.
    pub fn set_action<I: VmIo>(
        &self,
        vm: &mut I,
        signo: Signo,
        act: *const kernel_sigaction,
        oldact: *mut kernel_sigaction,
    ) -> SignalResult<isize> {
        let new_action = if let Some(act) = act.nullable() {
            let act = unsafe { act.vm_read_uninit(vm)?.assume_init() }.into();
            Some(act)
        } else {
            None
        };
        self.apply_action(vm, signo, new_action, oldact)
    }

    /// Applies an already-copied action (if any) and writes the previous one.
    pub fn apply_action<I: VmIo>(
        &self,
        vm: &mut I,
        signo: Signo,
        new_action: Option<SignalAction>,
        oldact: *mut kernel_sigaction,
    ) -> SignalResult<isize> {
        if let Some(act) = new_action.as_ref() {
            debug!("sys_rt_sigaction <= signo: {signo:?}, act: {act:?}");
        }

        let old_action = {
            let actions_arc = self.actions();
            let mut actions = actions_arc.lock_irqsave();
            let old = actions[signo].clone();
            if let Some(act) = new_action {
                actions[signo] = act;
            }
            old
        };

        if let Some(oldact) = oldact.nullable() {
            write_kernel_sigaction(vm, oldact, old_action)?;
        }
        Ok(0)
    }
}

fn write_kernel_sigaction<I: VmIo>(
    vm: &mut I,
    oldact: *mut kernel_sigaction,
    action: SignalAction,
) -> SignalResult<()> {
    let action: kernel_sigaction = action.into();
    vm_write_slice(vm, oldact.cast::<usize>(), &kernel_sigaction_words(action))?;
    Ok(())
}

#[cfg(sa_restorer)]
fn kernel_sigaction_words(action: kernel_sigaction) -> [usize; 4] {
    [
        action
            .sa_handler_kernel
            .map_or(0, |handler| handler as usize),
        action.sa_flags as usize,
        action.sa_restorer.map_or(0, |restorer| restorer as usize),
        action.sa_mask.sig[0] as usize,
    ]
}

#[cfg(not(sa_restorer))]
fn kernel_sigaction_words(action: kernel_sigaction) -> [usize; 3] {
    [
        action
            .sa_handler_kernel
            .map_or(0, |handler| handler as usize),
        action.sa_flags as usize,
        action.sa_mask.sig[0] as usize,
    ]
}

#[cfg(sa_restorer)]
const _: () = {
    assert!(size_of::<kernel_sigaction>() == 4 * size_of::<usize>());
    assert!(offset_of!(kernel_sigaction, sa_handler_kernel) == 0);
    assert!(offset_of!(kernel_sigaction, sa_flags) == size_of::<usize>());
    assert!(offset_of!(kernel_sigaction, sa_restorer) == 2 * size_of::<usize>());
    assert!(offset_of!(kernel_sigaction, sa_mask) == 3 * size_of::<usize>());
};

#[cfg(not(sa_restorer))]
const _: () = {
    assert!(size_of::<kernel_sigaction>() == 3 * size_of::<usize>());
    assert!(offset_of!(kernel_sigaction, sa_handler_kernel) == 0);
    assert!(offset_of!(kernel_sigaction, sa_flags) == size_of::<usize>());
    assert!(offset_of!(kernel_sigaction, sa_mask) == 2 * size_of::<usize>());
};

fn reserve_empty_child_slots(slots: &mut Vec<(u32, Weak<ThreadSignalManager>)>, required: usize) {
    debug_assert!(slots.is_empty());
    if slots.capacity() < required {
        // reserve_exact counts additional elements from len, which is zero
        // throughout a retry, rather than from the existing capacity.
        slots.reserve_exact(required);
    }
}

#[cfg(test)]
mod tests {
    use alloc::{sync::Arc, task::Wake};
    use core::{
        sync::atomic::{AtomicUsize, Ordering},
        task::Waker,
    };

    use super::*;

    struct CountWake(AtomicUsize);

    impl Wake for CountWake {
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn last_thread_owner_unregisters_without_an_unrelated_signal() {
        let actions = Arc::new(RawSpinLock::new(SignalActions::default()));
        let process = Arc::new(ProcessSignalManager::new(actions, 0, Arc::default()));
        let thread = ThreadSignalManager::new(7, Arc::clone(&process)).unwrap();
        let retired = Arc::downgrade(&thread);
        drop(thread);
        assert!(
            process.children.lock().is_empty(),
            "last thread owner must retire its registry lease"
        );
        let replacement = ThreadSignalManager::new(7, Arc::clone(&process)).unwrap();
        process.unregister_child(retired.as_ptr());
        assert_eq!(
            process.children.lock().len(),
            1,
            "stale cleanup removed a reused TID"
        );
        drop(replacement);
        assert!(process.children.lock().is_empty());
    }

    #[test]
    fn renamed_thread_owner_unregisters_after_exec() {
        let actions = Arc::new(RawSpinLock::new(SignalActions::default()));
        let process = Arc::new(ProcessSignalManager::new(actions, 0, Arc::default()));
        let thread = ThreadSignalManager::new(7, Arc::clone(&process)).unwrap();
        process.rename_child(7, 1);
        let replacement = ThreadSignalManager::new(7, Arc::clone(&process)).unwrap();
        drop(thread);
        {
            let children = process.children.lock();
            assert_eq!(
                children.len(),
                1,
                "exec-renamed owner left a registry lease"
            );
            assert_eq!(children[0].0, 7);
            assert!(core::ptr::eq(
                children[0].1.as_ptr(),
                Arc::as_ptr(&replacement)
            ));
        }
        drop(replacement);
        assert!(process.children.lock().is_empty());
    }

    #[test]
    fn blocked_process_signal_wakes_the_matching_sigwait_future() {
        let actions = Arc::new(RawSpinLock::new(SignalActions::default()));
        let process = Arc::new(ProcessSignalManager::new(actions, 0, Arc::default()));
        let mut blocked = SignalSet::default();
        blocked.add(Signo::SIGCHLD);
        let thread =
            ThreadSignalManager::new_with_blocked(1, Arc::clone(&process), blocked).unwrap();
        let counter = Arc::new(CountWake(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&counter));

        thread.begin_sigwait(blocked);
        thread.register_sigwait_waker(&waker);

        assert_eq!(
            process.send_signal(SignalInfo::new_kernel(Signo::SIGCHLD), false),
            None
        );
        assert_eq!(counter.0.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn shared_sigkill_is_not_thread_pending_until_fatal_broadcast() {
        let actions = Arc::new(RawSpinLock::new(SignalActions::default()));
        let process = Arc::new(ProcessSignalManager::new(actions, 0, Arc::default()));
        let kill = SignalInfo::new_kernel(Signo::SIGKILL);

        // With no target yet, the normal process send fills only the shared
        // queue. A thread registered before the fatal decision sees both views.
        let _ = process.send_signal(kill, false);
        let thread =
            ThreadSignalManager::new(1, Arc::clone(&process)).expect("register signal recipient");
        assert!(
            thread.pending().has(Signo::SIGKILL),
            "missing shared SIGKILL"
        );
        assert!(
            !thread.private_pending().has(Signo::SIGKILL),
            "a shared pending bit is not a thread pending bit"
        );

        let _ = process.send_signal(kill, false);
        assert!(
            thread.private_pending().has(Signo::SIGKILL),
            "fatal broadcast must publish private SIGKILL"
        );
    }

    #[test]
    fn process_signal_prepares_and_releases_targets_outside_action_lock() {
        let actions = Arc::new(RawSpinLock::new(SignalActions::default()));
        let process = Arc::new(ProcessSignalManager::new(
            Arc::clone(&actions),
            0,
            Arc::default(),
        ));
        let thread = ThreadSignalManager::new(1, Arc::clone(&process)).unwrap();
        let retired = ThreadSignalManager::new(2, Arc::clone(&process)).unwrap();
        drop(retired);

        let realtime = Signo::from_repr(34).unwrap();
        unsafe extern "C" fn receiver(_: i32) {}
        {
            let mut table = actions.lock_irqsave();
            table[Signo::SIGUSR1].disposition = SignalDisposition::Handler(receiver);
            table[realtime].disposition = SignalDisposition::Handler(receiver);
        }
        let ((ignored, selected, selected_realtime), locked_heap_operations) =
            crate::allocation_audit::with_action_lock(&actions, || {
                (
                    process.send_signal(SignalInfo::new_kernel(Signo::SIGCHLD), false),
                    process.send_signal(SignalInfo::new_kernel(Signo::SIGUSR1), false),
                    process.send_signal(SignalInfo::new_kernel(realtime), true),
                )
            });

        assert_eq!(ignored, None);
        assert_eq!(selected, Some(1));
        assert_eq!(selected_realtime, Some(1));
        assert!(thread.pending().has(realtime));
        assert!(thread.pending().has(Signo::SIGUSR1));
        assert_eq!(
            locked_heap_operations, 0,
            "signal target allocation or final release held the action lock"
        );
    }

    #[test]
    fn registry_growth_retry_reserves_the_complete_slot_count() {
        let mut slots = Vec::with_capacity(2);
        let required = slots.capacity() + 1;
        reserve_empty_child_slots(&mut slots, required);
        assert!(
            slots.capacity() >= required,
            "registry growth retry made no progress"
        );
        assert!(slots.is_empty());
    }

    // [SLOTHANDLE] Regression pin: a legitimate std-test heap Arc must pass
    // the pure form check or the S2 fallback table swallows force_signal's
    // disposition reset (introducing commit 194ba8a78). Forged shapes must
    // still be rejected in test builds.
    #[test]
    fn slothandle_slot_accepts_test_heap_handles_and_rejects_forged_shapes() {
        let heap = Arc::new(0usize);
        let raw = Arc::as_ptr(&heap) as usize;
        assert!(slothandle_slot("t.test_heap", raw));
        assert!(!slothandle_slot("t.null", 0));
        assert!(!slothandle_slot("t.small_int", 0x1));
        assert!(!slothandle_slot("t.user_val", 0x4000_1000));
        assert!(!slothandle_slot("t.unaligned", raw | 1));
    }
}
