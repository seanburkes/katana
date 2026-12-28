/* User-memory copy helper with a single-instruction fault fixup.
 *
 * katana_copy_user_mem(dst, src, len) copies with rep movsb. An active flag
 * and the recovery address are published while the copy runs. If a kernel
 * #PF occurs, the exception dispatcher rewrites the saved RIP to .Lfixup,
 * which returns 1 from the same call frame without unwinding it. The wrapper
 * in src/uaccess.nim masks interrupts across the call so the active address
 * space and page tables cannot change underneath the copy.
 */

.section .text

.global katana_copy_user_mem
.type katana_copy_user_mem, @function
katana_copy_user_mem:
    cld
    movq %rdx, %rcx
    movq $1, katana_uaccess_active(%rip)
    leaq .Lfixup(%rip), %rax
    movq %rax, katana_uaccess_fixup(%rip)
    rep movsb
    movq $0, katana_uaccess_active(%rip)
    movq $0, katana_uaccess_fixup(%rip)
    xorl %eax, %eax
    ret
.Lfixup:
    movq $0, katana_uaccess_active(%rip)
    movq $0, katana_uaccess_fixup(%rip)
    movl $1, %eax
    ret
.size katana_copy_user_mem, .-katana_copy_user_mem

.section .bss
.balign 8
.global katana_uaccess_active
katana_uaccess_active:
    .quad 0
.global katana_uaccess_fixup
katana_uaccess_fixup:
    .quad 0
