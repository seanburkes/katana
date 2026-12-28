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
/* fldz; with CR0.TS=1 expect #NM. Bytes stay in .rodata so kernel
 * disassembly checks never see an FP/SIMD operand in executable code. */
.global katana_user_fault_fp_start
katana_user_fault_fp_start:
    .byte 0xd9, 0xee
.Lff_stop:
    jmp .Lff_stop
.global katana_user_fault_fp_end
katana_user_fault_fp_end:
