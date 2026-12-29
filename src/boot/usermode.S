/* Tiny position-independent ring-3 payloads embedded in kernel .rodata.
 *
 * The kernel copies these byte ranges into user RX frames at UserCodeVa.
 * Fixed user addresses match src/usermode.nim:
 *   UserCodeVa = 0x0000008000000000
 *   UserDataVa = 0x0000008000001000
 * Syscall ABI: rax = number, rdi/rsi = arguments, int $0x80.
 * SYS_WRITE = 1, SYS_EXIT = 2, SYS_YIELD = 3.
 */

.section .rodata.userprog,"a",@progbits
.p2align 4

/* Write 16 bytes from UserDataVa, yield once, then exit. */
.global katana_user_probe_start
katana_user_probe_start:
    movl $1, %eax
    movabsq $0x0000008000001000, %rdi
    movl $16, %esi
    int $0x80
    movl $3, %eax
    int $0x80
    movl $2, %eax
    xorl %edi, %edi
    int $0x80
.Lprobe_stop:
    jmp .Lprobe_stop
.global katana_user_probe_end
katana_user_probe_end:

.p2align 4
/* rdi = target TSC ticks. Write 8-byte start tag, spin, write 8-byte done tag. */
.global katana_user_spin_start
katana_user_spin_start:
    movq %rdi, %r12
    movl $1, %eax
    movabsq $0x0000008000001000, %rdi
    movl $8, %esi
    int $0x80
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    movq %rax, %r13
.Lspin_loop:
    pause
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    subq %r13, %rax
    cmpq %r12, %rax
    jb .Lspin_loop
    movl $1, %eax
    movabsq $0x0000008000001008, %rdi
    movl $8, %esi
    int $0x80
    movl $2, %eax
    xorl %edi, %edi
    int $0x80
.Lspin_stop:
    jmp .Lspin_stop
.global katana_user_spin_end
katana_user_spin_end:

.p2align 4
/* Read a kernel virtual address: expect ring-3 #PF. */
.global katana_user_fault_kernel_start
katana_user_fault_kernel_start:
    movabsq $0xffffffff80000000, %rax
    movq (%rax), %rax
.Lfk_stop:
    jmp .Lfk_stop
.global katana_user_fault_kernel_end
katana_user_fault_kernel_end:

.p2align 4
/* Write to the read-only user code page: expect ring-3 #PF. */
.global katana_user_fault_code_start
katana_user_fault_code_start:
    movabsq $0x0000008000000000, %rax
    movq $1, (%rax)
.Lfc_stop:
    jmp .Lfc_stop
.global katana_user_fault_code_end
katana_user_fault_code_end:

.p2align 4
/* Read an unmapped user address: expect ring-3 #PF. */
.global katana_user_fault_unmapped_start
katana_user_fault_unmapped_start:
    movabsq $0x0000008000100000, %rax
    movq (%rax), %rax
.Lfu_stop:
    jmp .Lfu_stop
.global katana_user_fault_unmapped_end
katana_user_fault_unmapped_end:

.p2align 4
/* CLI is privileged at CPL3: expect ring-3 #GP. */
.global katana_user_fault_priv_start
katana_user_fault_priv_start:
    cli
.Lfp_stop:
    jmp .Lfp_stop
.global katana_user_fault_priv_end
katana_user_fault_priv_end:

.p2align 4
/* Cross-page write must fail with -EFAULT, emit no partial serial output, and
 * leave the task alive to print a message from its code page and exit 0. */
.global katana_user_badwrite_start
katana_user_badwrite_start:
    movabsq $0x0000008000002ff8, %rax
    movabsq $0x0a4c414954524150, %rdx  /* "PARTIAL\n" little-endian */
    movq %rdx, (%rax)
    movq %rax, %rdi
    movl $16, %esi
    movl $1, %eax
    int $0x80
    movq $-14, %rcx
    cmpq %rcx, %rax
    jne .Lbw_bad
    movl $1, %eax
    leaq .Lbw_msg(%rip), %rdi
    movl $18, %esi
    int $0x80
    movl $2, %eax
    xorl %edi, %edi
    int $0x80
.Lbw_bad:
    movl $2, %eax
    movl $9, %edi
    int $0x80
.Lbw_stop:
    jmp .Lbw_stop
.Lbw_msg:
    .ascii "USER: badwrite ok\n"
.global katana_user_badwrite_end
katana_user_badwrite_end:

.p2align 4
/* Per-task FPU state payload. Data page layout (at UserDataVa):
 *   +0  expected 64-bit XMM0 pattern
 *   +8  expected x87 st0 double bits
 *   +16 TSC ticks to spin after one yield
 *   +24 MXCSR value to keep for this task
 * The payload verifies the fresh-task default image, installs its distinct
 * XMM/x87/MXCSR state, yields once, then spins across timer preemption while
 * checking all three values every iteration. Exit 0 on success, 91 on fail. */
