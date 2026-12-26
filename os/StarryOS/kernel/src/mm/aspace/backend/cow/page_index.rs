//! Source-local COW identities with lock-external node allocation and retirement.

use alloc::boxed::Box;
use core::cmp::Ordering;

use super::{
    Arc, CowPageIndexEntry, CowPageIndexOwner, PAGE_SIZE_4K, PageObject, PhysAddr, StarryError,
    StarryResult,
};

type Link = Option<Box<Node>>;

struct Node {
    // Only a caller-owned, not-yet-installed reservation may have no entry.
    entry: Option<CowPageIndexEntry>,
    left: Link,
    right: Link,
    height: usize,
}

// Growing the index must remain possible with isolated free base pages.
const _: () = assert!(core::mem::size_of::<Node>() <= PAGE_SIZE_4K);

impl Node {
    fn entry(&self) -> &CowPageIndexEntry {
        self.entry
            .as_ref()
            .expect("installed COW node owns an entry")
    }

    fn entry_mut(&mut self) -> &mut CowPageIndexEntry {
        self.entry
            .as_mut()
            .expect("installed COW node owns an entry")
    }

    fn key(&self) -> usize {
        self.entry().paddr.as_usize()
    }

    fn refresh(&mut self) {
        self.height = 1 + height(&self.left).max(height(&self.right));
    }
}

/// Owns unused storage and displaced owners until the index guard is released.
pub(super) struct CowPageIndexReservation {
    prepared: Link,
    retired: Link,
    retired_owner: Option<CowPageIndexOwner>,
}

impl CowPageIndexReservation {
    pub(super) const fn empty() -> Self {
        Self {
            prepared: None,
            retired: None,
            retired_owner: None,
        }
    }

    pub(super) fn try_with_capacity(capacity: usize) -> StarryResult<Self> {
        let prepared = match capacity {
            0 => None,
            1 => {
                let n = Box::try_new(Node {
                    entry: None,
                    left: None,
                    right: None,
                    height: 1,
                })
                .map_err(|_| StarryError::NoMemory)?;
                nshist_log(core::ptr::from_ref(&*n) as usize as u64, false); // [PROBE7] alloc
                crate::dr_watch::arm_new("cowpage", core::ptr::from_ref(&*n) as usize);
                Some(n)
            }
            _ => return Err(StarryError::BadState),
        };
        Ok(Self {
            prepared,
            retired: None,
            retired_owner: None,
        })
    }

    fn retire(&mut self, mut node: Box<Node>) {
        if node.left.is_some() || node.right.is_some() {
            // Release-mode guard: a retired node must already be unlinked.
            // Leaking beats corrupting the retirement chain with a node whose
            // subtree may still be reachable from the live tree.
            warn!("COW retire of a linked node leaked it instead of freeing");
            core::mem::forget(node);
            return;
        }
        node.right = self.retired.take();
        self.retired = Some(node);
    }

    /// Zero-allocation merge of `other`'s deferred storage into `self`.
    /// Only pointer surgery happens here, so this is legal under the
    /// IRQ-saving index guard: no allocator destructor runs.
    fn absorb(&mut self, mut other: Self) -> Option<CowPageIndexOwner> {
        // Unowned prepared storage joins the retirement chain as a plain node.
        if let Some(mut node) = other.prepared.take() {
            node.right = self.retired.take();
            self.retired = Some(node);
        }
        // Splice the other chain in front of ours, node by node.
        let mut chain = other.retired.take();
        while let Some(mut node) = chain {
            chain = node.right.take();
            node.right = self.retired.take();
            self.retired = Some(node);
        }
        if self.retired_owner.is_none() {
            self.retired_owner = other.retired_owner.take();
            None
        } else {
            other.retired_owner.take()
        }
    }
}

impl Drop for Node {
    fn drop(&mut self) {
        crate::dr_watch::disarm(self as *const _ as usize);
        nshist_log(self as *const _ as usize as u64, true); // [PROBE7] free
        // [PROBE8][SHADOW] P-SHADOW retirement-window check (fix3 建议3): the
        // unlink -> drain-drop graveyard window is where the NSPROXY x13 family
        // wild-writes an owner slot; today that write surfaces only when the drop
        // glue decrements the garbage (Arc drop_slow WRITE 0x1). Comparing the
        // live owner against the last-legitimate shadow HERE moves the warn ahead
        // of the drop glue. WARN-ONLY: control flow unchanged.
        // HARD SKIP: entry:None = absorbed prepared storage whose shadow bytes
        // are uninitialized garbage; checking it floods false positives.
        if let Some(entry) = &self.entry {
            let live = entry.owner_raw();
            if live != entry.shadow_owner {
                warn!(
                    "[SHADOW] MISMATCH node={:#x} key={:#x} phase=retire-drop live_owner={:#x}:{:#x} shadow={:#x}:{:#x}",
                    self as *const _ as usize,
                    entry.paddr.as_usize(),
                    live[0], live[1],
                    entry.shadow_owner[0], entry.shadow_owner[1]
                );
                nshist_dump(self as *const _ as usize); // [PROBE7/8] alloc/free replay
            }
        }
    }
}

