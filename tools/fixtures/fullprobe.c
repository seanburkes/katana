/* Freestanding full-screen terminal operations probe.
 *
 * Emits a deterministic split-write stream exercising scroll regions,
 * insert/delete/erase characters, insert/delete lines, scroll up/down, the
 * alternate screen buffer, and a final marker line.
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

static void full_main(void) {
    W("\033[2J\033[H\033[?25l");

    /* Scroll region rows 2..4: newline at the bottom margin moves only the region. */
    W("\033[1;1HAAAA\033[2;1HBBBB\033[3;1HCCCC\033[4;1HDDDD");
    W("\033[2;4r\033[4;1H\n");
    W("\033[r");

    /* Character edits: DCH, ICH, ECH on rows 5..7. */
    W("\033[5;1HABCDE\033[5;2H\033[2P");
    W("\033[6;1HABCDE\033[6;2H\033[2@");
    W("\033[7;1HABCDE\033[7;2H\033[2X");

    /* Line insert/delete inside rows 9..11. */
    W("\033[8;1HAAAA\033[9;1HBBBB\033[10;1HCCCC\033[11;1HDDDD");
    W("\033[9;11r\033[9;1H\033[L\033[9;1H\033[M");
    W("\033[r");

    /* Scroll up/down inside rows 13..14. */
    W("\033[12;1HU1\033[13;1HU2\033[14;1HU3");
    W("\033[13;14r\033[S\033[T");
    W("\033[r");

    /* Alternate screen: main row 16/cursor/red attr must survive the round trip. */
    W("\033[16;1HMAIN");
    W("\033[17;5H\033[31m");
    W("\033[?1049h");
    W("\033[0;32mALT");
    W("\033[?1049l");
    W("R");
    W("\033[0m");

    W("\033[18;1HFULL: fullscreen ok\n");
    W("\033[?25h");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    (void)sp;
    full_main();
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
