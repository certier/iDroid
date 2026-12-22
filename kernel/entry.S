// SPDX-License-Identifier: GPL-3.0-or-later

// Entering guest code and coming back on a signal or fast userspace svc trampoline.
//
// A guest thread is a host thread that has jumped into guest code. Rewritten `svc #0x80`
// sites in libsystem_kernel and dyld jump directly to idroid_fast_svc_entry in userspace
// (no seccomp/SIGSYS round-trip); any remaining `svc` or fault comes back through
// idroid_signal_entry on the alternate stack. Two registers differ between the worlds:
//   x18        guest: its thread pointer (Apple leaves x18 to the platform)
//              host: Android's shadow call stack
//   TPIDR_EL0  guest: ThreadHost* (guest `mrs xN, tpidr_el0` reads are rewritten to 0)
//              host: bionic's TLS
// The host values live in the ThreadHost block at the base of the alternate stack.

    .text
    .p2align 2

#define TH_MAGIC    0
#define TH_X18      8
#define TH_TPIDR    48
#define TH_TMP15        64
#define TH_TMP16        72
#define TH_PENDING_SIGS 80
#define TH_SIGMASK      84
#define TH_SUSPEND      88
#define TH_FAST_Q       96
#define TH_FAST_UC      608
#define TH_FAST_MC      (TH_FAST_UC + 176)
#define MC_REGS     8
#define MC_SP       256
#define MC_PC       264
#define MC_PSTATE   272
#define TH_FAST_FPSR 5264  // fast_fpsr, beside fast_q in ThreadHost (signals.h)

// void idroid_enter_guest_regs(const uint64_t regs[11])  x0..x7, sp, pc, x18
    .globl idroid_enter_guest_regs
    .type idroid_enter_guest_regs, %function
