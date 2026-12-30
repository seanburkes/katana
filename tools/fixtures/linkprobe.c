/* Ring-3 symbolic-link syscall probe.
 * Exercises SYS_SYMLINK/SYS_READLINK/SYS_LSTAT, relative/absolute/intermediate
 * links, `..` after expansion, dangling links, loops, final no-follow rules,
 * and EFAULT copies. */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE    1
#define SYS_EXIT     2
#define SYS_OPEN     6
#define SYS_READ     7
#define SYS_CLOSE    8
#define SYS_STAT     9
#define SYS_FWRITE  13
#define SYS_MKDIR   15
#define SYS_UNLINK  16
#define SYS_RENAME  34
#define SYS_RMDIR   35
#define SYS_SYMLINK 36
#define SYS_READLINK 37
#define SYS_LSTAT   38

#define O_WRONLY 1
#define O_CREAT  4
#define O_TRUNC  8

#define ENOENT    2
#define EEXIST   17
#define ENOTDIR  20
#define EINVAL   22
#define EFAULT   14
#define ENOTEMPTY 39
#define ELOOP    40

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
    write_str("LINKPROBE: bad step ");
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

static i64 write_new(const char *path, const char *data, u64 len) {
    i64 fd = open3(path, O_WRONLY | O_CREAT | O_TRUNC);
    if (fd < 3) return fd;
    i64 w = writen(fd, data, len);
    close1(fd);
    return w == (i64)len ? 0 : -5;
}

static i64 symlink2(const char *target, const char *linkp) {
    return syscall3(SYS_SYMLINK, (u64)target, (u64)linkp, 0);
}

static i64 readlink3(const char *path, u8 *buf, u64 size) {
    return syscall3(SYS_READLINK, (u64)path, (u64)buf, size);
}

static i64 lstat2(const char *path, u8 *wire) {
    return syscall3(SYS_LSTAT, (u64)path, (u64)wire, 0);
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
    u8 buf[160];
    u8 wire[64];
    i64 n;

    CHECK(mkdir1("/lp_dir") == 0, 1);
    CHECK(write_new("/lp_dir/file.txt", "hello", 5) == 0, 2);

    /* Relative symlink, readlink, lstat, follow stat, and read. */
    CHECK(symlink2("file.txt", "/lp_dir/rel") == 0, 3);
    n = readlink3("/lp_dir/rel", buf, sizeof(buf));
    CHECK(n == 8 && bytes_eq(buf, "file.txt", 8), 4);
    CHECK(lstat2("/lp_dir/rel", wire) == 0, 5);
    CHECK(get64(wire) == 3 && get64(wire + 8) == 8, 6);
    CHECK(syscall3(SYS_STAT, (u64)"/lp_dir/rel", (u64)wire, 0) == 0, 7);
    CHECK(get64(wire) == 1 && get64(wire + 8) == 5, 8);
    CHECK(check_read("/lp_dir/rel", "hello") == 0, 9);

    /* Absolute symlink. */
    CHECK(symlink2("/lp_dir/file.txt", "/lp_abs") == 0, 10);
    CHECK(check_read("/lp_abs", "hello") == 0, 11);
    CHECK(lstat2("/lp_abs", wire) == 0, 12);
    CHECK(get64(wire) == 3 && get64(wire + 8) == slen("/lp_dir/file.txt"), 13);

    /* Intermediate directory symlink canonicalizes create/mkdir paths. */
    CHECK(symlink2("/lp_dir", "/lp_dir_link") == 0, 14);
    CHECK(mkdir1("/lp_dir_link/sub") == 0, 15);
    CHECK(write_new("/lp_dir_link/sub/x", "xdata", 5) == 0, 16);
    CHECK(check_read("/lp_dir/sub/x", "xdata") == 0, 17);
    CHECK(syscall3(SYS_RMDIR, (u64)"/lp_dir_link/sub", 0, 0) == -ENOTEMPTY,
          18);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_dir/sub/x", 0, 0) == 0, 19);
    CHECK(syscall3(SYS_RMDIR, (u64)"/lp_dir_link/sub", 0, 0) == 0, 20);

    /* Dangling symlink: lstat/readlink work, follow fails with ENOENT. */
    CHECK(symlink2("missing_target", "/lp_dangling") == 0, 21);
    CHECK(lstat2("/lp_dangling", wire) == 0, 22);
    CHECK(get64(wire) == 3 && get64(wire + 8) == slen("missing_target"), 23);
    CHECK(open3("/lp_dangling", 0) == -ENOENT, 24);

    /* Loop detection on follow, no-follow operations still work. */
    CHECK(symlink2("/lp_loopB", "/lp_loopA") == 0, 25);
    CHECK(symlink2("/lp_loopA", "/lp_loopB") == 0, 26);
    CHECK(open3("/lp_loopA", 0) == -ELOOP, 27);
    CHECK(lstat2("/lp_loopA", wire) == 0, 28);
    CHECK(get64(wire) == 3 && get64(wire + 8) == slen("/lp_loopB"), 29);
    n = readlink3("/lp_loopA", buf, sizeof(buf));
    CHECK(n == (i64)slen("/lp_loopB") &&
          bytes_eq(buf, "/lp_loopB", (u64)n), 30);

    /* `..` applies after symlink expansion, not lexical collapse. */
    CHECK(mkdir1("/lp_a") == 0, 31);
    CHECK(mkdir1("/lp_a/b") == 0, 32);
    CHECK(write_new("/lp_a/target.txt", "A", 1) == 0, 33);
    CHECK(write_new("/target.txt", "ROOT", 4) == 0, 34);
    CHECK(symlink2("/lp_a/b", "/lp_x") == 0, 35);
    CHECK(check_read("/lp_x/../target.txt", "A") == 0, 36);

    /* Rename moves the symlink; rmdir does not follow it; errors. */
    CHECK(symlink2("file.txt", "/lp_ren") == 0, 37);
    CHECK(syscall3(SYS_RENAME, (u64)"/lp_ren", (u64)"/lp_ren2", 0) == 0, 38);
    n = readlink3("/lp_ren2", buf, sizeof(buf));
    CHECK(n == 8 && bytes_eq(buf, "file.txt", 8), 39);
    CHECK(syscall3(SYS_RMDIR, (u64)"/lp_ren2", 0, 0) == -ENOTDIR, 40);
    CHECK(readlink3("/lp_dir/file.txt", buf, sizeof(buf)) == -EINVAL, 41);
    CHECK(symlink2("file.txt", "/lp_dir/file.txt") == -EEXIST, 42);

    /* Unlink removes the link, not its target. */
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_abs", 0, 0) == 0, 43);
    CHECK(open3("/lp_abs", 0) == -ENOENT, 44);
    CHECK(check_read("/lp_dir/file.txt", "hello") == 0, 45);

    /* Faulted user pointers report EFAULT. */
    CHECK(syscall3(SYS_SYMLINK, 0x0000008000100000UL, (u64)"/lp_bad", 0) ==
          -EFAULT, 46);
    CHECK(syscall3(SYS_READLINK, (u64)"/lp_dir/rel",
                   0x0000008000100000UL, 64) == -EFAULT, 47);
    CHECK(syscall3(SYS_LSTAT, (u64)"/lp_dir/rel",
                   0x0000008000100000UL, 0) == -EFAULT, 48);

    /* Cleanup. */
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_dangling", 0, 0) == 0, 49);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_loopA", 0, 0) == 0, 50);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_loopB", 0, 0) == 0, 51);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_x", 0, 0) == 0, 52);
    CHECK(syscall3(SYS_UNLINK, (u64)"/target.txt", 0, 0) == 0, 53);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_a/target.txt", 0, 0) == 0, 54);
    CHECK(syscall3(SYS_RMDIR, (u64)"/lp_a/b", 0, 0) == 0, 55);
    CHECK(syscall3(SYS_RMDIR, (u64)"/lp_a", 0, 0) == 0, 56);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_ren2", 0, 0) == 0, 57);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_dir/rel", 0, 0) == 0, 58);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_dir/file.txt", 0, 0) == 0, 59);
    CHECK(syscall3(SYS_UNLINK, (u64)"/lp_dir_link", 0, 0) == 0, 60);
    CHECK(syscall3(SYS_RMDIR, (u64)"/lp_dir", 0, 0) == 0, 61);

    write_str("LINKPROBE: ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}