impl Drop for CowPageIndexReservation {
    fn drop(&mut self) {
        // Unlike the balanced live tree, a retirement chain may be arbitrarily
        // deep when a huge extent replaces many expired base-page identities.
        while let Some(mut node) = self.retired.take() {
            self.retired = node.right.take();
        }
    }
}

pub(super) enum CowPageIndexInsertError {
    StaleReservation,
    Invalid(StarryError),
}

pub(super) struct CowPageIndex {
    root: Link,
    prune_after: Option<usize>,
    pub(super) zero_page: Option<Arc<PageObject>>,
    /// Retirement graveyard: deferred-drop storage for everything unlinked
    /// from this index. Items stay allocated until the next safe-point drain
    /// ([`Self::take_graveyard`]), so a reader racing one operation cycle
    /// still finds live memory instead of a reused allocation.
    graveyard: CowPageIndexReservation,
}

impl CowPageIndex {
    pub(super) const fn new() -> Self {
        Self {
            root: None,
            prune_after: None,
            zero_page: None,
            graveyard: CowPageIndexReservation::empty(),
        }
    }

    /// Defers destruction of retired storage to the next safe-point drain.
    /// Returns an owner that did not fit; the caller must drop it outside
    /// every guard.
    pub(super) fn bury(
        &mut self,
        reservation: CowPageIndexReservation,
    ) -> Option<CowPageIndexOwner> {
        self.graveyard.absorb(reservation)
    }

    /// Defers a displaced owner the same way.
    pub(super) fn bury_owner(
        &mut self,
        owner: CowPageIndexOwner,
    ) -> Option<CowPageIndexOwner> {
        if self.graveyard.retired_owner.is_none() {
            self.graveyard.retired_owner = Some(owner);
            None
        } else {
            Some(owner)
        }
    }

    /// Swaps the accumulated graveyard out for a fresh one.
    pub(super) fn take_graveyard(&mut self) -> CowPageIndexReservation {
        core::mem::replace(&mut self.graveyard, CowPageIndexReservation::empty())
    }

    #[cfg(all(test, axtest))]
    pub(super) fn is_empty(&self) -> bool {
        self.root.is_none()
    }

    fn exact(&self, key: usize) -> Option<&Node> {
        self.lower_bound(key).filter(|node| node.key() == key)
    }

    fn exact_mut(&mut self, key: usize) -> Option<&mut Node> {
        let mut link = self.root.as_deref_mut();
        while let Some(node) = link {
            match key.cmp(&node.key()) {
                Ordering::Less => link = node.left.as_deref_mut(),
                Ordering::Greater => link = node.right.as_deref_mut(),
                Ordering::Equal => return Some(node),
            }
        }
        None
    }

