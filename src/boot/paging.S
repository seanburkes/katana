/* Katana control-register, MSR, TLB, and deliberate-paging-fault helpers.
 * All code follows the System V x86-64 ABI. */

.section .text

/* Control register accessors -------------------------------------------- */

.global katana_read_cr0
.type katana_read_cr0, @function
katana_read_cr0:
    movq %cr0, %rax
    ret
.size katana_read_cr0, .-katana_read_cr0

.global katana_write_cr0
.type katana_write_cr0, @function
katana_write_cr0:
    movq %rdi, %cr0
    ret
.size katana_write_cr0, .-katana_write_cr0

.global katana_read_cr3
.type katana_read_cr3, @function
katana_read_cr3:
    movq %cr3, %rax
    ret
.size katana_read_cr3, .-katana_read_cr3

.global katana_write_cr3
.type katana_write_cr3, @function
katana_write_cr3:
    movq %rdi, %cr3
    ret
.size katana_write_cr3, .-katana_write_cr3

.global katana_read_cr4
.type katana_read_cr4, @function
katana_read_cr4:
    movq %cr4, %rax
    ret
.size katana_read_cr4, .-katana_read_cr4

.global katana_write_cr4
.type katana_write_cr4, @function
katana_write_cr4:
    movq %rdi, %cr4
    ret
.size katana_write_cr4, .-katana_write_cr4

/* uint64_t katana_read_efer(void) ----- */
.global katana_read_efer
.type katana_read_efer, @function
katana_read_efer:
    movl $0xC0000080, %ecx
    rdmsr
    shlq $32, %rdx
    orq %rdx, %rax
    ret
.size katana_read_efer, .-katana_read_efer

/* void katana_write_efer(uint64_t value) ----- */
.global katana_write_efer
.type katana_write_efer, @function
katana_write_efer:
    movq %rdi, %rax
    movq %rdi, %rdx
    shrq $32, %rdx
    movl $0xC0000080, %ecx
    wrmsr
    ret
.size katana_write_efer, .-katana_write_efer

/* void katana_invlpg(uint64_t virtual_address) ----- */
.global katana_invlpg
.type katana_invlpg, @function
katana_invlpg:
    invlpg (%rdi)
    ret
.size katana_invlpg, .-katana_invlpg

/* uint32_t katana_cpuid_leaf1_edx(void)
 * CPUID leaf 1 EDX (feature flags, including PAT bit 16).
 * Preserve callee-saved rbx. */
.global katana_cpuid_leaf1_edx
.type katana_cpuid_leaf1_edx, @function
katana_cpuid_leaf1_edx:
    pushq %rbx
    movl $1, %eax
    xorl %ecx, %ecx
    cpuid
    movl %edx, %eax
    popq %rbx
    ret
.size katana_cpuid_leaf1_edx, .-katana_cpuid_leaf1_edx

/* Deliberate paging-fault triggers -------------------------------------- */

/* uint64_t katana_test_read_u64(uint64_t address) ----- */
.global katana_test_read_u64
.type katana_test_read_u64, @function
katana_test_read_u64:
    movq (%rdi), %rax
    ret
.size katana_test_read_u64, .-katana_test_read_u64

/* void katana_test_write_u64(uint64_t address) ----- */
.global katana_test_write_u64
.type katana_test_write_u64, @function
katana_test_write_u64:
    movq $0x1122334455667788, %rax
    movq %rax, (%rdi)
    ret
.size katana_test_write_u64, .-katana_test_write_u64

/* void katana_test_call_addr(uint64_t address) ----- */
.global katana_test_call_addr
.type katana_test_call_addr, @function
katana_test_call_addr:
    call *%rdi
    ret
.size katana_test_call_addr, .-katana_test_call_addr
