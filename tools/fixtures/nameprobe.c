/* Ring-3 rename/rmdir syscall probe.
 * Exercises SYS_RENAME and SYS_RMDIR, open-handle identity across rename and
 * atomic replacement, directory subtree rename, error errnos, and EFAULT. */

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
#define SYS_RENAME 34
#define SYS_RMDIR  35

#define O_WRONLY 1
#define O_RDWR   2
#define O_CREAT  4
#define O_TRUNC  8

#define ENOENT    2
#define ENOTDIR  20
#define EISDIR   21
#define EINVAL   22
#define EFAULT   14
#define ENOTEMPTY 39

static i64 syscall3(u64 number, u64 a, u64 b, u64 c) {
    i64 ret;
    __asm__ volatile ("syscall"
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
    write_str("NAMEPROBE: bad step ");
    write_u64((u64)step);
    write_str("\n");
    syscall3(SYS_EXIT, 95, 0, 0);
    for (;;) { }
}

#define CHECK(cond, step) do { if (!(cond)) fail(step); } while (0)

static i64 mkdir1(const char *p) {
    return syscall3(SYS_MKDIR, (u64)p, 0, 0);
}

static i64 open3(const char *p, u64 flags) {
    return syscall3(SYS_OPEN, (u64)p, flags, 0);
}

static i64 close1(i64 fd) {
    return syscall3(SYS_CLOSE, (u64)fd, 0, 0);
}

static i64 seek0(i64 fd) {
    return syscall3(SYS_SEEK, (u64)fd, 0, 0);
}

static i64 readn(i64 fd, u8 *buf, u64 len) {
    return syscall3(SYS_READ, (u64)fd, (u64)buf, len);
}

static i64 writen(i64 fd, const char *buf, u64 len) {
    return syscall3(SYS_FWRITE, (u64)fd, (u64)buf, len);
}

static i64 rename2(const char *oldp, const char *newp) {
    return syscall3(SYS_RENAME, (u64)oldp, (u64)newp, 0);
}

static i64 rmdir1(const char *p) {
    return syscall3(SYS_RMDIR, (u64)p, 0, 0);
}

void _start(void) {
    u8 buf[64];
    i64 fd, fd_dest, n;

    CHECK(mkdir1("/np_a") == 0, 1);
    CHECK(mkdir1("/np_b") == 0, 2);

    fd = open3("/np_a/old.txt", O_RDWR | O_CREAT | O_TRUNC);
    CHECK(fd >= 3, 3);
    CHECK(writen(fd, "data", 4) == 4, 4);
    CHECK(close1(fd) == 0, 5);

    /* Keep a handle open across a rename, then read through it. */
    fd = open3("/np_a/old.txt", O_RDWR);
    CHECK(fd >= 3, 6);
    CHECK(rename2("/np_a/old.txt", "/np_a/new.txt") == 0, 7);
    CHECK(open3("/np_a/old.txt", 0) == -ENOENT, 8);
    CHECK(seek0(fd) == 0, 9);
    n = readn(fd, buf, 4);
    CHECK(n == 4 && bytes_eq(buf, "data", 4), 10);

    /* Atomically replace another open file; both handles keep their data. */
    fd_dest = open3("/np_b/old.txt", O_RDWR | O_CREAT | O_TRUNC);
    CHECK(fd_dest >= 3, 11);
    CHECK(writen(fd_dest, "orig", 4) == 4, 12);
    CHECK(close1(fd_dest) == 0, 13);
    fd_dest = open3("/np_b/old.txt", 0);
    CHECK(fd_dest >= 3, 14);
    CHECK(rename2("/np_a/new.txt", "/np_b/old.txt") == 0, 15);
    CHECK(seek0(fd) == 0, 16);
    n = readn(fd, buf, 4);
    CHECK(n == 4 && bytes_eq(buf, "data", 4), 17);
    CHECK(seek0(fd_dest) == 0, 18);
    n = readn(fd_dest, buf, 4);
    CHECK(n == 4 && bytes_eq(buf, "orig", 4), 19);
    CHECK(close1(fd) == 0, 20);
    CHECK(close1(fd_dest) == 0, 21);

    fd = open3("/np_b/old.txt", 0);
    CHECK(fd >= 3, 22);
    n = readn(fd, buf, 4);
    CHECK(n == 4 && bytes_eq(buf, "data", 4), 23);
    CHECK(close1(fd) == 0, 24);

    /* Rename a directory with a descendant path. */
    CHECK(mkdir1("/np_a/sub") == 0, 25);
    fd = open3("/np_a/sub/deep", O_WRONLY | O_CREAT | O_TRUNC);
    CHECK(fd >= 3, 26);
    CHECK(writen(fd, "deep", 4) == 4, 27);
    CHECK(close1(fd) == 0, 28);
    CHECK(rename2("/np_a", "/np_moved") == 0, 29);
    CHECK(open3("/np_a/sub/deep", 0) == -ENOENT, 30);
    fd = open3("/np_moved/sub/deep", 0);
    CHECK(fd >= 3, 31);
    n = readn(fd, buf, 4);
    CHECK(n == 4 && bytes_eq(buf, "deep", 4), 32);
    CHECK(close1(fd) == 0, 33);

    /* Error errnos and invalid user pointers. */
    CHECK(rename2("/missing", "/x") == -ENOENT, 34);
    CHECK(rename2("/np_moved", "/np_moved/sub/x") == -EINVAL, 35);
    CHECK(rename2("/np_b/old.txt", "/np_moved") == -EISDIR, 36);
    CHECK(rename2("/np_moved", "/np_b/old.txt") == -ENOTDIR, 37);
    CHECK(rename2("/np_moved", "/np_b") == -ENOTEMPTY, 38);
    CHECK(rmdir1("/np_moved") == -ENOTEMPTY, 39);
    CHECK(rmdir1("/np_b/old.txt") == -ENOTDIR, 40);
    CHECK(rmdir1("/missing") == -ENOENT, 41);
    CHECK(rmdir1("/") == -EINVAL, 42);
    CHECK(syscall3(SYS_RENAME, 0x0000008000100000UL, (u64)"/x", 0) ==
          -EFAULT, 43);
    CHECK(syscall3(SYS_RMDIR, 0x0000008000100000UL, 0, 0) == -EFAULT, 44);

    CHECK(mkdir1("/np_empty") == 0, 45);
    CHECK(rmdir1("/np_empty") == 0, 46);
    CHECK(open3("/np_empty", 0) == -ENOENT, 47);

    /* Clean up so kernel persistence checks see only their own state. */
    CHECK(syscall3(SYS_UNLINK, (u64)"/np_b/old.txt", 0, 0) == 0, 48);
    CHECK(rmdir1("/np_b") == 0, 49);
    CHECK(syscall3(SYS_UNLINK, (u64)"/np_moved/sub/deep", 0, 0) == 0, 50);
    CHECK(rmdir1("/np_moved/sub") == 0, 51);
    CHECK(rmdir1("/np_moved") == 0, 52);

    write_str("NAMEPROBE: ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}
