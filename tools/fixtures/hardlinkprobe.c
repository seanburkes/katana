/* Ring-3 hard-link syscall probe.
 * Exercises SYS_LINK, shared data/truncation across aliases, rename/unlink
 * lifecycle, symlink-source following, error errnos, and EFAULT copies. */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE   1
#define SYS_EXIT    2
#define SYS_OPEN    6
#define SYS_READ    7
#define SYS_CLOSE   8
#define SYS_STAT    9
#define SYS_FWRITE 13
#define SYS_SEEK   14
#define SYS_MKDIR  15
#define SYS_UNLINK 16
#define SYS_RENAME 34
#define SYS_RMDIR  35
#define SYS_SYMLINK 36
#define SYS_LSTAT  38
#define SYS_LINK   39

#define O_WRONLY 1
#define O_RDWR   2
#define O_CREAT  4
#define O_TRUNC  8

#define ENOENT 2
#define EPERM 13
#define EFAULT 14
#define EEXIST 17
#define ENOTDIR 20
#define EISDIR 21
#define EINVAL 22
#define EROFS 30
#define ENAMETOOLONG 36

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
    write_str("HARDLINKPROBE: bad step ");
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

static i64 writen(i64 fd, const char *buf, u64 len) {
    return syscall3(SYS_FWRITE, (u64)fd, (u64)buf, len);
}

static i64 readn(i64 fd, u8 *buf, u64 len) {
    return syscall3(SYS_READ, (u64)fd, (u64)buf, len);
}

static i64 seek3(i64 fd, i64 off, u64 whence) {
    return syscall3(SYS_SEEK, (u64)fd, (u64)off, whence);
}

static i64 write_new(const char *path, const char *data, u64 len) {
    i64 fd = open3(path, O_WRONLY | O_CREAT | O_TRUNC);
    if (fd < 3) return fd;
    i64 w = writen(fd, data, len);
    close1(fd);
    return w == (i64)len ? 0 : -5;
}

static i64 link2(const char *oldp, const char *newp) {
    return syscall3(SYS_LINK, (u64)oldp, (u64)newp, 0);
}

static i64 stat2(const char *p, u8 *wire) {
    return syscall3(SYS_STAT, (u64)p, (u64)wire, 0);
}

static i64 lstat2(const char *p, u8 *wire) {
    return syscall3(SYS_LSTAT, (u64)p, (u64)wire, 0);
}

static i64 check_read(const char *path, const char *expected) {
    u8 buf[32];
    i64 fd = open3(path, 0);
    if (fd < 3) return fd;
    i64 n = readn(fd, buf, sizeof(buf));
    close1(fd);
    if (n != (i64)slen(expected)) return -5;
    if (!bytes_eq(buf, expected, (u64)n)) return -5;
    return 0;
}

static u64 get64(const u8 *p) {
    u64 v = 0;
    for (int i = 0; i < 8; i++) v |= ((u64)p[i]) << (i * 8);
    return v;
}

void _start(void) {
    u8 wire[64];
    u8 wire2[64];
    i64 fd;
    char longp[64];
    int lp = 0;

    CHECK(mkdir1("/hlp") == 0, 1);
    CHECK(write_new("/hlp/a.txt", "alpha", 5) == 0, 2);
    CHECK(link2("/hlp/a.txt", "/hlp/b.txt") == 0, 3);
    CHECK(check_read("/hlp/b.txt", "alpha") == 0, 4);
    CHECK(stat2("/hlp/b.txt", wire) == 0, 5);
    CHECK(stat2("/hlp/a.txt", wire2) == 0, 6);
    CHECK(get64(wire) == 1 && get64(wire + 8) == 5, 7);
    CHECK(get64(wire2) == 1 && get64(wire2 + 8) == 5, 8);

    /* Writes and truncation through one name are visible through all. */
    fd = open3("/hlp/b.txt", O_RDWR);
    CHECK(fd >= 3, 9);
    CHECK(seek3(fd, 0, 2) == 5, 10);
    CHECK(writen(fd, "!", 1) == 1, 11);
    CHECK(close1(fd) == 0, 12);
    CHECK(check_read("/hlp/a.txt", "alpha!") == 0, 13);
    fd = open3("/hlp/a.txt", O_WRONLY | O_TRUNC);
    CHECK(fd >= 3, 14);
    CHECK(close1(fd) == 0, 15);
    CHECK(stat2("/hlp/b.txt", wire) == 0 && get64(wire + 8) == 0, 16);
    fd = open3("/hlp/a.txt", O_WRONLY);
    CHECK(fd >= 3, 17);
    CHECK(writen(fd, "beta", 4) == 4, 18);
    CHECK(close1(fd) == 0, 19);
    CHECK(check_read("/hlp/b.txt", "beta") == 0, 20);

    /* Three links; same-inode rename is a no-op and rename moves only one name. */
    CHECK(link2("/hlp/b.txt", "/hlp/c.txt") == 0, 21);
    CHECK(check_read("/hlp/c.txt", "beta") == 0, 22);
    CHECK(syscall3(SYS_RENAME, (u64)"/hlp/a.txt", (u64)"/hlp/b.txt", 0) == 0,
          23);
    CHECK(check_read("/hlp/a.txt", "beta") == 0, 24);
    CHECK(check_read("/hlp/b.txt", "beta") == 0, 25);
    CHECK(syscall3(SYS_RENAME, (u64)"/hlp/c.txt", (u64)"/hlp/d.txt", 0) == 0,
          26);
    CHECK(open3("/hlp/c.txt", 0) == -ENOENT, 27);
    CHECK(check_read("/hlp/d.txt", "beta") == 0, 28);
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/b.txt", 0, 0) == 0, 29);
    CHECK(check_read("/hlp/a.txt", "beta") == 0, 30);
    CHECK(check_read("/hlp/d.txt", "beta") == 0, 31);
    CHECK(open3("/hlp/b.txt", 0) == -ENOENT, 32);

    /* Last-name unlink while an open descriptor keeps the extent alive. */
    fd = open3("/hlp/a.txt", O_RDWR);
    CHECK(fd >= 3, 33);
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/a.txt", 0, 0) == 0, 34);
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/d.txt", 0, 0) == 0, 35);
    CHECK(open3("/hlp/a.txt", 0) == -ENOENT, 36);
    CHECK(open3("/hlp/d.txt", 0) == -ENOENT, 37);
    CHECK(seek3(fd, 0, 0) == 0, 38);
    CHECK(writen(fd, "Z", 1) == 1, 39);
    CHECK(close1(fd) == 0, 40);

    /* Error matrix and symlink-source following. */
    CHECK(write_new("/hlp/file.txt", "file", 4) == 0, 41);
    CHECK(link2("/missing", "/hlp/x") == -ENOENT, 42);
    CHECK(link2("/hlp/file.txt", "/missing/x") == -ENOENT, 43);
    CHECK(link2("/hlp", "/hlp/dirhard") == -EPERM, 44);
    CHECK(link2("/data/hello.txt", "/hlp/ro") == -EROFS, 45);
    CHECK(link2("/hlp/file.txt", "/hlp/file.txt") == -EEXIST, 46);
    CHECK(write_new("/hlp/exists.txt", "e", 1) == 0, 47);
    CHECK(link2("/hlp/file.txt", "/hlp/exists.txt") == -EEXIST, 48);
    CHECK(link2("/hlp/file.txt", "/hlp/file.txt/child") == -ENOTDIR, 49);
    CHECK(syscall3(SYS_SYMLINK, (u64)"file.txt", (u64)"/hlp/sym", 0) == 0, 50);
    CHECK(link2("/hlp/sym", "/hlp/symhard") == 0, 51);
    CHECK(check_read("/hlp/symhard", "file") == 0, 52);
    CHECK(lstat2("/hlp/symhard", wire) == 0, 53);
    CHECK(get64(wire) == 1 && get64(wire + 8) == 4, 54);
    CHECK(syscall3(SYS_SYMLINK, (u64)"missing", (u64)"/hlp/dsym", 0) == 0,
          55);
    CHECK(link2("/hlp/dsym", "/hlp/dhard") == -ENOENT, 56);
    CHECK(link2("/hlp/file.txt", "/hlp/dsym") == -EEXIST, 57);
    const char *prefix = "/hlp/";
    while (prefix[lp] != '\0') {
        longp[lp] = prefix[lp];
        lp++;
    }
    for (int i = 0; i < 36; i++) longp[lp++] = 'q';
    longp[lp] = '\0';
    CHECK(link2("/hlp/file.txt", longp) == -ENAMETOOLONG, 58);
    CHECK(syscall3(SYS_LINK, 0x0000008000100000UL, (u64)"/hlp/bad", 0) ==
          -EFAULT, 59);
    CHECK(syscall3(SYS_LINK, (u64)"/hlp/file.txt",
                   0x0000008000100000UL, 0) == -EFAULT, 60);

    /* Cleanup. */
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/file.txt", 0, 0) == 0, 61);
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/exists.txt", 0, 0) == 0, 62);
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/sym", 0, 0) == 0, 63);
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/symhard", 0, 0) == 0, 64);
    CHECK(syscall3(SYS_UNLINK, (u64)"/hlp/dsym", 0, 0) == 0, 65);
    CHECK(syscall3(SYS_RMDIR, (u64)"/hlp", 0, 0) == 0, 66);

    write_str("HARDLINKPROBE: ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}
