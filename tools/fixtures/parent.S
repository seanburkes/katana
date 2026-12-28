/* Statically linked ELF64 parent fixture: validates argv, spawns the embedded
 * child ELF (passed as a user pointer), exercises EFAULT/ECHILD error paths,
 * blocks in SYS_WAIT until the child exits, observes status 42, and exits 7. */

.equ SYS_WRITE, 1
.equ SYS_EXIT, 2
.equ SYS_WAIT, 4
.equ SYS_SPAWN, 5

.section .text
.global _start
.type _start, @function
_start:
    movq (%rsp), %r12       /* argc */
    movq 8(%rsp), %r13      /* argv[0] */
    movq 16(%rsp), %r14     /* argv[1] */
    movq 24(%rsp), %r15     /* argv[2] */
    cmpq $0, 32(%rsp)       /* argv[argc] == NULL */
    jne .Lparent_bad
    subq $64, %rsp          /* status slot at 0(%rsp), child argv at 16(%rsp) */

    cmpq $3, %r12
    jne .Lparent_bad
    cmpq $0, parent_bss(%rip)
    jne .Lparent_bad
    cmpq $0, parent_bss+8(%rip)
    jne .Lparent_bad
    leaq parent_data(%rip), %rax
    movq (%rax), %rax
    movabsq $0x8877665544332211, %rcx
    cmpq %rcx, %rax
    jne .Lparent_bad

    /* SYS_SPAWN with an unmapped image pointer must return -EFAULT. */
    movabsq $0x0000008000100000, %rdi
    movl $64, %esi
    xorl %edx, %edx
    xorl %ecx, %ecx
    movl $SYS_SPAWN, %eax
    int $0x80
    movq $-14, %rcx
    cmpq %rcx, %rax
    jne .Lparent_bad
    leaq .Lbad_spawn_ok(%rip), %rdi
    call .Lwrite_str

    /* SYS_WAIT on a pid that is not our child must return -ECHILD. */
    movl $999, %edi
    movq %rsp, %rsi
    movl $SYS_WAIT, %eax
    int $0x80
    movq $-10, %rcx
    cmpq %rcx, %rax
    jne .Lparent_bad
    leaq .Lnonchild_ok(%rip), %rdi
    call .Lwrite_str

    leaq .Lprefix(%rip), %rdi
    call .Lwrite_str
    movq %r14, %rdi
    call .Lwrite_str
    leaq .Lcomma(%rip), %rdi
    call .Lwrite_str
    movq %r15, %rdi
    call .Lwrite_str
    leaq .Lnewline(%rip), %rdi
    call .Lwrite_str

    /* Build child argv on our stack and spawn the embedded ELF. */
    leaq .Lchild_arg0(%rip), %rax
    movq %rax, 16(%rsp)
    leaq .Lchild_arg1(%rip), %rax
    movq %rax, 24(%rsp)
    leaq .Lchild_elf_start(%rip), %rdi
    movq $(.Lchild_elf_end - .Lchild_elf_start), %rsi
    leaq 16(%rsp), %rdx
    movl $2, %ecx
    movl $SYS_SPAWN, %eax
    int $0x80
    testq %rax, %rax
    jle .Lparent_bad
    movq %rax, %rbx         /* child pid */

    /* First wait uses an unmapped status pointer: expect -EFAULT and no reap. */
    movq %rbx, %rdi
    movabsq $0x0000008000100000, %rsi
    movl $SYS_WAIT, %eax
    int $0x80
    movq $-14, %rcx
    cmpq %rcx, %rax
    jne .Lparent_bad
    leaq .Lwaitptr_ok(%rip), %rdi
    call .Lwrite_str

    /* Second wait reaps the zombie child and copies status 42 to user memory. */
    movq %rbx, %rdi
    movq %rsp, %rsi
    movl $SYS_WAIT, %eax
    int $0x80
    cmpq %rbx, %rax
    jne .Lparent_bad
    cmpq $42, (%rsp)
    jne .Lparent_bad
    leaq .Lwait_ok(%rip), %rdi
    call .Lwrite_str

    movl $SYS_EXIT, %eax
    movl $7, %edi
    int $0x80
.Lparent_bad:
    leaq .Lbad(%rip), %rdi
    call .Lwrite_str
    movl $SYS_EXIT, %eax
    movl $97, %edi
    int $0x80
.Lparent_hang:
    jmp .Lparent_hang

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
    .asciz "ELF: parent argv="
.Lcomma:
    .asciz ","
.Lnewline:
    .asciz "\n"
.Lbad_spawn_ok:
    .asciz "ELF: parent bad-root spawn ok\n"
.Lnonchild_ok:
    .asciz "ELF: parent nonchild wait ok\n"
.Lwaitptr_ok:
    .asciz "ELF: parent bad waitptr ok\n"
.Lwait_ok:
    .asciz "ELF: parent reaped child status=42\n"
.Lbad:
    .asciz "ELF: parent bad state\n"
.Lchild_arg0:
    .asciz "child"
.Lchild_arg1:
    .asciz "gamma"
.p2align 4
.Lchild_elf_start:
    .incbin "build/elf-fixtures/child.elf"
.Lchild_elf_end:

.section .data
.align 8
parent_data:
    .quad 0x8877665544332211

.section .bss
.align 8
parent_bss:
    .skip 16
