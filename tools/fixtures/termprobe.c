/* Freestanding ANSI terminal probe.
 *
 * Emits a deterministic, split-write escape stream exercising SGR colors and
 * attributes, cursor addressing, erase-line, save/restore, malformed/OSC
 * recovery, cursor hide/show, and a final marker line.
 */

typedef unsigned long u64;
typedef long i64;
typedef unsigned char u8;

#define SYS_WRITE 1
#define SYS_EXIT  2

static i64 syscall3(u64 number, u64 a, u64 b, u64 c) {
    i64 ret;
    __asm__ volatile ("int $0x80"
        : "=a"(ret)
        : "a"(number), "D"(a), "S"(b), "d"(c)
        : "rcx", "r11", "memory");
    return ret;
}

static void write_lit(const char *s, u64 len) {
    syscall3(SYS_WRITE, (u64)s, len, 0);
}

#define W(s) write_lit((s), sizeof(s) - 1)

static const char overlong_sequence[] =
    "\033[9999999999999999999999999999999999999999x";

static void term_main(void) {
    W("\033");
    W("[2J\033[H");
    W("\033[0;31m");
    W("R");
    W("\033[1;3H");
    W("\033[0;1");
    W(";31m");
    W("B");
    W("\033[1;5H\033[0;44m ");
    W("\033[2;2H\033[0;32mG");
    W("\033[2;5H\033[0;7;33mY");
    W("\033[3;1H\033[0;33m");
    W("JUNK");
    W("\033[3;3H\033[0m\033[0K");
    W("\033[4;1H\033[0;35m\0337\033[1;1H\033[0m\0338S");
    W("\033[5;1H\033[0m");
    write_lit(overlong_sequence, sizeof(overlong_sequence) - 1);
    W("\033[5z\033]0;title\x07");
    W("\033[0;36mM");
    W("\033[?25l\033[?25h");
    W("\033[6;1H\033[0mTERM: ansi ok\n");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    (void)sp;
    term_main();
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
