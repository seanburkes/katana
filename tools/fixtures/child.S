/* Tiny statically linked ELF64 child fixture for the Katana ELF loader test.
 * Syscall ABI matches src/usermode.nim: rax number, rdi/rsi/rdx/rcx args,
 * int $0x80. */

.equ SYS_WRITE, 1
.equ SYS_EXIT, 2

.section .text
.global _start
.type _start, @function
_start:
    movq (%rsp), %r12       /* argc */
    movq 8(%rsp), %r13      /* argv[0] */
    movq 16(%rsp), %r14     /* argv[1] */
    cmpq $0, 24(%rsp)       /* argv[argc] == NULL */
    jne .Lchild_bad
    cmpq $2, %r12
    jne .Lchild_bad
    /* Fresh/spawned/exec image starts with the default x87/SSE image. */
    movq %xmm0, %rax
    testq %rax, %rax
    jne .Lchild_bad
    subq $16, %rsp
    stmxcsr 8(%rsp)
    cmpl $0x1F80, 8(%rsp)
    jne .Lchild_bad_restore
    addq $16, %rsp
    fnstsw %ax
    testw %ax, %ax
    jne .Lchild_bad
    /* If CPUID advertises XSAVE+OSXSAVE+AVX, the fresh image must also have
     * zero YMM upper halves (exec reset must clear the wider AVX state). */
    pushq %rbx
    movl $1, %eax
    xorl %ecx, %ecx
    cpuid
    movl %ecx, %eax
    popq %rbx
    andl $0x1C000000, %eax
    cmpl $0x1C000000, %eax
    jne .Lchild_avx_skip
    subq $64, %rsp
    vmovdqu %ymm0, 0(%rsp)
    movq 0(%rsp), %rax
    orq 8(%rsp), %rax
    orq 16(%rsp), %rax
    orq 24(%rsp), %rax
    testq %rax, %rax
    jne .Lchild_bad_avx_restore
    vmovdqu %ymm1, 0(%rsp)
    movq 0(%rsp), %rax
    orq 8(%rsp), %rax
    orq 16(%rsp), %rax
    orq 24(%rsp), %rax
    testq %rax, %rax
    jne .Lchild_bad_avx_restore
    addq $64, %rsp
.Lchild_avx_skip:
    cmpq $0, child_bss(%rip)
    jne .Lchild_bad
    cmpq $0, child_bss+8(%rip)
    jne .Lchild_bad
    leaq child_data(%rip), %rax
    movq (%rax), %rax
    movabsq $0x1122334455667788, %rcx
    cmpq %rcx, %rax
    jne .Lchild_bad

    leaq .Lprefix(%rip), %rdi
    call .Lwrite_str
    movq %r13, %rdi
    call .Lwrite_str
    leaq .Lcomma(%rip), %rdi
    call .Lwrite_str
    movq %r14, %rdi
    call .Lwrite_str
    leaq .Lnewline(%rip), %rdi
    call .Lwrite_str

    movl $SYS_EXIT, %eax
    movl $42, %edi
    int $0x80
.Lchild_bad_avx_restore:
    addq $64, %rsp
    jmp .Lchild_bad
.Lchild_bad_restore:
    addq $16, %rsp
.Lchild_bad:
    leaq .Lbad(%rip), %rdi
    call .Lwrite_str
    movl $SYS_EXIT, %eax
    movl $93, %edi
    int $0x80
.Lchild_hang:
    jmp .Lchild_hang

/* rdi = NUL-terminated string; writes it; clobbers rsi, rax. */
.Lwrite_str:
    xorl %esi, %esi
.Lwrite_len:
    cmpb $0, (%rdi,%rsi)
    je .Lwrite_do
    incq %rsi
    jmp .Lwrite_len
.Lwrite_do:
    movl $SYS_WRITE, %eax
    int $0x80
    ret

.section .rodata
.Lprefix:
    .asciz "ELF: child argv="
.Lcomma:
    .asciz ","
.Lnewline:
    .asciz "\n"
.Lbad:
    .asciz "ELF: child bad state\n"

.section .data
.align 8
child_data:
    .quad 0x1122334455667788

.section .bss
.align 8
child_bss:
    .skip 16
