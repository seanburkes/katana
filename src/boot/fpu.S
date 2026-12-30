/* Per-task x87/SSE/AVX state helpers. The kernel never uses FP/SIMD
 * registers; these wrappers only name memory operands on aligned state areas
 * and use CPUID/XGETBV/XSETBV for policy setup. All code follows the System V
 * x86-64 ABI. */

.section .text

/* uint32_t katana_cpuid_max_leaf(void): CPUID leaf 0 EAX. */
.global katana_cpuid_max_leaf
.type katana_cpuid_max_leaf, @function
katana_cpuid_max_leaf:
    pushq %rbx
    xorl %eax, %eax
    xorl %ecx, %ecx
    cpuid
    movl %eax, %eax
    popq %rbx
    ret
.size katana_cpuid_max_leaf, .-katana_cpuid_max_leaf

/* uint32_t katana_cpuid_leaf1_ecx(void): CPUID leaf 1 ECX. */
.global katana_cpuid_leaf1_ecx
.type katana_cpuid_leaf1_ecx, @function
katana_cpuid_leaf1_ecx:
    pushq %rbx
    movl $1, %eax
    xorl %ecx, %ecx
    cpuid
    movl %ecx, %eax
    popq %rbx
    ret
.size katana_cpuid_leaf1_ecx, .-katana_cpuid_leaf1_ecx

/* uint32_t katana_cpuid_leaf0d_eax(uint32_t subleaf): leaf 0xD EAX. */
.global katana_cpuid_leaf0d_eax
.type katana_cpuid_leaf0d_eax, @function
katana_cpuid_leaf0d_eax:
    pushq %rbx
    movl %edi, %ecx
    movl $0xD, %eax
    cpuid
    movl %eax, %eax
    popq %rbx
    ret
.size katana_cpuid_leaf0d_eax, .-katana_cpuid_leaf0d_eax

/* uint32_t katana_cpuid_leaf0d_ebx(uint32_t subleaf): leaf 0xD EBX. */
.global katana_cpuid_leaf0d_ebx
.type katana_cpuid_leaf0d_ebx, @function
katana_cpuid_leaf0d_ebx:
    pushq %rbx
    movl %edi, %ecx
    movl $0xD, %eax
    cpuid
    movl %ebx, %eax
    popq %rbx
    ret
.size katana_cpuid_leaf0d_ebx, .-katana_cpuid_leaf0d_ebx

/* uint64_t katana_read_xcr0(void) */
.global katana_read_xcr0
.type katana_read_xcr0, @function
katana_read_xcr0:
    xorl %ecx, %ecx
    xgetbv
    shlq $32, %rdx
    orq %rdx, %rax
    ret
.size katana_read_xcr0, .-katana_read_xcr0

/* void katana_write_xcr0(uint64_t value) */
.global katana_write_xcr0
.type katana_write_xcr0, @function
katana_write_xcr0:
    movq %rdi, %rax
    movq %rdi, %rdx
    shrq $32, %rdx
    xorl %ecx, %ecx
    xsetbv
    ret
.size katana_write_xcr0, .-katana_write_xcr0

/* void katana_fpu_save(void *area): XSAVE x87/SSE/AVX components (XCR0=7). */
.global katana_fpu_save_xsave
.type katana_fpu_save_xsave, @function
katana_fpu_save_xsave:
    movl $7, %eax
    xorl %edx, %edx
    xsave (%rdi)
    ret
.size katana_fpu_save_xsave, .-katana_fpu_save_xsave

/* void katana_fpu_restore(const void *area): XRSTOR x87/SSE/AVX state. */
.global katana_fpu_restore_xsave
.type katana_fpu_restore_xsave, @function
katana_fpu_restore_xsave:
    movl $7, %eax
    xorl %edx, %edx
    xrstor (%rdi)
    ret
.size katana_fpu_restore_xsave, .-katana_fpu_restore_xsave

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
