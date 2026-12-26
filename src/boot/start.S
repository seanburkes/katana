/* Katana Phase 1 entry point and port-I/O helpers (x86-64, System V ABI). */

.section .text

/* Limine enters here with IF and DF cleared, a >=64 KiB stack with an invalid
 * return address, and all general-purpose registers zeroed. Normalise the ABI
 * state, run Nim module initialisation once, then enter Nim's kmain. */
.global _start
.type _start, @function
_start:
    cli                     /* maskable interrupts stay off: no IDT loaded */
    cld                     /* SysV ABI requires the direction flag clear */
    andq $-16, %rsp         /* rsp is 16-byte aligned before a call */
    xorl %ebp, %ebp         /* terminate the frame-pointer chain */
    call NimMain            /* run Nim module initialisation exactly once */
    call kmain              /* C ABI entry into Nim */
    jmp katana_halt         /* kmain must not return; fail closed */
.size _start, .-_start

/* Nonreturning halt path: maskable interrupts disabled, repeated hlt. */
.global katana_halt
.type katana_halt, @function
katana_halt:
.Lhalt_loop:
    cli
    hlt
    jmp .Lhalt_loop
.size katana_halt, .-katana_halt

/* void katana_outb(uint16_t port, uint8_t value) */
.global katana_outb
.type katana_outb, @function
katana_outb:
    movl %edi, %edx
    movl %esi, %eax
    outb %al, %dx
    ret
.size katana_outb, .-katana_outb

/* uint8_t katana_inb(uint16_t port) */
.global katana_inb
.type katana_inb, @function
katana_inb:
    movl %edi, %edx
    inb %dx, %al
    movzbl %al, %eax
    ret
.size katana_inb, .-katana_inb
