/* Fast ring-3 -> kernel SYSCALL entry and its MSR/CPUID helpers.
 *
 * SYSCALL does not switch stacks or push a return frame: the CPU saves RIP in
 * RCX and RFLAGS in R11, loads CS/SS from STAR, masks RFLAGS with FMASK, and
 * jumps to LSTAR with the user RSP still live. This stub publishes the user
 * RSP in a single-CPU scratch slot, switches to the current task's kernel
 * stack top (kept in sync with TSS.rsp0 on every switch), and builds the same
 * 176-byte normalized ExceptionFrame used by the ISR path so the syscall
 * dispatcher, fork/COW, exec rewrite, signal stop, and scheduler blocking all
 * work unchanged. The frame's errorCode carries FastSyscallMarker; the shared
 * trap-return router in isr.S sees that tag and returns via sysretq instead of
 * iretq.
 *
 * All code follows the System V x86-64 ABI.
 */

.section .text

/* uint32_t katana_cpuid_ext_max(void): CPUID 0x80000000 EAX. */
.global katana_cpuid_ext_max
.type katana_cpuid_ext_max, @function
katana_cpuid_ext_max:
    pushq %rbx
    movl $0x80000000, %eax
    xorl %ecx, %ecx
    cpuid
    movl %eax, %eax
    popq %rbx
    ret
.size katana_cpuid_ext_max, .-katana_cpuid_ext_max

/* uint32_t katana_cpuid_ext_edx(void): CPUID 0x80000001 EDX. */
.global katana_cpuid_ext_edx
.type katana_cpuid_ext_edx, @function
katana_cpuid_ext_edx:
    pushq %rbx
    movl $0x80000001, %eax
    xorl %ecx, %ecx
    cpuid
    movl %edx, %eax
    popq %rbx
    ret
.size katana_cpuid_ext_edx, .-katana_cpuid_ext_edx

/* void katana_syscall_set_stack(uint64_t top) */
.global katana_syscall_set_stack
.type katana_syscall_set_stack, @function
katana_syscall_set_stack:
    movq %rdi, katana_syscall_stack_top(%rip)
    ret
.size katana_syscall_set_stack, .-katana_syscall_set_stack

/* uint64_t katana_read_sysret_count(void) */
.global katana_read_sysret_count
.type katana_read_sysret_count, @function
katana_read_sysret_count:
    movq katana_sysret_count(%rip), %rax
    ret
.size katana_read_sysret_count, .-katana_read_sysret_count

/* SYSCALL entry point (LSTAR). Stack layout after construction matches
 * ExceptionFrame at rsp:
 *   0..112   r15,r14,r13,r12,r11,r10,r9,r8,rbp,rdi,rsi,rdx,rcx,rbx,rax
 *   120      vector (SyscallVector 0x80)
 *   128      errorCode (FastSyscallMarker)
 *   136      rip (saved RCX)
 *   144      cs (0x33)
 *   152      rflags (saved R11)
 *   160      user rsp (saved before stack switch)
 *   168      ss (0x2b)
 */
.global katana_syscall_entry
.type katana_syscall_entry, @function
katana_syscall_entry:
    movq %rsp, katana_syscall_user_rsp(%rip)
    movq katana_syscall_stack_top(%rip), %rsp
    subq $176, %rsp

    movq %r15, 0(%rsp)
    movq %r14, 8(%rsp)
    movq %r13, 16(%rsp)
    movq %r12, 24(%rsp)
    movq %r11, 32(%rsp)
    movq %r10, 40(%rsp)
    movq %r9, 48(%rsp)
    movq %r8, 56(%rsp)
    movq %rbp, 64(%rsp)
    movq %rdi, 72(%rsp)
    movq %rsi, 80(%rsp)
    movq %rdx, 88(%rsp)
    movq %rcx, 96(%rsp)
    movq %rbx, 104(%rsp)
    movq %rax, 112(%rsp)

    movq $0x80, 120(%rsp)
    movabsq $0x4B4154414E414653, %rax
    movq %rax, 128(%rsp)
    movq 96(%rsp), %rax
    movq %rax, 136(%rsp)
    movq $0x33, 144(%rsp)
    movq 32(%rsp), %rax
    movq %rax, 152(%rsp)
    movq katana_syscall_user_rsp(%rip), %rax
    movq %rax, 160(%rsp)
    movq $0x2b, 168(%rsp)

    movq %rsp, %rdi
    call katanaExceptionDispatch
    movq %rax, %rsp
    jmp katana_trap_return
.size katana_syscall_entry, .-katana_syscall_entry

.section .bss
.balign 8
katana_syscall_user_rsp:
    .quad 0
katana_syscall_stack_top:
    .quad 0
.global katana_sysret_count
katana_sysret_count:
    .quad 0
