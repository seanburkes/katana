/* Ring-3 permissions/ownership/timestamp syscall probe.
 * Exercises SYS_CHMOD/SYS_CHOWN/SYS_UTIME and SYS_GETUID/SYS_GETGID/
 * SYS_SETUID/SYS_SETGID, fork child credential drop, owner/group/other
 * permissions, directory search/write rules, archive read-only metadata,
 * EFAULT copies, and non-root ELF execute denial/allowance. */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE   1
#define SYS_EXIT    2
#define SYS_WAIT    4
#define SYS_OPEN    6
#define SYS_READ    7
#define SYS_CLOSE   8
#define SYS_STAT    9
#define SYS_CHDIR  11
#define SYS_FWRITE 13
#define SYS_MKDIR  15
#define SYS_UNLINK 16
#define SYS_EXEC   17
#define SYS_FORK   18
#define SYS_RENAME 34
#define SYS_RMDIR  35
#define SYS_SYMLINK 36
#define SYS_LSTAT  38
#define SYS_LINK   39
#define SYS_CHMOD  40
#define SYS_CHOWN  41
#define SYS_UTIME  42
#define SYS_GETUID 43
#define SYS_GETGID 44
#define SYS_SETUID 45
#define SYS_SETGID 46

#define O_WRONLY 1
#define O_CREAT  4
#define O_TRUNC  8

#define ENOENT 2
#define EPERM 13
#define EFAULT 14
#define EINVAL 22
#define ENOTDIR 20
#define EROFS 30

typedef struct {
    u64 atime;
    u64 mtime;
} Times;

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

static void fail(int step) {
    write_str("PERMPROBE: bad step ");
    write_u64((u64)step);
    write_str("\n");
    syscall3(SYS_EXIT, 95, 0, 0);
    for (;;) { }
}

#define CHECK(cond, step) do { if (!(cond)) fail(step); } while (0)

static i64 open3(const char *p, u64 flags) {
    return syscall3(SYS_OPEN, (u64)p, flags, 0);
}
static i64 close1(i64 fd) {
    return syscall3(SYS_CLOSE, (u64)fd, 0, 0);
}
static i64 readn(i64 fd, u8 *buf, u64 len) {
    return syscall3(SYS_READ, (u64)fd, (u64)buf, len);
}
static i64 writen(i64 fd, const char *buf, u64 len) {
    return syscall3(SYS_FWRITE, (u64)fd, (u64)buf, len);
}
static i64 mkdir1(const char *p) {
    return syscall3(SYS_MKDIR, (u64)p, 0, 0);
}
static i64 unlink1(const char *p) {
    return syscall3(SYS_UNLINK, (u64)p, 0, 0);
}
static i64 rmdir1(const char *p) {
    return syscall3(SYS_RMDIR, (u64)p, 0, 0);
}
static i64 rename2(const char *a, const char *b) {
    return syscall3(SYS_RENAME, (u64)a, (u64)b, 0);
}
static i64 link2(const char *a, const char *b) {
    return syscall3(SYS_LINK, (u64)a, (u64)b, 0);
}
static i64 symlink2(const char *a, const char *b) {
    return syscall3(SYS_SYMLINK, (u64)a, (u64)b, 0);
}
static i64 chmod2(const char *p, u64 mode) {
    return syscall3(SYS_CHMOD, (u64)p, mode, 0);
}
static i64 chown3(const char *p, u64 uid, u64 gid) {
    return syscall3(SYS_CHOWN, (u64)p, uid, gid);
}
static i64 utime2(const char *p, const Times *t) {
    return syscall3(SYS_UTIME, (u64)p, (u64)t, 0);
}
static i64 stat2(const char *p, u8 *wire) {
    return syscall3(SYS_STAT, (u64)p, (u64)wire, 0);
}
static i64 chdir1(const char *p) {
    return syscall3(SYS_CHDIR, (u64)p, 0, 0);
}

static u64 get64(const u8 *p) {
    u64 v = 0;
    for (int i = 0; i < 8; i++) v |= ((u64)p[i]) << (i * 8);
    return v;
}

static int bytes_eq(const u8 *a, const char *b, u64 n) {
    for (u64 i = 0; i < n; i++) {
        if (a[i] != (u8)b[i]) return 0;
    }
    return 1;
}

static i64 write_new(const char *path, const char *data, u64 len) {
    i64 fd = open3(path, O_WRONLY | O_CREAT | O_TRUNC);
    if (fd < 3) return fd;
    i64 w = writen(fd, data, len);
    close1(fd);
    return w == (i64)len ? 0 : -5;
}

static int stat_fields(const char *path, u64 kind, u64 mode, u64 uid,
                       u64 gid, u64 size) {
    u8 wire[64];
    if (stat2(path, wire) != 0) return 0;
    return get64(wire) == kind && get64(wire + 8) == size &&
           get64(wire + 16) == mode && get64(wire + 24) == uid &&
           get64(wire + 32) == gid && get64(wire + 40) != 0 &&
           get64(wire + 48) != 0 && get64(wire + 56) != 0;
}

static int read_is(const char *path, const char *expected) {
    u8 buf[32];
    i64 fd = open3(path, 0);
    if (fd < 3) return 0;
    i64 n = readn(fd, buf, sizeof(buf));
    close1(fd);
    if (n != (i64)slen(expected)) return 0;
    return bytes_eq(buf, expected, (u64)n);
}

static int copy_file(const char *src, const char *dst) {
    u8 buf[512];
    i64 in = open3(src, 0);
    if (in < 3) return 0;
    i64 out = open3(dst, O_WRONLY | O_CREAT | O_TRUNC);
    if (out < 3) {
        close1(in);
        return 0;
    }
    for (;;) {
        i64 n = readn(in, buf, sizeof(buf));
        if (n < 0) { close1(in); close1(out); return 0; }
        if (n == 0) break;
        if (writen(out, (const char *)buf, (u64)n) != n) {
            close1(in);
            close1(out);
            return 0;
        }
    }
    close1(in);
    close1(out);
    return 1;
}

static i64 run_child(int (*fn)(void)) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) return pid;
    if (pid == 0) {
        int rc = fn();
        syscall3(SYS_EXIT, (u64)rc, 0, 0);
        for (;;) { }
    }
    u64 status = 0;
    i64 w = syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0);
    if (w != pid) return -1;
    return (i64)status;
}

static int child_creds(void) {
    CHECK(syscall3(SYS_GETUID, 0, 0, 0) == 0, 10);
    CHECK(syscall3(SYS_GETGID, 0, 0, 0) == 0, 11);
    CHECK(syscall3(SYS_SETGID, 100, 0, 0) == 0, 12);
    CHECK(syscall3(SYS_SETUID, 1000, 0, 0) == 0, 13);
    CHECK(syscall3(SYS_GETUID, 0, 0, 0) == 1000, 14);
    CHECK(syscall3(SYS_GETGID, 0, 0, 0) == 100, 15);
    CHECK(syscall3(SYS_SETUID, 0, 0, 0) == -EPERM, 16);
    CHECK(syscall3(SYS_SETGID, 0, 0, 0) == -EPERM, 17);
    CHECK(syscall3(SYS_SETUID, 1000, 0, 0) == 0, 18);
    CHECK(syscall3(SYS_SETGID, 100, 0, 0) == 0, 19);
    return 0;
}

static int child_perms(void) {
    u8 buf[16];
    u8 wire[64];
    i64 fd;
    Times t;
    const u64 bad_ptr = 0x0000008000100000UL;

    CHECK(syscall3(SYS_SETGID, 100, 0, 0) == 0, 20);
    CHECK(syscall3(SYS_SETUID, 1000, 0, 0) == 0, 21);

    fd = open3("/pp/w/own", 0);
    CHECK(fd >= 3, 22);
    CHECK(readn(fd, buf, 6) == 6 && bytes_eq(buf, "abcdef", 6), 23);
    CHECK(close1(fd) == 0, 24);
    fd = open3("/pp/w/own", O_WRONLY);
    CHECK(fd >= 3, 25);
    CHECK(close1(fd) == 0, 26);

    fd = open3("/pp/w/grp", 0);
    CHECK(fd >= 3, 27);
    CHECK(close1(fd) == 0, 28);
    CHECK(open3("/pp/w/grp", O_WRONLY) == -EPERM, 29);
    CHECK(read_is("/pp/w/oth", "oth"), 30);
    CHECK(open3("/pp/w/oth", O_WRONLY) == -EPERM, 31);
    CHECK(open3("/pp/w/none", 0) == -EPERM, 32);
    CHECK(open3("/pp/w/none", O_WRONLY) == -EPERM, 33);
    CHECK(open3("/pp/w/wo", 0) == -EPERM, 34);
    fd = open3("/pp/w/wo", O_WRONLY);
    CHECK(fd >= 3, 35);
    CHECK(close1(fd) == 0, 36);
    fd = open3("/pp/w/x", 2);
    CHECK(fd >= 3, 37);
    CHECK(close1(fd) == 0, 38);

    CHECK(write_new("/pp/w/new", "new", 3) == 0, 39);
    CHECK(stat_fields("/pp/w/new", 1, 0644, 1000, 100, 3), 40);
    CHECK(rename2("/pp/w/new", "/pp/w/new2") == 0, 41);
    CHECK(link2("/pp/w/new2", "/pp/w/new3") == 0, 42);
    CHECK(stat_fields("/pp/w/new3", 1, 0644, 1000, 100, 3), 43);
    CHECK(unlink1("/pp/w/new3") == 0, 44);
    CHECK(unlink1("/pp/w/new2") == 0, 45);
    CHECK(mkdir1("/pp/w/sub") == 0, 46);
    CHECK(rmdir1("/pp/w/sub") == 0, 47);

    CHECK(mkdir1("/pp/r/sub") == -EPERM, 48);
    CHECK(mkdir1("/pp/new") == -EPERM, 49);
    CHECK(unlink1("/pp/r/f") == -EPERM, 50);
    CHECK(rename2("/pp/w/own", "/pp/r/moved") == -EPERM, 51);
    CHECK(link2("/pp/w/own", "/pp/r/hard") == -EPERM, 52);
    CHECK(symlink2("x", "/pp/r/sym") == -EPERM, 53);
    CHECK(stat2("/pp/lock/f", wire) == -EPERM, 54);
    CHECK(open3("/pp/lock/f", 0) == -EPERM, 55);
    CHECK(open3("/pp/lock", 0) == -EPERM, 56);
    CHECK(chdir1("/pp/lock") == -EPERM, 57);
    CHECK(chdir1("/pp/w") == 0, 58);
    CHECK(chdir1("/") == 0, 59);

    CHECK(chmod2("/pp/w/own", 0600) == 0, 60);
    CHECK(chmod2("/pp/w/grp", 0644) == -EPERM, 61);
    CHECK(write_new("/pp/w/mine", "mine", 4) == 0, 62);
    CHECK(stat_fields("/pp/w/mine", 1, 0644, 1000, 100, 4), 63);
    CHECK(chmod2("/pp/w/mine", 0600) == 0, 64);
    CHECK(stat_fields("/pp/w/mine", 1, 0600, 1000, 100, 4), 65);
    CHECK(chmod2("/pp/w/mine", 01000) == -EINVAL, 66);
    CHECK(chown3("/pp/w/mine", 0, 0) == -EPERM, 67);
    t.atime = 123;
    t.mtime = 456;
    CHECK(utime2("/pp/w/mine", &t) == 0, 68);
    CHECK(stat2("/pp/w/mine", wire) == 0, 69);
    CHECK(get64(wire + 40) == 123 && get64(wire + 48) == 456, 70);
    fd = open3("/pp/w/mine", O_WRONLY);
    CHECK(fd >= 3, 71);
    CHECK(writen(fd, "M", 1) == 1, 72);
    CHECK(close1(fd) == 0, 73);
    CHECK(stat2("/pp/w/mine", wire) == 0, 74);
    CHECK(get64(wire + 40) == 123 && get64(wire + 48) > 456, 75);
    CHECK(utime2("/pp/w/grp", &t) == -EPERM, 76);

    CHECK(chmod2("/data/hello.txt", 0600) == -EROFS, 77);
    CHECK(utime2("/data/hello.txt", &t) == -EROFS, 78);
    CHECK(chown3("/data/hello.txt", 0, 0) == -EPERM, 79);
    CHECK(chmod2((const char *)bad_ptr, 0600) == -EFAULT, 80);
    CHECK(chown3((const char *)bad_ptr, 0, 0) == -EFAULT, 81);
    CHECK(utime2((const char *)bad_ptr, &t) == -EFAULT, 82);
    CHECK(utime2("/pp/w/mine", (const Times *)bad_ptr) == -EFAULT, 83);

    {
        char *args[3];
        args[0] = (char *)"execprog";
        args[1] = (char *)"ok";
        args[2] = 0;
        CHECK(syscall3(SYS_EXEC, (u64)"/pp/w/execprog", (u64)args, 2) ==
              -EPERM, 84);
    }
    CHECK(unlink1("/pp/w/mine") == 0, 85);
    return 0;
}

static int child_exec_allowed(void) {
    CHECK(syscall3(SYS_SETGID, 100, 0, 0) == 0, 86);
    CHECK(syscall3(SYS_SETUID, 1000, 0, 0) == 0, 87);
    char *args[3];
    args[0] = (char *)"execprog";
    args[1] = (char *)"ok";
    args[2] = 0;
    syscall3(SYS_EXEC, (u64)"/pp/w/execprog", (u64)args, 2);
    write_str("PERMPROBE: exec allow failed\n");
    syscall3(SYS_EXIT, 92, 0, 0);
    for (;;) { }
}

void _start(void) {
    i64 fd;
    Times t;
    const u64 bad_ptr = 0x0000008000100000UL;

    CHECK(mkdir1("/pp") == 0, 100);
    CHECK(mkdir1("/pp/w") == 0, 101);
    CHECK(mkdir1("/pp/r") == 0, 102);
    CHECK(mkdir1("/pp/lock") == 0, 103);
    CHECK(chmod2("/pp/w", 0777) == 0, 104);
    CHECK(chmod2("/pp/r", 0555) == 0, 105);
    CHECK(chmod2("/pp/lock", 0700) == 0, 106);

    CHECK(write_new("/pp/w/own", "abcdef", 6) == 0, 107);
    CHECK(chown3("/pp/w/own", 1000, 100) == 0, 108);
    CHECK(chmod2("/pp/w/own", 0640) == 0, 109);
    CHECK(write_new("/pp/w/grp", "grp", 3) == 0, 110);
    CHECK(chown3("/pp/w/grp", 2000, 100) == 0, 111);
    CHECK(chmod2("/pp/w/grp", 0640) == 0, 112);
    CHECK(write_new("/pp/w/oth", "oth", 3) == 0, 113);
    CHECK(chown3("/pp/w/oth", 2000, 200) == 0, 114);
    CHECK(chmod2("/pp/w/oth", 0644) == 0, 115);
    CHECK(write_new("/pp/w/none", "none", 4) == 0, 116);
    CHECK(chown3("/pp/w/none", 2000, 200) == 0, 117);
    CHECK(chmod2("/pp/w/none", 0600) == 0, 118);
    CHECK(write_new("/pp/w/wo", "wo", 2) == 0, 119);
    CHECK(chown3("/pp/w/wo", 1000, 100) == 0, 120);
    CHECK(chmod2("/pp/w/wo", 0200) == 0, 121);
    CHECK(write_new("/pp/w/x", "exe", 3) == 0, 122);
    CHECK(chown3("/pp/w/x", 1000, 100) == 0, 123);
    CHECK(chmod2("/pp/w/x", 0700) == 0, 124);
    CHECK(write_new("/pp/r/f", "ro", 2) == 0, 125);
    CHECK(write_new("/pp/lock/f", "lock", 4) == 0, 126);
    CHECK(copy_file("/bin/child", "/pp/w/execprog"), 127);
    CHECK(chmod2("/pp/w/execprog", 0600) == 0, 128);

    CHECK(run_child(child_creds) == 0, 129);
    CHECK(run_child(child_perms) == 0, 130);

    CHECK(chmod2("/pp/w/grp", 0600) == 0, 131);
    CHECK(stat_fields("/pp/w/grp", 1, 0600, 2000, 100, 3), 132);
    CHECK(chown3("/pp/w/grp", 4321, 8765) == 0, 133);
    CHECK(stat_fields("/pp/w/grp", 1, 0600, 4321, 8765, 3), 134);
    CHECK(chown3("/pp/w/grp", 0xFFFFFFFFUL, 99) == 0, 135);
    CHECK(stat_fields("/pp/w/grp", 1, 0600, 4321, 99, 3), 136);
    t.atime = 111;
    t.mtime = 222;
    CHECK(utime2("/pp/w/grp", &t) == 0, 137);
    {
        u8 wire[64];
        CHECK(stat2("/pp/w/grp", wire) == 0, 138);
        CHECK(get64(wire + 40) == 111 && get64(wire + 48) == 222, 139);
    }
    CHECK(utime2("/pp/w/grp", 0) == 0, 140);
    {
        u8 wire[64];
        CHECK(stat2("/pp/w/grp", wire) == 0, 141);
        CHECK(get64(wire + 40) > 222 && get64(wire + 48) > 222, 142);
    }
    CHECK(chmod2("/data/hello.txt", 0600) == -EROFS, 143);
    CHECK(chown3("/data/hello.txt", 0, 0) == -EROFS, 144);
    CHECK(utime2("/data/hello.txt", &t) == -EROFS, 145);

    fd = open3("/pp/w/none", 0);
    CHECK(fd >= 3, 146);
    CHECK(close1(fd) == 0, 147);
    fd = open3("/pp/w/none", O_WRONLY);
    CHECK(fd >= 3, 148);
    CHECK(close1(fd) == 0, 149);
    CHECK(mkdir1("/pp/r/rsub") == 0, 150);
    CHECK(rmdir1("/pp/r/rsub") == 0, 151);

    CHECK(chmod2((const char *)bad_ptr, 0600) == -EFAULT, 152);
    CHECK(chown3((const char *)bad_ptr, 0, 0) == -EFAULT, 153);
    CHECK(utime2((const char *)bad_ptr, &t) == -EFAULT, 154);
    CHECK(utime2("/pp/w/grp", (const Times *)bad_ptr) == -EFAULT, 155);

    CHECK(chmod2("/pp/w/execprog", 0755) == 0, 156);
    CHECK(run_child(child_exec_allowed) == 42, 157);

    CHECK(unlink1("/pp/w/own") == 0, 160);
    CHECK(unlink1("/pp/w/grp") == 0, 161);
    CHECK(unlink1("/pp/w/oth") == 0, 162);
    CHECK(unlink1("/pp/w/none") == 0, 163);
    CHECK(unlink1("/pp/w/wo") == 0, 164);
    CHECK(unlink1("/pp/w/x") == 0, 165);
    CHECK(unlink1("/pp/w/execprog") == 0, 166);
    CHECK(unlink1("/pp/r/f") == 0, 167);
    CHECK(unlink1("/pp/lock/f") == 0, 168);
    CHECK(rmdir1("/pp/r") == 0, 169);
    CHECK(rmdir1("/pp/lock") == 0, 170);
    CHECK(rmdir1("/pp/w") == 0, 171);
    CHECK(rmdir1("/pp") == 0, 172);

    write_str("PERMPROBE: ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}