idroid_enter_guest_regs:
    mov x19, x0                         // preserve regs pointer across helper (noreturn)
    bl  idroid_thread_host_for_enter    // x0 = ThreadHost* for this thread
    msr tpidr_el0, x0                   // guest TPIDR_EL0 = ThreadHost*
    mov x17, x19
    ldr x16, [x17, #72]                 // pc
    ldr x9, [x17, #64]                  // sp
    mov sp, x9
    ldr x18, [x17, #80]
    ldp x0, x1, [x17, #0]
    ldp x2, x3, [x17, #16]
    ldp x4, x5, [x17, #32]
    ldp x6, x7, [x17, #48]
    mov x8, #0
    mov x9, #0
    mov x10, #0
    mov x11, #0
    mov x12, #0
    mov x13, #0
    mov x14, #0
    mov x15, #0
    mov x17, #0
    mov x19, #0
    mov x20, #0
    mov x21, #0
    mov x22, #0
    mov x23, #0
    mov x24, #0
    mov x25, #0
    mov x26, #0
    mov x27, #0
    mov x28, #0
    mov x29, #0
    mov x30, #0
    br x16
    .size idroid_enter_guest_regs, .-idroid_enter_guest_regs

// void idroid_enter_guest_state(const uint64_t state[34])
// arm_thread_state64: x0..x28 at 0, fp 232, lr 240, sp 248, pc 256, cpsr 264. Every general
// register comes from the state but x16, the intra-procedure scratch register, which carries
// the branch to pc.
    .globl idroid_enter_guest_state
    .type idroid_enter_guest_state, %function
idroid_enter_guest_state:
    mov x19, x0                         // preserve state pointer across helper (noreturn)
    bl  idroid_thread_host_for_enter    // x0 = ThreadHost* for this thread
    msr tpidr_el0, x0                   // guest TPIDR_EL0 = ThreadHost*
    mov x17, x19
    ldr w9, [x17, #264]                 // cpsr: its condition flags
    and w9, w9, #0xf0000000
    msr nzcv, x9
    ldr x9, [x17, #248]                 // sp
    mov sp, x9
    ldr x16, [x17, #256]                // pc
    ldp x0, x1, [x17, #0]
    ldp x2, x3, [x17, #16]
    ldp x4, x5, [x17, #32]
    ldp x6, x7, [x17, #48]
    ldp x8, x9, [x17, #64]
    ldp x10, x11, [x17, #80]
    ldp x12, x13, [x17, #96]
    ldp x14, x15, [x17, #112]
    ldp x18, x19, [x17, #144]
    ldp x20, x21, [x17, #160]
    ldp x22, x23, [x17, #176]
    ldp x24, x25, [x17, #192]
    ldp x26, x27, [x17, #208]
    ldp x28, x29, [x17, #224]
    ldr x30, [x17, #240]
    ldr x17, [x17, #136]
    br x16
    .size idroid_enter_guest_state, .-idroid_enter_guest_state

// Userspace fast-svc entry reached from rewritten `svc #0x80` trampolines.
// On entry:
//   x17 = ThreadHost* th
//   [x17, #TH_TMP15] = guest x15
//   [x17, #TH_TMP16] = guest x16 (Darwin syscall number)
//   [x17, #TH_FAST_MC + MC_PC] = return PC (site + 4)
//   all other GPRs, sp, nzcv, q0..q31 = guest values.
    .globl idroid_fast_svc_entry
    .type idroid_fast_svc_entry, %function
idroid_fast_svc_entry:
    // Zero-context-save fast path for mach_absolute_time (-3) and mach_continuous_time (-4).
    // Preserves NZCV, TPIDR_EL0, SP, Q0..Q31, and all GPRs except x0 (result) and x17
    // (trampoline scratch).
    ldr  w16, [x17, #TH_TMP16]
    add  w15, w16, #3
    cbz  w15, .Lfast_time
    add  w15, w16, #4
    cbz  w15, .Lfast_time
    b    .Lfast_svc_slow

.Lfast_time:
    // Bail to the slow path (preserving guest x0 and NZCV) if thread suspend, child
    // auto-reap, or any unmasked guest signal is pending, so tight clock loops cannot
    // defer signal delivery or suspend. Auto-reap is checked as call_leave() does: with
    // SIGCHLD ignored, a later child exit only sets the process's child_exited flag, so
    // the slow path must run whenever auto-reaping is on.
    ldr  w15, [x17, #TH_SUSPEND]
    cbnz w15, .Lfast_svc_slow
    adrp x15, g_need_reap_children
    ldrb w15, [x15, :lo12:g_need_reap_children]
    cbnz w15, .Lfast_svc_slow
    adrp x15, g_sigchld_autoreap
    ldrb w15, [x15, :lo12:g_sigchld_autoreap]
    cbnz w15, .Lfast_svc_slow
    ldr  w15, [x17, #TH_PENDING_SIGS]
    adrp x16, g_pending_guest_sigs
    ldr  w16, [x16, :lo12:g_pending_guest_sigs]
    orr  w15, w15, w16
    cbz  w15, .Lfast_time_no_sig
    ldr  w16, [x17, #TH_SIGMASK]
    bic  w15, w15, w16
    cbnz w15, .Lfast_svc_slow
.Lfast_time_no_sig:
    adrp x15, g_fast_time_mode
    ldr  w15, [x15, :lo12:g_fast_time_mode]
    cbz  w15, .Lfast_svc_slow
    isb
    mrs  x0, cntvct_el0
    adrp x16, g_fast_time_boot_cnt
    ldr  x16, [x16, :lo12:g_fast_time_boot_cnt]
    sub  x0, x0, x16
    adrp x15, g_fast_time_mul_frac
    ldr  x15, [x15, :lo12:g_fast_time_mul_frac]
    umulh x16, x0, x15
    adrp x15, g_fast_time_mul_int
    ldr  x15, [x15, :lo12:g_fast_time_mul_int]
    madd x0, x0, x15, x16
    movz x15, #0x3600
    movk x15, #0x016e, lsl #16
    add  x0, x0, x15
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_svc_slow:
    add x16, x17, #TH_FAST_MC           // x16 = &th->fast_uc.uc_mcontext
    stp x0,  x1,  [x16, #MC_REGS + 0*8]
    stp x2,  x3,  [x16, #MC_REGS + 2*8]
    stp x4,  x5,  [x16, #MC_REGS + 4*8]
    stp x6,  x7,  [x16, #MC_REGS + 6*8]
    stp x8,  x9,  [x16, #MC_REGS + 8*8]
    stp x10, x11, [x16, #MC_REGS + 10*8]
    stp x12, x13, [x16, #MC_REGS + 12*8]
    ldr x0,  [x17, #TH_TMP15]
    stp x14, x0,  [x16, #MC_REGS + 14*8]
    ldr x0,  [x17, #TH_TMP16]
    stp x0,  xzr, [x16, #MC_REGS + 16*8]
    stp x18, x19, [x16, #MC_REGS + 18*8]
    stp x20, x21, [x16, #MC_REGS + 20*8]
    stp x22, x23, [x16, #MC_REGS + 22*8]
    stp x24, x25, [x16, #MC_REGS + 24*8]
    stp x26, x27, [x16, #MC_REGS + 26*8]
    stp x28, x29, [x16, #MC_REGS + 28*8]
    mov x0,  sp
    stp x30, x0,  [x16, #MC_REGS + 30*8] // regs[30] = lr, mcontext.sp = guest sp
    mrs x0,  nzcv
    str x0,  [x16, #MC_PSTATE]

    // Preserve guest SIMD/FP q0..q31 (outside sigaltstack).
    add x1,  x17, #TH_FAST_Q
    stp q0,  q1,  [x1, #0*32]
    stp q2,  q3,  [x1, #1*32]
    stp q4,  q5,  [x1, #2*32]
    stp q6,  q7,  [x1, #3*32]
    stp q8,  q9,  [x1, #4*32]
    stp q10, q11, [x1, #5*32]
    stp q12, q13, [x1, #6*32]
    stp q14, q15, [x1, #7*32]
    stp q16, q17, [x1, #8*32]
    stp q18, q19, [x1, #9*32]
    stp q20, q21, [x1, #10*32]
    stp q22, q23, [x1, #11*32]
    stp q24, q25, [x1, #12*32]
    stp q26, q27, [x1, #13*32]
    stp q28, q29, [x1, #14*32]
    stp q30, q31, [x1, #15*32]
    mrs x0,  fpsr
    str w0,  [x17, #TH_FAST_FPSR]
    mrs x0,  fpcr
    str w0,  [x17, #(TH_FAST_FPSR + 4)]

    // Switch to host stack (strictly inside [th + 8KiB, th + 256KiB) so current_thread()
    // and sigaltstack both recognize it), host shadow call stack (x18), and bionic TLS.
    add x0,  x17, #0x40, lsl #12        // th + 0x40000
    sub sp,  x0,  #32                   // th + 0x3ffe0 (16-byte aligned)
    mov x29, #0
    ldr x18, [x17, #TH_X18]
    ldr x0,  [x17, #TH_TPIDR]
    msr tpidr_el0, x0

    mov x0,  x17                        // arg0: ThreadHost* th
    add x1,  x17, #TH_FAST_UC           // arg1: ucontext_t* uc
    bl  idroid_fast_svc_dispatch

    // Back from dispatch (works across fork and workqueue restart()).
    mov x17, sp
    and x17, x17, #~(0x40000 - 1)       // x17 = ThreadHost* th
    msr tpidr_el0, x17                  // restore guest TPIDR_EL0 = th

    add x1,  x17, #TH_FAST_Q
    ldp q0,  q1,  [x1, #0*32]
    ldp q2,  q3,  [x1, #1*32]
    ldp q4,  q5,  [x1, #2*32]
    ldp q6,  q7,  [x1, #3*32]
    ldp q8,  q9,  [x1, #4*32]
    ldp q10, q11, [x1, #5*32]
    ldp q12, q13, [x1, #6*32]
    ldp q14, q15, [x1, #7*32]
    ldp q16, q17, [x1, #8*32]
    ldp q18, q19, [x1, #9*32]
    ldp q20, q21, [x1, #10*32]
    ldp q22, q23, [x1, #11*32]
    ldp q24, q25, [x1, #12*32]
    ldp q26, q27, [x1, #13*32]
    ldp q28, q29, [x1, #14*32]
    ldp q30, q31, [x1, #15*32]

    add x16, x17, #TH_FAST_MC           // x16 = &th->fast_uc.uc_mcontext (below sigaltstack)
    ldr x0,  [x16, #MC_PSTATE]
    msr nzcv, x0
    ldp x0,  x1,  [x16, #MC_REGS + 0*8]
    ldp x2,  x3,  [x16, #MC_REGS + 2*8]
    ldp x4,  x5,  [x16, #MC_REGS + 4*8]
    ldp x6,  x7,  [x16, #MC_REGS + 6*8]
    ldp x8,  x9,  [x16, #MC_REGS + 8*8]
    ldp x10, x11, [x16, #MC_REGS + 10*8]
    ldp x12, x13, [x16, #MC_REGS + 12*8]
    ldp x14, x15, [x16, #MC_REGS + 14*8]
    ldp x18, x19, [x16, #MC_REGS + 18*8]
    ldp x20, x21, [x16, #MC_REGS + 20*8]
    ldp x22, x23, [x16, #MC_REGS + 22*8]
    ldp x24, x25, [x16, #MC_REGS + 24*8]
    ldp x26, x27, [x16, #MC_REGS + 26*8]
    ldp x28, x29, [x16, #MC_REGS + 28*8]
    ldp x30, x17, [x16, #MC_REGS + 30*8] // x30 = guest lr, x17 = guest sp
    mov sp,  x17
    ldr x17, [x16, #MC_PC]              // x17 = return PC (or workqueue restart PC)
    ldr x16, [x16, #MC_REGS + 16*8]     // restore guest x16
    br  x17
    .size idroid_fast_svc_entry, .-idroid_fast_svc_entry

// void idroid_signal_entry(int sig, siginfo_t*, void* ucontext)  (SA_SIGINFO|SA_ONSTACK)
// lr is the kernel's restorer (rt_sigreturn); it runs with whatever TPIDR_EL0 we
// restore here, which it does not use.
    .globl idroid_signal_entry
    .type idroid_signal_entry, %function
idroid_signal_entry:
    mrs x10, tpidr_el0                  // the interrupted world's value
    stp x29, x30, [sp, #-32]!
    str x10, [sp, #16]
    mov x29, sp
    mov x9, sp
    and x9, x9, #~(0x40000 - 1)         // ThreadHost at the 256 KiB-aligned stack base
    ldr x10, [x9, #TH_MAGIC]
    movz x11, #0x4944
    movk x11, #0x524f, lsl #16
    cmp x10, x11
    b.ne 1f
    ldr x18, [x9, #TH_X18]
    ldr x10, [x9, #TH_TPIDR]
    msr tpidr_el0, x10
1:  bl idroid_signal_dispatch
    ldr x10, [sp, #16]
    msr tpidr_el0, x10                  // back to the interrupted world's value
    ldp x29, x30, [sp], #32
    ret
    .size idroid_signal_entry, .-idroid_signal_entry

// Fault-contained guest memory helpers in their own section so host tests linking entry.S
// with --gc-sections do not pull in the syscall/signal entry points above.
    .section .text.guest_word,"ax",@progbits
    .p2align 2

// A port name is a single guest word. Give a plain store the same fault
// recovery as compare-exchange, avoiding a process_vm_writev per name.
    .globl idroid_guest_word_fault_lo
    .globl idroid_guest_word_fault_hi
    .globl idroid_guest_word_recover
    .globl idroid_guest_store32
    .type idroid_guest_store32, %function
idroid_guest_word_fault_lo:
idroid_guest_store32:
    str w1, [x0]
    mov w0, #0
    ret
    .size idroid_guest_store32, .-idroid_guest_store32

// int idroid_guest_write(void* dst, const void* src, size_t n)
// Copies n bytes into or out of guest memory. An access that cannot be made (unmapped
// page, or a store to a write-protected one; CoW writes are retried by the signal handler)
// faults inside [fault_lo, fault_hi), which signals.cpp redirects to recover (-1).
    .globl idroid_guest_write
    .type idroid_guest_write, %function
idroid_guest_write:
    cbz x2, 3f
1:  cmp x2, #8
    b.lo 2f
    ldr x3, [x1], #8
    str x3, [x0], #8
    sub x2, x2, #8
    b.ne 1b
    b 3f
2:  ldrb w3, [x1], #1
    strb w3, [x0], #1
    subs x2, x2, #1
    b.ne 2b
3:  mov w0, #0
    ret
    .size idroid_guest_write, .-idroid_guest_write

// int idroid_guest_cas32(uint32_t* addr, uint32_t* expected, uint32_t desired)
// Fault-contained 32-bit sequentially-consistent compare-exchange on guest memory.
// Returns 1 on swap, 0 on mismatch (*expected updated), -1 on SIGSEGV/SIGBUS.
// signals.cpp handles vm::write_held and memobj::on_write_fault before redirecting
// any remaining fault in [fault_lo, fault_hi) to recover.
    .globl idroid_guest_cas32
    .type idroid_guest_cas32, %function
idroid_guest_cas32:
    ldr w3, [x1]
1:  ldaxr w4, [x0]
    cmp w4, w3
    b.ne 2f
    stlxr w5, w2, [x0]
    cbnz w5, 1b
    mov w0, #1
    ret
2:  clrex
    str w4, [x1]
    mov w0, #0
    ret
    .size idroid_guest_cas32, .-idroid_guest_cas32

// int idroid_guest_load_acq(const void* addr, uint64_t* out, unsigned size)
// Fault-contained load-acquire (1, 2, 4, or 8 bytes) on guest memory for software
// FEAT_LRCPC2 emulation. Naturally aligned accesses use ldar{b,h,w,x}; unaligned accesses
// use ldr{h,w,x} + dmb ishld so hosts without FEAT_LSE2 do not take an alignment fault.
// Returns 0 on success (*out zero-extended), -1 on SIGSEGV/SIGBUS.
    .globl idroid_guest_load_acq
    .type idroid_guest_load_acq, %function
idroid_guest_load_acq:
    cmp w2, #1
    b.eq .Lla_1
    cmp w2, #2
    b.eq .Lla_2
    cmp w2, #4
    b.eq .Lla_4
    cmp w2, #8
    b.eq .Lla_8
    mov w0, #-1
    ret
.Lla_1:
    ldarb w3, [x0]
    b .Lla_done
.Lla_2:
    tst x0, #1
    b.ne .Lla_2u
    ldarh w3, [x0]
    b .Lla_done
.Lla_2u:
    ldrh w3, [x0]
    dmb ishld
    b .Lla_done
.Lla_4:
    tst x0, #3
    b.ne .Lla_4u
    ldar w3, [x0]
    b .Lla_done
.Lla_4u:
    ldr w3, [x0]
    dmb ishld
    b .Lla_done
.Lla_8:
    tst x0, #7
    b.ne .Lla_8u
    ldar x3, [x0]
    b .Lla_done
.Lla_8u:
    ldr x3, [x0]
    dmb ishld
.Lla_done:
    str x3, [x1]
    mov w0, #0
    ret
    .size idroid_guest_load_acq, .-idroid_guest_load_acq

// int idroid_guest_store_rel(void* addr, uint64_t val, unsigned size)
// Fault-contained store-release (1, 2, 4, or 8 bytes) on guest memory for software
// FEAT_LRCPC2 emulation. Naturally aligned accesses use stlr{b,h,w,x}; unaligned accesses
// issue dmb ish before str{h,w,x}. Returns 0 on success, -1 on SIGSEGV/SIGBUS.
    .globl idroid_guest_store_rel
    .type idroid_guest_store_rel, %function
idroid_guest_store_rel:
    cmp w2, #1
    b.eq .Lsr_1
    cmp w2, #2
    b.eq .Lsr_2
    cmp w2, #4
    b.eq .Lsr_4
    cmp w2, #8
    b.eq .Lsr_8
    mov w0, #-1
    ret
.Lsr_1:
    stlrb w1, [x0]
    mov w0, #0
    ret
.Lsr_2:
    tst x0, #1
    b.ne .Lsr_2u
    stlrh w1, [x0]
    mov w0, #0
    ret
.Lsr_2u:
    dmb ish
    strh w1, [x0]
    mov w0, #0
    ret
.Lsr_4:
    tst x0, #3
    b.ne .Lsr_4u
    stlr w1, [x0]
    mov w0, #0
    ret
.Lsr_4u:
    dmb ish
    str w1, [x0]
    mov w0, #0
    ret
.Lsr_8:
    tst x0, #7
    b.ne .Lsr_8u
    stlr x1, [x0]
    mov w0, #0
    ret
.Lsr_8u:
    dmb ish
    str x1, [x0]
    mov w0, #0
    ret
    .size idroid_guest_store_rel, .-idroid_guest_store_rel

// Fault-contained ARMv8.1 LSE atomics, implemented with ARMv8.0 exclusive loops.
// All instructions that can touch guest memory remain between fault_lo and fault_hi,
// so a guest protection/page fault is returned to isa_compat as -1, not a host crash.
//
// int idroid_guest_lse_rmw(void *addr, uint64_t value, unsigned size, unsigned op,
//                          unsigned acquire, unsigned release, uint64_t *old);
// size: 0/1/2/3 = 8/16/32/64 bits; op: LDADD/CLR/EOR/SET/SMAX/MIN/UMAX/MIN/SWP.
    .globl idroid_guest_lse_rmw
    .type idroid_guest_lse_rmw, %function
idroid_guest_lse_rmw:
.Llse_rmw_loop:
    cmp w2, #0
    b.eq .Llse_rmw_load8
    cmp w2, #1
    b.eq .Llse_rmw_load16
    cmp w2, #2
    b.eq .Llse_rmw_load32
    cbz w4, .Llse_rmw_ldx64
    ldaxr x7, [x0]
    b .Llse_rmw_loaded
.Llse_rmw_ldx64:
    ldxr x7, [x0]
    b .Llse_rmw_loaded
.Llse_rmw_load8:
    cbz w4, .Llse_rmw_ldx8
    ldaxrb w7, [x0]
    b .Llse_rmw_loaded
.Llse_rmw_ldx8:
    ldxrb w7, [x0]
    b .Llse_rmw_loaded
.Llse_rmw_load16:
    cbz w4, .Llse_rmw_ldx16
    ldaxrh w7, [x0]
    b .Llse_rmw_loaded
.Llse_rmw_ldx16:
    ldxrh w7, [x0]
    b .Llse_rmw_loaded
.Llse_rmw_load32:
    cbz w4, .Llse_rmw_ldx32
    ldaxr w7, [x0]
    b .Llse_rmw_loaded
.Llse_rmw_ldx32:
    ldxr w7, [x0]
.Llse_rmw_loaded:
    mov x10, x7                         // preserve the original value for Rt
    cmp w3, #8
    b.eq .Llse_rmw_swap
    cmp w3, #4
    b.hs .Llse_rmw_minmax
    // Normalize the input to the operation width.
    cmp w2, #0
    b.eq .Llse_rmw_uxt8
    cmp w2, #1
    b.eq .Llse_rmw_uxth
    cmp w2, #2
    b.eq .Llse_rmw_uxtw
    mov x12, x1
    b .Llse_rmw_logic
.Llse_rmw_uxt8:
    uxtb x12, w1
    b .Llse_rmw_logic
.Llse_rmw_uxth:
    uxth x12, w1
    b .Llse_rmw_logic
.Llse_rmw_uxtw:
    uxtw x12, w1
.Llse_rmw_logic:
    cmp w3, #0
    b.eq .Llse_rmw_add
    cmp w3, #1
    b.eq .Llse_rmw_clr
    cmp w3, #2
    b.eq .Llse_rmw_eor
    orr x8, x7, x12
    b .Llse_rmw_store
.Llse_rmw_add:
    add x8, x7, x12
    b .Llse_rmw_store
.Llse_rmw_clr:
    bic x8, x7, x12
    b .Llse_rmw_store
.Llse_rmw_eor:
    eor x8, x7, x12
    b .Llse_rmw_store
.Llse_rmw_swap:
    cmp w2, #0
    b.eq .Llse_rmw_swap8
    cmp w2, #1
    b.eq .Llse_rmw_swap16
    cmp w2, #2
    b.eq .Llse_rmw_swap32
    mov x8, x1
    b .Llse_rmw_store
.Llse_rmw_swap8:
    uxtb x8, w1
    b .Llse_rmw_store
.Llse_rmw_swap16:
    uxth x8, w1
    b .Llse_rmw_store
.Llse_rmw_swap32:
    uxtw x8, w1
    b .Llse_rmw_store
.Llse_rmw_minmax:
    cmp w3, #6
    b.hs .Llse_rmw_unsigned
    // LDSMAX/LDSMIN compare signed values at the operand width.
    cmp w2, #0
    b.eq .Llse_rmw_s8
    cmp w2, #1
    b.eq .Llse_rmw_s16
    cmp w2, #2
    b.eq .Llse_rmw_s32
    mov x11, x7
    mov x13, x1
    b .Llse_rmw_signed_cmp
.Llse_rmw_s8:
    sxtb x11, w7
    sxtb x13, w1
    b .Llse_rmw_signed_cmp
.Llse_rmw_s16:
    sxth x11, w7
    sxth x13, w1
    b .Llse_rmw_signed_cmp
.Llse_rmw_s32:
    sxtw x11, w7
    sxtw x13, w1
.Llse_rmw_signed_cmp:
    cmp w3, #4
    b.eq .Llse_rmw_signed_max
    cmp x11, x13
    csel x8, x7, x13, lt               // LDSMIN
    b .Llse_rmw_store
.Llse_rmw_signed_max:
    cmp x11, x13
    csel x8, x7, x13, gt               // LDSMAX
    b .Llse_rmw_store
.Llse_rmw_unsigned:
    // LDUMAX/LDUMIN compare zero-extended values at the operand width.
    cmp w2, #0
    b.eq .Llse_rmw_u8
    cmp w2, #1
    b.eq .Llse_rmw_u16
    cmp w2, #2
    b.eq .Llse_rmw_u32
    mov x11, x7
    mov x13, x1
    b .Llse_rmw_unsigned_cmp
.Llse_rmw_u8:
    uxtb x11, w7
    uxtb x13, w1
    b .Llse_rmw_unsigned_cmp
.Llse_rmw_u16:
    uxth x11, w7
    uxth x13, w1
    b .Llse_rmw_unsigned_cmp
.Llse_rmw_u32:
    uxtw x11, w7
    uxtw x13, w1
.Llse_rmw_unsigned_cmp:
    cmp w3, #6
    b.eq .Llse_rmw_unsigned_max
    cmp x11, x13
    csel x8, x7, x13, lo
    b .Llse_rmw_store
.Llse_rmw_unsigned_max:
    cmp x11, x13
    csel x8, x7, x13, hi
.Llse_rmw_store:
    cmp w2, #0
    b.eq .Llse_rmw_store8
    cmp w2, #1
    b.eq .Llse_rmw_store16
    cmp w2, #2
    b.eq .Llse_rmw_store32
    cbz w5, .Llse_rmw_stx64
    stlxr w9, x8, [x0]
    b .Llse_rmw_stored
.Llse_rmw_stx64:
    stxr w9, x8, [x0]
    b .Llse_rmw_stored
.Llse_rmw_store8:
    cbz w5, .Llse_rmw_stx8
    stlxrb w9, w8, [x0]
    b .Llse_rmw_stored
.Llse_rmw_stx8:
    stxrb w9, w8, [x0]
    b .Llse_rmw_stored
.Llse_rmw_store16:
    cbz w5, .Llse_rmw_stx16
    stlxrh w9, w8, [x0]
    b .Llse_rmw_stored
.Llse_rmw_stx16:
    stxrh w9, w8, [x0]
    b .Llse_rmw_stored
.Llse_rmw_store32:
    cbz w5, .Llse_rmw_stx32
    stlxr w9, w8, [x0]
    b .Llse_rmw_stored
.Llse_rmw_stx32:
    stxr w9, w8, [x0]
.Llse_rmw_stored:
    cbnz w9, .Llse_rmw_loop
    str x10, [x6]
    mov w0, #0
    ret
    .size idroid_guest_lse_rmw, .-idroid_guest_lse_rmw

// int idroid_guest_lse_cas(void *addr, uint64_t expected, uint64_t desired,
//                          unsigned size, unsigned acquire, unsigned release, uint64_t *old)
    .globl idroid_guest_lse_cas
    .type idroid_guest_lse_cas, %function
idroid_guest_lse_cas:
.Llse_cas_loop:
    cmp w3, #0
    b.eq .Llse_cas_load8
    cmp w3, #1
    b.eq .Llse_cas_load16
    cmp w3, #2
    b.eq .Llse_cas_load32
    cbz w4, .Llse_cas_ldx64
    ldaxr x7, [x0]
    b .Llse_cas_loaded
.Llse_cas_ldx64:
    ldxr x7, [x0]
    b .Llse_cas_loaded
.Llse_cas_load8:
    cbz w4, .Llse_cas_ldx8
    ldaxrb w7, [x0]
    b .Llse_cas_loaded
.Llse_cas_ldx8:
    ldxrb w7, [x0]
    b .Llse_cas_loaded
.Llse_cas_load16:
    cbz w4, .Llse_cas_ldx16
    ldaxrh w7, [x0]
    b .Llse_cas_loaded
.Llse_cas_ldx16:
    ldxrh w7, [x0]
    b .Llse_cas_loaded
.Llse_cas_load32:
    cbz w4, .Llse_cas_ldx32
    ldaxr w7, [x0]
    b .Llse_cas_loaded
.Llse_cas_ldx32:
    ldxr w7, [x0]
.Llse_cas_loaded:
    mov x10, x7
    cmp w3, #0
    b.eq .Llse_cas_expect8
    cmp w3, #1
    b.eq .Llse_cas_expect16
    cmp w3, #2
    b.eq .Llse_cas_expect32
    mov x11, x1
    b .Llse_cas_compare
.Llse_cas_expect8:
    uxtb x11, w1
    b .Llse_cas_compare
.Llse_cas_expect16:
    uxth x11, w1
    b .Llse_cas_compare
.Llse_cas_expect32:
    uxtw x11, w1
.Llse_cas_compare:
    cmp x7, x11
    b.ne .Llse_cas_mismatch
    cmp w3, #0
    b.eq .Llse_cas_store8
    cmp w3, #1
    b.eq .Llse_cas_store16
    cmp w3, #2
    b.eq .Llse_cas_store32
    cbz w5, .Llse_cas_stx64
    stlxr w9, x2, [x0]
    b .Llse_cas_stored
.Llse_cas_stx64:
    stxr w9, x2, [x0]
    b .Llse_cas_stored
.Llse_cas_store8:
    cbz w5, .Llse_cas_stx8
    stlxrb w9, w2, [x0]
    b .Llse_cas_stored
.Llse_cas_stx8:
    stxrb w9, w2, [x0]
    b .Llse_cas_stored
.Llse_cas_store16:
    cbz w5, .Llse_cas_stx16
    stlxrh w9, w2, [x0]
    b .Llse_cas_stored
.Llse_cas_stx16:
    stxrh w9, w2, [x0]
    b .Llse_cas_stored
.Llse_cas_store32:
    cbz w5, .Llse_cas_stx32
    stlxr w9, w2, [x0]
    b .Llse_cas_stored
.Llse_cas_stx32:
    stxr w9, w2, [x0]
.Llse_cas_stored:
    cbnz w9, .Llse_cas_loop
    b .Llse_cas_done
.Llse_cas_mismatch:
    clrex
.Llse_cas_done:
    str x10, [x6]
    mov w0, #0
    ret
    .size idroid_guest_lse_cas, .-idroid_guest_lse_cas

// CASP pair state: expected[2], desired[2], old[2], all uint64_t.
// For the 32-bit pair form, the two W registers are one aligned 64-bit value.
    .globl idroid_guest_lse_casp
    .type idroid_guest_lse_casp, %function
idroid_guest_lse_casp:
    ldp x9, x10, [x1]
    ldp x11, x12, [x1, #16]
    cbnz w2, .Llse_casp_loop128
    uxtw x9, w9
    uxtw x10, w10
    orr x9, x9, x10, lsl #32
    uxtw x11, w11
    uxtw x12, w12
    orr x11, x11, x12, lsl #32
.Llse_casp_loop64:
    cbz w3, .Llse_casp_ldx64
    ldaxr x5, [x0]
    b .Llse_casp_loaded64
.Llse_casp_ldx64:
    ldxr x5, [x0]
.Llse_casp_loaded64:
    cmp x5, x9
    b.ne .Llse_casp_mismatch64
    cbz w4, .Llse_casp_stx64
    stlxr w7, x11, [x0]
    b .Llse_casp_stored64
.Llse_casp_stx64:
    stxr w7, x11, [x0]
.Llse_casp_stored64:
    cbnz w7, .Llse_casp_loop64
    b .Llse_casp_done64
.Llse_casp_mismatch64:
    clrex
.Llse_casp_done64:
    str w5, [x1, #32]
    lsr x6, x5, #32
    str w6, [x1, #40]
    mov w0, #0
    ret
.Llse_casp_loop128:
    cbz w3, .Llse_casp_ldxp
    ldaxp x5, x6, [x0]
    b .Llse_casp_loaded128
.Llse_casp_ldxp:
    ldxp x5, x6, [x0]
.Llse_casp_loaded128:
    eor x7, x5, x9
    eor x8, x6, x10
    orr x7, x7, x8
    cbnz x7, .Llse_casp_mismatch128
    cbz w4, .Llse_casp_stxp
    stlxp w7, x11, x12, [x0]
    b .Llse_casp_stored128
.Llse_casp_stxp:
    stxp w7, x11, x12, [x0]
.Llse_casp_stored128:
    cbnz w7, .Llse_casp_loop128
    b .Llse_casp_done128
.Llse_casp_mismatch128:
    clrex
.Llse_casp_done128:
    stp x5, x6, [x1, #32]
    mov w0, #0
    ret
    .size idroid_guest_lse_casp, .-idroid_guest_lse_casp

idroid_guest_word_fault_hi:
idroid_guest_word_recover:
    clrex
    mov w0, #-1
    ret

    .section .note.GNU-stack,"",%progbits
