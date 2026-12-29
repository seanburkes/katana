/* Tiny position-independent ring-3 payloads exercising the SYSCALL/SYSRET
 * fast path. They are copied into UserCodeVa by the kernel. Syscall ABI:
 * rax = number, rdi/rsi/rdx = arguments, syscall instruction; return in rax
 * with rcx/r11 clobbered. All other GPRs must be preserved.
 *
 * User addresses match src/usermode.nim:
 *   UserDataVa = 0x0000008000001000
 * Syscall numbers match src/usermode.nim: SYS_WRITE=1, SYS_EXIT=2,
 * SYS_YIELD=3, SYS_WAIT=4, SYS_EXEC=17, SYS_FORK=18.
 */

.section .rodata.userprog,"a",@progbits
.p2align 4

/* Direct fast-path probe: unknown syscall error, write, yield, GPR/RFLAGS
 * preservation, and exit 0 through syscall. Fail exit 94. */
.global katana_fast_probe_start
katana_fast_probe_start:
    subq $16, %rsp
    movabsq $0x1111111111111111, %rbx
    movabsq $0x2222222222222222, %rbp
    movabsq $0x3333333333333333, %r8
    movabsq $0x4444444444444444, %r9
    movabsq $0x5555555555555555, %r10
    movabsq $0x6666666666666666, %r12
    movabsq $0x7777777777777777, %r13
    movabsq $0x8888888888888888, %r14
    movabsq $0x9999999999999999, %r15

    /* Unknown syscall returns SysErr (-1) and preserves rdi/rsi/rdx. */
    movabsq $0xDEADBEEF, %rdi
    movabsq $0x123456789, %rsi
    movabsq $0xCAFEBABE, %rdx
    movl $0x7FFFFFFF, %eax
    syscall
    cmpq $-1, %rax
    jne .Lfp_fail
    movabsq $0xDEADBEEF, %rcx
    cmpq %rcx, %rdi
    jne .Lfp_fail
    movabsq $0x123456789, %rcx
    cmpq %rcx, %rsi
    jne .Lfp_fail
    movabsq $0xCAFEBABE, %rcx
    cmpq %rcx, %rdx
    jne .Lfp_fail

    /* Write with CF set: SYSRET must restore the saved RFLAGS (CF=1) and
     * preserve the argument registers across the kernel dispatch. */
    movl $1, %eax
    leaq .Lfp_msg(%rip), %rdi
    movl $(.Lfp_msg_end - .Lfp_msg), %esi
    xorl %edx, %edx
    stc
    syscall
    jnc .Lfp_fail
    cmpq $(.Lfp_msg_end - .Lfp_msg), %rax
    jne .Lfp_fail
    leaq .Lfp_msg(%rip), %rcx
    cmpq %rcx, %rdi
    jne .Lfp_fail
    cmpq $(.Lfp_msg_end - .Lfp_msg), %rsi
    jne .Lfp_fail
    testq %rdx, %rdx
    jne .Lfp_fail

    /* GPR sentinels survived the write syscall. */
    movabsq $0x1111111111111111, %rcx
    cmpq %rcx, %rbx
    jne .Lfp_fail
    movabsq $0x2222222222222222, %rcx
    cmpq %rcx, %rbp
    jne .Lfp_fail
    movabsq $0x3333333333333333, %rcx
    cmpq %rcx, %r8
    jne .Lfp_fail
    movabsq $0x4444444444444444, %rcx
    cmpq %rcx, %r9
    jne .Lfp_fail
    movabsq $0x5555555555555555, %rcx
    cmpq %rcx, %r10
    jne .Lfp_fail
    movabsq $0x6666666666666666, %rcx
    cmpq %rcx, %r12
    jne .Lfp_fail
    movabsq $0x7777777777777777, %rcx
    cmpq %rcx, %r13
    jne .Lfp_fail
    movabsq $0x8888888888888888, %rcx
    cmpq %rcx, %r14
    jne .Lfp_fail
    movabsq $0x9999999999999999, %rcx
    cmpq %rcx, %r15
    jne .Lfp_fail

    /* IF must be restored after SYSRET. */
    pushfq
    popq %rax
    testq $0x200, %rax
    jz .Lfp_fail

    /* Yield through syscall with CF set again. */
    stc
    movl $3, %eax
    syscall
    jnc .Lfp_fail
    testq %rax, %rax
    jne .Lfp_fail
    movabsq $0x6666666666666666, %rcx
    cmpq %rcx, %r12
    jne .Lfp_fail
    movabsq $0x9999999999999999, %rcx
    cmpq %rcx, %r15
    jne .Lfp_fail

    /* Exit 0 through syscall (no SYSRET return expected). */
    movl $2, %eax
    xorl %edi, %edi
    syscall
