/* Freestanding exec/SYS_EXEC probe.
 *
 * Modes (argv[0]):
 *   plain  - print argc/argv/cwd; exits 0
 *   spawn  - SYS_SPAWN(target, child args) and SYS_WAIT, print status
 *   chain  - open/write/read /work/execdata.txt, chdir /work, verify failed
 *            SYS_EXEC calls return exact errnos and leave state intact, then
 *            SYS_EXEC(target, ["after","kept","/work"])
 *   after  - post-exec target: verify argv, cwd, inherited fd 3 offset/data,
 *            yield, print a deterministic line, exit 0
 */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE   1
#define SYS_EXIT    2
#define SYS_YIELD   3
#define SYS_WAIT    4
#define SYS_SPAWN   5
#define SYS_OPEN    6
#define SYS_READ    7
#define SYS_CLOSE   8
#define SYS_CHDIR  11
#define SYS_GETCWD 12
#define SYS_FWRITE 13
#define SYS_SEEK   14
#define SYS_EXEC   17

#define O_RDWR  2
#define O_CREAT 4
#define O_TRUNC 8

#define ENOENT 2
#define EFAULT 14
#define EISDIR 21
#define EINVAL 22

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

static void write_str(const char *s) {
    syscall3(SYS_WRITE, (u64)s, slen(s), 0);
}

static void write_char(char c) {
    syscall3(SYS_WRITE, (u64)&c, 1, 0);
}

static void write_u64(u64 value) {
    char digits[24];
    int n = 0;
    if (value == 0) {
        write_char('0');
        return;
    }
    while (value > 0) {
        digits[n++] = (char)('0' + (value % 10));
        value /= 10;
    }
    while (n > 0) write_char(digits[--n]);
}

static void write_i64(i64 value) {
    if (value < 0) {
        write_char('-');
        write_u64((u64)(-value));
    } else {
        write_u64((u64)value);
    }
}

static void fail(int code) {
    write_str("EXEC: probe bad step ");
    write_u64((u64)code);
    write_str("\n");
    syscall3(SYS_EXIT, 90, 0, 0);
    for (;;) { }
}

static int getcwd_is(const char *expected) {
    char buf[64];
    i64 n = syscall3(SYS_GETCWD, (u64)buf, sizeof(buf), 0);
    if (n < 0) return 0;
    return str_eq(buf, expected);
}

static void write_cwd(void) {
    char buf[64];
    i64 n = syscall3(SYS_GETCWD, (u64)buf, sizeof(buf), 0);
    if (n < 0) {
        write_str("?");
    } else {
        write_str(buf);
    }
}

static void expect_exec_err(const char *path, char **args, u64 argc, i64 want,
                            int step) {
    i64 r = syscall3(SYS_EXEC, (u64)path, (u64)args, argc);
    if (r != -want) {
        write_str("EXEC: exec failure step ");
        write_u64((u64)step);
        write_str(" got ");
        write_i64(r);
        write_str(" want ");
        write_i64(-want);
        write_str("\n");
        syscall3(SYS_EXIT, 93, 0, 0);
        for (;;) { }
    }
}

static void expect_exec_raw_err(u64 path, u64 argv, u64 argc, i64 want,
                                int step) {
    i64 r = syscall3(SYS_EXEC, path, argv, argc);
    if (r != -want) {
        write_str("EXEC: exec failure step ");
        write_u64((u64)step);
        write_str(" got ");
        write_i64(r);
        write_str(" want ");
        write_i64(-want);
        write_str("\n");
        syscall3(SYS_EXIT, 93, 0, 0);
        for (;;) { }
    }
}

#define BAD_USER_PTR 0x0000008000100000UL

static void run_plain(u64 argc, char **argv) {
    write_str("EXEC: probe argc=");
    write_u64(argc);
    write_str(" argv=");
    for (u64 i = 0; i < argc; i++) {
        if (i > 0) write_char(',');
        write_str(argv[i]);
    }
    write_str(" cwd=");
    write_cwd();
    write_str("\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

static void run_spawn(u64 argc, char **argv) {
    if (argc < 2) fail(20);
    const char *target = argv[1];
    char **child_args = argv + 2;
    u64 child_argc = argc - 2;
    i64 pid = syscall3(SYS_SPAWN, (u64)target, (u64)child_args, child_argc);
    if (pid <= 0) fail(21);
    u64 status = 0;
    i64 waited = syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0);
    if (waited != pid) fail(22);
    if (status != 0) fail(23);
    write_str("EXEC: spawn status=");
    write_u64(status);
    write_str("\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

static void run_chain(u64 argc, char **argv) {
    if (argc < 2) fail(30);
    const char *target = argv[1];

    i64 fd = syscall3(SYS_OPEN, (u64)"/work/execdata.txt",
                      O_RDWR | O_CREAT | O_TRUNC, 0);
    if (fd < 0) fail(31);
    if (fd != 3) fail(32);
    if (syscall3(SYS_FWRITE, (u64)fd, (u64)"EXECDATA", 8) != 8) fail(33);
    if (syscall3(SYS_SEEK, (u64)fd, 0, 0) != 0) fail(34);
    u8 prefix[3];
    i64 n = syscall3(SYS_READ, (u64)fd, (u64)prefix, 3);
    if (n != 3 || prefix[0] != 'E' || prefix[1] != 'X' || prefix[2] != 'E') {
        fail(35);
    }
    if (syscall3(SYS_CHDIR, (u64)"/work", 0, 0) != 0) fail(36);
    if (!getcwd_is("/work")) fail(37);

    char *one[1];
    one[0] = (char *)"probe";
    expect_exec_err("/work/missing.elf", one, 1, ENOENT, 38);
    expect_exec_err("/work", one, 1, EISDIR, 39);
    expect_exec_err("/work/bad.elf", one, 1, EINVAL, 40);
    expect_exec_err((const char *)BAD_USER_PTR, one, 1, EFAULT, 41);
    expect_exec_raw_err((u64)target, (u64)BAD_USER_PTR, 1, EFAULT, 42);
    expect_exec_raw_err((u64)target, (u64)one, 9, EINVAL, 43);

    if (syscall3(SYS_SEEK, (u64)fd, 0, 1) != 3) fail(44);
    if (!getcwd_is("/work")) fail(45);
    write_str("EXEC: failures ok\n");

    char *after[3];
    after[0] = (char *)"after";
    after[1] = (char *)"kept";
    after[2] = (char *)"/work";
    i64 r = syscall3(SYS_EXEC, (u64)target, (u64)after, 3);
    write_str("EXEC: chain exec failed ");
    write_i64(r);
    write_str("\n");
    syscall3(SYS_EXIT, 91, 0, 0);
    for (;;) { }
}

static void run_after(u64 argc, char **argv) {
    if (argc != 3) fail(50);
    if (!str_eq(argv[0], "after")) fail(51);
    if (!str_eq(argv[1], "kept")) fail(52);
    if (!str_eq(argv[2], "/work")) fail(53);
    if (!getcwd_is("/work")) fail(54);

    u8 rest[16];
    i64 n = syscall3(SYS_READ, 3, (u64)rest, sizeof(rest));
    if (n != 5 || rest[0] != 'C' || rest[1] != 'D' || rest[2] != 'A' ||
        rest[3] != 'T' || rest[4] != 'A') {
        fail(55);
    }
    if (syscall3(SYS_READ, 3, (u64)rest, sizeof(rest)) != 0) fail(56);
    if (syscall3(SYS_YIELD, 0, 0, 0) != 0) fail(57);

    write_str("EXEC: after argc=3 argv=after,kept,/work cwd=/work fd=CDATA\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    u64 argc = sp[0];
    char **argv = (char **)(sp + 1);
    if (argc > 0 && str_eq(argv[0], "spawn")) {
        run_spawn(argc, argv);
    } else if (argc > 0 && str_eq(argv[0], "chain")) {
        run_chain(argc, argv);
    } else if (argc > 0 && str_eq(argv[0], "after")) {
        run_after(argc, argv);
    }
    run_plain(argc, argv);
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