    fn lower_bound(&self, key: usize) -> Option<&Node> {
        let mut link = self.root.as_deref();
        let mut found = None;
        while let Some(node) = link {
            let node_addr = node as *const Node as usize;
            let d = node_dump(node_addr);
            // [PROBE8][IDXTREE] P-IDX M2: owner-slot pointer-form check (Tier-1).
            // Intercepts the R6 family (entry Arc slot = 0x1) BEFORE the refcount
            // `lock incq` write-through, turning crash forensics into a runtime warn.
            let owner = unsafe { core::ptr::read((node_addr + OWNER_SLOT_OFF) as *const [usize; 2]) };
            // [PROBE8][SHADOW] P-SHADOW v1.1 (FULL 16B) shadow-compare: live owner vs last-
            // legitimate shadow. 16B = discriminant word + pointer word (CowPageIndexOwner no
            // niche). Catches BOTH a pointer-word write AND an `owner+8` discriminant-only flip
            // (Pending<->Published => drop-glue misclassification => refcount skew => delayed UAF)
            // that the first-8B view would miss. FOREIGN owner write that missed the shadow
            // => MISMATCH => nshist_dump conviction.
            let shadow = unsafe { core::ptr::read((node_addr + SHADOW_SLOT_OFF) as *const [usize; 2]) };
            if shadow != owner {
                warn!(
                    "[SHADOW] MISMATCH node={:#x} key={:#x} live_owner={:#x}:{:#x} shadow={:#x}:{:#x}",
                    node_addr, node.key(), owner[0], owner[1], shadow[0], shadow[1]
                );
                nshist_dump(node_addr);
            }
            // [PROBE8][IDXTREE] P-IDX M2 anchor fix (post-0707cbb96 16B owner): the
            // owner slot is (discriminant word, pointer word) — owner[0] is a TAG in
            // {0=Pending, 1=Published}, NOT a pointer. The pre-16B form check on
            // owner[0] flagged the legal discriminant 1 on every Published entry
            // (fix3_r01..r12 first run VOIDED: 10k-17k BAD-ENTRY/round val==0x1 with
            // [SHADOW] MISMATCH==0 => value equals last-legitimate shadow => probe
            // anchor defect per PROBE8-DESIGN 5.2 误报复核, not corruption). The form
            // check now targets the POINTER word owner[1] (R6-family 0x1/0x10 garbage
            // lands there); the tag word is checked only against its legal domain, and
            // in-band tag flips (Pending<->Published) remain P-SHADOW's job.
            if owner[0] > 1 {
                warn!(
                    "[IDXTREE] BAD-ENTRY node={:#x} key={:#x} slot_off={:#x} val={:#x} kind=owner-tag",
                    node_addr, node.key(), OWNER_SLOT_OFF, owner[0]
                );
                warn!(
                    "[IDXTREE] BAD-ENTRY entry-dump d0={:#x} d1={:#x} d2={:#x} d3={:#x}",
                    d[0], d[1], d[2], d[3]
                );
                nshist_dump(node_addr); // [PROBE7/8] alloc/free history replay
                return found;
            }
            if owner_check(owner[1]) {
                warn!(
                    "[IDXTREE] BAD-ENTRY node={:#x} key={:#x} slot_off={:#x} val={:#x} kind=owner-ptr",
                    node_addr, node.key(), OWNER_SLOT_OFF + 8, owner[1]
                );
                warn!(
                    "[IDXTREE] BAD-ENTRY entry-dump d0={:#x} d1={:#x} d2={:#x} d3={:#x}",
                    d[0], d[1], d[2], d[3]
                );
                nshist_dump(node_addr); // [PROBE7/8] alloc/free history replay
                return found;
            }
            // [PROBE8][IDXTREE] P-IDX M2 anchor fix 2 (post-e50b5434d entry growth):
            // shadow_owner [usize;2] at entry+32 grew the entry 32B->48B, silently
            // moving left/right from +32/+40 to +48/+56 — raw d[4],d[5] are now the
            // SHADOW words, not links (fix3 run-2 r01 flood: 4430 "BAD node="
            // slotL=0x1 slotR=heap-ptr = duplicated owner/shadow pair; [SHADOW]
            // MISMATCH==0 => legal values => 误报复核, run-2 VOIDED; masked in run-1
            // by the owner-check `return found` short-circuit). Links are read via
            // offset_of!(Node, left/right) — compile-time anchored, immune to later
            // field shifts ("任何后续字段插入都会静默挪位").
            let link_l = unsafe { core::ptr::read((node_addr + LINK_LEFT_OFF) as *const usize) };
            let link_r = unsafe { core::ptr::read((node_addr + LINK_RIGHT_OFF) as *const usize) };
            if link_check(link_l) || link_check(link_r) {
                warn!(
                    "[IDXTREE] BAD node={:#x} key={:#x} slotL={:#x} slotR={:#x} kind=link nodedump={:#x} {:#x} {:#x} {:#x} {:#x} {:#x} {:#x} {:#x} {:#x}",
                    node_addr, node.key(), link_l, link_r, d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8]
                );
                nshist_dump(node_addr); // [PROBE7] alloc/free history replay
                return found;
            }
            if node.key() >= key {
                found = Some(node);
                link = node.left.as_deref();
            } else {
                link = node.right.as_deref();
            }
        }
        found
    }

    fn predecessor(&self, key: usize) -> Option<&Node> {
        let mut link = self.root.as_deref();
        let mut found = None;
        while let Some(node) = link {
            if node.key() <= key {
                found = Some(node);
                link = node.right.as_deref();
            } else {
                link = node.left.as_deref();
            }
        }
        found
    }

    fn first_overlap(&self, start: usize, end: usize) -> Option<&Node> {
        if let Some(node) = self.predecessor(start)
            && node.entry().end().is_none_or(|after| start < after)
        {
            return Some(node);
        }
        self.lower_bound(start).filter(|node| node.key() < end)
    }

    /// Returns a node count, never storage proportional to the live index.
    pub(super) fn insert_reservation_capacity(
        &self,
        page: &Arc<PageObject>,
    ) -> StarryResult<usize> {
        Ok(usize::from(
            !self
                .exact(page.frame().paddr().as_usize())
                .is_some_and(|node| !node.entry().is_live()),
        ))
    }

    pub(super) fn ensure_published_reservation_capacity(
        &self,
        page: &Arc<PageObject>,
    ) -> StarryResult<usize> {
        if self.exact(page.frame().paddr().as_usize()).is_some() {
            return Ok(0);
        }
        Ok(1)
    }

    fn remove(&mut self, key: usize) -> Option<Box<Node>> {
        let (root, removed) = remove_node(self.root.take(), key);
        self.root = root;
        removed
    }

    fn prune_one(&mut self, reservation: &mut CowPageIndexReservation) {
        let candidate = self
            .prune_after
            .and_then(|key| self.lower_bound(key))
            .or_else(|| self.lower_bound(0));
        let Some(node) = candidate else { return };
        let key = node.key();
        let expired = !node.entry().is_live();
        self.prune_after = key.checked_add(1);
        if expired {
            reservation.retire(
                self.remove(key)
                    .expect("selected COW node is still present"),
            );
        }
    }

    fn insert_reserved(
        &mut self,
        entry: CowPageIndexEntry,
        reservation: &mut CowPageIndexReservation,
    ) -> Result<(), (CowPageIndexInsertError, CowPageIndexEntry)> {
        entry.srcheck("src");
        let start = entry.paddr.as_usize();
        let Some(end) = entry.end().filter(|end| start < *end) else {
            return Err((
                CowPageIndexInsertError::Invalid(StarryError::BadState),
                entry,
            ));
        };
        // Validate all overlaps before touching the tree. Dead Weak owners
        // cannot become live again while the index guard excludes replacement.
        let mut overlap = self.first_overlap(start, end);
        while let Some(node) = overlap {
            if node.entry().is_live() {
                return Err((
                    CowPageIndexInsertError::Invalid(StarryError::BadState),
                    entry,
                ));
            }
            overlap = node
                .key()
                .checked_add(1)
                .and_then(|key| self.lower_bound(key))
                .filter(|next| next.key() < end);
        }
        if reservation.retired_owner.is_some() {
            return Err((CowPageIndexInsertError::StaleReservation, entry));
        }
        let mut node = if self.exact(start).is_some() {
            self.remove(start)
                .expect("expired exact node was validated")
        } else if let Some(node) = reservation.prepared.take() {
            node
        } else {
            return Err((CowPageIndexInsertError::StaleReservation, entry));
        };
        while let Some(overlap) = self.first_overlap(start, end) {
            let key = overlap.key();
            reservation.retire(self.remove(key).expect("overlap was validated"));
        }
        if let Some(retired) = node.entry.replace(entry) {
            reservation.retired_owner = Some(retired.owner);
        }
        node.height = 1;
        self.root = insert_node(self.root.take(), node);
        // Visit faster than insertion can extend the ordered tail, so a
        // monotonically growing source cannot starve expired earlier keys.
        self.prune_one(reservation);
        self.prune_one(reservation);
        Ok(())
    }

    pub(super) fn insert_pending_reserved(
        &mut self,
        page: &Arc<PageObject>,
        reservation: &mut CowPageIndexReservation,
    ) -> Result<(), CowPageIndexInsertError> {
        if page.mapping_refs() != 0 {
            return Err(CowPageIndexInsertError::Invalid(StarryError::BadState));
        }
        // The caller keeps a strong owner, so dropping a rejected duplicate
        // Arc here cannot release its allocation or physical frame.
        self.insert_reserved(CowPageIndexEntry::pending(page), reservation)
            .map_err(|(error, _entry)| error)
    }

    pub(super) fn ensure_published_reserved(
        &mut self,
        page: &Arc<PageObject>,
        reservation: &mut CowPageIndexReservation,
    ) -> Result<Option<CowPageIndexOwner>, CowPageIndexInsertError> {
        if let Some(node) = self.exact_mut(page.frame().paddr().as_usize())
            && node.entry().is_live()
        {
            if !node.entry().owner.owns(page) {
                return Err(CowPageIndexInsertError::Invalid(StarryError::BadState));
            }
            return Ok(Some(node.entry_mut().replace_owner(
                CowPageIndexOwner::Published(Arc::downgrade(page)),
            )));
        }
        // The caller's Arc also keeps a rejected Weak control block alive.
        self.insert_reserved(CowPageIndexEntry::published(page), reservation)
            .map(|()| None)
            .map_err(|(error, _entry)| error)
    }

    pub(super) fn get(&self, paddr: PhysAddr) -> Option<Arc<PageObject>> {
        if let Some(page) = &self.zero_page
            && page.frame().paddr() == paddr
        {
            return Some(page.clone());
        }
        let entry = self.predecessor(paddr.as_usize())?.entry();
        entry.contains(paddr)?.then(|| entry.owner.page()).flatten()
    }

    pub(super) fn publish(&mut self, page: &Arc<PageObject>) -> StarryResult<CowPageIndexOwner> {
        let entry = self
            .exact_mut(page.frame().paddr().as_usize())
            .ok_or(StarryError::BadState)?
            .entry_mut();
        if !entry.owner.owns(page) || page.mapping_refs() == 0 {
            return Err(StarryError::BadState);
        }
        Ok(entry.replace_owner(CowPageIndexOwner::Published(Arc::downgrade(page))))
    }

    pub(super) fn discard_pending(
        &mut self,
        page: &Arc<PageObject>,
    ) -> StarryResult<CowPageIndexReservation> {
        let key = page.frame().paddr().as_usize();
        let entry = self.exact(key).ok_or(StarryError::BadState)?.entry();
        if !matches!(&entry.owner, CowPageIndexOwner::Pending(current) if Arc::ptr_eq(current, page))
            || page.mapping_refs() != 0
        {
            return Err(StarryError::BadState);
        }
        let mut retired = CowPageIndexReservation::try_with_capacity(0)?;
        retired.retire(self.remove(key).expect("pending COW node was validated"));
        Ok(retired)
    }
}


