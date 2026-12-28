/* Freestanding pipes / fcntl / O_CLOEXEC probe.
 *
 * Runs from the initramfs as /bin/pipeprobe. Modes (argv[0]):
 *   default   - run the pipe, fcntl, O_CLOEXEC, and fork blocking tests
 *   checkexec - entered by SYS_EXEC from O_CLOEXEC test: fd 3 must be closed
 *               and fd 4 must still refer to the inherited file
 *   catstdin  - copy stdin (fd 0) to stdout (fd 1), used for shell `<` tests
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
#define SYS_PIPE   21
#define SYS_FCNTL  22

#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 4
#define O_TRUNC 8
#define O_CLOEXEC 16
#define O_NONBLOCK 32

#define F_DUPFD 0
#define F_GETFD 1
#define F_SETFD 2
#define F_GETFL 3
#define F_SETFL 4
#define F_DUPFD_CLOEXEC 5
#define FD_CLOEXEC 1

#define EBADF  9
#define EAGAIN 11
#define EINVAL 22
#define EMFILE 24
#define EEXIST 17
#define EPIPE  32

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

__attribute__((noinline)) static void write_err(const char *s) {
    syscall3(SYS_FWRITE, 2, (u64)s, slen(s));
}

__attribute__((noinline)) static void write_str(const char *s) {
    syscall3(SYS_WRITE, (u64)s, slen(s), 0);
}

static void write_char_fd2(char c) {
    syscall3(SYS_FWRITE, 2, (u64)&c, 1);
}

__attribute__((noinline)) static void fail(int step) {
    write_err("PIPE: probe bad step ");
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
    while (n > 0) write_char_fd2(digits[--n]);
    write_char_fd2('\n');
    syscall3(SYS_EXIT, 90, 0, 0);
    for (;;) { }
}

__attribute__((noinline)) static void expect_eq(i64 got, i64 want, int step) {
    if (got != want) fail(step);
}

static i64 write_all(int fd, const u8 *buf, u64 len) {
    u64 off = 0;
    while (off < len) {
        i64 n = syscall3(SYS_FWRITE, (u64)fd, (u64)(buf + off), len - off);
        if (n <= 0) return n;
        off += (u64)n;
    }
    return (i64)off;
}

static i64 read_exact(int fd, u8 *buf, u64 len) {
    u64 off = 0;
    while (off < len) {
        i64 n = syscall3(SYS_READ, (u64)fd, (u64)(buf + off), len - off);
        if (n <= 0) return n;
        off += (u64)n;
    }
    return (i64)off;
}

static int make_pipe(int out[2]) {
    u64 fds[2];
    fds[0] = 0;
    fds[1] = 0;
    i64 r = syscall3(SYS_PIPE, (u64)fds, 0, 0);
    if (r < 0) return (int)r;
    out[0] = (int)fds[0];
    out[1] = (int)fds[1];
    return 0;
}

static void test_basic(void) {
    int fds[2];
    expect_eq(make_pipe(fds), 0, 1);
    expect_eq(fds[0], 3, 2);
    expect_eq(fds[1], 4, 3);
    expect_eq(syscall3(SYS_FWRITE, (u64)fds[1], (u64)"hello", 5), 5, 4);
    char buf[8];
    expect_eq(syscall3(SYS_READ, (u64)fds[0], (u64)buf, 5), 5, 5);
    for (int i = 0; i < 5; i++) {
        if (buf[i] != "hello"[i]) fail(6);
    }
    expect_eq(syscall3(SYS_READ, (u64)fds[1], (u64)buf, 1), -EBADF, 7);
    expect_eq(syscall3(SYS_FWRITE, (u64)fds[0], (u64)"x", 1), -EBADF, 8);
    expect_eq(syscall3(SYS_SEEK, (u64)fds[0], 0, 0), -EINVAL, 9);
    expect_eq(syscall3(SYS_GETDENTS, (u64)fds[0], (u64)buf, 1),
              -EINVAL, 10);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[0], 0, 0), 0, 11);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[1], 0, 0), 0, 12);

    /* EOF after the last write descriptor closes. */
    expect_eq(make_pipe(fds), 0, 13);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[1], 0, 0), 0, 14);
    expect_eq(syscall3(SYS_READ, (u64)fds[0], (u64)buf, 1), 0, 15);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[0], 0, 0), 0, 16);

    /* EPIPE after the last read descriptor closes. */
    expect_eq(make_pipe(fds), 0, 17);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[0], 0, 0), 0, 18);
    expect_eq(syscall3(SYS_FWRITE, (u64)fds[1], (u64)"x", 1), -EPIPE, 19);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[1], 0, 0), 0, 20);

    /* A duplicated write descriptor delays EOF until the last alias closes. */
    expect_eq(make_pipe(fds), 0, 21);
    i64 wdup = syscall3(SYS_DUP, (u64)fds[1], 0, 0);
    expect_eq(wdup, 5, 22);
    expect_eq(syscall3(SYS_FCNTL, (u64)fds[0], F_SETFL, O_NONBLOCK), 0, 23);
    expect_eq(syscall3(SYS_FWRITE, (u64)fds[1], (u64)"A", 1), 1, 24);
    expect_eq(syscall3(SYS_READ, (u64)fds[0], (u64)buf, 2), 1, 25);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[1], 0, 0), 0, 26);
    expect_eq(syscall3(SYS_READ, (u64)fds[0], (u64)buf, 2), -EAGAIN, 27);
    expect_eq(syscall3(SYS_CLOSE, (u64)wdup, 0, 0), 0, 28);
    expect_eq(syscall3(SYS_READ, (u64)fds[0], (u64)buf, 2), 0, 29);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[0], 0, 0), 0, 30);
    write_str("PIPE: basic ok\n");
}

static void test_fcntl(void) {
    int fds[2];
    expect_eq(make_pipe(fds), 0, 31);
    expect_eq(syscall3(SYS_FCNTL, (u64)fds[0], F_GETFL, 0), 0, 32);
    expect_eq(syscall3(SYS_FCNTL, (u64)fds[1], F_GETFL, 0), O_WRONLY, 33);
    expect_eq(syscall3(SYS_FCNTL, (u64)fds[1], F_SETFL, O_NONBLOCK), 0, 34);
    expect_eq(syscall3(SYS_FCNTL, (u64)fds[1], F_GETFL, 0),
              O_WRONLY | O_NONBLOCK, 35);
    u8 buf[256];
    for (int i = 0; i < 256; i++) buf[i] = (u8)i;
    for (int i = 0; i < 4; i++) {
        expect_eq(syscall3(SYS_FWRITE, (u64)fds[1], (u64)buf, 256), 256,
                  40 + i);
    }
    /* PipeBufferSize is 1024; the next nonblocking write must report EAGAIN. */
    expect_eq(syscall3(SYS_FWRITE, (u64)fds[1], (u64)buf, 256), -EAGAIN, 44);
    expect_eq(syscall3(SYS_FCNTL, (u64)fds[0], F_SETFL, O_NONBLOCK), 0, 45);
    for (int i = 0; i < 4; i++) {
        expect_eq(syscall3(SYS_READ, (u64)fds[0], (u64)buf, 256), 256,
                  46 + i);
        for (int k = 0; k < 256; k++) {
            if (buf[k] != (u8)k) fail(50);
        }
    }
    expect_eq(syscall3(SYS_READ, (u64)fds[0], (u64)buf, 1), -EAGAIN, 51);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[0], 0, 0), 0, 52);
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[1], 0, 0), 0, 53);

    i64 fd = syscall3(SYS_OPEN, (u64)"/work/fcntl_probe",
                      O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0);
    expect_eq(fd, 3, 54);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_GETFD, 0), FD_CLOEXEC, 55);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_SETFD, 0), 0, 56);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_GETFD, 0), 0, 57);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_SETFD, FD_CLOEXEC), 0, 58);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_GETFD, 0), FD_CLOEXEC, 59);
    i64 d1 = syscall3(SYS_DUP, (u64)fd, 0, 0);
    expect_eq(d1, 4, 60);
    expect_eq(syscall3(SYS_FCNTL, (u64)d1, F_GETFD, 0), 0, 61);
    i64 d2 = syscall3(SYS_FCNTL, (u64)fd, F_DUPFD, 5);
    expect_eq(d2, 5, 62);
    expect_eq(syscall3(SYS_FCNTL, (u64)d2, F_GETFD, 0), 0, 63);
    i64 d3 = syscall3(SYS_FCNTL, (u64)fd, F_DUPFD_CLOEXEC, 6);
    expect_eq(d3, 6, 64);
    expect_eq(syscall3(SYS_FCNTL, (u64)d3, F_GETFD, 0), FD_CLOEXEC, 65);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_GETFL, 0), O_RDWR, 66);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_SETFL, O_NONBLOCK), 0, 67);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_GETFL, 0),
              O_RDWR | O_NONBLOCK, 68);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_SETFL, O_RDWR), 0, 69);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_GETFL, 0), O_RDWR, 70);
    expect_eq(syscall3(SYS_FCNTL, 99, F_GETFD, 0), -EBADF, 71);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, 99, 0), -EINVAL, 72);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_SETFD, 2), -EINVAL, 73);
    expect_eq(syscall3(SYS_FCNTL, (u64)fd, F_DUPFD, 8), -EINVAL, 74);
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 75);
    expect_eq(syscall3(SYS_CLOSE, (u64)d1, 0, 0), 0, 76);
    expect_eq(syscall3(SYS_CLOSE, (u64)d2, 0, 0), 0, 77);
    expect_eq(syscall3(SYS_CLOSE, (u64)d3, 0, 0), 0, 78);
    expect_eq(syscall3(SYS_UNLINK, (u64)"/work/fcntl_probe", 0, 0), 0, 79);
    write_str("PIPE: fcntl ok\n");
}

static void test_cloexec_exec(void) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    expect_eq(pid >= 0, 1, 80);
    if (pid == 0) {
        i64 fd = syscall3(SYS_OPEN, (u64)"/work/coexec",
                          O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0);
        if (fd != 3) fail(81);
        i64 keep = syscall3(SYS_OPEN, (u64)"/work/cokeep",
                            O_RDWR | O_CREAT | O_TRUNC, 0);
        if (keep != 4) fail(82);
        if (write_all(4, (const u8 *)"KEEP", 4) != 4) fail(83);
        if (syscall3(SYS_SEEK, 4, 0, 0) != 0) fail(84);
        char *args[1];
        args[0] = (char *)"checkexec";
        syscall3(SYS_EXEC, (u64)"/bin/pipeprobe", (u64)args, 1);
        write_err("PIPE: exec failed\n");
        syscall3(SYS_EXIT, 99, 0, 0);
        for (;;) { }
    }
    u64 status = 0;
    expect_eq(syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0), pid, 85);
    expect_eq((i64)status, 0, 86);
    i64 fd = syscall3(SYS_OPEN, (u64)"/work/cokeep", 0, 0);
    expect_eq(fd, 3, 87);
    char buf[4];
    expect_eq(read_exact((int)fd, (u8 *)buf, 4), 4, 88);
    for (int i = 0; i < 4; i++) {
        if (buf[i] != "DONE"[i]) fail(89);
    }
    expect_eq(syscall3(SYS_CLOSE, (u64)fd, 0, 0), 0, 90);
    write_str("PIPE: cloexec ok\n");
}

