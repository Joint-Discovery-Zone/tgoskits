//! fix9 probe: DRn hardware watchpoint, NEW-armed lifetime window
//! (lead fix9 ruling): arm at CONSTRUCTION of the four known-poisoned
//! victim families (NsProxy / FrameAllocation / CowPageIndex node /
//! MappingGroup), disarm at their drop. The poison write happens while
//! the object is ALIVE, so fix8 retirement-time arming structurally
//! missed it (fix8 hits were all allocator-reuse inits, static audit).
//! Record layer carries the full chain: writer RIP + slot + value +
//! family + age(tsc) + epoch; value filter prioritizes the poison domain
//! (small ints, 0x2086b0). Semantic-ownership classification (writer
//! symbol vs slot owner type) runs OFFLINE on these records; the emitted
//! line is the C0 writer-naming evidence format.

use core::sync::atomic::{AtomicBool, AtomicU32, AtomicU8, AtomicU64, AtomicUsize, Ordering};

use ax_cpu::trap::{set_debug_handler, KernelTrapFrame};

const MAX_CPU: usize = 16;
const SLOTS_PER_CPU: usize = 4;
const RING_WORDS: usize = 4096;
const REC_WORDS: usize = 20;
const WARN_CAP: u32 = 48;
const SAMPLE_N: u64 = 16;
// ~a few ms of TSC: hits younger than this are construction texture.
const CONSTR_WINDOW_TICKS: u64 = 20_000_000;

const FAM_NONE: u8 = 0;
const FAM_NSP: u8 = 1;
const FAM_FRAME: u8 = 2;
const FAM_COWPAGE: u8 = 3;
const FAM_MGRP: u8 = 4;
const FAM_COUNT: usize = 5;

static IN_TRAP: [AtomicBool; MAX_CPU] = [const { AtomicBool::new(false) }; MAX_CPU];
static RING: [AtomicU64; RING_WORDS] = [const { AtomicU64::new(0) }; RING_WORDS];
static RING_CUR: AtomicUsize = AtomicUsize::new(0);
static RING_OVERFLOW: AtomicU64 = AtomicU64::new(0);
static HIT_TOTAL: AtomicU64 = AtomicU64::new(0);
static EMITTED: AtomicU64 = AtomicU64::new(0);
static WARNED: AtomicU32 = AtomicU32::new(0);
static ARMED_SLOTS: AtomicU64 = AtomicU64::new(0);
static STALE_CLEARED: AtomicU64 = AtomicU64::new(0);
static ARM_SEQ: AtomicU64 = AtomicU64::new(0);
static ARMED: AtomicBool = AtomicBool::new(false);
static NEXT_DR: [AtomicUsize; MAX_CPU] = [const { AtomicUsize::new(0) }; MAX_CPU];
static FAM_CTR: [[AtomicU64; FAM_COUNT]; MAX_CPU] =
    [const { [const { AtomicU64::new(0) }; FAM_COUNT] }; MAX_CPU];
static NSP_ROT: [AtomicUsize; MAX_CPU] = [const { AtomicUsize::new(0) }; MAX_CPU];

static SLOT_ADDR: [[AtomicUsize; SLOTS_PER_CPU]; MAX_CPU] =
    [const { [const { AtomicUsize::new(0) }; SLOTS_PER_CPU] }; MAX_CPU];
static SLOT_FAM: [[AtomicU8; SLOTS_PER_CPU]; MAX_CPU] =
    [const { [const { AtomicU8::new(0) }; SLOTS_PER_CPU] }; MAX_CPU];
static SLOT_TICK: [[AtomicU64; SLOTS_PER_CPU]; MAX_CPU] =
    [const { [const { AtomicU64::new(0) }; SLOTS_PER_CPU] }; MAX_CPU];
static SLOT_SEQ: [[AtomicU64; SLOTS_PER_CPU]; MAX_CPU] =
    [const { [const { AtomicU64::new(0) }; SLOTS_PER_CPU] }; MAX_CPU];
static SLOT_ACTIVE: [[AtomicBool; SLOTS_PER_CPU]; MAX_CPU] =
    [const { [const { AtomicBool::new(false) }; SLOTS_PER_CPU] }; MAX_CPU];

#[inline(always)]
fn cpu_idx() -> usize {
    ax_runtime::hal::percpu::this_cpu_id() % MAX_CPU
}

#[inline(always)]
fn tsc() -> u64 { unsafe { core::arch::x86_64::_rdtsc() } }

