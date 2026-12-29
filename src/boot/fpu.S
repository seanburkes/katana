/* Per-task x87/SSE state helpers. The kernel never uses FP/SIMD registers;
 * these wrappers only name memory operands on 16-byte-aligned 512-byte
 * FXSAVE areas. All code follows the System V x86-64 ABI. */

.section .text

/* void katana_fpu_save(void *area) ----- */
.global katana_fpu_save
.type katana_fpu_save, @function
katana_fpu_save:
    fxsave (%rdi)
    ret
.size katana_fpu_save, .-katana_fpu_save

/* void katana_fpu_restore(const void *area) ----- */
.global katana_fpu_restore
.type katana_fpu_restore, @function
katana_fpu_restore:
    fxrstor (%rdi)
    ret
.size katana_fpu_restore, .-katana_fpu_restore
