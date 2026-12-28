/* Ring-3 cwd inheritance probe: print SYS_GETCWD and open a cwd-relative file.
 * Syscall ABI: rax number, rdi/rsi/rdx args, int $0x80. Exits 0 on success,
 * 92 on failure. */

.equ SYS_WRITE, 1
.equ SYS_EXIT, 2
.equ SYS_OPEN, 6
.equ SYS_CLOSE, 8
.equ SYS_GETCWD, 12

.section .text
.global _start
.type _start, @function
_start:
    subq $128, %rsp

    leaq .Lmsg_cwd(%rip), %rdi
    call .Lwrite_str

    leaq 16(%rsp), %rdi
    movl $64, %esi
    movl $SYS_GETCWD, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_cwd
    leaq 16(%rsp), %rdi
    call .Lwrite_str
    leaq .Lnewline(%rip), %rdi
    call .Lwrite_str

    leaq .Lhello(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_open
    movq %rax, %rdi
    movl $SYS_CLOSE, %eax
    int $0x80
    leaq .Lmsg_open_ok(%rip), %rdi
    call .Lwrite_str

    movl $SYS_EXIT, %eax
    xorl %edi, %edi
    int $0x80
.Lhang:
    jmp .Lhang

.Lbad_cwd:
    leaq .Lmsg_bad_cwd(%rip), %rdi
    call .Lwrite_str
    movl $SYS_EXIT, %eax
    movl $92, %edi
    int $0x80
    jmp .Lhang
.Lbad_open:
    leaq .Lmsg_bad_open(%rip), %rdi
    call .Lwrite_str
    movl $SYS_EXIT, %eax
    movl $92, %edi
    int $0x80
    jmp .Lhang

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
.Lhello:        .asciz "hello.txt"
.Lnewline:      .asciz "\n"
.Lmsg_cwd:      .asciz "CWD: "
.Lmsg_open_ok:  .asciz "CWD: open ok\n"
.Lmsg_bad_cwd:  .asciz "CWD: getcwd failed\n"
.Lmsg_bad_open: .asciz "CWD: open failed\n"
