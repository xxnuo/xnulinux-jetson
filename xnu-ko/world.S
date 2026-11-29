// SPDX-License-Identifier: APSL-2.0
/* World switch, see world.h. No PAC instructions here: keys change under our feet.
 * x18 is Linux's shadow call stack pointer (CONFIG_SHADOW_CALL_STACK), which belongs to the Linux task that entered the
 * world on this CPU. XNU does not use it or save it per thread, so it stays this CPU's while XNU runs (Linux code XNU
 * calls pushes and pops on it, balanced); the way out puts back the value the task entered with.
 * TPIDR_EL1 stays Linux's: the LINUX64 XNU keeps its kernel thread pointer in TPIDR_EL0 (swapping user TPIDR_EL0 on
 * EL0 entry/exit and persisting it in thread->machine.linux64_user_tpidr), so a fault taken in XNU code reaches Linux
 * with a sane per-cpu base and becomes a normal oops. Each CPU has its own save area. */
/*
 * This CPU's save area: xnu_worlds[slot], slot = Aff0[3:0] | (Aff1[3:0] << 4) | (Aff2[3:0] << 8) (LINUX64_CPU_SLOT).
 * Clobbers x10.
 */
#define W(reg) mrs x10, mpidr_el1; and reg, x10, #0xf; lsr x10, x10, #8; bfi reg, x10, #4, #4; \
	lsr x10, x10, #8; bfi reg, x10, #8, #4; \
	adrp x10, xnu_worlds; add x10, x10, :lo12:xnu_worlds; ldr reg, [x10, reg, lsl #3]

/*
 * The user half (TTBR0, TCR.T0SZ) belongs to whichever world runs: XNU switches TTBR0 to its user pmaps (with its own
 * ASIDs and T0SZ), Linux to the current task's mm. Each switch saves one and loads the other, then drops the local TLB
 * (the two worlds' ASIDs are unrelated). x9 = &xnu_W; clobbers x10.
 */
.macro TO_XNU_MM
	mrs	x10, ttbr0_el1
	str	x10, [x9, #416]
	mrs	x10, tcr_el1
	str	x10, [x9, #424]
	ldr	x10, [x9, #440]
	msr	tcr_el1, x10
	ldr	x10, [x9, #432]
	msr	ttbr0_el1, x10
	adrp	x10, xnu_vbar_mode
	ldr	w10, [x10, :lo12:xnu_vbar_mode]
	cbz	w10, .Lto_xnu_vbar_done_\@
	mrs	x10, vbar_el1
	str	x10, [x9, #472]
	adrp	x10, xnu_el1_vectors
	add	x10, x10, :lo12:xnu_el1_vectors
	msr	vbar_el1, x10
.Lto_xnu_vbar_done_\@:
	isb
	tlbi	vmalle1
	dsb	nsh
	isb
.endm
.macro TO_LINUX_MM
	mrs	x10, ttbr0_el1
	str	x10, [x9, #432]
	mrs	x10, tcr_el1
	str	x10, [x9, #440]
	ldr	x10, [x9, #424]
	msr	tcr_el1, x10
	ldr	x10, [x9, #416]
	msr	ttbr0_el1, x10
	adrp	x10, xnu_vbar_mode
	ldr	w10, [x10, :lo12:xnu_vbar_mode]
	cbz	w10, .Lto_linux_vbar_done_\@
	ldr	x10, [x9, #472]
	msr	vbar_el1, x10
.Lto_linux_vbar_done_\@:
	isb
	tlbi	vmalle1
	dsb	nsh
	isb
.endm

	.text
	.globl	xnu_world_call
	.type	xnu_world_call, %function
xnu_world_call:
	hint	#34			/* bti c */
	W(x9)
	str	x18, [x9, #464]
	stp	x19, x20, [x9, #0]
	stp	x21, x22, [x9, #16]
	stp	x23, x24, [x9, #32]
	stp	x25, x26, [x9, #48]
	stp	x27, x28, [x9, #64]
	stp	x29, x30, [x9, #80]
	mov	x10, sp
	str	x10, [x9, #96]
	mov	x19, x0
	mov	x20, x1
	add	x0, x9, #328		/* load XNU keys */
	add	x1, x9, #240		/* save Linux keys */
	bl	fki_enter		/* no preemption, no IRQs */
	W(x9)
	str	x0, [x9, #104]
	msr	daifset, #0xf		/* XNU's kernel runs with debug exceptions masked (PSTATE.D) */
	mrs	x10, tpidr_el0		/* XNU writes the user TLS registers of the thread it believes current */
	str	x10, [x9, #216]
	mrs	x10, tpidrro_el0
	str	x10, [x9, #224]
	TO_XNU_MM
	/* XNU runs on the Linux task stack: Linux's entry code treats any other stack as overflow. */
	mov	x0, x20
	blr	x19
	/* fn returned: XNU keys and thread pointer are live */
	W(x9)
	mov	x19, #0
	b	2f
/*
 * From the upcall: Linux keys, TPIDR and user half are live. The upcall's TO_LINUX_MM already switched, and Linux may
 * have scheduled during the host call since, so the TTBR0 saved at the last TO_XNU_MM is stale: loading it again would
 * leave this CPU on an mm Linux has moved off (the next task with the same mm faults on its user addresses for ever).
 */
xnu_world_abort:
	W(x9)
	mov	x19, #1
	b	3f
xnu_world_abort_mm:			/* from a fault in XNU: XNU's user half is live */
	W(x9)
	mov	x19, #1
2:	TO_LINUX_MM
3:	ldr	x18, [x9, #464]
	ldr	x10, [x9, #216]
	msr	tpidr_el0, x10
	ldr	x10, [x9, #224]
	msr	tpidrro_el0, x10
	ldr	x10, [x9, #96]
	mov	sp, x10
	ldr	x0, [x9, #104]
	add	x1, x9, #240
	bl	fki_leave		/* Linux keys, IRQs, preemption back */
	mov	x0, x19
	W(x9)
	ldp	x19, x20, [x9, #0]
	ldp	x21, x22, [x9, #16]
	ldp	x23, x24, [x9, #32]
	ldp	x25, x26, [x9, #48]
	ldp	x27, x28, [x9, #64]
	ldp	x29, x30, [x9, #80]
	ret
	.size	xnu_world_call, . - xnu_world_call

	.globl	xnu_world_fault_abort
	.type	xnu_world_fault_abort, %function
xnu_world_fault_abort:			/* exception return here: XNU keys live, XNU stack */
	hint	#38			/* bti jc */
	W(x9)
	add	x0, x9, #240		/* load Linux keys */
	add	x1, x9, #328		/* save XNU keys */
	bl	fki_pac_swap
	b	xnu_world_abort_mm
	.size	xnu_world_fault_abort, . - xnu_world_fault_abort

	.globl	xnu_world_upcall
	.type	xnu_world_upcall, %function
xnu_world_upcall:			/* x0 = stage, called by XNU with blr */
	hint	#34			/* bti c: module text may be guarded */
	W(x9)
	stp	x19, x20, [x9, #112]
	stp	x21, x22, [x9, #128]
	stp	x23, x24, [x9, #144]
	stp	x25, x26, [x9, #160]
	stp	x27, x28, [x9, #176]
	stp	x29, x30, [x9, #192]
	mov	x10, sp
	str	x10, [x9, #208]
	mov	x19, x0
	mov	x20, x1
	mov	x21, x2
	/*
	 * The current XNU thread's user TLS registers: Linux may schedule during the upcall (idle, file I/O), and its
	 * context switch rewrites TPIDR_EL0 and zeroes TPIDRRO_EL0 (where Darwin user code keeps its TSD pointer).
	 */
	mrs	x10, tpidr_el0
	str	x10, [x9, #448]
	mrs	x10, tpidrro_el0
	str	x10, [x9, #456]
	TO_LINUX_MM
	add	x0, x9, #240		/* load Linux keys */
	add	x1, x9, #328		/* save XNU keys */
	bl	fki_pac_swap
	mov	x0, x19
	mov	x1, x20
	mov	x2, x21
	bl	xnu_hook
	cbnz	x0, xnu_world_abort
	W(x9)
	ldr	x10, [x9, #448]
	msr	tpidr_el0, x10
	ldr	x10, [x9, #456]
	msr	tpidrro_el0, x10
	TO_XNU_MM
	add	x0, x9, #328		/* load XNU keys */
	add	x1, x9, #240		/* save Linux keys */
	bl	fki_pac_swap
	W(x9)
	ldr	x10, [x9, #208]
	mov	sp, x10
	ldp	x19, x20, [x9, #112]
	ldp	x21, x22, [x9, #128]
	ldp	x23, x24, [x9, #144]
	ldp	x25, x26, [x9, #160]
	ldp	x27, x28, [x9, #176]
	ldp	x29, x30, [x9, #192]
	ret
	.size	xnu_world_upcall, . - xnu_world_upcall

/*
 * Deferred XNU kernel fault (see xnu_fault in xnu_main.c): Linux's exception returns here with the faulting context's
 * registers, stack and PSTATE. Save them, let xnu_fault_deferred resolve the fault in XNU's context (it returns where
 * to go and may set x0 for a copyio recovery; frame[31] is the SPSR), then eret there with every register restored.
 *
 * Every register: the FP/SIMD ones too, as XNU's own exception entry keeps them (exception_asm.h, arm_neon_saved_state64).
 * The fault is taken in the middle of XNU kernel code, which holds values in them across loads and stores that can fault
 * (strlen and strnlen keep v2 across their loads; a structure the compiler copies or zeroes through q registers), and
 * what resolves it uses them: vm_fault's own code, the threads that run when it blocks, Linux when the fault yields.
 * The frame: x0-x30 and the SPSR in its first 256 bytes (xnu_fault_deferred's frame[]), then FPSR, FPCR and q0-q31.
 */
	.globl	xnu_fault_tramp
	.type	xnu_fault_tramp, %function
xnu_fault_tramp:
	hint	#38			/* bti jc */
	sub	sp, sp, #784
	stp	x0, x1, [sp, #0]
	stp	x2, x3, [sp, #16]
	stp	x4, x5, [sp, #32]
	stp	x6, x7, [sp, #48]
	stp	x8, x9, [sp, #64]
	stp	x10, x11, [sp, #80]
	stp	x12, x13, [sp, #96]
	stp	x14, x15, [sp, #112]
	stp	x16, x17, [sp, #128]
	stp	x18, x19, [sp, #144]
	stp	x20, x21, [sp, #160]
	stp	x22, x23, [sp, #176]
	stp	x24, x25, [sp, #192]
	stp	x26, x27, [sp, #208]
	stp	x28, x29, [sp, #224]
	str	x30, [sp, #240]
	stp	q0, q1, [sp, #272]
	stp	q2, q3, [sp, #304]
	stp	q4, q5, [sp, #336]
	stp	q6, q7, [sp, #368]
	stp	q8, q9, [sp, #400]
	stp	q10, q11, [sp, #432]
	stp	q12, q13, [sp, #464]
	stp	q14, q15, [sp, #496]
	stp	q16, q17, [sp, #528]
	stp	q18, q19, [sp, #560]
	stp	q20, q21, [sp, #592]
	stp	q22, q23, [sp, #624]
	stp	q24, q25, [sp, #656]
	stp	q26, q27, [sp, #688]
	stp	q28, q29, [sp, #720]
	stp	q30, q31, [sp, #752]
	mrs	x1, fpsr
	mrs	x2, fpcr
	stp	x1, x2, [sp, #256]
	/*
	 * PAN on, as a real exception entry would set it (copyio runs with PAN off; vm_fault may block, and XNU panics on
	 * a context switch with PAN off). The eret below restores the faulting context's PSTATE, PAN included.
	 */
	.inst	0xd500419f		/* msr pan, #1 */
	mov	x0, sp
	bl	xnu_fault_deferred
	msr	elr_el1, x0
	ldr	x1, [sp, #248]
	msr	spsr_el1, x1
	ldp	x1, x2, [sp, #256]
	msr	fpsr, x1
	msr	fpcr, x2
	ldp	q0, q1, [sp, #272]
	ldp	q2, q3, [sp, #304]
	ldp	q4, q5, [sp, #336]
	ldp	q6, q7, [sp, #368]
	ldp	q8, q9, [sp, #400]
	ldp	q10, q11, [sp, #432]
	ldp	q12, q13, [sp, #464]
	ldp	q14, q15, [sp, #496]
	ldp	q16, q17, [sp, #528]
	ldp	q18, q19, [sp, #560]
	ldp	q20, q21, [sp, #592]
	ldp	q22, q23, [sp, #624]
	ldp	q24, q25, [sp, #656]
	ldp	q26, q27, [sp, #688]
	ldp	q28, q29, [sp, #720]
	ldp	q30, q31, [sp, #752]
	ldp	x0, x1, [sp, #0]
	ldp	x2, x3, [sp, #16]
	ldp	x4, x5, [sp, #32]
	ldp	x6, x7, [sp, #48]
	ldp	x8, x9, [sp, #64]
	ldp	x10, x11, [sp, #80]
	ldp	x12, x13, [sp, #96]
	ldp	x14, x15, [sp, #112]
	ldp	x16, x17, [sp, #128]
	ldp	x18, x19, [sp, #144]
	ldp	x20, x21, [sp, #160]
	ldp	x22, x23, [sp, #176]
	ldp	x24, x25, [sp, #192]
	ldp	x26, x27, [sp, #208]
	ldp	x28, x29, [sp, #224]
	ldr	x30, [sp, #240]
	add	sp, sp, #784
	eret
	.size	xnu_fault_tramp, . - xnu_fault_tramp

/*
 * Pure EL0 host world switch (FKI_CAP_EL0): zero EL1 system instructions.
 * Slot comes from TPIDRRO_EL0 (set to the host CPU id per vCPU).
 * Linux keeps its per-CPU TLS pointer in TPIDR_EL0; XNU keeps its current thread pointer in TPIDR_EL0.
 * Always restore Linux's TPIDR_EL0 before calling into FKI or xnu_hook, and switch PAC keys while Linux's
 * TPIDR_EL0 is live.
 */
#define W_EL0(reg) mrs reg, tpidrro_el0; and reg, reg, #0xfff; \
	adrp x10, xnu_worlds; add x10, x10, :lo12:xnu_worlds; ldr reg, [x10, reg, lsl #3]

	.globl	xnu_world_call_el0
	.type	xnu_world_call_el0, %function
xnu_world_call_el0:
	hint	#34			/* bti c */
	W_EL0(x9)
	str	x18, [x9, #464]
	stp	x19, x20, [x9, #0]
	stp	x21, x22, [x9, #16]
	stp	x23, x24, [x9, #32]
	stp	x25, x26, [x9, #48]
	stp	x27, x28, [x9, #64]
	stp	x29, x30, [x9, #80]
	mov	x10, sp
	str	x10, [x9, #96]
	mov	x19, x0
	mov	x20, x1
	add	x0, x9, #328		/* load XNU keys */
	add	x1, x9, #240		/* save Linux keys */
	bl	fki_enter		/* no preemption, no IRQs */
	W_EL0(x9)
	str	x0, [x9, #104]
	mrs	x10, tpidr_el0
	str	x10, [x9, #216]		/* save Linux TPIDR_EL0 */
	ldr	x10, [x9, #448]
	msr	tpidr_el0, x10		/* load XNU TPIDR_EL0 */
	mov	x0, x20
	blr	x19
	W_EL0(x9)
	mov	x19, #0
	ldr	x10, [x9, #216]
	msr	tpidr_el0, x10		/* restore Linux TPIDR_EL0 before fki_leave */
	b	2f
xnu_world_abort_el0:			/* from xnu_world_upcall_el0: Linux TPIDR_EL0 and keys are already live */
	W_EL0(x9)
	mov	x19, #1
2:	ldr	x18, [x9, #464]
	ldr	x10, [x9, #96]
	mov	sp, x10
	ldr	x0, [x9, #104]
	add	x1, x9, #240
	bl	fki_leave		/* Linux keys, IRQs, preemption back */
	mov	x0, x19
	W_EL0(x9)
	ldp	x19, x20, [x9, #0]
	ldp	x21, x22, [x9, #16]
	ldp	x23, x24, [x9, #32]
	ldp	x25, x26, [x9, #48]
	ldp	x27, x28, [x9, #64]
	ldp	x29, x30, [x9, #80]
	ret
	.size	xnu_world_call_el0, . - xnu_world_call_el0

	.globl	xnu_world_upcall_el0
	.type	xnu_world_upcall_el0, %function
xnu_world_upcall_el0:
	hint	#34			/* bti c */
	W_EL0(x9)
	stp	x19, x20, [x9, #112]
	stp	x21, x22, [x9, #128]
	stp	x23, x24, [x9, #144]
	stp	x25, x26, [x9, #160]
	stp	x27, x28, [x9, #176]
	stp	x29, x30, [x9, #192]
	mov	x10, sp
	str	x10, [x9, #208]
	mov	x19, x0
	mov	x20, x1
	mov	x21, x2
	mrs	x10, tpidr_el0
	str	x10, [x9, #448]		/* save XNU TPIDR_EL0 */
	ldr	x10, [x9, #216]
	msr	tpidr_el0, x10		/* restore Linux TPIDR_EL0 first */
	add	x0, x9, #240		/* load Linux keys */
	add	x1, x9, #328		/* save XNU keys */
	bl	fki_pac_swap
	cbnz	x0, .Lpac_fail_el0
	mov	x0, x19
	mov	x1, x20
	mov	x2, x21
	bl	xnu_hook
	cbnz	x0, xnu_world_abort_el0
	W_EL0(x9)
	add	x0, x9, #328		/* load XNU keys (while Linux TPIDR_EL0 is live) */
	add	x1, x9, #240		/* save Linux keys */
	bl	fki_pac_swap
	cbnz	x0, .Lpac_fail_el0
	W_EL0(x9)
	mrs	x10, tpidr_el0
	str	x10, [x9, #216]
	ldr	x10, [x9, #448]
	msr	tpidr_el0, x10		/* restore XNU TPIDR_EL0 */
	ldr	x10, [x9, #208]
	mov	sp, x10
	ldp	x19, x20, [x9, #112]
	ldp	x21, x22, [x9, #128]
	ldp	x23, x24, [x9, #144]
	ldp	x25, x26, [x9, #160]
	ldp	x27, x28, [x9, #176]
	ldp	x29, x30, [x9, #192]
	ret
/*
 * The host could not switch PAC keys. XNU is not returned to: the run ends as from a hook that says so. After the first
 * swap XNU's keys are still loaded, and fki_leave loads Linux's once more (the host's own keys that cannot be put back
 * are fki's to give up on); after the second, Linux's are. Linux's TPIDR_EL0 is live in both.
 */
.Lpac_fail_el0:
	bl	xnu_world_pac_abort_el0
	b	xnu_world_abort_el0
	.size	xnu_world_upcall_el0, . - xnu_world_upcall_el0

/*
 * EL1 fault vector table for XNU when Linux lacks CONFIG_KPROBES: swapped into VBAR_EL1 across TO_XNU_MM/TO_LINUX_MM.
 * IRQs, FIQs, SError and Debug remain masked while in XNU; only EL1h synchronous exceptions are expected.
 */
	.align	11
	.globl	xnu_el1_vectors
xnu_el1_vectors:
	.rept	4			/* Current EL with SP0: switch to SP_EL1 before saving frame */
	msr	spsel, #1
	b	xnu_el1_unexpected
	.align	7
	.endr
	b	xnu_el1_sync		/* Current EL with SPx: synchronous */
	.align	7
	.rept	11			/* Current EL SPx irq/fiq/serror, Lower EL AArch64/AArch32 */
	b	xnu_el1_unexpected
	.align	7
	.endr

.macro SAVE_VBAR_FRAME
	sub	sp, sp, #800
	stp	x0, x1, [sp, #0]
	stp	x2, x3, [sp, #16]
	stp	x4, x5, [sp, #32]
	stp	x6, x7, [sp, #48]
	stp	x8, x9, [sp, #64]
	stp	x10, x11, [sp, #80]
	stp	x12, x13, [sp, #96]
	stp	x14, x15, [sp, #112]
	stp	x16, x17, [sp, #128]
	stp	x18, x19, [sp, #144]
	stp	x20, x21, [sp, #160]
	stp	x22, x23, [sp, #176]
	stp	x24, x25, [sp, #192]
	stp	x26, x27, [sp, #208]
	stp	x28, x29, [sp, #224]
	str	x30, [sp, #240]
	mrs	x0, spsr_el1
	str	x0, [sp, #248]
	mrs	x0, elr_el1
	str	x0, [sp, #256]
	/* Only save FP/SIMD when EL1 FP is enabled (CPACR_EL1.FPEN[20] == 1); avoids recursive FP trap! */
	mrs	x1, cpacr_el1
	str	x1, [sp, #264]
	tbz	x1, #20, .Lskip_vbar_fp_save_\@
	mrs	x1, fpsr
	mrs	x2, fpcr
	stp	x1, x2, [sp, #272]
	stp	q0, q1, [sp, #288]
	stp	q2, q3, [sp, #320]
	stp	q4, q5, [sp, #352]
	stp	q6, q7, [sp, #384]
	stp	q8, q9, [sp, #416]
	stp	q10, q11, [sp, #448]
	stp	q12, q13, [sp, #480]
	stp	q14, q15, [sp, #512]
	stp	q16, q17, [sp, #544]
	stp	q18, q19, [sp, #576]
	stp	q20, q21, [sp, #608]
	stp	q22, q23, [sp, #640]
	stp	q24, q25, [sp, #672]
	stp	q26, q27, [sp, #704]
	stp	q28, q29, [sp, #736]
	stp	q30, q31, [sp, #768]
.Lskip_vbar_fp_save_\@:
	/* PAN on, matching xnu_fault_tramp; eret restores the faulting context's PSTATE (PAN included). */
	.inst	0xd500419f		/* msr pan, #1 */
.endm

.macro RESTORE_VBAR_FRAME
	ldr	x0, [sp, #248]
	msr	spsr_el1, x0
	ldr	x1, [sp, #264]
	tbz	x1, #20, .Lskip_vbar_fp_rest_\@
	mrs	x2, cpacr_el1
	tbz	x2, #20, .Lskip_vbar_fp_rest_\@
	ldp	x1, x2, [sp, #272]
	msr	fpsr, x1
	msr	fpcr, x2
	ldp	q0, q1, [sp, #288]
	ldp	q2, q3, [sp, #320]
	ldp	q4, q5, [sp, #352]
	ldp	q6, q7, [sp, #384]
	ldp	q8, q9, [sp, #416]
	ldp	q10, q11, [sp, #448]
	ldp	q12, q13, [sp, #480]
	ldp	q14, q15, [sp, #512]
	ldp	q16, q17, [sp, #544]
	ldp	q18, q19, [sp, #576]
	ldp	q20, q21, [sp, #608]
	ldp	q22, q23, [sp, #640]
	ldp	q24, q25, [sp, #672]
	ldp	q26, q27, [sp, #704]
	ldp	q28, q29, [sp, #736]
	ldp	q30, q31, [sp, #768]
.Lskip_vbar_fp_rest_\@:
	ldp	x0, x1, [sp, #0]
	ldp	x2, x3, [sp, #16]
	ldp	x4, x5, [sp, #32]
	ldp	x6, x7, [sp, #48]
	ldp	x8, x9, [sp, #64]
	ldp	x10, x11, [sp, #80]
	ldp	x12, x13, [sp, #96]
	ldp	x14, x15, [sp, #112]
	ldp	x16, x17, [sp, #128]
	ldp	x18, x19, [sp, #144]
	ldp	x20, x21, [sp, #160]
	ldp	x22, x23, [sp, #176]
	ldp	x24, x25, [sp, #192]
	ldp	x26, x27, [sp, #208]
	ldp	x28, x29, [sp, #224]
	ldr	x30, [sp, #240]
	add	sp, sp, #800
	eret
.endm

	.type	xnu_el1_sync, %function
xnu_el1_sync:
	SAVE_VBAR_FRAME
	mov	x0, sp
	bl	xnu_vbar_sync_handler
	cbz	x0, .Lxnu_vbar_forward
.Lxnu_vbar_ret:
	msr	elr_el1, x0
	RESTORE_VBAR_FRAME
.Lxnu_vbar_forward:
	W(x9)
	ldr	x10, [x9, #472]
	msr	vbar_el1, x10
	isb
	ldr	x0, [sp, #256]
	msr	elr_el1, x0
	RESTORE_VBAR_FRAME
	.size	xnu_el1_sync, . - xnu_el1_sync

	.type	xnu_el1_unexpected, %function
xnu_el1_unexpected:
	SAVE_VBAR_FRAME
	mov	x0, sp
	bl	xnu_vbar_unexpected_handler
	b	.Lxnu_vbar_ret
	.size	xnu_el1_unexpected, . - xnu_el1_unexpected