// [PROBE7] Node heap alloc/free history ring (lock-free, irq-safe) per COW-RETIRE-SEMANTICS-AUDIT.md §5:
// on an [IDXTREE] BAD hit, dump matching history to discriminate cross-domain stale-&mut UAF write
// (bad node addr was freed then reused by another domain) vs wild-self write (node still alive).
#[allow(dead_code)]
const NSHIST_SZ: usize = 256;
static NSHIST_ADDR: [core::sync::atomic::AtomicU64; NSHIST_SZ] = [const { core::sync::atomic::AtomicU64::new(0) }; NSHIST_SZ];
static NSHIST_SEQ: [core::sync::atomic::AtomicU64; NSHIST_SZ] = [const { core::sync::atomic::AtomicU64::new(0) }; NSHIST_SZ];
static NSHIST_IDX: core::sync::atomic::AtomicUsize = core::sync::atomic::AtomicUsize::new(0);

#[inline]
fn nshist_log(addr: u64, kind_free: bool) {
    use core::sync::atomic::Ordering::Relaxed;
    let i = NSHIST_IDX.fetch_add(1, Relaxed) % NSHIST_SZ;
    static SEQ: core::sync::atomic::AtomicU64 = core::sync::atomic::AtomicU64::new(2);
    let seq = SEQ.fetch_add(2, Relaxed) | if kind_free { 1 } else { 0 };
    NSHIST_ADDR[i].store(addr, Relaxed);
    NSHIST_SEQ[i].store(seq, Relaxed);
}

// [PROBE7] dump ring entries matching the inspected node (same addr or same 4K page window) + last events.
#[cold]
#[inline(never)]
fn nshist_dump(node: usize) {
    use core::sync::atomic::Ordering::Relaxed;
    warn!("[IDXTREE] HIST-DUMP node={:#x} (seq kind: 0=alloc 1=free):", node);
    let mut shown = 0usize;
    let idx = NSHIST_IDX.load(Relaxed);
    for k in 0..NSHIST_SZ {
        let i = (idx + NSHIST_SZ - 1 - k) % NSHIST_SZ;
        let a = NSHIST_ADDR[i].load(Relaxed);
        if a == 0 {
            continue;
        }
        let sq = NSHIST_SEQ[i].load(Relaxed);
        if a == node as u64 || (a & !0xfff) == ((node as u64) & !0xfff) {
            warn!("[IDXTREE] HIST-MATCH seq={} kind={} addr={:#x}", sq >> 1, sq & 1, a);
            shown += 1;
        }
    }
    if shown == 0 {
        warn!("[IDXTREE] HIST-MATCH none for {:#x}", node);
    }
    warn!("[IDXTREE] HIST-TAIL last 8:");
    for k in 0..8.min(NSHIST_SZ) {
        let i = (idx + NSHIST_SZ - 1 - k) % NSHIST_SZ;
        let a = NSHIST_ADDR[i].load(Relaxed);
        let sq = NSHIST_SEQ[i].load(Relaxed);
        if a != 0 {
            warn!("[IDXTREE] HIST-T seq={} kind={} addr={:#x}", sq >> 1, sq & 1, a);
        }
    }
}

// [PROBE8][IDXTREE] P-IDX: entry.owner pointer-form check (I1/I2/I3/I4, Tier-1).
// Owner word offset anchored at COMPILE time (PROBE8-DESIGN 1.1: forbid cell
// counting) = offset_of!(Node, entry) + offset_of!(CowPageIndexEntry, owner).
const OWNER_SLOT_OFF: usize =
    core::mem::offset_of!(Node, entry) + core::mem::offset_of!(CowPageIndexEntry, owner);

// true = BAD. Flags ONLY unambiguous corruption of a pointer word; never derefs
// the suspect value (R-e). Legit forms pass: kernel-heap Arc/Weak ptr, the
// Weak::new() sentinel (usize::MAX, I4), and the 0/None niche. Integer slots
// (paddr/size/height) are never checked (PROBE8-DESIGN guardrail #2); the owner
// tag word is domain-checked (>1 = BAD) at the call site, not form-checked here.
// [PROBE8][SHADOW] shadow slot offset (compiled-time anchored, beside owner).
const SHADOW_SLOT_OFF: usize = core::mem::offset_of!(Node, entry)
    + core::mem::offset_of!(CowPageIndexEntry, shadow_owner);