static void test_fork_blocking(void) {
    int fds[2];
    expect_eq(make_pipe(fds), 0, 100);
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    expect_eq(pid >= 0, 1, 101);
    if (pid == 0) {
        if (syscall3(SYS_CLOSE, (u64)fds[1], 0, 0) != 0) fail(102);
        u8 buf[128];
        u64 count = 0;
        u64 sum = 0;
        for (;;) {
            i64 n = syscall3(SYS_READ, (u64)fds[0], (u64)buf, sizeof(buf));
            if (n < 0) fail(103);
            if (n == 0) break;
            for (i64 i = 0; i < n; i++) sum += buf[i];
            count += (u64)n;
        }
        if (syscall3(SYS_CLOSE, (u64)fds[0], 0, 0) != 0) fail(104);
        if (count != 4096) fail(105);
        if (sum != 522240) fail(106);
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    if (syscall3(SYS_CLOSE, (u64)fds[0], 0, 0) != 0) fail(107);
    u8 chunk[256];
    for (u64 off = 0; off < 4096; off += 256) {
        for (int i = 0; i < 256; i++) chunk[i] = (u8)((off + (u64)i) & 0xFF);
        if (write_all(fds[1], chunk, 256) != 256) fail(108);
    }
    expect_eq(syscall3(SYS_CLOSE, (u64)fds[1], 0, 0), 0, 109);
    u64 status = 0;
    expect_eq(syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0), pid, 110);
    expect_eq((i64)status, 0, 111);
    write_str("PIPE: blocking ok\n");
}

static void test_exhaustion(void) {
    int p1[2];
    int p2[2];
    int p3[2];
    expect_eq(make_pipe(p1), 0, 120);
    expect_eq(make_pipe(p2), 0, 121);
    expect_eq(make_pipe(p3), -EMFILE, 122);
    expect_eq(syscall3(SYS_CLOSE, (u64)p1[0], 0, 0), 0, 123);
    expect_eq(syscall3(SYS_CLOSE, (u64)p1[1], 0, 0), 0, 124);
    expect_eq(syscall3(SYS_CLOSE, (u64)p2[0], 0, 0), 0, 125);
    expect_eq(syscall3(SYS_CLOSE, (u64)p2[1], 0, 0), 0, 126);
    expect_eq(make_pipe(p3), 0, 127);
    expect_eq(syscall3(SYS_CLOSE, (u64)p3[0], 0, 0), 0, 128);
    expect_eq(syscall3(SYS_CLOSE, (u64)p3[1], 0, 0), 0, 129);
    write_str("PIPE: exhaustion ok\n");
}

static void run_checkexec(void) {
    expect_eq(syscall3(SYS_FCNTL, 3, F_GETFD, 0), -EBADF, 200);
    expect_eq(syscall3(SYS_FWRITE, 3, (u64)"x", 1), -EBADF, 201);
    u8 buf[4];
    expect_eq(read_exact(4, buf, 4), 4, 202);
    for (int i = 0; i < 4; i++) {
        if (buf[i] != "KEEP"[i]) fail(203);
    }
    expect_eq(syscall3(SYS_SEEK, 4, 0, 0), 0, 204);
    expect_eq(write_all(4, (const u8 *)"DONE", 4), 4, 205);
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

static void run_catstdin(void) {
    u8 buf[256];
    for (;;) {
        i64 n = syscall3(SYS_READ, 0, (u64)buf, sizeof(buf));
        if (n < 0) fail(300);
        if (n == 0) break;
        if (write_all(1, buf, (u64)n) != n) fail(301);
    }
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    u64 argc = sp[0];
    char **argv = (char **)(sp + 1);
    if (argc >= 1 && str_eq(argv[0], "checkexec")) {
        run_checkexec();
    }
    if (argc >= 1 && str_eq(argv[0], "catstdin")) {
        run_catstdin();
    }
    i64 mk = syscall3(SYS_MKDIR, (u64)"/work", 0, 0);
    if (mk != 0 && mk != -EEXIST) fail(1);
    test_basic();
    test_fcntl();
    test_cloexec_exec();
    test_fork_blocking();
    test_exhaustion();
    write_str("PIPE: probe ok\n");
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
