/* Freestanding process-group / session / job-control probe.
 *
 * Runs from the initramfs as /bin/jobprobe. Modes (argv[0]):
 *   model  - ring-3 checks for groups, sessions, foreground pgrp, stop/continue, wait options
 *   spin   - print a ready marker then yield forever until stopped/continued/killed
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
#define SYS_SIGNAL 25
#define SYS_KILL   26
#define SYS_GETPID 27
#define SYS_SETPGID 28
#define SYS_GETPGID 29
#define SYS_SETSID 30
#define SYS_GETSID 31
#define SYS_TCGETPGRP 32
#define SYS_TCSETPGRP 33

#define SIGCONT 18
#define SIGSTOP 19
#define SIGTSTP 20
#define SIGKILL 9
#define SIG_DFL 0
#define SIG_IGN 1

#define WAIT_STOPPED_OPT 1
#define WAIT_NOHANG_OPT 2
#define WAIT_STOPPED_TAG 0x4000000000000000UL

#define ESRCH 3
#define EBADF 9
#define EPERM 13
#define EINVAL 22
#define ENOTTY 25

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
    write_str("JOB: probe bad step ");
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
    syscall3(SYS_EXIT, 92, 0, 0);
    for (;;) { }
}

static void check(int cond, int step) {
    if (!cond) fail(step);
}

static i64 getpid(void) { return syscall3(SYS_GETPID, 0, 0, 0); }
static i64 setpgid(i64 pid, i64 pgid) {
    return syscall3(SYS_SETPGID, (u64)pid, (u64)pgid, 0);
}
static i64 getpgid(i64 pid) { return syscall3(SYS_GETPGID, (u64)pid, 0, 0); }
static i64 setsid(void) { return syscall3(SYS_SETSID, 0, 0, 0); }
static i64 getsid(i64 pid) { return syscall3(SYS_GETSID, (u64)pid, 0, 0); }
static i64 tcgetpgrp(int fd) { return syscall3(SYS_TCGETPGRP, (u64)fd, 0, 0); }
static i64 tcsetpgrp(int fd, i64 pgid) {
    return syscall3(SYS_TCSETPGRP, (u64)fd, (u64)pgid, 0);
}

static void mode_model(void) {
    i64 pid = getpid();
    check(pid > 0, 1);
    check(getpgid(0) == getpgid(pid), 2);
    check(setpgid(0, 0) == 0, 3);
    check(getpgid(0) == pid, 4);
    check(getpgid(pid) == pid, 5);
    check(getsid(0) == getsid(pid), 6);
    check(setpgid(0, 5) == -EPERM, 7);
    check(getpgid(999) == -ESRCH, 8);
    check(getsid(999) == -ESRCH, 9);
    check(tcgetpgrp(7) == -EBADF, 10);
    check(tcsetpgrp(7, pid) == -EBADF, 11);
    i64 fd = syscall3(SYS_OPEN, (u64)"/data/hello.txt", 0, 0);
    check(fd >= 3, 12);
    check(tcgetpgrp((int)fd) == -ENOTTY, 13);
    check(tcsetpgrp((int)fd, pid) == -ENOTTY, 14);
    syscall3(SYS_CLOSE, (u64)fd, 0, 0);
    check(syscall3(SYS_SIGNAL, SIGSTOP, SIG_IGN, 0) == -EINVAL, 15);
    check(syscall3(SYS_SIGNAL, SIGCONT, SIG_IGN, 0) == -EINVAL, 16);
    check(syscall3(SYS_SIGNAL, SIGTSTP, SIG_IGN, 0) == 0, 17);
    check(syscall3(SYS_SIGNAL, SIGTSTP, SIG_DFL, 0) == 0, 18);

    i64 sid = setsid();
    check(sid == pid, 19);
    check(getsid(0) == pid, 20);
    check(getpgid(0) == pid, 21);
    check(setsid() == -EPERM, 22);
    check(tcgetpgrp(0) == pid, 23);
    check(tcsetpgrp(0, pid) == 0, 24);
    check(tcsetpgrp(0, 999) == -ESRCH, 25);
    write_str("JOB: groups ok\n");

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
    i64 child = syscall3(SYS_FORK, 0, 0, 0);
    check(child >= 0, 32);
    if (child == 0) {
        check(setpgid(0, 0) == 0, 33);
        u8 ready = 'r';
        check(syscall3(SYS_FWRITE, (u64)readyWrite, (u64)&ready, 1) == 1, 34);
        u8 release = 0;
        check(syscall3(SYS_READ, (u64)releaseRead, (u64)&release, 1) == 1, 35);
        write_str("JOB: child continued\n");
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    check(setpgid(child, child) == 0, 36);
    u8 ready = 0;
    check(syscall3(SYS_READ, (u64)readyRead, (u64)&ready, 1) == 1, 37);
    check(ready == 'r', 38);
    check(getpgid(child) == child, 39);
    check(getsid(child) == getsid(0), 40);
    check(syscall3(SYS_KILL, (u64)(-(i64)child), SIGTSTP, 0) == 0, 41);
    u64 st = 0;
    check(syscall3(SYS_WAIT, (u64)child, (u64)&st,
                   WAIT_STOPPED_OPT) == child, 42);
    check(st == (WAIT_STOPPED_TAG | SIGTSTP), 43);
    st = 0;
    check(syscall3(SYS_WAIT, (u64)child, (u64)&st,
                   WAIT_STOPPED_OPT | WAIT_NOHANG_OPT) == 0, 44);
    check(getpgid(child) == child, 45);
    check(syscall3(SYS_KILL, (u64)(-(i64)child), SIGCONT, 0) == 0, 46);
    u8 release = 'x';
    check(syscall3(SYS_FWRITE, (u64)releaseWrite, (u64)&release, 1) == 1, 47);
    st = 0;
    check(syscall3(SYS_WAIT, (u64)child, (u64)&st, 0) == child, 48);
    check(st == 0, 49);
    syscall3(SYS_CLOSE, (u64)readyRead, 0, 0);
    syscall3(SYS_CLOSE, (u64)readyWrite, 0, 0);
    syscall3(SYS_CLOSE, (u64)releaseRead, 0, 0);
    syscall3(SYS_CLOSE, (u64)releaseWrite, 0, 0);
    write_str("JOB: stop ok\n");

    i64 spin = syscall3(SYS_FORK, 0, 0, 0);
    check(spin >= 0, 50);
    if (spin == 0) {
        for (;;) syscall3(SYS_YIELD, 0, 0, 0);
    }
    check(setpgid(spin, spin) == 0, 51);
    check(syscall3(SYS_WAIT, (u64)spin, (u64)&st,
                   WAIT_NOHANG_OPT) == 0, 52);
    check(tcsetpgrp(0, spin) == 0, 53);
    check(tcgetpgrp(0) == spin, 54);
    check(tcsetpgrp(0, pid) == 0, 55);
    check(syscall3(SYS_KILL, (u64)(-(i64)spin), SIGKILL, 0) == 0, 56);
    st = 0;
    check(syscall3(SYS_WAIT, (u64)spin, (u64)&st, 0) == spin, 57);
    check(st == 137, 58);
    write_str("JOB: foreground ok\n");

    i64 other = syscall3(SYS_FORK, 0, 0, 0);
    check(other >= 0, 60);
    if (other == 0) {
        i64 s = setsid();
        if (s < 0) syscall3(SYS_EXIT, 10, 0, 0);
        i64 err = tcsetpgrp(0, getpid());
        syscall3(SYS_EXIT, err == -EPERM ? 0 : 11, 0, 0);
        for (;;) { }
    }
    st = 0;
    check(syscall3(SYS_WAIT, (u64)other, (u64)&st, 0) == other, 61);
    check(st == 0, 62);
    write_str("JOB: session ok\n");
    write_str("JOB: model ok\n");
}

static void mode_spin(void) {
    write_str("JOB: spin ready\n");
    for (;;) {
        syscall3(SYS_YIELD, 0, 0, 0);
    }
}

void probe_main(u64 *sp) {
    int argc = (int)sp[0];
    char **argv = (char **)&sp[1];
    if (argc < 1) fail(100);
    const char *mode = argv[0];
    if (str_eq(mode, "model")) {
        mode_model();
    } else if (str_eq(mode, "spin")) {
        mode_spin();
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
