/* Freestanding terminal query-reply and input-mode probe.
 *
 * Switches to raw mode, toggles bracketed-paste/mouse modes, sends DSR/CPR/DA
 * queries and verifies the exact replies arrive on stdin, restores terminal
 * attributes, and prints a final marker.
 */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE 1
#define SYS_EXIT  2
#define SYS_READ  7
#define SYS_FWRITE 13
#define SYS_TCGETATTR 23
#define SYS_TCSETATTR 24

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

static void write_lit(const char *s, u64 len) {
    syscall3(SYS_WRITE, (u64)s, len, 0);
}

#define W(s) write_lit((s), sizeof(s) - 1)

static void fail(int step) {
    write_lit("QUERY: probe bad step ", slen("QUERY: probe bad step "));
    char digits[8];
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
    while (n > 0) {
        char c = digits[--n];
        syscall3(SYS_FWRITE, 2, (u64)&c, 1);
    }
    char nl = '\n';
    syscall3(SYS_FWRITE, 2, (u64)&nl, 1);
    syscall3(SYS_EXIT, 93, 0, 0);
    for (;;) { }
}

static void check(int cond, int step) {
    if (!cond) fail(step);
}

static void read_exact(u8 *buf, int want, int step) {
    int got = 0;
    while (got < want) {
        i64 n = syscall3(SYS_READ, 0, (u64)(buf + got), (u64)(want - got));
        if (n <= 0) fail(step);
        got += (int)n;
    }
}

static void expect_bytes(const char *want, int want_len, int step) {
    u8 got[64];
    check(want_len <= (int)sizeof(got), step + 1);
    read_exact(got, want_len, step);
    for (int i = 0; i < want_len; i++) {
        if (got[i] != (u8)want[i]) fail(step);
    }
}

static void query_main(void) {
    i64 saved = syscall3(SYS_TCGETATTR, 0, 0, 0);
    check(saved == 7, 1);
    check(syscall3(SYS_TCSETATTR, 0, 0, 0) == 0, 2);

    W("\033[2J\033[H");
    W("\033[?2004h\033[?1000h\033[?1002h\033[?1003h\033[?1006h");
    W("\033[?1006l\033[?1003l\033[?1002l\033[?1000l\033[?2004l");

    W("\033[4;6H");
    W("\033[6n");
    expect_bytes("\033[4;6R", 6, 3);
    W("\033[5n");
    expect_bytes("\033[0n", 4, 4);
    W("\033[c");
    expect_bytes("\033[?1;2c", 7, 5);
    W("\033[>0c");
    expect_bytes("\033[>1;10;0c", 10, 6);

    W("\033[2;2H\033[6n\033[5n");
    expect_bytes("\033[2;2R\033[0n", 10, 7);

    check(syscall3(SYS_TCSETATTR, 0, (u64)saved, 0) == 0, 8);
    W("\033[3;1HQUERY: replies ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    (void)sp;
    query_main();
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