.global katana_user_fp_state_start
katana_user_fp_state_start:
    subq $16, %rsp
    movq %xmm0, %rax
    testq %rax, %rax
    jne .Lfps_fail
    fnstsw %ax
    testw %ax, %ax
    jne .Lfps_fail
    stmxcsr 8(%rsp)
    cmpl $0x1F80, 8(%rsp)
    jne .Lfps_fail
    movabsq $0x0000008000001000, %rbx
    movq 0(%rbx), %r12
    movq 8(%rbx), %r13
    movq 16(%rbx), %r14
    movl 24(%rbx), %r15d
    movq %r12, %xmm0
    movl %r15d, 12(%rsp)
    ldmxcsr 12(%rsp)
    fldl 8(%rbx)
    movl $3, %eax
    int $0x80
    movq %xmm0, %rax
    cmpq %r12, %rax
    jne .Lfps_fail
    stmxcsr 8(%rsp)
    cmpl %r15d, 8(%rsp)
    jne .Lfps_fail
    fstl 0(%rsp)
    movq 0(%rsp), %rax
    cmpq %r13, %rax
    jne .Lfps_fail
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    movq %rax, %r8
.Lfps_loop:
    movq %xmm0, %rax
    cmpq %r12, %rax
    jne .Lfps_fail
    stmxcsr 8(%rsp)
    cmpl %r15d, 8(%rsp)
    jne .Lfps_fail
    fstl 0(%rsp)
    movq 0(%rsp), %rax
    cmpq %r13, %rax
    jne .Lfps_fail
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    subq %r8, %rax
    cmpq %r14, %rax
    jb .Lfps_loop
    addq $16, %rsp
    xorl %edi, %edi
    movl $2, %eax
    int $0x80
.Lfps_fail:
    movl $91, %edi
    movl $2, %eax
    int $0x80
.Lfps_stop:
    jmp .Lfps_stop
.global katana_user_fp_state_end
katana_user_fp_state_end:

.p2align 4
/* Fork FPU inheritance payload. Data page layout:
 *   +0  parent XMM0 pattern, +8 child mutated XMM0 pattern,
 *   +16 parent x87 double bits. The child checks inherited state, mutates XMM
 *   and x87, and exits 0; the parent waits, checks its own state survived
 *   unchanged, and exits 0. Fail exit 92. */
.global katana_user_fp_fork_start
katana_user_fp_fork_start:
    subq $32, %rsp
    movabsq $0x0000008000001000, %rbx
    movq 0(%rbx), %r12
    movq 8(%rbx), %r13
    movq 16(%rbx), %r14
    movq %r12, %xmm0
    fldl 16(%rbx)
    xorl %edi, %edi
    xorl %esi, %esi
    xorl %edx, %edx
    movl $18, %eax
    int $0x80
    testq %rax, %rax
    js .Lfpf_fail
    jz .Lfpf_child
    movq %rax, %r15
    movq %r15, %rdi
    leaq 0(%rsp), %rsi
    xorl %edx, %edx
    movl $4, %eax
    int $0x80
    cmpq %r15, %rax
    jne .Lfpf_fail
    cmpq $0, 0(%rsp)
    jne .Lfpf_fail
    movq %xmm0, %rax
    cmpq %r12, %rax
    jne .Lfpf_fail
    fstl 8(%rsp)
    movq 8(%rsp), %rax
    cmpq %r14, %rax
    jne .Lfpf_fail
    addq $32, %rsp
    xorl %edi, %edi
    movl $2, %eax
    int $0x80
.Lfpf_child:
    movq %xmm0, %rax
    cmpq %r12, %rax
    jne .Lfpf_fail
    fstl 8(%rsp)
    movq 8(%rsp), %rax
    cmpq %r14, %rax
    jne .Lfpf_fail
    movq %r13, %xmm0
    fstp %st(0)
    fld1
    movq %xmm0, %rax
    cmpq %r13, %rax
    jne .Lfpf_fail
    fstl 8(%rsp)
    movabsq $0x3FF0000000000000, %rcx
    cmpq %rcx, 8(%rsp)
    jne .Lfpf_fail
    addq $32, %rsp
    xorl %edi, %edi
    movl $2, %eax
    int $0x80
.Lfpf_fail:
    movl $92, %edi
    movl $2, %eax
    int $0x80
.Lfpf_stop:
    jmp .Lfpf_stop
.global katana_user_fp_fork_end
katana_user_fp_fork_end:

.p2align 4
/* Exec FPU reset payload: poison XMM0/MXCSR/x87 then SYS_EXEC /bin/child,
 * whose fixture verifies the default FP image before exiting 42. */
.global katana_user_fp_exec_start
katana_user_fp_exec_start:
    movabsq $0x1122334455667788, %rax
    movq %rax, %xmm0
    movl $0x3F80, %eax
    subq $32, %rsp
    movl %eax, 24(%rsp)
    ldmxcsr 24(%rsp)
    fld1
    leaq .Lfpe_arg0(%rip), %rax
    movq %rax, 0(%rsp)
    leaq .Lfpe_arg1(%rip), %rax
    movq %rax, 8(%rsp)
    movq $0, 16(%rsp)
    leaq .Lfpe_path(%rip), %rdi
    movq %rsp, %rsi
    movl $2, %edx
    movl $17, %eax
    int $0x80
    movl $93, %edi
    movl $2, %eax
    int $0x80
.Lfpe_stop:
    jmp .Lfpe_stop
.Lfpe_path:
    .asciz "/bin/child"
.Lfpe_arg0:
    .asciz "child"
.Lfpe_arg1:
    .asciz "fpu"
.global katana_user_fp_exec_end
katana_user_fp_exec_end:
