/* Freestanding terminal-descriptor / dup / redirection probe.
 *
 * Runs from the initramfs as /bin/fdprobe. Exercises the per-task descriptor
 * table ABI directly: default terminal descriptors, dup/dup2/close, lowest
 * free allocation, shared file offsets, unlinked lifetime, wrong-kind/access
 * errors, fork inheritance, and exec preservation. A second invocation mode
 * ("checkexec") is entered by SYS_EXEC to observe inherited fds.
 */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE   1
#define SYS_EXIT    2
#define SYS_WAIT    4
#define SYS_OPEN    6
#define SYS_READ    7
#define SYS_CLOSE   8
#define SYS_GETDENTS 10
#define SYS_FWRITE 13
#define SYS_SEEK   14
#define SYS_MKDIR  15
#define SYS_UNLINK 16
#define SYS_EXEC   17
#define SYS_FORK   18
#define SYS_DUP    19
#define SYS_DUP2   20

#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 4
#define O_TRUNC 8

#define ENOENT 2
#define EBADF  9
#define EINVAL 22
#define EEXIST 17

static i64 syscall3(u64 number, u64 a, u64 b, u64 c) {
    i64 ret;
    __asm__ volatile ("int $0x80"
        : "=a"(ret)
        : "a"(number), "D"(a), "S"(b), "d"(c)
        : "rcx", "r11", "memory");
    return ret;
}

void *memset(void *dst, int value, u64 len) {
    u8 *p = (u8 *)dst;
    for (u64 i = 0; i < len; i++) p[i] = (u8)value;
    return dst;
}

void *memcpy(void *dst, const void *src, u64 len) {
    u8 *d = (u8 *)dst;
    const u8 *s = (const u8 *)src;
    for (u64 i = 0; i < len; i++) d[i] = s[i];
    return dst;
}

static u64 slen(const char *s) {
    u64 n = 0;
    while (s[n] != '\0') n++;
    return n;
}

static int str_eq(const char *a, const char *b) {
    while (*a != '\0' && *b != '\0') {
        if (*a != *b) return 0;
        a++;
        b++;
    }
    return *a == *b;
}

static void write_err(const char *s) {
    syscall3(SYS_FWRITE, 2, (u64)s, slen(s));
}

__attribute__((noinline)) static void write_str(const char *s) {
    syscall3(SYS_WRITE, (u64)s, slen(s), 0);
}

__attribute__((noinline)) static void write_str_fd(i64 fd, const char *s) {
    syscall3(SYS_FWRITE, (u64)fd, (u64)s, slen(s));
}

__attribute__((noinline)) static void write_u64(u64 value) {
    char digits[24];
    int n = 0;
    if (value == 0) {
        syscall3(SYS_WRITE, (u64)"0", 1, 0);
        return;
    }
    while (value > 0) {
        digits[n++] = (char)('0' + (value % 10));
        value /= 10;
    }
    while (n > 0) {
        char c = digits[--n];
        syscall3(SYS_WRITE, (u64)&c, 1, 0);
    }
}

__attribute__((noinline)) static void fail(int step) {
    write_err("FD: probe bad step ");
    char digits[16];
    int n = 0;
    u64 v = (u64)step;
    if (v == 0) {
        digits[n++] = '0';
    } else {
        while (v > 0) {
            digits[n++] = (char)('0' + (v % 10));
            v /= 10;
        }
    }
    /* Emit error digits without relying on redirected stdout. */
    while (n > 0) {
        char c = digits[--n];
        syscall3(SYS_FWRITE, 2, (u64)&c, 1);
    }
    syscall3(SYS_FWRITE, 2, (u64)"\n", 1);
    syscall3(SYS_EXIT, 90, 0, 0);
    for (;;) { }
}

__attribute__((noinline)) static void expect_eq(i64 got, i64 want, int step) {
    if (got != want) fail(step);
}

__attribute__((noinline)) static void io_write(i64 fd, const char *s) {
    i64 n = syscall3(SYS_FWRITE, (u64)fd, (u64)s, slen(s));
    if (n != (i64)slen(s)) fail(900);
}

__attribute__((noinline)) static void read_expect(i64 fd, const char *expected, int step) {
    u64 len = slen(expected);
    char buf[64];
    if (len > sizeof(buf)) fail(901);
    i64 n = syscall3(SYS_READ, (u64)fd, (u64)buf, len);
    if (n != (i64)len) fail(step);
    for (u64 i = 0; i < len; i++) {
        if (buf[i] != expected[i]) fail(step);
    }
}

__attribute__((noinline)) static i64 open_file(const char *path, u64 flags, int step) {
    i64 fd = syscall3(SYS_OPEN, (u64)path, flags, 0);
    if (fd < 0) fail(step);
    return fd;
}

static void test_terminal_defaults(void) {
    if (syscall3(SYS_SEEK, 1, 0, 0) != -EINVAL) fail(2);
    char dent[16];
    if (syscall3(SYS_GETDENTS, 1, (u64)dent, 1) != -EINVAL) fail(3);
    if (syscall3(SYS_FWRITE, 0, (u64)"x", 1) != -EBADF) fail(4);
    char c = 0;
    if (syscall3(SYS_READ, 2, (u64)&c, 1) != -EBADF) fail(5);
    if (syscall3(SYS_READ, 1, (u64)&c, 1) != -EBADF) fail(6);

    i64 d = syscall3(SYS_DUP, 1, 0, 0);
    expect_eq(d, 3, 7);
    write_str_fd(d, "FD: terminal dup ok\n");
    expect_eq(syscall3(SYS_CLOSE, (u64)d, 0, 0), 0, 8);
    expect_eq(syscall3(SYS_DUP, 99, 0, 0), -EBADF, 9);
    expect_eq(syscall3(SYS_DUP2, 1, 1, 0), 1, 10);
    expect_eq(syscall3(SYS_DUP2, 99, 1, 0), -EBADF, 11);
    expect_eq(syscall3(SYS_DUP2, 1, 99, 0), -EBADF, 12);
    expect_eq(syscall3(SYS_SEEK, 1, 0, 0), -EINVAL, 13);
}

static void test_shared_offsets_and_unlink(void) {
    i64 fd = open_file("/work/fdshare", O_RDWR | O_CREAT | O_TRUNC, 20);
    expect_eq(fd, 3, 21);
    io_write(fd, "ABCDEFGH");
    expect_eq(syscall3(SYS_SEEK, (u64)fd, 0, 0), 0, 22);
    i64 d = syscall3(SYS_DUP, (u64)fd, 0, 0);
    expect_eq(d, 4, 23);
    read_expect(fd, "ABC", 24);
    read_expect(d, "DEF", 25);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 26);
    read_expect(d, "GH", 27);
    char eof = 0;
    expect_eq(syscall3(SYS_READ, (u64)d, (u64)&eof, 1), 0, 28);
    expect_eq(syscall3(SYS_CLOSE, (u64)d, 0, 0), 0, 29);

    fd = open_file("/work/fdunlink", O_RDWR | O_CREAT | O_TRUNC, 30);
    expect_eq(fd, 3, 31);
    io_write(fd, "XYZ");
    expect_eq(syscall3(SYS_SEEK, (u64)fd, 0, 0), 0, 32);
    expect_eq(syscall3(SYS_UNLINK, (u64)"/work/fdunlink", 0, 0), 0, 33);
    d = syscall3(SYS_DUP, (u64)fd, 0, 0);
    expect_eq(d, 4, 34);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 35);
    read_expect(d, "XYZ", 36);
    expect_eq(syscall3(SYS_CLOSE, (u64)d, 0, 0), 0, 37);
    expect_eq(syscall3(SYS_OPEN, (u64)"/work/fdunlink", 0, 0), -ENOENT, 38);
}

static void test_redirect_and_reopen(void) {
    i64 saved = syscall3(SYS_DUP, 1, 0, 0);
    expect_eq(saved, 3, 40);
    i64 fd = open_file("/work/fdredir", O_WRONLY | O_CREAT | O_TRUNC, 41);
    expect_eq(fd, 4, 42);
    expect_eq(syscall3(SYS_DUP2, (u64)fd, 1, 0), 1, 43);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 44);
    write_str("REDIRECTED\n");
    io_write(1, "ALSO\n");
    expect_eq(syscall3(SYS_CLOSE, 1, 0, 0), 0, 45);
    expect_eq(syscall3(SYS_CLOSE, 1, 0, 0), -EBADF, 46);
    expect_eq(syscall3(SYS_WRITE, (u64)"x", 1, 0), -EBADF, 47);

    i64 low = open_file("/work/fdredir2",
                        O_WRONLY | O_CREAT | O_TRUNC, 48);
    expect_eq(low, 1, 49);
    write_str("LOWFD\n");
    expect_eq(syscall3(SYS_CLOSE, 1, 0, 0), 0, 50);
    expect_eq(syscall3(SYS_DUP2, (u64)saved, 1, 0), 1, 51);
    expect_eq(syscall3(SYS_CLOSE, (u64)saved, 0, 0), 0, 52);
    write_str("FD: redirect ok\n");

    fd = open_file("/work/fdredir", 0, 53);
    read_expect(fd, "REDIRECTED\nALSO\n", 54);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 55);
    fd = open_file("/work/fdredir2", 0, 56);
    read_expect(fd, "LOWFD\n", 57);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 58);
}

static void test_dup2_replaces(void) {
    i64 fd = open_file("/work/fdrepl", O_RDWR | O_CREAT | O_TRUNC, 60);
    expect_eq(fd, 3, 61);
    io_write(fd, "ABC");
    expect_eq(syscall3(SYS_SEEK, (u64)fd, 0, 0), 0, 62);
    expect_eq(syscall3(SYS_DUP2, (u64)fd, 4, 0), 4, 63);
    read_expect(fd, "AB", 64);
    read_expect(4, "C", 65);
    expect_eq(syscall3(SYS_DUP2, 1, 4, 0), 4, 66);
    expect_eq(syscall3(SYS_SEEK, 4, 0, 0), -EINVAL, 67);
    char eof = 0;
    expect_eq(syscall3(SYS_READ, (u64)fd, (u64)&eof, 1), 0, 68);
    expect_eq(syscall3(SYS_CLOSE, 4, 0, 0), 0, 69);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 70);
}

static void test_fork_inheritance(void) {
    i64 fd = open_file("/work/fdfork", O_RDWR | O_CREAT | O_TRUNC, 80);
    expect_eq(fd, 3, 81);
    io_write(fd, "FORKDATA");
    expect_eq(syscall3(SYS_SEEK, (u64)fd, 0, 0), 0, 82);
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(83);
    if (pid == 0) {
        u8 part[4];
        if (syscall3(SYS_READ, (u64)fd, (u64)part, 4) != 4) fail(84);
        if (part[0] != 'F' || part[1] != 'O' || part[2] != 'R' ||
            part[3] != 'K') fail(85);
        if (syscall3(SYS_CLOSE, (u64)fd, 0, 0) != 0) fail(86);
        syscall3(SYS_EXIT, 11, 0, 0);
        for (;;) { }
    }
    u64 status = 0;
    if (syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0) != pid) fail(87);
    expect_eq((i64)status, 11, 88);
    read_expect(fd, "DATA", 89);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 90);

    pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(91);
    if (pid == 0) {
        if (syscall3(SYS_CLOSE, 1, 0, 0) != 0) fail(92);
        if (syscall3(SYS_WRITE, (u64)"x", 1, 0) != -EBADF) fail(93);
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    status = 0;
    if (syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0) != pid) fail(94);
    expect_eq((i64)status, 0, 95);
    write_str("FD: fork fds ok\n");
}

static void test_exec_preserve(void) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(100);
    if (pid == 0) {
        i64 fd = syscall3(SYS_OPEN,
                          (u64)"/work/fdexec",
                          O_WRONLY | O_CREAT | O_TRUNC, 0);
        if (fd != 3) fail(101);
        if (syscall3(SYS_DUP2, (u64)fd, 1, 0) != 1) fail(102);
        if (syscall3(SYS_CLOSE, (u64)fd, 0, 0) != 0) fail(103);
        fd = syscall3(SYS_OPEN,
                      (u64)"/work/fdexecfd",
                      O_RDWR | O_CREAT | O_TRUNC, 0);
        if (fd != 3) fail(104);
        if (syscall3(SYS_FWRITE, (u64)fd, (u64)"DATA", 4) != 4) fail(105);
        if (syscall3(SYS_SEEK, (u64)fd, 0, 0) != 0) fail(106);
        char *args[1];
        args[0] = (char *)"checkexec";
        i64 r = syscall3(SYS_EXEC, (u64)"/bin/fdprobe", (u64)args, 1);
        write_err("FD: exec failed\n");
        (void)r;
        syscall3(SYS_EXIT, 99, 0, 0);
        for (;;) { }
    }
    u64 status = 0;
    if (syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0) != pid) fail(107);
    expect_eq((i64)status, 0, 108);
    i64 fd = open_file("/work/fdexec", 0, 109);
    read_expect(fd, "EXECFD\nFD: exec inherits\n", 110);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 111);
}

static void run_checkexec(void) {
    u8 data[4];
    if (syscall3(SYS_READ, 3, (u64)data, 4) != 4) fail(200);
    if (data[0] != 'D' || data[1] != 'A' || data[2] != 'T' ||
        data[3] != 'A') fail(201);
    if (syscall3(SYS_SEEK, 1, 0, 0) != 0) fail(202);
    io_write(1, "EXECFD\n");
    write_str("FD: exec inherits\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    u64 argc = sp[0];
    char **argv = (char **)(sp + 1);
    if (argc >= 1 && str_eq(argv[0], "checkexec")) {
        run_checkexec();
    }
    i64 mk = syscall3(SYS_MKDIR, (u64)"/work", 0, 0);
    if (mk != 0 && mk != -EEXIST) fail(1);
    test_terminal_defaults();
    test_shared_offsets_and_unlink();
    test_redirect_and_reopen();
    test_dup2_replaces();
    test_fork_inheritance();
    test_exec_preserve();
    write_str("FD: probe ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

__asm__(
    ".section .text\n"
    ".global _start\n"
    ".type _start, @function\n"
    "_start:\n"
    "    movq %rsp, %rdi\n"
    "    call probe_main\n"
    "    ud2\n"
    ".size _start, .-_start\n"
);