#[inline(always)]
fn write_dr(slot: usize, addr: usize) {
    unsafe {
        match slot {
            0 => core::arch::asm!("mov {}, %dr0", in(reg) addr, options(att_syntax, nostack, preserves_flags)),
            1 => core::arch::asm!("mov {}, %dr1", in(reg) addr, options(att_syntax, nostack, preserves_flags)),
            2 => core::arch::asm!("mov {}, %dr2", in(reg) addr, options(att_syntax, nostack, preserves_flags)),
            _ => core::arch::asm!("mov {}, %dr3", in(reg) addr, options(att_syntax, nostack, preserves_flags)),
        }
    }
}

#[inline(always)]
fn read_dr(slot: usize) -> usize {
    let v: usize;
    unsafe {
        match slot {
            0 => core::arch::asm!("mov %dr0, {}", out(reg) v, options(att_syntax, nostack, preserves_flags)),
            1 => core::arch::asm!("mov %dr1, {}", out(reg) v, options(att_syntax, nostack, preserves_flags)),
            2 => core::arch::asm!("mov %dr2, {}", out(reg) v, options(att_syntax, nostack, preserves_flags)),
            _ => core::arch::asm!("mov %dr3, {}", out(reg) v, options(att_syntax, nostack, preserves_flags)),
        }
    }
    v
}

#[inline(always)]
fn read_dr6() -> usize {
    let v: usize;
    unsafe {
        core::arch::asm!("mov %dr6, {}", out(reg) v, options(att_syntax, nostack, preserves_flags));
    }
    v
}

#[inline(always)]
fn clear_dr6() {
    unsafe {
        core::arch::asm!("mov {}, %dr6", in(reg) 0usize, options(att_syntax, nostack, preserves_flags));
    }
}

#[inline(always)]
fn set_dr7(dr7: usize) {
    unsafe {
        core::arch::asm!("mov {}, %dr7", in(reg) dr7, options(att_syntax, nostack, preserves_flags));
    }
}

#[inline(always)]
fn read_dr7() -> usize {
    let v: usize;
    unsafe {
        core::arch::asm!("mov %dr7, {}", out(reg) v, options(att_syntax, nostack, preserves_flags));
    }
    v
}

fn ensure_handler() {
    if !ARMED.swap(true, Ordering::AcqRel) {
        set_debug_handler(drn_handler);
    }
}

fn fam_id(family: &str) -> u8 {
    match family {
        "nsp" => FAM_NSP,
        "frame" => FAM_FRAME,
        "cowpage" => FAM_COWPAGE,
        "mgrp" => FAM_MGRP,
        _ => FAM_NONE,
    }
}

fn fam_off(fam: u8, cpu: usize) -> [usize; 2] {
    match fam {
        FAM_NSP => {
            // rotate across the 6 Arc slots so successive samples cover all
            let k = NSP_ROT[cpu].fetch_add(1, Ordering::Relaxed) % 6;
            let o = k * 8;
            [o, o + 8]
        }
        FAM_FRAME => [0x10, 0x28], // _anchor data / bytes
        FAM_COWPAGE => [0x10, 0x18], // entry.owner words
        FAM_MGRP => [0x00, 0x10], // Arc strong / first field
        _ => [0x00, 0x08],
    }
}

/// NEW-time arming: sampled per family per cpu. Watches two poisonable
/// slots of the freshly constructed object for its whole lifetime.
pub fn arm_new(family: &str, base: usize) {
    if base == 0 {
        return;
    }
    let cpu = cpu_idx();
    let fam = fam_id(family);
    if fam == FAM_NONE {
        return;
    }
    let c = FAM_CTR[cpu][fam as usize].fetch_add(1, Ordering::Relaxed);
    if c % SAMPLE_N != 0 {
        return;
    }
    ensure_handler();
    let seq = ARM_SEQ.fetch_add(1, Ordering::Relaxed);
    for off in fam_off(fam, cpu) {
        let addr = base.wrapping_add(off);
        if (addr & 7) != 0 {
            continue;
        }
        let s = NEXT_DR[cpu].fetch_add(1, Ordering::Relaxed) & 3;
        SLOT_ACTIVE[cpu][s].store(false, Ordering::Release);
        write_dr(s, addr);
        let shift = 16 + 4 * s;
        let mut dr7 = read_dr7();
        dr7 &= !(0xFusize << shift);
        dr7 |= 0x9usize << shift;
        dr7 |= 1usize << (2 * s);
        set_dr7(dr7);
        SLOT_ADDR[cpu][s].store(addr, Ordering::Release);
        SLOT_FAM[cpu][s].store(fam, Ordering::Release);
        SLOT_TICK[cpu][s].store(tsc(), Ordering::Release);
        SLOT_SEQ[cpu][s].store(seq, Ordering::Release);
        SLOT_ACTIVE[cpu][s].store(true, Ordering::Release);
        ARMED_SLOTS.fetch_add(1, Ordering::Relaxed);
    }
}