// [PROBE8][IDXTREE] link slot offsets (compile-time anchored). CAUTION: raw-qword
// indices into a node (d[N]) go stale on any entry growth — the shadow_owner
// insertion moved left/right from +32/+40 to +48/+56 (fix3 run-2 "BAD node="
// misfire on shadow words). Prefer offset_of! anchors over d[N].
const LINK_LEFT_OFF: usize = core::mem::offset_of!(Node, left);
const LINK_RIGHT_OFF: usize = core::mem::offset_of!(Node, right);

// [PROBE8][IDXTREE] Layout pins (fix3 anchor audit, lead order 2026-12-22):
// every offset the M2 checker and the forensic dump assume is pinned at
// COMPILE time. repr(Rust) may reorder fields and any insertion may grow the
// entry (the e50b5434d incident: entry 32B->48B silently moved left/right and
// d[4],d[5] became shadow words) — from now on such drift must break the
// BUILD, not the anchor. Includes Option<CowPageIndexEntry> niche-transparency:
// OWNER/SHADOW_SLOT_OFF add bare-entry offsets onto the Option field.
const _: () = assert!(core::mem::size_of::<CowPageIndexEntry>() == 48);
const _: () = assert!(core::mem::offset_of!(CowPageIndexEntry, owner) == 0);
const _: () = assert!(core::mem::offset_of!(CowPageIndexEntry, paddr) == 16);
const _: () = assert!(core::mem::offset_of!(CowPageIndexEntry, size) == 24);
const _: () = assert!(core::mem::offset_of!(CowPageIndexEntry, shadow_owner) == 32);
const _: () = assert!(core::mem::size_of::<Option<CowPageIndexEntry>>() == 48);
const _: () = assert!(core::mem::size_of::<Node>() == 72);
const _: () = assert!(core::mem::offset_of!(Node, entry) == 0);
const _: () = assert!(core::mem::offset_of!(Node, left) == 48);
const _: () = assert!(core::mem::offset_of!(Node, right) == 56);
const _: () = assert!(core::mem::offset_of!(Node, height) == 64);
const _: () = assert!(OWNER_SLOT_OFF == 0);
const _: () = assert!(SHADOW_SLOT_OFF == 32);
const _: () = assert!(LINK_LEFT_OFF == 48);
const _: () = assert!(LINK_RIGHT_OFF == 56);

fn owner_check(val: usize) -> bool {
    if val == 0 { return false; }             // None / zero niche (I6 logged separately)
    if val == usize::MAX { return false; }    // Weak::new() sentinel whitelist (I4)
    if val < 0x1000 { return true; }           // small-int 0x1/0x10 -> R6 family (I3)
    if (val & 7) != 0 { return true; }         // misaligned non-null (I1)
    if val < 0xffff_8000_0000_0000usize || val >= 0xffff_c000_0000_0000usize {
        return true;                           // out-of-kernel-heap domain (I2)
    }
    false
}

fn link_check(raw: usize) -> bool {
    raw != 0
        && ((raw & 7) != 0
            || raw < 0xffff_8000_0000_0000usize
            || raw > 0xffff_c000_0000_0000usize)
}

// Raw forensic word dump of a Node (warn forensics only, never gates control
// flow). Extent = the whole node = 9 qwords, kept in-bounds by the
// size_of::<Node>() == 72 pin below. Word map per the pinned layout:
// [0..2)=owner(tag,ptr) [2)=paddr [3)=size [4..6)=shadow_owner(tag,ptr)
// [6)=left [7)=right [8)=height. (Pre-e50b5434d this was 7 words with
// d[4],d[5]=left,right — the stale map that fed the run-2 misfire.)
fn node_dump(node_addr: usize) -> [usize; 9] {
    let mut out = [0usize; 9];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = unsafe { (node_addr.wrapping_add(i * 8) as *const usize).read() };
    }
    out
}

fn height(link: &Link) -> usize {
    link.as_deref().map_or(0, |node| node.height)
}
fn balance(node: &Node) -> isize {
    height(&node.left) as isize - height(&node.right) as isize
}

fn rotate_left(mut root: Box<Node>) -> Box<Node> {
    let mut promoted = root
        .right
        .take()
        .expect("left rotation requires right child");
    root.right = promoted.left.take();
    root.refresh();
    promoted.left = Some(root);
    promoted.refresh();
    promoted
}

fn rotate_right(mut root: Box<Node>) -> Box<Node> {
    let mut promoted = root
        .left
        .take()
        .expect("right rotation requires left child");
    root.left = promoted.right.take();
    root.refresh();
    promoted.right = Some(root);
    promoted.refresh();
    promoted
}

fn rebalance(mut root: Box<Node>) -> Box<Node> {
    root.refresh();
    match balance(&root) {
        factor if factor > 1 => {
            if root.left.as_deref().is_some_and(|node| balance(node) < 0) {
                root.left = Some(rotate_left(root.left.take().expect("left child exists")));
            }
            rotate_right(root)
        }
        factor if factor < -1 => {
            if root.right.as_deref().is_some_and(|node| balance(node) > 0) {
                root.right = Some(rotate_right(root.right.take().expect("right child exists")));
            }
            rotate_left(root)
        }
        _ => root,
    }
}

