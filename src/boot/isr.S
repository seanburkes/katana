/* Katana early-exception entry stubs, descriptor-table loaders, and test
 * triggers. All code follows the System V x86-64 ABI. */

.section .text

/* --- GDT/TSS/IDT load helpers ------------------------------------------- */

/* void katana_load_gdt(const void *gdtr) ----- */
.global katana_load_gdt
.type katana_load_gdt, @function
katana_load_gdt:
    lgdt (%rdi)
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    movw %ax, %fs
    movw %ax, %gs
    pushq $0x08
    leaq .Lgdt_loaded(%rip), %rax
    pushq %rax
    lretq
.Lgdt_loaded:
    ret
.size katana_load_gdt, .-katana_load_gdt

/* void katana_load_tss(uint16_t selector) ----- */
.global katana_load_tss
.type katana_load_tss, @function
katana_load_tss:
    movl %edi, %eax
    ltr %ax
    ret
.size katana_load_tss, .-katana_load_tss

/* void katana_load_idt(const void *idtr) ----- */
.global katana_load_idt
.type katana_load_idt, @function
katana_load_idt:
    lidt (%rdi)
    ret
.size katana_load_idt, .-katana_load_idt

/* uint64_t katana_read_cr2(void) ----- */
.global katana_read_cr2
.type katana_read_cr2, @function
katana_read_cr2:
    movq %cr2, %rax
    ret
.size katana_read_cr2, .-katana_read_cr2

/* --- Test triggers ------------------------------------------------------ */

/* uint64_t katana_test_breakpoint(void)
 * Load known values into every caller-saved GPR, trigger int3, and return 1
 * only if the handler restored every one of them across iretq. */
.global katana_test_breakpoint
.type katana_test_breakpoint, @function
katana_test_breakpoint:
    movl $0x11223344, %eax
    movl $0x22334455, %ecx
    movl $0x33445566, %edx
    movl $0x44556677, %esi
    movl $0x55667788, %edi
    movl $0x66778899, %r8d
    movl $0x778899aa, %r9d
    movl $0x12345678, %r10d
    movl $0x23456789, %r11d
    int3
    cmpq $0x11223344, %rax
    jne .Lbreakpoint_bad
    cmpq $0x22334455, %rcx
    jne .Lbreakpoint_bad
    cmpq $0x33445566, %rdx
    jne .Lbreakpoint_bad
    cmpq $0x44556677, %rsi
    jne .Lbreakpoint_bad
    cmpq $0x55667788, %rdi
    jne .Lbreakpoint_bad
    cmpq $0x66778899, %r8
    jne .Lbreakpoint_bad
    cmpq $0x778899aa, %r9
    jne .Lbreakpoint_bad
    cmpq $0x12345678, %r10
    jne .Lbreakpoint_bad
    cmpq $0x23456789, %r11
    jne .Lbreakpoint_bad
    movl $1, %eax
    ret
.Lbreakpoint_bad:
    xorl %eax, %eax
    ret
.size katana_test_breakpoint, .-katana_test_breakpoint

/* void katana_test_ud2(void) ----- */
.global katana_test_ud2
.type katana_test_ud2, @function
katana_test_ud2:
    ud2
    ret
.size katana_test_ud2, .-katana_test_ud2

/* void katana_test_divide_error(void) ----- */
.global katana_test_divide_error
.type katana_test_divide_error, @function
katana_test_divide_error:
    xorl %ecx, %ecx
    xorl %eax, %eax
    xorl %edx, %edx
    divl %ecx
    ret
.size katana_test_divide_error, .-katana_test_divide_error

/* void katana_test_gp(void) ----- */
.global katana_test_gp
.type katana_test_gp, @function
katana_test_gp:
    int $0x80
    ret
.size katana_test_gp, .-katana_test_gp

/* void katana_test_pf(void) ----- */
.global katana_test_pf
.type katana_test_pf, @function
katana_test_pf:
    movl $0xdead0000, %eax
    movq (%rax), %rax
    ret
.size katana_test_pf, .-katana_test_pf

/* --- Exception stubs ---------------------------------------------------- */

.macro ISR_NOERR num
.global katana_isr_\num
.type katana_isr_\num, @function
katana_isr_\num:
    pushq $0
    pushq $\num
    jmp katana_isr_common
.size katana_isr_\num, .-katana_isr_\num
.endm

.macro ISR_ERR num
.global katana_isr_\num
.type katana_isr_\num, @function
katana_isr_\num:
    pushq $\num
    jmp katana_isr_common
.size katana_isr_\num, .-katana_isr_\num
.endm

ISR_NOERR 0
ISR_NOERR 1
ISR_NOERR 2
ISR_NOERR 3
ISR_NOERR 4
ISR_NOERR 5
ISR_NOERR 6
ISR_NOERR 7
ISR_ERR   8
ISR_NOERR 9
ISR_ERR   10
ISR_ERR   11
ISR_ERR   12
ISR_ERR   13
ISR_ERR   14
ISR_NOERR 15
ISR_NOERR 16
ISR_ERR   17
ISR_NOERR 18
ISR_NOERR 19
ISR_NOERR 20
ISR_ERR   21
ISR_NOERR 22
ISR_NOERR 23
ISR_NOERR 24
ISR_NOERR 25
ISR_NOERR 26
ISR_NOERR 27
ISR_NOERR 28
ISR_ERR   29
ISR_ERR   30
ISR_NOERR 31

/* Stack on entry (top to bottom):
 *   vector, error_code, rip, cs, rflags[, rsp, ss]
 * Save all general-purpose registers, call the Nim dispatcher with a pointer
 * to the saved-register frame, align the stack for the System V call, then
 * restore and return through iretq. r12 holds the frame pointer across the
 * call (it is itself saved in the frame and restored by the pops below). */
katana_isr_common:
    pushq %rax
    pushq %rbx
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %rbp
    pushq %r8
    pushq %r9
    pushq %r10
    pushq %r11
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15

    movq %rsp, %r12
    andq $-16, %rsp
    movq %r12, %rdi
    call katanaExceptionDispatch

    movq %r12, %rsp
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rbp
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rbx
    popq %rax
    addq $16, %rsp          /* drop normalized vector and error code */
    iretq
.size katana_isr_common, .-katana_isr_common

/* --- Stub address table and dedicated Double Fault IST stack ------------ */

.section .rodata
.balign 8
.global katana_isr_stub_table
katana_isr_stub_table:
    .quad katana_isr_0
    .quad katana_isr_1
    .quad katana_isr_2
    .quad katana_isr_3
    .quad katana_isr_4
    .quad katana_isr_5
    .quad katana_isr_6
    .quad katana_isr_7
    .quad katana_isr_8
    .quad katana_isr_9
    .quad katana_isr_10
    .quad katana_isr_11
    .quad katana_isr_12
    .quad katana_isr_13
    .quad katana_isr_14
    .quad katana_isr_15
    .quad katana_isr_16
    .quad katana_isr_17
    .quad katana_isr_18
    .quad katana_isr_19
    .quad katana_isr_20
    .quad katana_isr_21
    .quad katana_isr_22
    .quad katana_isr_23
    .quad katana_isr_24
    .quad katana_isr_25
    .quad katana_isr_26
    .quad katana_isr_27
    .quad katana_isr_28
    .quad katana_isr_29
    .quad katana_isr_30
    .quad katana_isr_31

.section .bss
.balign 16
.global katana_df_stack
katana_df_stack:
    .skip 16384
.global katana_df_stack_top
katana_df_stack_top:
