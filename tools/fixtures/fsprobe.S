/* Ring-3 filesystem probe fixture: open/read/close/stat/getdents, path
 * normalization, error-code paths, and path-based SYS_SPAWN. Syscall ABI:
 * rax number, rdi/rsi/rdx/rcx args, int $0x80. Exits 0 on success, 91 on a
 * failed check. */

.equ SYS_WRITE, 1
.equ SYS_EXIT, 2
.equ SYS_WAIT, 4
.equ SYS_SPAWN, 5
.equ SYS_OPEN, 6
.equ SYS_READ, 7
.equ SYS_CLOSE, 8
.equ SYS_STAT, 9
.equ SYS_GETDENTS, 10

.equ OFF_STAT, 0
.equ OFF_FILE, 32
.equ OFF_DIR, 128
.equ OFF_ARGV, 400

.section .text
.global _start
.type _start, @function
_start:
    subq $512, %rsp

    /* stat("/data/hello.txt") -> file, 17 bytes */
    leaq .Lhello_path(%rip), %rdi
    leaq OFF_STAT(%rsp), %rsi
    movl $SYS_STAT, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_stat
    cmpq $1, OFF_STAT(%rsp)
    jne .Lbad_stat
    cmpq $17, OFF_STAT+8(%rsp)
    jne .Lbad_stat
    leaq .Lmsg_stat_ok(%rip), %rdi
    call .Lwrite_str

    /* open + read full file + EOF + close + double-close error */
    leaq .Lhello_path(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_open
    movq %rax, %r12

    movq %r12, %rdi
    leaq OFF_FILE(%rsp), %rsi
    movl $64, %edx
    movl $SYS_READ, %eax
    int $0x80
    cmpq $17, %rax
    jne .Lbad_read
    leaq .Lhello(%rip), %rsi
    leaq OFF_FILE(%rsp), %rdi
    movl $17, %ecx
    repe cmpsb
    jne .Lbad_read

    movq %r12, %rdi
    leaq OFF_FILE(%rsp), %rsi
    movl $8, %edx
    movl $SYS_READ, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_read

    movq %r12, %rdi
    movl $SYS_CLOSE, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_close
    movq %r12, %rdi
    movl $SYS_CLOSE, %eax
    int $0x80
    movq $-9, %rcx
    cmpq %rcx, %rax
    jne .Lbad_close
    leaq .Lmsg_read_ok(%rip), %rdi
    call .Lwrite_str

    /* Normalized path with .., duplicate slashes, and . components */
    leaq .Lnorm_path(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_path
    movq %rax, %rdi
    movl $SYS_CLOSE, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_path

    /* Zero-length file reads EOF immediately */
    leaq .Lempty_path(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_path
    movq %rax, %r12
    movq %r12, %rdi
    leaq OFF_FILE(%rsp), %rsi
    movl $8, %edx
    movl $SYS_READ, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_path
    movq %r12, %rdi
    movl $SYS_CLOSE, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_path
    leaq .Lmsg_path_ok(%rip), %rdi
    call .Lwrite_str

    /* Error mappings: ENOENT, ENOTDIR, EINVAL(empty/flags), EFAULT */
    leaq .Lmissing_path(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    movq $-2, %rcx
    cmpq %rcx, %rax
    jne .Lbad_errors

    leaq .Lnotdir_path(%rip), %rdi
    leaq OFF_STAT(%rsp), %rsi
    movl $SYS_STAT, %eax
    int $0x80
    movq $-20, %rcx
    cmpq %rcx, %rax
    jne .Lbad_errors

    leaq .Lempty_str(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    movq $-22, %rcx
    cmpq %rcx, %rax
    jne .Lbad_errors

    leaq .Lhello_path(%rip), %rdi
    movl $64, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    movq $-22, %rcx
    cmpq %rcx, %rax
    jne .Lbad_errors

    movabsq $0x0000008000100000, %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    movq $-14, %rcx
    cmpq %rcx, %rax
    jne .Lbad_errors

    leaq .Lroot_path(%rip), %rdi
    movabsq $0x0000008000100000, %rsi
    movl $SYS_STAT, %eax
    int $0x80
    movq $-14, %rcx
    cmpq %rcx, %rax
    jne .Lbad_errors
    leaq .Lmsg_errors_ok(%rip), %rdi
    call .Lwrite_str

    /* Directory iteration: /data has empty, hello.txt, nested */
    leaq .Ldata_path(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_dir
    movq %rax, %r13

    movq %r13, %rdi
    leaq OFF_FILE(%rsp), %rsi
    movl $8, %edx
    movl $SYS_READ, %eax
    int $0x80
    movq $-21, %rcx
    cmpq %rcx, %rax
    jne .Lbad_dir

    movq %r13, %rdi
    leaq OFF_DIR(%rsp), %rsi
    movl $1, %edx
    movl $SYS_GETDENTS, %eax
    int $0x80
    cmpq $1, %rax
    jne .Lbad_dir
    cmpq $1, OFF_DIR(%rsp)
    jne .Lbad_dir
    cmpq $5, OFF_DIR+8(%rsp)
    jne .Lbad_dir
    leaq .Lname_empty(%rip), %rsi
    leaq OFF_DIR+16(%rsp), %rdi
    movl $5, %ecx
    repe cmpsb
    jne .Lbad_dir

    movq %r13, %rdi
    leaq OFF_DIR(%rsp), %rsi
    movl $8, %edx
    movl $SYS_GETDENTS, %eax
    int $0x80
    cmpq $2, %rax
    jne .Lbad_dir
    cmpq $1, OFF_DIR(%rsp)
    jne .Lbad_dir
    cmpq $9, OFF_DIR+8(%rsp)
    jne .Lbad_dir
    leaq .Lname_hello(%rip), %rsi
    leaq OFF_DIR+16(%rsp), %rdi
    movl $9, %ecx
    repe cmpsb
    jne .Lbad_dir
    cmpq $2, OFF_DIR+64(%rsp)
    jne .Lbad_dir
    cmpq $6, OFF_DIR+72(%rsp)
    jne .Lbad_dir
    leaq .Lname_nested(%rip), %rsi
    leaq OFF_DIR+80(%rsp), %rdi
    movl $6, %ecx
    repe cmpsb
    jne .Lbad_dir

    movq %r13, %rdi
    leaq OFF_DIR(%rsp), %rsi
    movl $8, %edx
    movl $SYS_GETDENTS, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_dir
    movq %r13, %rdi
    movl $SYS_CLOSE, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_dir

    /* Root lists bin then data */
    leaq .Lroot_path(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_dir
    movq %rax, %r13
    movq %r13, %rdi
    leaq OFF_DIR(%rsp), %rsi
    movl $8, %edx
    movl $SYS_GETDENTS, %eax
    int $0x80
    cmpq $2, %rax
    jne .Lbad_dir
    cmpq $2, OFF_DIR(%rsp)
    jne .Lbad_dir
    cmpq $3, OFF_DIR+8(%rsp)
    jne .Lbad_dir
    leaq .Lname_bin(%rip), %rsi
    leaq OFF_DIR+16(%rsp), %rdi
    movl $3, %ecx
    repe cmpsb
    jne .Lbad_dir
    cmpq $2, OFF_DIR+64(%rsp)
    jne .Lbad_dir
    cmpq $4, OFF_DIR+72(%rsp)
    jne .Lbad_dir
    leaq .Lname_data(%rip), %rsi
    leaq OFF_DIR+80(%rsp), %rdi
    movl $4, %ecx
    repe cmpsb
    jne .Lbad_dir
    movq %r13, %rdi
    leaq OFF_DIR(%rsp), %rsi
    movl $8, %edx
    movl $SYS_GETDENTS, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_dir
    movq %r13, %rdi
    movl $SYS_CLOSE, %eax
    int $0x80
    testq %rax, %rax
    jne .Lbad_dir
    leaq .Lmsg_dir_ok(%rip), %rdi
    call .Lwrite_str

    /* Path-based spawn, blocking wait, child exit status 42 */
    leaq .Larg_fsprobe(%rip), %rax
    movq %rax, OFF_ARGV(%rsp)
    leaq .Larg_spawned(%rip), %rax
    movq %rax, OFF_ARGV+8(%rsp)
    leaq .Lchild_path(%rip), %rdi
    leaq OFF_ARGV(%rsp), %rsi
    movl $2, %edx
    movl $SYS_SPAWN, %eax
    int $0x80
    testq %rax, %rax
    jle .Lbad_spawn
    movq %rax, %rbx
    movq %rbx, %rdi
    leaq OFF_STAT(%rsp), %rsi
    xorl %edx, %edx
    movl $SYS_WAIT, %eax
    int $0x80
    cmpq %rbx, %rax
    jne .Lbad_spawn
    cmpq $42, OFF_STAT(%rsp)
    jne .Lbad_spawn
    leaq .Lmsg_spawn_ok(%rip), %rdi
    call .Lwrite_str

    /* Spawn error mappings: missing path -> ENOENT, directory -> EISDIR */
    leaq .Lnofile_path(%rip), %rdi
    xorl %esi, %esi
    xorl %edx, %edx
    movl $SYS_SPAWN, %eax
    int $0x80
    movq $-2, %rcx
    cmpq %rcx, %rax
    jne .Lbad_spawn
    leaq .Ldata_path(%rip), %rdi
    xorl %esi, %esi
    xorl %edx, %edx
    movl $SYS_SPAWN, %eax
    int $0x80
    movq $-21, %rcx
    cmpq %rcx, %rax
    jne .Lbad_spawn

    /* Leave a descriptor open: task termination must close it. */
    leaq .Lhello_path(%rip), %rdi
    xorl %esi, %esi
    movl $SYS_OPEN, %eax
    int $0x80
    testq %rax, %rax
    js .Lbad_open

    leaq .Lmsg_probe_ok(%rip), %rdi
    call .Lwrite_str
    movl $SYS_EXIT, %eax
    xorl %edi, %edi
    int $0x80
.Lprobe_hang:
    jmp .Lprobe_hang

.Lbad_stat: leaq .Lmsg_bad_stat(%rip), %rdi; jmp .Lfail
.Lbad_open: leaq .Lmsg_bad_open(%rip), %rdi; jmp .Lfail
.Lbad_read: leaq .Lmsg_bad_read(%rip), %rdi; jmp .Lfail
.Lbad_close: leaq .Lmsg_bad_close(%rip), %rdi; jmp .Lfail
.Lbad_path: leaq .Lmsg_bad_path(%rip), %rdi; jmp .Lfail
.Lbad_errors: leaq .Lmsg_bad_errors(%rip), %rdi; jmp .Lfail
.Lbad_dir: leaq .Lmsg_bad_dir(%rip), %rdi; jmp .Lfail
.Lbad_spawn: leaq .Lmsg_bad_spawn(%rip), %rdi; jmp .Lfail
.Lfail:
    call .Lwrite_str
    movl $SYS_EXIT, %eax
    movl $91, %edi
    int $0x80
    jmp .Lprobe_hang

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
.Lhello_path:   .asciz "/data/hello.txt"
.Lnorm_path:    .asciz "data/../data//hello.txt"
.Lempty_path:   .asciz "data/empty"
.Lmissing_path: .asciz "data/missing"
.Lnotdir_path:  .asciz "/data/hello.txt/x"
.Lempty_str:    .asciz ""
.Lroot_path:    .asciz "/"
.Ldata_path:    .asciz "/data"
.Lchild_path:   .asciz "bin/child"
.Lnofile_path:  .asciz "bin/nope"
.Lhello:        .asciz "KATANA initramfs\n"
.Lname_empty:   .ascii "empty"
.Lname_hello:   .ascii "hello.txt"
.Lname_nested:  .ascii "nested"
.Lname_bin:     .ascii "bin"
.Lname_data:    .ascii "data"
.Larg_fsprobe:  .asciz "fsprobe"
.Larg_spawned:  .asciz "spawned"

.Lmsg_stat_ok:   .asciz "FS: probe stat ok\n"
.Lmsg_read_ok:   .asciz "FS: probe read ok\n"
.Lmsg_path_ok:   .asciz "FS: probe path ok\n"
.Lmsg_errors_ok: .asciz "FS: probe errors ok\n"
.Lmsg_dir_ok:    .asciz "FS: probe dir ok\n"
.Lmsg_spawn_ok:  .asciz "FS: probe spawn ok\n"
.Lmsg_probe_ok:  .asciz "FS: probe ok\n"
.Lmsg_bad_stat:  .asciz "FS: probe bad stat\n"
.Lmsg_bad_open:  .asciz "FS: probe bad open\n"
.Lmsg_bad_read:  .asciz "FS: probe bad read\n"
.Lmsg_bad_close: .asciz "FS: probe bad close\n"
.Lmsg_bad_path:  .asciz "FS: probe bad path\n"
.Lmsg_bad_errors: .asciz "FS: probe bad errors\n"
.Lmsg_bad_dir:   .asciz "FS: probe bad dir\n"
.Lmsg_bad_spawn: .asciz "FS: probe bad spawn\n"
