/* Freestanding environment/argv[0] probe.
 *
 * Modes (argv[0]):
 *   show    - print each inherited envp entry as "ENV: NAME=VALUE"
 *   spawned - verify spawn inheritance and argv preservation, exit 23
 *   after   - verify exec env/argv preservation, print marker, exit 0
 *   /bin/envprobe (synthesized argv[0], argc 1) - full syscall/inheritance test
 */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE     1
#define SYS_EXIT      2
#define SYS_WAIT      4
#define SYS_SPAWN     5
#define SYS_EXEC     17
#define SYS_FORK     18
#define SYS_GETENV   47
#define SYS_SETENV   48
#define SYS_UNSETENV 49
#define SYS_ENV_ENTRY 50

#define ENOENT 2
#define EFAULT 14
#define EINVAL 22
#define ENOSPC 28
#define ERANGE 34

#define BAD_PTR 0x0000008000100000UL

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

static int str_eq(const char *a, const char *b) {
    while (*a != '\0' && *b != '\0') {
        if (*a != *b) return 0;
        a++;
        b++;
    }
    return *a == *b;
}

static int bytes_eq(const char *a, const char *b, u64 n) {
    for (u64 i = 0; i < n; i++) {
        if (a[i] != b[i]) return 0;
    }
    return 1;
}

static void write_str(const char *s) {
    syscall3(SYS_WRITE, (u64)s, slen(s), 0);
}

static void write_u64(u64 value) {
    char digits[24];
    int n = 0;
    if (value == 0) {
        char z = '0';
        syscall3(SYS_WRITE, (u64)&z, 1, 0);
        return;
    }
    while (value > 0) {
        digits[n++] = (char)('0' + (value % 10));
        value /= 10;
    }
    while (n > 0) {
        n--;
        syscall3(SYS_WRITE, (u64)&digits[n], 1, 0);
    }
}

static void fail(u64 code) {
    write_str("ENVPROBE: bad step ");
    write_u64(code);
    write_str("\n");
    syscall3(SYS_EXIT, 90, 0, 0);
    for (;;) { }
}

static void expect(i64 got, i64 want, u64 code) {
    if (got != want) fail(code);
}

static void expect_str(const char *got, const char *want, u64 code) {
    if (!str_eq(got, want)) fail(code);
}

static int env_has(char **envp, const char *want) {
    for (char **e = envp; *e != 0; e++) {
        if (str_eq(*e, want)) return 1;
    }
    return 0;
}

static int env_count(char **envp) {
    int n = 0;
    while (envp[n] != 0) n++;
    return n;
}

static void mode_show(char **envp) {
    for (char **e = envp; *e != 0; e++) {
        write_str("ENV: ");
        write_str(*e);
        write_str("\n");
    }
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

static void mode_spawned(u64 argc, char **argv, char **envp) {
    if (argc != 1 || !str_eq(argv[0], "spawned")) fail(30);
    if (!env_has(envp, "INHERIT=yes")) fail(31);
    if (!env_has(envp, "OVER=one")) fail(32);
    if (env_has(envp, "CHILD=only")) fail(33);
    char buf[16];
    expect(syscall3(SYS_GETENV, (u64)"INHERIT", (u64)buf, sizeof(buf)),
           3, 34);
    expect_str(buf, "yes", 35);
    write_str("ENVPROBE: spawned ok\n");
    syscall3(SYS_EXIT, 23, 0, 0);
    for (;;) { }
}

static void mode_after(u64 argc, char **argv, char **envp) {
    if (argc != 2 || !str_eq(argv[0], "after") ||
        !str_eq(argv[1], "arg")) fail(40);
    if (!env_has(envp, "EXEC=kept")) fail(41);
    if (!env_has(envp, "INHERIT=yes")) fail(42);
    if (!env_has(envp, "KATANA=enved")) fail(43);
    char buf[16];
    expect(syscall3(SYS_GETENV, (u64)"EXEC", (u64)buf, sizeof(buf)), 4, 44);
    expect_str(buf, "kept", 45);
    write_str("ENVPROBE: exec ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

static void mode_full(u64 argc, char **argv, char **envp) {
    if (argc != 1 || !str_eq(argv[0], "/bin/envprobe")) fail(1);
    if (env_count(envp) != 2) fail(2);
    if (!env_has(envp, "KATANA=enved") || !env_has(envp, "MODE=alpha")) {
        fail(3);
    }
    write_str("ENVPROBE: stack ok\n");

    char buf[80];
    expect(syscall3(SYS_GETENV, (u64)"KATANA", (u64)buf, sizeof(buf)), 5, 10);
    expect_str(buf, "enved", 11);
    expect(syscall3(SYS_GETENV, (u64)"MISSING", (u64)buf, sizeof(buf)),
           -ENOENT, 12);
    expect(syscall3(SYS_GETENV, (u64)"KATANA", (u64)buf, 3), -ERANGE, 13);
    expect(syscall3(SYS_GETENV, (u64)"1BAD", (u64)buf, sizeof(buf)),
           -EINVAL, 14);
    expect(syscall3(SYS_GETENV, BAD_PTR, (u64)buf, sizeof(buf)),
           -EFAULT, 15);
    expect(syscall3(SYS_GETENV, (u64)"KATANA", BAD_PTR, sizeof(buf)),
           -EFAULT, 16);

    /* setenv flags: 0 preserves an existing value, 1 overwrites. */
    expect(syscall3(SYS_SETENV, (u64)"KATANA", (u64)"other", 0), 0, 20);
    expect(syscall3(SYS_GETENV, (u64)"KATANA", (u64)buf, sizeof(buf)), 5, 21);
    expect_str(buf, "enved", 22);
    expect(syscall3(SYS_SETENV, (u64)"KATANA", (u64)"enved", 1), 0, 23);
    expect(syscall3(SYS_SETENV, (u64)"NEW", (u64)"one", 1), 0, 24);
    expect(syscall3(SYS_GETENV, (u64)"NEW", (u64)buf, sizeof(buf)), 3, 25);
    expect_str(buf, "one", 26);
    expect(syscall3(SYS_SETENV, (u64)"BAD=NAME", (u64)"x", 1),
           -EINVAL, 27);
    expect(syscall3(SYS_SETENV, (u64)"OK", (u64)"x", 2), -EINVAL, 28);
    expect(syscall3(SYS_SETENV, BAD_PTR, (u64)"x", 1), -EFAULT, 29);
    expect(syscall3(SYS_SETENV, (u64)"OK", BAD_PTR, 1), -EFAULT, 30);

    char longval[70];
    for (int i = 0; i < 69; i++) longval[i] = 'x';
    longval[69] = '\0';
    expect(syscall3(SYS_SETENV, (u64)"LONG", (u64)longval, 1),
           -EINVAL, 31);

    /* Fill the remaining slots and verify ENOSPC on the next insert. */
    expect(syscall3(SYS_SETENV, (u64)"T1", (u64)"1", 1), 0, 32);
    expect(syscall3(SYS_SETENV, (u64)"T2", (u64)"2", 1), 0, 33);
    expect(syscall3(SYS_SETENV, (u64)"T3", (u64)"3", 1), 0, 34);
    expect(syscall3(SYS_SETENV, (u64)"T4", (u64)"4", 1), 0, 35);
    expect(syscall3(SYS_SETENV, (u64)"T5", (u64)"5", 1), 0, 36);
    expect(syscall3(SYS_SETENV, (u64)"T6", (u64)"6", 1),
           -ENOSPC, 37);
    const char *tmpnames[5] = {"T1", "T2", "T3", "T4", "T5"};
    for (int i = 0; i < 5; i++) {
        expect(syscall3(SYS_UNSETENV, (u64)tmpnames[i], 0, 0), 0, 38);
    }

    expect(syscall3(SYS_UNSETENV, (u64)"NEW", 0, 0), 0, 40);
    expect(syscall3(SYS_UNSETENV, (u64)"NEW", 0, 0), 0, 41);
    expect(syscall3(SYS_GETENV, (u64)"NEW", (u64)buf, sizeof(buf)),
           -ENOENT, 42);
    expect(syscall3(SYS_UNSETENV, (u64)"1BAD", 0, 0), -EINVAL, 43);
    expect(syscall3(SYS_UNSETENV, BAD_PTR, 0, 0), -EFAULT, 44);

    /* Enumeration exposes NAME=VALUE entries and stops with ENOENT. */
    char entry[96];
    expect(syscall3(SYS_ENV_ENTRY, 0, (u64)entry, sizeof(entry)),
           12, 50);
    if (!bytes_eq(entry, "KATANA=enved", 12)) fail(51);
    expect(syscall3(SYS_ENV_ENTRY, 1, (u64)entry, sizeof(entry)),
           10, 52);
    if (!bytes_eq(entry, "MODE=alpha", 10)) fail(53);
    expect(syscall3(SYS_ENV_ENTRY, 2, (u64)entry, sizeof(entry)),
           -ENOENT, 54);
    expect(syscall3(SYS_ENV_ENTRY, 0, (u64)entry, 4), -ERANGE, 55);
    expect(syscall3(SYS_ENV_ENTRY, 0, BAD_PTR, sizeof(entry)),
           -EFAULT, 56);

    /* Fork copies the environment; child mutations stay private. */
    expect(syscall3(SYS_SETENV, (u64)"INHERIT", (u64)"yes", 1), 0, 60);
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(61);
    if (pid == 0) {
        expect(syscall3(SYS_GETENV, (u64)"INHERIT", (u64)buf, sizeof(buf)),
               3, 62);
        expect_str(buf, "yes", 63);
        expect(syscall3(SYS_SETENV, (u64)"CHILD", (u64)"only", 1), 0, 64);
        expect(syscall3(SYS_SETENV, (u64)"INHERIT", (u64)"no", 1), 0, 65);
        expect(syscall3(SYS_GETENV, (u64)"INHERIT", (u64)buf, sizeof(buf)),
               2, 66);
        expect_str(buf, "no", 67);
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    u64 status = 999;
    expect(syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0), pid, 68);
    expect((i64)status, 0, 69);
    expect(syscall3(SYS_GETENV, (u64)"INHERIT", (u64)buf, sizeof(buf)),
           3, 70);
    expect_str(buf, "yes", 71);
    expect(syscall3(SYS_GETENV, (u64)"CHILD", (u64)buf, sizeof(buf)),
           -ENOENT, 72);
    write_str("ENVPROBE: fork ok\n");

    /* SYS_SPAWN copies the environment and preserves explicit argv. */
    expect(syscall3(SYS_SETENV, (u64)"OVER", (u64)"one", 1), 0, 80);
    char *spawn_args[1];
    spawn_args[0] = (char *)"spawned";
    i64 spid = syscall3(SYS_SPAWN, (u64)"/bin/envprobe",
                        (u64)spawn_args, 1);
    if (spid <= 0) fail(81);
    status = 999;
    expect(syscall3(SYS_WAIT, (u64)spid, (u64)&status, 0), spid, 82);
    expect((i64)status, 23, 83);
    write_str("ENVPROBE: spawn ok\n");

    /* SYS_EXEC keeps the task environment and builds the new image's envp. */
    expect(syscall3(SYS_SETENV, (u64)"EXEC", (u64)"kept", 1), 0, 90);
    char *exec_args[2];
    exec_args[0] = (char *)"after";
    exec_args[1] = (char *)"arg";
    i64 r = syscall3(SYS_EXEC, (u64)"/bin/envprobe", (u64)exec_args, 2);
    (void)r;
    fail(91);
}

void probe_main(u64 *sp) {
    u64 argc = sp[0];
    char **argv = (char **)(sp + 1);
    char **envp = (char **)(sp + 1 + argc + 1);
    if (argc >= 1 && str_eq(argv[0], "show")) {
        mode_show(envp);
    }
    if (argc >= 1 && str_eq(argv[0], "spawned")) {
        mode_spawned(argc, argv, envp);
    }
    if (argc >= 1 && str_eq(argv[0], "after")) {
        mode_after(argc, argv, envp);
    }
    mode_full(argc, argv, envp);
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
