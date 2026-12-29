/* Freestanding UTF-8 and wide-character terminal output probe.
 *
 * Emits valid narrow/combining/wide/malformed UTF-8 output through the shell,
 * then a final marker. The host script checks the exact raw COM1 byte stream
 * and framebuffer rendering cells.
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

static void utf8_main(void) {
    W("\033[2J\033[H\033[?25l");

    /* Row 0: ASCII A, narrow non-ASCII (fallback ?), ASCII B. */
    W("A" "\xC3\xA9" "B\n");

    /* Row 1: combining acute is zero-width; Z occupies the next cell. */
    W("e" "\xCC\x81" "Z\n");

    /* Row 2: CJK ideograph occupies two cells, then ASCII B. */
    W("\xE4\xB8\xAD" "B\n");

    /* Row 3: emoji occupies two cells, then ASCII C. */
    W("\xF0\x9F\x98\x80" "C\n");

    /* Row 4: fullwidth Latin A occupies two cells, then ASCII D. */
    W("\xEF\xBC\xA1" "D\n");

    /* Row 5: lone continuation byte becomes replacement ?, then X. */
    W("\x80X\n");

    /* Row 6: truncated sequence replaced at row 6; ESC still homes to row 7. */
    W("\xE2\x82" "\033[8;1HF\n");

    W("\033[9;1HUTF8: wide ok\n");
    W("\033[?25h");
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

void probe_main(u64 *sp) {
    (void)sp;
    utf8_main();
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