.Lfp_fail:
    movl $2, %eax
    movl $94, %edi
    syscall
.Lfp_stop:
    jmp .Lfp_stop
.Lfp_msg:
    .ascii "FAST: fast write ok\n"
.Lfp_msg_end:
.global katana_fast_probe_end
katana_fast_probe_end:

.p2align 4
/* Fork + blocking wait through syscall. The parent waits and must retry the
 * blocked SYS_WAIT after the child yields twice and exits; the parent then
 * writes a marker and exits 0. Fail exit 95. */
.global katana_fast_fork_start
katana_fast_fork_start:
    subq $32, %rsp
    movl $18, %eax
    syscall
    testq %rax, %rax
    js .Lff_fail
    jz .Lff_child
    movq %rax, %r12
    movq %r12, %rdi
    leaq 0(%rsp), %rsi
    xorl %edx, %edx
    movl $4, %eax
    syscall
    cmpq %r12, %rax
    jne .Lff_fail
    cmpq $0, 0(%rsp)
    jne .Lff_fail
    movl $1, %eax
    leaq .Lff_msg(%rip), %rdi
    movl $(.Lff_msg_end - .Lff_msg), %esi
    xorl %edx, %edx
    syscall
    cmpq $(.Lff_msg_end - .Lff_msg), %rax
    jne .Lff_fail
    movl $2, %eax
    xorl %edi, %edi
    syscall
.Lff_child:
    movl $3, %eax
    syscall
    movl $3, %eax
    syscall
    movl $2, %eax
    xorl %edi, %edi
    syscall
.Lff_fail:
    movl $2, %eax
    movl $95, %edi
    syscall
.Lff_stop:
    jmp .Lff_stop
.Lff_msg:
    .ascii "FAST: fork write ok\n"
.Lff_msg_end:
.global katana_fast_fork_end
katana_fast_fork_end:

.p2align 4
/* Exec through syscall into /bin/child, which must start with the rewritten
 * frame and exit 42 after checking its argv and default FPU image. */
.global katana_fast_exec_start
katana_fast_exec_start:
    subq $32, %rsp
    leaq .Lfe_arg0(%rip), %rax
    movq %rax, 0(%rsp)
    leaq .Lfe_arg1(%rip), %rax
    movq %rax, 8(%rsp)
    movq $0, 16(%rsp)
    leaq .Lfe_path(%rip), %rdi
    movq %rsp, %rsi
    movl $2, %edx
    movl $17, %eax
    syscall
    movl $2, %eax
    movl $93, %edi
    syscall
.Lfe_stop:
    jmp .Lfe_stop
.Lfe_path:
    .asciz "/bin/child"
.Lfe_arg0:
    .asciz "child"
.Lfe_arg1:
    .asciz "fast"
.global katana_fast_exec_end
katana_fast_exec_end:

.p2align 4
/* Fast-path spinner for timer preemption: arg = TSC ticks, data page holds
 * two 8-byte tags (start at +0, done at +8). Writes both through syscall. */
.global katana_fast_spin_start
katana_fast_spin_start:
    movq %rdi, %r12
    movl $1, %eax
    movabsq $0x0000008000001000, %rdi
    movl $8, %esi
    xorl %edx, %edx
    syscall
    cmpq $8, %rax
    jne .Lfs_fail
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    movq %rax, %r8
.Lfs_loop:
    pause
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    subq %r8, %rax
    cmpq %r12, %rax
    jb .Lfs_loop
    movl $1, %eax
    movabsq $0x0000008000001008, %rdi
    movl $8, %esi
    xorl %edx, %edx
    syscall
    cmpq $8, %rax
    jne .Lfs_fail
    movl $2, %eax
    xorl %edi, %edi
    syscall
.Lfs_fail:
    movl $2, %eax
    movl $96, %edi
    syscall
.Lfs_stop:
    jmp .Lfs_stop
.global katana_fast_spin_end
katana_fast_spin_end:
