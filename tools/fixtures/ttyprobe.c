/* Freestanding line-discipline / termios / terminal-signal probe.
 *
 * Runs from the initramfs as /bin/ttyprobe. Modes (argv[0]):
 *   attrs    - default flags, invalid flag/descriptor errors, ENOTTY, SIGKILL ignore rejection
 *   sig      - ignored SIGINT survives kill, default SIGKILL terminates with status 137
 *   raw      - raw mode read of three bytes including Ctrl-C as data, no echo
 *   canon    - canonical read of one line echoed by the kernel
 *   waitint  - block reading the terminal until Ctrl-C terminates the task (130)
 */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE   1
#define SYS_EXIT    2
#define SYS_YIELD   3
#define SYS_WAIT    4
#define SYS_OPEN    6
#define SYS_READ    7
#define SYS_CLOSE   8
#define SYS_FWRITE 13
#define SYS_FORK   18
#define SYS_PIPE   21
#define SYS_TCGETATTR 23
#define SYS_TCSETATTR 24
#define SYS_SIGNAL 25
#define SYS_KILL   26

#define SIGINT 2
#define SIGKILL 9
#define SIG_IGN 1
#define SIG_DFL 0

#define EBADF 9
#define EINVAL 22
#define ENOTTY 25
#define ESRCH 3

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

static void write_err_char(char c) {
    syscall3(SYS_FWRITE, 2, (u64)&c, 1);
}

__attribute__((noinline)) static void fail(int step) {
    write_str("TTY: probe bad step ");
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
    while (n > 0) write_err_char(digits[--n]);
    write_err_char('\n');
    syscall3(SYS_EXIT, 91, 0, 0);
    for (;;) { }
}

static void check(int cond, int step) {
    if (!cond) fail(step);
}

static i64 tcget(int fd) {
    return syscall3(SYS_TCGETATTR, (u64)fd, 0, 0);
}

static i64 tcset(int fd, u64 flags) {
    return syscall3(SYS_TCSETATTR, (u64)fd, flags, 0);
}

static void mode_attrs(void) {
    check(tcget(0) == 7, 1);
    check(tcget(1) == 7, 2);
    check(tcset(0, 0x100) == -EINVAL, 3);
    check(tcget(0) == 7, 4);
    check(tcset(0, 0) == 0, 5);
    check(tcget(0) == 0, 6);
    check(tcset(0, 7) == 0, 7);
    check(tcget(0) == 7, 8);

    i64 fd = syscall3(SYS_OPEN, (u64)"/data/hello.txt", 0, 0);
    check(fd >= 3, 9);
    check(tcget((int)fd) == -ENOTTY, 10);
    check(tcset((int)fd, 7) == -ENOTTY, 11);
    syscall3(SYS_CLOSE, (u64)fd, 0, 0);
    check(tcget(7) == -EBADF, 12);
    check(tcset(7, 7) == -EBADF, 13);

    check(syscall3(SYS_SIGNAL, SIGKILL, SIG_IGN, 0) == -EINVAL, 14);
    check(syscall3(SYS_SIGNAL, 99, SIG_IGN, 0) == -EINVAL, 15);
    check(syscall3(SYS_KILL, 0, SIGINT, 0) == -ESRCH, 16);
    check(syscall3(SYS_KILL, 200, SIGINT, 0) == -ESRCH, 17);
    check(syscall3(SYS_SIGNAL, SIGINT, SIG_IGN, 0) == 0, 18);
    check(syscall3(SYS_SIGNAL, SIGINT, SIG_DFL, 0) == 0, 19);
    write_str("TTY: attrs ok\n");
}

static void mode_sig(void) {
    u64 readyFds[2];
    u64 releaseFds[2];
    readyFds[0] = 0; readyFds[1] = 0;
    releaseFds[0] = 0; releaseFds[1] = 0;
    check(syscall3(SYS_PIPE, (u64)readyFds, 0, 0) == 0, 30);
    check(syscall3(SYS_PIPE, (u64)releaseFds, 0, 0) == 0, 31);
    int readyRead = (int)readyFds[0];
    int readyWrite = (int)readyFds[1];
    int releaseRead = (int)releaseFds[0];
    int releaseWrite = (int)releaseFds[1];
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    check(pid >= 0, 32);
    if (pid == 0) {
        check(syscall3(SYS_SIGNAL, SIGINT, SIG_IGN, 0) == 0, 33);
        u8 ready = 'r';
        check(syscall3(SYS_FWRITE, (u64)readyWrite, (u64)&ready, 1) == 1, 34);
        u8 release = 0;
        check(syscall3(SYS_READ, (u64)releaseRead, (u64)&release, 1) == 1, 35);
        write_str("TTY: child survived\n");
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    u8 ready = 0;
    check(syscall3(SYS_READ, (u64)readyRead, (u64)&ready, 1) == 1, 36);
    check(ready == 'r', 37);
    check(syscall3(SYS_KILL, (u64)pid, 99, 0) == -EINVAL, 38);
    check(syscall3(SYS_KILL, (u64)pid, SIGINT, 0) == 0, 39);
    u8 release = 'x';
    check(syscall3(SYS_FWRITE, (u64)releaseWrite, (u64)&release, 1) == 1, 40);
    u64 status = 0;
    check(syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0) == pid, 41);
    check(status == 0, 42);
    syscall3(SYS_CLOSE, (u64)readyRead, 0, 0);
    syscall3(SYS_CLOSE, (u64)readyWrite, 0, 0);
    syscall3(SYS_CLOSE, (u64)releaseRead, 0, 0);
    syscall3(SYS_CLOSE, (u64)releaseWrite, 0, 0);
    write_str("TTY: sig ok\n");

    i64 killPid = syscall3(SYS_FORK, 0, 0, 0);
    check(killPid >= 0, 43);
    if (killPid == 0) {
        for (;;) {
            syscall3(SYS_YIELD, 0, 0, 0);
        }
    }
    syscall3(SYS_YIELD, 0, 0, 0);
    check(syscall3(SYS_KILL, (u64)killPid, SIGKILL, 0) == 0, 44);
    status = 0;
    check(syscall3(SYS_WAIT, (u64)killPid, (u64)&status, 0) == killPid, 45);
    check(status == 137, 46);
    write_str("TTY: kill ok\n");
}

static void mode_raw(void) {
    i64 saved = tcget(0);
    check(saved >= 0, 50);
    check(tcset(0, 0) == 0, 51);
    check(tcget(0) == 0, 52);
    write_str("TTY: raw ready\n");
    u8 buf[3];
    int total = 0;
    while (total < 3) {
        i64 n = syscall3(SYS_READ, 0, (u64)(buf + total), (u64)(3 - total));
        check(n > 0, 53);
        total += (int)n;
    }
    check(buf[0] == 'A' && buf[1] == 3 && buf[2] == 'B', 54);
    check(tcset(0, (u64)saved) == 0, 55);
    check(tcget(0) == saved, 56);
    write_str("TTY: raw ok\n");
}

static void mode_canon(void) {
    i64 saved = tcget(0);
    check(saved == 7, 60);
    write_str("TTY: canon ready\n");
    char buf[8];
    i64 n = syscall3(SYS_READ, 0, (u64)buf, sizeof(buf));
    check(n == 4, 61);
    check(buf[0] == 'h' && buf[1] == 'i' && buf[2] == '!' &&
          buf[3] == '\n', 62);
    write_str("TTY: canon ok\n");
}

static void mode_waitint(void) {
    write_str("TTY: waitint ready\n");
    char ch = 0;
    for (;;) {
        i64 n = syscall3(SYS_READ, 0, (u64)&ch, 1);
        (void)n;
    }
}

void probe_main(u64 *sp) {
    int argc = (int)sp[0];
    char **argv = (char **)&sp[1];
    if (argc < 1) fail(100);
    const char *mode = argv[0];
    if (str_eq(mode, "attrs")) {
        mode_attrs();
    } else if (str_eq(mode, "sig")) {
        mode_sig();
    } else if (str_eq(mode, "raw")) {
        mode_raw();
    } else if (str_eq(mode, "canon")) {
        mode_canon();
    } else if (str_eq(mode, "waitint")) {
        mode_waitint();
    } else {
        fail(101);
    }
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