/// DROP-time disarm: deactivate every slot whose address falls inside the
/// dying object (any cpu); a stale per-cpu watch self-clears at next #DB.
pub fn disarm(base: usize) {
    if base == 0 {
        return;
    }
    let lo = base.wrapping_sub(0x10);
    let hi = base.wrapping_add(0x40);
    for cpu in 0..MAX_CPU {
        for s in 0..SLOTS_PER_CPU {
            let a = SLOT_ADDR[cpu][s].load(Ordering::Acquire);
            if a >= lo && a < hi {
                SLOT_ACTIVE[cpu][s].store(false, Ordering::Release);
            }
        }
    }
}

fn drn_handler(tf: &mut KernelTrapFrame<'_>) -> bool {
    let cpu = cpu_idx();
    if IN_TRAP[cpu].swap(true, Ordering::AcqRel) {
        clear_dr6();
        return true;
    }
    let dr6 = read_dr6();
    clear_dr6();
    let bits = dr6 & 0xF;
    if bits == 0 {
        IN_TRAP[cpu].store(false, Ordering::Release);
        return false;
    }
    let slot = bits.trailing_zeros() as usize;
    let addr = read_dr(slot);
    if !SLOT_ACTIVE[cpu][slot].load(Ordering::Acquire) {
        // stale watch of a dropped object: self-heal, do not record
        write_dr(slot, 0);
        STALE_CLEARED.fetch_add(1, Ordering::Relaxed);
        IN_TRAP[cpu].store(false, Ordering::Release);
        return true;
    }
    let value = if addr != 0 {
        unsafe { core::ptr::read_volatile(addr as *const u64) }
    } else {
        0
    };
    let snap = tf.snapshot();
    let fam = SLOT_FAM[cpu][slot].load(Ordering::Acquire);
    let arm_tick = SLOT_TICK[cpu][slot].load(Ordering::Acquire);
    let seq = SLOT_SEQ[cpu][slot].load(Ordering::Acquire);
    let age = tsc().wrapping_sub(arm_tick);
    let total = HIT_TOTAL.fetch_add(1, Ordering::Relaxed);
    let pos = RING_CUR.fetch_add(REC_WORDS, Ordering::AcqRel);
    if pos + REC_WORDS <= RING_WORDS {
        let b = &RING[pos];
        b.store(dr6 as u64, Ordering::Release);
        RING[pos + 1].store(snap.rip as u64, Ordering::Release);
        RING[pos + 2].store(addr as u64, Ordering::Release);
        RING[pos + 3].store(value, Ordering::Release);
        let regs: [u64; 16] = [
            snap.regs.rax as u64, snap.regs.rbx as u64, snap.regs.rcx as u64, snap.regs.rdx as u64,
            snap.regs.rsi as u64, snap.regs.rdi as u64, snap.regs.rbp as u64, snap.rsp as u64,
            snap.regs.r8 as u64, snap.regs.r9 as u64, snap.regs.r10 as u64, snap.regs.r11 as u64,
            snap.regs.r12 as u64, snap.regs.r13 as u64, snap.regs.r14 as u64, snap.regs.r15 as u64,
        ];
        for (i, r) in regs.iter().enumerate() {
            RING[pos + 4 + i].store(*r, Ordering::Release);
        }
    } else {
        RING_OVERFLOW.fetch_add(1, Ordering::Relaxed);
    }
    // record-layer value filter (lead): poison domain or post-construction
    let poison = value <= 0xFFFF || value == 0x2086b0;
    let late = age > CONSTR_WINDOW_TICKS;
    if poison || late {
        EMITTED.fetch_add(1, Ordering::Relaxed);
        let w = WARNED.fetch_add(1, Ordering::AcqRel);
        if w < WARN_CAP {
            warn!("[DRWATCH] hit rip={:#x} addr={:#x} val={:#x} fam={} age={} seq={} total={}", snap.rip, addr, value, fam, age, seq, total + 1);
        } else if w & 0xFF == 0xFF {
            warn!("[DRWATCH] cap total={} emitted={} overflow={} stale={}", total + 1, EMITTED.load(Ordering::Relaxed), RING_OVERFLOW.load(Ordering::Relaxed), STALE_CLEARED.load(Ordering::Relaxed));
        }
    }
    IN_TRAP[cpu].store(false, Ordering::Release);
    true
}
