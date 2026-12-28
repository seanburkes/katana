/* Freestanding fork/COW probe.
 *
 * Runs from the initramfs as /bin/forkprobe core. Exercises SYS_FORK return
 * semantics, COW isolation of data/stack pages, uaccess copies into COW pages,
 * shared open-file descriptions (including unlinked lifetime), child cwd
 * independence, fork+exec, failed exec in a child, child fault containment,
 * nested fork, and task-slot exhaustion rollback.
 */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE    1
#define SYS_EXIT     2
#define SYS_YIELD    3
#define SYS_WAIT     4
#define SYS_OPEN     6
#define SYS_READ     7
#define SYS_CLOSE    8
#define SYS_CHDIR   11
#define SYS_GETCWD  12
#define SYS_FWRITE  13
#define SYS_SEEK    14
#define SYS_MKDIR   15
#define SYS_UNLINK  16
#define SYS_EXEC    17
#define SYS_FORK    18

#define O_RDWR  2
#define O_CREAT 4
#define O_TRUNC 8

#define ENOENT 2
#define ENOMEM 12

#define FAULT_TAG 0x8000000000000000UL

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

static void fail(int step) {
    write_str("FORK: probe bad step ");
    write_u64((u64)step);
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

static i64 wait_status(i64 pid, int step) {
    u64 status = 0;
    i64 waited = syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0);
    if (waited != pid) fail(step);
    return (i64)status;
}

static volatile u64 fork_global = 0x1111222233334444UL;
static volatile u64 fork_second = 0xAAAAAAAAAAAAAAAAUL;

static void test_shared_and_cow(void) {
    volatile u64 local_var = 0x5555666677778888UL;
    fork_global = 0x123456789ABCDEF0UL;
    fork_second = 0x0F0F0F0F0F0F0F0FUL;

    if (syscall3(SYS_CHDIR, (u64)"/work", 0, 0) != 0) fail(10);
    if (!getcwd_is("/work")) fail(11);

    i64 fd = syscall3(SYS_OPEN, (u64)"/work/forkdata",
                      O_RDWR | O_CREAT | O_TRUNC, 0);
    if (fd != 3) fail(12);
    if (syscall3(SYS_FWRITE, (u64)fd, (u64)"FORKDATA", 8) != 8) fail(13);
    if (syscall3(SYS_SEEK, (u64)fd, 0, 0) != 0) fail(14);
    u8 prefix[3];
    if (syscall3(SYS_READ, (u64)fd, (u64)prefix, 3) != 3) fail(15);
    if (prefix[0] != 'F' || prefix[1] != 'O' || prefix[2] != 'R') fail(16);

    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(17);
    if (pid == 0) {
        if (fork_global != 0x123456789ABCDEF0UL) fail(20);
        if (fork_second != 0x0F0F0F0F0F0F0F0FUL) fail(21);
        if (local_var != 0x5555666677778888UL) fail(22);
        if (!getcwd_is("/work")) fail(23);
        u8 rest[8];
        if (syscall3(SYS_READ, (u64)fd, (u64)rest, 5) != 5) fail(24);
        if (rest[0] != 'K' || rest[1] != 'D' || rest[2] != 'A' ||
            rest[3] != 'T' || rest[4] != 'A') fail(25);
        fork_global = 0xDEADBEEFDEADBEEFUL;
        fork_second = 0x2222222222222222UL;
        local_var = 0xCAFEBABECAFEBABEUL;
        if (fork_global != 0xDEADBEEFDEADBEEFUL) fail(26);
        if (local_var != 0xCAFEBABECAFEBABEUL) fail(27);
        if (syscall3(SYS_CHDIR, (u64)"/work/sub", 0, 0) != 0) fail(28);
        if (!getcwd_is("/work/sub")) fail(29);
        if (syscall3(SYS_CLOSE, (u64)fd, 0, 0) != 0) fail(30);
        syscall3(SYS_EXIT, 7, 0, 0);
        for (;;) { }
    }

    if (wait_status(pid, 31) != 7) fail(32);
    if (fork_global != 0x123456789ABCDEF0UL) fail(33);
    if (fork_second != 0x0F0F0F0F0F0F0F0FUL) fail(34);
    if (local_var != 0x5555666677778888UL) fail(35);
    if (!getcwd_is("/work")) fail(36);
    if (syscall3(SYS_SEEK, (u64)fd, 0, 1) != 8) fail(37);
    u8 tail[4];
    if (syscall3(SYS_READ, (u64)fd, (u64)tail, sizeof(tail)) != 0) fail(38);
    if (syscall3(SYS_CLOSE, (u64)fd, 0, 0) != 0) fail(39);

    /* Parent-side COW break after the child exited. */
    fork_global = 0xCAFEBABECAFEBABEUL;
    local_var = 0xDEADBEEFDEADBEEFUL;
    if (fork_global != 0xCAFEBABECAFEBABEUL) fail(40);
    if (local_var != 0xDEADBEEFDEADBEEFUL) fail(41);
}

static void test_fork_exec(void) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(50);
    if (pid == 0) {
        char *args[2];
        args[0] = (char *)"plain";
        args[1] = (char *)"forked";
        syscall3(SYS_EXEC, (u64)"/bin/execprobe", (u64)args, 2);
        fail(51);
    }
    if (wait_status(pid, 52) != 0) fail(53);

    pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(54);
    if (pid == 0) {
        char *args[1];
        args[0] = (char *)"x";
        i64 err = syscall3(SYS_EXEC, (u64)"/work/missing.elf", (u64)args, 1);
        if (err != -ENOENT) fail(55);
        syscall3(SYS_EXIT, 42, 0, 0);
        for (;;) { }
    }
    if (wait_status(pid, 56) != 42) fail(57);
}

static void test_child_fault(void) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(60);
    if (pid == 0) {
        volatile u8 *code = (volatile u8 *)0x0000008000000000UL;
        *code = 0x90;
        syscall3(SYS_EXIT, 1, 0, 0);
        for (;;) { }
    }
    i64 status = wait_status(pid, 61);
    if ((u64)status != (FAULT_TAG | 14UL)) fail(62);
}

static void test_unlinked_shared_fd(void) {
    i64 fd = syscall3(SYS_OPEN, (u64)"/work/unlinked",
                      O_RDWR | O_CREAT | O_TRUNC, 0);
    if (fd != 3) fail(70);
    if (syscall3(SYS_FWRITE, (u64)fd, (u64)"UNLINKED", 8) != 8) fail(71);
    if (syscall3(SYS_SEEK, (u64)fd, 0, 0) != 0) fail(72);
    if (syscall3(SYS_UNLINK, (u64)"/work/unlinked", 0, 0) != 0) fail(73);

    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(74);
    if (pid == 0) {
        u8 part[4];
        if (syscall3(SYS_READ, (u64)fd, (u64)part, 4) != 4) fail(75);
        if (part[0] != 'U' || part[1] != 'N' || part[2] != 'L' ||
            part[3] != 'I') fail(76);
        if (syscall3(SYS_CLOSE, (u64)fd, 0, 0) != 0) fail(77);
        syscall3(SYS_EXIT, 11, 0, 0);
        for (;;) { }
    }
    if (wait_status(pid, 78) != 11) fail(79);
    u8 rest[4];
    if (syscall3(SYS_READ, (u64)fd, (u64)rest, 4) != 4) fail(80);
    if (rest[0] != 'N' || rest[1] != 'K' || rest[2] != 'E' ||
        rest[3] != 'D') fail(81);
    if (syscall3(SYS_READ, (u64)fd, (u64)rest, 4) != 0) fail(82);
    if (syscall3(SYS_CLOSE, (u64)fd, 0, 0) != 0) fail(83);
    if (syscall3(SYS_OPEN, (u64)"/work/unlinked", 0, 0) != -ENOENT) fail(84);
}

static void test_nested_fork(void) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) fail(90);
    if (pid == 0) {
        fork_global = 0x2222222222222222UL;
        i64 grand = syscall3(SYS_FORK, 0, 0, 0);
        if (grand < 0) fail(91);
        if (grand == 0) {
            fork_global = 0x3333333333333333UL;
            syscall3(SYS_EXIT, 21, 0, 0);
            for (;;) { }
        }
        if (wait_status(grand, 92) != 21) fail(93);
        if (fork_global != 0x2222222222222222UL) fail(94);
        syscall3(SYS_EXIT, 22, 0, 0);
        for (;;) { }
    }
    if (wait_status(pid, 95) != 22) fail(96);
    if (fork_global != 0xCAFEBABECAFEBABEUL) fail(97);
}

static void test_task_slot_exhaustion(void) {
    i64 pids[4];
    for (int i = 0; i < 4; i++) {
        i64 pid = syscall3(SYS_FORK, 0, 0, 0);
        if (pid < 0) fail(100 + i);
        if (pid == 0) {
            for (int j = 0; j < 4; j++) syscall3(SYS_YIELD, 0, 0, 0);
            syscall3(SYS_EXIT, 30 + i, 0, 0);
            for (;;) { }
        }
        pids[i] = pid;
    }
    i64 extra = syscall3(SYS_FORK, 0, 0, 0);
    if (extra != -ENOMEM) fail(110);
    for (int i = 0; i < 4; i++) {
        if (wait_status(pids[i], 111 + i) != 30 + i) fail(120 + i);
    }
}

static void run_core(void) {
    test_shared_and_cow();
    test_fork_exec();
    test_child_fault();
    test_unlinked_shared_fd();
    test_nested_fork();
    test_task_slot_exhaustion();
    write_str("FORK: probe ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    u64 argc = sp[0];
    char **argv = (char **)(sp + 1);
    if (argc < 2 || !str_eq(argv[1], "core")) {
        write_str("FORK: probe usage: forkprobe core\n");
        syscall3(SYS_EXIT, 91, 0, 0);
        for (;;) { }
    }
    run_core();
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
