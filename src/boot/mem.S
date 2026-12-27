/* Freestanding memory helpers emitted by the C compiler for aggregate copies.
 * System V x86-64 ABI; DF is clear by contract. */

.section .text

/* void *memcpy(void *dest, const void *src, size_t n) */
.global memcpy
.type memcpy, @function
memcpy:
    movq %rdi, %rax
    movq %rdx, %rcx
    rep movsb
    ret
.size memcpy, .-memcpy

/* void *memset(void *dest, int value, size_t n) */
.global memset
.type memset, @function
memset:
    movq %rdi, %r8
    movb %sil, %al
    movq %rdx, %rcx
    rep stosb
    movq %r8, %rax
    ret
.size memset, .-memset
