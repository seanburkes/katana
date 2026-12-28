/* Tiny ELF64 fixture that reads an unmapped user address to prove a
 * fault-killed process reports the tagged fault exit status. */

.section .text
.global _start
.type _start, @function
_start:
    movabsq $0x0000008000100000, %rax
    movq (%rax), %rax
.Lfault_hang:
    jmp .Lfault_hang