fn insert_node(root: Link, inserted: Box<Node>) -> Link {
    let Some(mut root) = root else {
        return Some(inserted);
    };
    match inserted.key().cmp(&root.key()) {
        Ordering::Less => root.left = insert_node(root.left.take(), inserted),
        Ordering::Greater => root.right = insert_node(root.right.take(), inserted),
        Ordering::Equal => unreachable!("COW insertion removed expired overlaps"),
    }
    Some(rebalance(root))
}

fn take_min(mut root: Box<Node>) -> (Link, Box<Node>) {
    let Some(left) = root.left.take() else {
        let right = root.right.take();
        return (right, root);
    };
    let (left, removed) = take_min(left);
    root.left = left;
    (Some(rebalance(root)), removed)
}

fn remove_node(root: Link, key: usize) -> (Link, Link) {
    let Some(mut root) = root else {
        return (None, None);
    };
    match key.cmp(&root.key()) {
        Ordering::Less => {
            let (left, removed) = remove_node(root.left.take(), key);
            root.left = left;
            (Some(rebalance(root)), removed)
        }
        Ordering::Greater => {
            let (right, removed) = remove_node(root.right.take(), key);
            root.right = right;
            (Some(rebalance(root)), removed)
        }
        Ordering::Equal => match (root.left.take(), root.right.take()) {
            (None, right) => (right, Some(root)),
            (left, None) => (left, Some(root)),
            (Some(left), Some(right)) => {
                let (right, mut successor) = take_min(right);
                successor.left = Some(left);
                successor.right = right;
                (Some(rebalance(successor)), Some(root))
            }
        },
    }
}

#[cfg(all(test, axtest))]
mod tests {
    use super::*;
    use crate::mm::{FrameLease, PageId};

    fn page(address: usize, size: usize) -> Arc<PageObject> {
        PageObject::new_present(
            PageId::allocate(),
            FrameLease::borrowed(address.into(), size, None).unwrap(),
        )
    }

    fn insert(
        index: &mut CowPageIndex,
        page: &Arc<PageObject>,
    ) -> Result<(), CowPageIndexInsertError> {
        let count = index.insert_reservation_capacity(page).unwrap();
        let mut reservation = CowPageIndexReservation::try_with_capacity(count).unwrap();
        index.insert_pending_reserved(page, &mut reservation)
    }

    fn expire(index: &mut CowPageIndex, page: Arc<PageObject>) {
        index
            .exact_mut(page.frame().paddr().as_usize())
            .unwrap()
            .entry_mut()
            .replace_owner(CowPageIndexOwner::Published(Arc::downgrade(&page)));
    }

    fn check_tree(link: &Link, before: Option<usize>, after: Option<usize>) -> (usize, usize) {
        let Some(node) = link else { return (0, 0) };
        assert!(before.is_none_or(|key| key < node.key()));
        assert!(after.is_none_or(|key| node.key() < key));
        let (left_height, left_count) = check_tree(&node.left, before, Some(node.key()));
        let (right_height, right_count) = check_tree(&node.right, Some(node.key()), after);
        assert!(left_height.abs_diff(right_height) <= 1);
        assert_eq!(node.height, 1 + left_height.max(right_height));
        (node.height, 1 + left_count + right_count)
    }

    #[axtest::axtest]
    fn probe8_owner_word_order_nail() {
        // [PROBE8][IDXTREE] (tag,ptr) word-order nail (fix3 anchor audit): the
        // M2 checker treats owner_raw()[0] as the discriminant (legal {0,1}) and
        // owner_raw()[1] as the pointer word. repr(Rust) enum layout is
        // unspecified and stable Rust cannot offset_of enum payloads, so nail it
        // here. A flipped order is LOUD (every legitimate pointer trips
        // kind=owner-tag -> flood), never silent; this test makes it red in the
        // suite as well.
        let page = page(0x9000_0000, 0x1000);
        let pending = CowPageIndexOwner::Pending(page.clone());
        let published = CowPageIndexOwner::Published(Arc::downgrade(&page));
        let rp = unsafe {
            core::ptr::read(&pending as *const CowPageIndexOwner as *const [usize; 2])
        };
        let ru = unsafe {
            core::ptr::read(&published as *const CowPageIndexOwner as *const [usize; 2])
        };
        assert!(rp[0] <= 1, "pending tag word must be small: {:#x}", rp[0]);
        assert!(ru[0] <= 1, "published tag word must be small: {:#x}", ru[0]);
        assert_ne!(rp[0], ru[0], "variants must differ in the tag word");
        assert!(rp[1] > 1, "pending ptr word must be a pointer: {:#x}", rp[1]);
        assert!(ru[1] > 1, "published ptr word must be a pointer: {:#x}", ru[1]);
    }

