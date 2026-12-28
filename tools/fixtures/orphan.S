/* Tiny ELF64 fixture that spawns the child by path, then exits immediately
 * without waiting. The child is reparented to the boot kernel task and must
 * be reaped by the kernel idle orphan policy. Exits 5 on success. */

.equ SYS_EXIT, 2
.equ SYS_SPAWN, 5

.section .text
.global _start
.type _start, @function
_start:
    subq $16, %rsp
    leaq .Larg_orphan(%rip), %rax
    movq %rax, 0(%rsp)
    leaq .Larg_kid(%rip), %rax
    movq %rax, 8(%rsp)
    leaq .Lchild_path(%rip), %rdi
    movq %rsp, %rsi
    movl $2, %edx
    movl $SYS_SPAWN, %eax
    int $0x80
    testq %rax, %rax
    jle .Lbad
    movl $SYS_EXIT, %eax
    movl $5, %edi
    int $0x80
.Lbad:
    movl $SYS_EXIT, %eax
    movl $99, %edi
    int $0x80
.Lhang:
    jmp .Lhang

.section .rodata
.Lchild_path: .asciz "bin/child"
.Larg_orphan: .asciz "orphan"
.Larg_kid:    .asciz "kid"
