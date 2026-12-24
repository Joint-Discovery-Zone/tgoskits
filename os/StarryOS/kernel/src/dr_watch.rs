//! fix8 probe: DRn hardware watchpoint trap (probe8 sec.10).
//! Arms x86 debug-register write watchpoints on retired allocation slots;
//! the #DB trap records the writer (RIP + GPRs + written address + value).
//! Observational only: warn-only, capped serial output, no control-flow
//! change. Lock-free ring buffer with overflow counter; per-cpu recursion
//! guard. All hits recorded unfiltered; RIP stratification is post-hoc.

use core::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};

use ax_cpu::trap::{set_debug_handler, KernelTrapFrame};

const MAX_CPU: usize = 16;
const RING_WORDS: usize = 4096;
const REC_WORDS: usize = 20;
const WARN_CAP: u32 = 48;

static IN_TRAP: [AtomicBool; MAX_CPU] = [const { AtomicBool::new(false) }; MAX_CPU];
static RING: [AtomicU64; RING_WORDS] = [const { AtomicU64::new(0) }; RING_WORDS];
static RING_CUR: AtomicUsize = AtomicUsize::new(0);
static RING_OVERFLOW: AtomicU64 = AtomicU64::new(0);
static HIT_TOTAL: AtomicU64 = AtomicU64::new(0);
static WARNED: AtomicU32 = AtomicU32::new(0);
static ARMED: AtomicBool = AtomicBool::new(false);
static ALT: AtomicUsize = AtomicUsize::new(0);
static NEXT_DR: [AtomicUsize; MAX_CPU] = [const { AtomicUsize::new(0) }; MAX_CPU];

#[inline(always)]
fn cpu_idx() -> usize {
    ax_runtime::hal::percpu::this_cpu_id() % MAX_CPU
}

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

/// Arm one 8-byte write watchpoint (round-robin over 4 per-cpu DR slots).
pub fn arm_slot(addr: usize) {
    if addr == 0 || (addr & 7) != 0 {
        return;
    }
    ensure_handler();
    let cpu = cpu_idx();
    let slot = NEXT_DR[cpu].fetch_add(1, Ordering::Relaxed) & 3;
    write_dr(slot, addr);
    let shift = 16 + 4 * slot;
    let mut dr7 = read_dr7();
    dr7 &= !(0xFusize << shift);
    dr7 |= 0x9usize << shift;
    dr7 |= 1usize << (2 * slot);
    set_dr7(dr7);
}

/// Retirement sampling: alternate +0x10 slot / +0x28 vtable slot.
pub fn arm_retire(base: usize) {
    let t = ALT.fetch_add(1, Ordering::Relaxed) & 1;
    if t == 0 {
        arm_slot(base.wrapping_add(0x10));
    } else {
        arm_slot(base.wrapping_add(0x28));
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
    let snap = tf.snapshot();
    let slot = bits.trailing_zeros() as usize;
    let addr = read_dr(slot);
    let value = if addr != 0 {
        unsafe { core::ptr::read_volatile(addr as *const u64) }
    } else {
        0
    };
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
    let w = WARNED.fetch_add(1, Ordering::AcqRel);
    if w < WARN_CAP {
        warn!("[DRWATCH] hit rip={:#x} addr={:#x} val={:#x} slot={} total={}", snap.rip, addr, value, slot, total + 1);
    } else if w & 0xFF == 0xFF {
        warn!("[DRWATCH] cap total={} overflow={}", total + 1, RING_OVERFLOW.load(Ordering::Relaxed));
    }
    IN_TRAP[cpu].store(false, Ordering::Release);
    true
}