    #[axtest::axtest]
    fn cow_page_index_rejects_overlapping_frame_owners() {
        let mut index = CowPageIndex::new();
        let whole = page(0x400000, 2 * PAGE_SIZE_4K);
        assert!(insert(&mut index, &whole).is_ok());
        for address in [0x3ff000, 0x400000, 0x401000] {
            let conflict = page(address, 2 * PAGE_SIZE_4K);
            assert!(matches!(
                insert(&mut index, &conflict),
                Err(CowPageIndexInsertError::Invalid(StarryError::BadState))
            ));
            assert!(Arc::ptr_eq(&index.get(0x401fff.into()).unwrap(), &whole));
        }
        assert!(index.get(0x402000.into()).is_none());
        assert_eq!(check_tree(&index.root, None, None).1, 1);
    }

    #[axtest::axtest]
    fn cow_page_index_retires_expired_weak_storage_outside_the_lock() {
        let mut index = CowPageIndex::new();
        let first = page(0x500000, PAGE_SIZE_4K);
        let adjacent = page(0x501000, PAGE_SIZE_4K);
        assert!(insert(&mut index, &first).is_ok());
        assert!(insert(&mut index, &adjacent).is_ok());
        let original_node = index.exact(0x500000).unwrap() as *const Node;
        expire(&mut index, first);
        expire(&mut index, adjacent);
        let whole = page(0x500000, 2 * PAGE_SIZE_4K);
        assert_eq!(index.insert_reservation_capacity(&whole).unwrap(), 0);
        let mut reservation = CowPageIndexReservation::try_with_capacity(0).unwrap();
        assert!(
            index
                .insert_pending_reserved(&whole, &mut reservation)
                .is_ok()
        );
        assert_eq!(index.exact(0x500000).unwrap() as *const Node, original_node);
        assert!(
            reservation
                .retired_owner
                .as_ref()
                .is_some_and(|owner| !owner.is_live())
        );
        assert!(
            reservation
                .retired
                .as_ref()
                .is_some_and(|node| !node.entry().is_live())
        );
        assert!(Arc::ptr_eq(&index.get(0x501000.into()).unwrap(), &whole));
        assert_eq!(check_tree(&index.root, None, None).1, 1);
        drop(reservation);

        // Restoring an already published identity uses the same reserved path.
        let restored = page(0x600000, PAGE_SIZE_4K);
        let mut reservation = CowPageIndexReservation::try_with_capacity(
            index
                .ensure_published_reservation_capacity(&restored)
                .unwrap(),
        )
        .unwrap();
        assert!(matches!(
            index.ensure_published_reserved(&restored, &mut reservation),
            Ok(None)
        ));
        assert!(Arc::ptr_eq(&index.get(0x600000.into()).unwrap(), &restored));
    }

    #[axtest::axtest]
    fn cow_page_index_revalidates_storage_before_publication() {
        let mut index = CowPageIndex::new();
        let first = page(0x700000, PAGE_SIZE_4K);
        assert!(insert(&mut index, &first).is_ok());
        expire(&mut index, first);
        let replacement = page(0x700000, PAGE_SIZE_4K);
        let mut stale = CowPageIndexReservation::try_with_capacity(
            index.insert_reservation_capacity(&replacement).unwrap(),
        )
        .unwrap();
        // A racing publisher prunes the expired node this reservation expected
        // to reuse. No candidate identity may appear before a fresh node exists.
        let racing = page(0x800000, PAGE_SIZE_4K);
        assert!(insert(&mut index, &racing).is_ok());
        assert!(index.exact(0x700000).is_none());
        assert!(matches!(
            index.insert_pending_reserved(&replacement, &mut stale),
            Err(CowPageIndexInsertError::StaleReservation)
        ));
        assert!(index.get(0x700000.into()).is_none());
        assert!(insert(&mut index, &replacement).is_ok());

        // Cross the former 256-entry growth boundary in both address orders.
        let owners: alloc::vec::Vec<_> = (0..1024)
            .map(|number| {
                let key = if number % 2 == 0 {
                    2048 - number
                } else {
                    2048 + number
                };
                page(0x1000000 + key * PAGE_SIZE_4K, PAGE_SIZE_4K)
            })
            .collect();
        for owner in &owners {
            assert!(insert(&mut index, owner).is_ok());
            check_tree(&index.root, None, None);
        }
        for owner in &owners {
            assert!(Arc::ptr_eq(
                &index.get(owner.frame().paddr()).unwrap(),
                owner
            ));
        }
        for owner in owners.iter().step_by(2) {
            let retired = index.discard_pending(owner).unwrap();
            assert!(retired.retired.as_ref().unwrap().entry().owner.owns(owner));
            assert!(index.get(owner.frame().paddr()).is_none());
            check_tree(&index.root, None, None);
        }
        for owner in owners.iter().skip(1).step_by(2) {
            assert!(Arc::ptr_eq(
                &index.get(owner.frame().paddr()).unwrap(),
                owner
            ));
        }
    }
}
