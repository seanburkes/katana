/* Ring-3 writable-filesystem syscall probe.
 * Exercises open flags, write/seek/read, mkdir, unlink lifetime, and errors. */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE   1
#define SYS_EXIT    2
#define SYS_OPEN    6
#define SYS_READ    7
#define SYS_CLOSE   8
#define SYS_FWRITE 13
#define SYS_SEEK   14
#define SYS_MKDIR  15
#define SYS_UNLINK 16

#define O_WRONLY 1
#define O_RDWR   2
#define O_CREAT  4
#define O_TRUNC  8

#define EBADF     9
#define EFAULT   14
#define EEXIST   17
#define ENOTDIR  20
#define EISDIR   21
#define EINVAL   22
#define EROFS    30

static i64 syscall3(u64 number, u64 a, u64 b, u64 c) {
    i64 ret;
    __asm__ volatile ("int $0x80"
        : "=a"(ret)
        : "a"(number), "D"(a), "S"(b), "d"(c)
        : "rcx", "r11", "memory");
    return ret;
}

static u64 slen(const char *s) {
    u64 n = 0;
    while (s[n] != '\0') n++;
    return n;
}

static void write_str(const char *s) {
    syscall3(SYS_WRITE, (u64)s, slen(s), 0);
}

static void write_u64(u64 value) {
    char digits[24];
    int n = 0;
    if (value == 0) {
        write_str("0");
        return;
    }
    while (value > 0) {
        digits[n++] = (char)('0' + (value % 10));
        value /= 10;
    }
    char out[24];
    for (int i = 0; i < n; i++) out[i] = digits[n - 1 - i];
    syscall3(SYS_WRITE, (u64)out, (u64)n, 0);
}

static int bytes_eq(const u8 *a, const char *b, u64 n) {
    for (u64 i = 0; i < n; i++) {
        if (a[i] != (u8)b[i]) return 0;
    }
    return 1;
}

static void fail(int step) {
    write_str("FS2: probe bad step ");
    write_u64((u64)step);
    write_str("\n");
    syscall3(SYS_EXIT, 94, 0, 0);
    for (;;) { }
}

#define CHECK(cond, step) do { if (!(cond)) fail(step); } while (0)

void _start(void) {
    u8 buf[64];
    i64 fd, fd2, n;

    /* create + write + seek + read + close */
    fd = syscall3(SYS_OPEN, (u64)"/probe", O_RDWR | O_CREAT | O_TRUNC, 0);
    CHECK(fd >= 3, 1);
    CHECK(syscall3(SYS_FWRITE, (u64)fd, (u64)"abcdef", 6) == 6, 2);
    CHECK(syscall3(SYS_SEEK, (u64)fd, 0, 0) == 0, 3);
    n = syscall3(SYS_READ, (u64)fd, (u64)buf, 6);
    CHECK(n == 6 && bytes_eq(buf, "abcdef", 6), 4);
    CHECK(syscall3(SYS_SEEK, (u64)fd, 2, 0) == 2, 5);
    CHECK(syscall3(SYS_FWRITE, (u64)fd, (u64)"XY", 2) == 2, 6);
    CHECK(syscall3(SYS_SEEK, (u64)fd, 0, 0) == 0, 7);
    n = syscall3(SYS_READ, (u64)fd, (u64)buf, 8);
    CHECK(n == 6 && bytes_eq(buf, "abXYef", 6), 8);
    CHECK(syscall3(SYS_CLOSE, (u64)fd, 0, 0) == 0, 9);

    /* unlink while open keeps data alive until last close */
    fd = syscall3(SYS_OPEN, (u64)"/probe", O_RDWR, 0);
    CHECK(fd >= 3, 10);
    fd2 = syscall3(SYS_OPEN, (u64)"/probe", 0, 0);
    CHECK(fd2 >= 3, 11);
    CHECK(syscall3(SYS_UNLINK, (u64)"/probe", 0, 0) == 0, 12);
    CHECK(syscall3(SYS_OPEN, (u64)"/probe", 0, 0) == -2, 13);
    CHECK(syscall3(SYS_SEEK, (u64)fd, 6, 0) == 6, 14);
    CHECK(syscall3(SYS_FWRITE, (u64)fd, (u64)"Z", 1) == 1, 15);
    CHECK(syscall3(SYS_SEEK, (u64)fd, 0, 0) == 0, 16);
    n = syscall3(SYS_READ, (u64)fd, (u64)buf, 8);
    CHECK(n == 7 && bytes_eq(buf, "abXYefZ", 7), 17);
    n = syscall3(SYS_READ, (u64)fd2, (u64)buf, 8);
    CHECK(n == 7 && bytes_eq(buf, "abXYefZ", 7), 18);
    CHECK(syscall3(SYS_CLOSE, (u64)fd, 0, 0) == 0, 19);
    CHECK(syscall3(SYS_SEEK, (u64)fd2, 0, 0) == 0, 20);
    n = syscall3(SYS_READ, (u64)fd2, (u64)buf, 8);
    CHECK(n == 7 && bytes_eq(buf, "abXYefZ", 7), 21);
    CHECK(syscall3(SYS_CLOSE, (u64)fd2, 0, 0) == 0, 22);
    CHECK(syscall3(SYS_OPEN, (u64)"/probe", 0, 0) == -2, 23);

    /* mkdir and error paths */
    CHECK(syscall3(SYS_MKDIR, (u64)"/pdir", 0, 0) == 0, 24);
    CHECK(syscall3(SYS_MKDIR, (u64)"/pdir", 0, 0) == -EEXIST, 25);
    CHECK(syscall3(SYS_OPEN, (u64)"/pdir", O_WRONLY, 0) == -EISDIR, 26);
    CHECK(syscall3(SYS_UNLINK, (u64)"/pdir", 0, 0) == -EISDIR, 27);
    CHECK(syscall3(SYS_UNLINK, (u64)"/nope", 0, 0) == -2, 28);
    CHECK(syscall3(SYS_OPEN, (u64)"/data/hello.txt", O_WRONLY, 0) == -EROFS,
          29);
    CHECK(syscall3(SYS_UNLINK, (u64)"/data/hello.txt", 0, 0) == -EROFS, 30);
    CHECK(syscall3(SYS_OPEN, (u64)"/pdir", 64, 0) == -EINVAL, 31);

    /* descriptor access and fault checks */
    fd = syscall3(SYS_OPEN, (u64)"/data/hello.txt", 0, 0);
    CHECK(fd >= 3, 32);
    CHECK(syscall3(SYS_FWRITE, (u64)fd, (u64)"x", 1) == -EBADF, 33);
    CHECK(syscall3(SYS_FWRITE, (u64)fd, 1, 1) == -EFAULT, 34);
    CHECK(syscall3(SYS_SEEK, (u64)fd, 0, 9) == -EINVAL, 35);
    CHECK(syscall3(SYS_CLOSE, (u64)fd, 0, 0) == 0, 36);

    fd = syscall3(SYS_OPEN, (u64)"/pdir", 0, 0);
    CHECK(fd >= 3, 37);
    CHECK(syscall3(SYS_SEEK, (u64)fd, 0, 0) == -EISDIR, 38);
    CHECK(syscall3(SYS_CLOSE, (u64)fd, 0, 0) == 0, 39);
    CHECK(syscall3(SYS_MKDIR, (u64)"/pdir/sub", 0, 0) == 0, 40);

    fd = syscall3(SYS_OPEN, (u64)"/pdir/fault", O_RDWR | O_CREAT | O_TRUNC, 0);
    CHECK(fd >= 3, 41);
    CHECK(syscall3(SYS_FWRITE, (u64)fd, 1, 1) == -EFAULT, 42);
    CHECK(syscall3(SYS_CLOSE, (u64)fd, 0, 0) == 0, 43);
    CHECK(syscall3(SYS_UNLINK, (u64)"/pdir/fault", 0, 0) == 0, 44);

    write_str("FS2: probe ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}
