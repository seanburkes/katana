/* Katana interrupt-controller, MSR, CPUID, and IRQ-state helpers.
 * All code follows the System V x86-64 ABI. */

.section .text

/* Volatile MMIO accessors ------------------------------------------------ */

/* uint32_t katana_mmio_read32(uint64_t address) */
.global katana_mmio_read32
.type katana_mmio_read32, @function
katana_mmio_read32:
    movl (%rdi), %eax
    ret
.size katana_mmio_read32, .-katana_mmio_read32

/* void katana_mmio_write32(uint64_t address, uint32_t value) */
.global katana_mmio_write32
.type katana_mmio_write32, @function
katana_mmio_write32:
    movl %esi, (%rdi)
    ret
.size katana_mmio_write32, .-katana_mmio_write32

/* uint8_t katana_mmio_read8(uint64_t address) */
.global katana_mmio_read8
.type katana_mmio_read8, @function
katana_mmio_read8:
    movzbl (%rdi), %eax
    ret
.size katana_mmio_read8, .-katana_mmio_read8

/* uint16_t katana_mmio_read16(uint64_t address) */
.global katana_mmio_read16
.type katana_mmio_read16, @function
katana_mmio_read16:
    movzwl (%rdi), %eax
    ret
.size katana_mmio_read16, .-katana_mmio_read16

/* void katana_mmio_write8(uint64_t address, uint8_t value) */
.global katana_mmio_write8
.type katana_mmio_write8, @function
katana_mmio_write8:
    movb %sil, (%rdi)
    ret
.size katana_mmio_write8, .-katana_mmio_write8

/* void katana_mmio_write16(uint64_t address, uint16_t value) */
.global katana_mmio_write16
.type katana_mmio_write16, @function
katana_mmio_write16:
    movw %si, (%rdi)
    ret
.size katana_mmio_write16, .-katana_mmio_write16

/* void katana_mfence(void) / void katana_lfence(void) */
.global katana_mfence
.type katana_mfence, @function
katana_mfence:
    mfence
    ret
.size katana_mfence, .-katana_mfence

.global katana_lfence
.type katana_lfence, @function
katana_lfence:
    lfence
    ret
.size katana_lfence, .-katana_lfence

/* MSR helpers ------------------------------------------------------------ */

/* uint64_t katana_read_msr(uint32_t msr) */
.global katana_read_msr
.type katana_read_msr, @function
katana_read_msr:
    movl %edi, %ecx
    rdmsr
    shlq $32, %rdx
    orq %rdx, %rax
    ret
.size katana_read_msr, .-katana_read_msr

/* void katana_write_msr(uint32_t msr, uint64_t value) */
.global katana_write_msr
.type katana_write_msr, @function
katana_write_msr:
    movq %rsi, %rax
    movq %rsi, %rdx
    shrq $32, %rdx
    movl %edi, %ecx
    wrmsr
    ret
.size katana_write_msr, .-katana_write_msr

/* uint32_t katana_cpuid_apic_id(void)
 * CPUID leaf 1 EBX[31:24]. Preserve callee-saved rbx. */
.global katana_cpuid_apic_id
.type katana_cpuid_apic_id, @function
katana_cpuid_apic_id:
    pushq %rbx
    movl $1, %eax
    xorl %ecx, %ecx
    cpuid
    movl %ebx, %eax
    shrl $24, %eax
    popq %rbx
    ret
.size katana_cpuid_apic_id, .-katana_cpuid_apic_id

/* Interrupt-state helpers ------------------------------------------------ */

.global katana_cli
.type katana_cli, @function
katana_cli:
    cli
    ret
.size katana_cli, .-katana_cli

.global katana_sti
.type katana_sti, @function
katana_sti:
    sti
    ret
.size katana_sti, .-katana_sti

.global katana_hlt
.type katana_hlt, @function
katana_hlt:
    hlt
    ret
.size katana_hlt, .-katana_hlt

/* uint64_t katana_irq_save(void) / void katana_irq_restore(uint64_t flags) */
.global katana_irq_save
.type katana_irq_save, @function
katana_irq_save:
    pushfq
    cli
    popq %rax
    ret
.size katana_irq_save, .-katana_irq_save

.global katana_read_rflags
.type katana_read_rflags, @function
katana_read_rflags:
    pushfq
    popq %rax
    ret
.size katana_read_rflags, .-katana_read_rflags

/* uint64_t katana_rdtsc(void): ordered timestamp counter read. */
.global katana_rdtsc
.type katana_rdtsc, @function
katana_rdtsc:
    lfence
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    ret
.size katana_rdtsc, .-katana_rdtsc

.global katana_irq_restore
.type katana_irq_restore, @function
katana_irq_restore:
    pushq %rdi
    popfq
    ret
.size katana_irq_restore, .-katana_irq_restore

/* Software yield trap: enters the ISR path with vector 0x22 and returns
 * through whatever frame the scheduler chooses. */
.global katana_task_trap
.type katana_task_trap, @function
katana_task_trap:
    int $0x22
    ret
.size katana_task_trap, .-katana_task_trap

/* Explicit SPSC publication ordering: store-release / load-acquire on x86-64. */
.global katana_store_release_u32
.type katana_store_release_u32, @function
katana_store_release_u32:
    movl %esi, (%rdi)
    mfence
    ret
.size katana_store_release_u32, .-katana_store_release_u32

.global katana_load_acquire_u32
.type katana_load_acquire_u32, @function
katana_load_acquire_u32:
    movl (%rdi), %eax
    lfence
    ret
.size katana_load_acquire_u32, .-katana_load_acquire_u32

.global katana_store_release_u16
.type katana_store_release_u16, @function
katana_store_release_u16:
    movw %si, (%rdi)
    mfence
    ret
.size katana_store_release_u16, .-katana_store_release_u16

.global katana_load_acquire_u16
.type katana_load_acquire_u16, @function
katana_load_acquire_u16:
    movzwl (%rdi), %eax
    lfence
    ret
.size katana_load_acquire_u16, .-katana_load_acquire_u16

/* void katana_wait_irq(void): arm IF with interrupts masked on entry,
 * halt until one interrupt is delivered, then mask them again. STI defers
 * recognition until after HLT, closing the wakeup race. */
.global katana_wait_irq
.type katana_wait_irq, @function
katana_wait_irq:
    sti
    hlt
    cli
    ret
.size katana_wait_irq, .-katana_wait_irq

/* void katana_idle_forever(void): normal kernel idle loop with IF set. */
.global katana_idle_forever
.type katana_idle_forever, @function
katana_idle_forever:
    sti
.Lidle_forever:
    hlt
    jmp .Lidle_forever
.size katana_idle_forever, .-katana_idle_forever

/* uint64_t katana_test_ipi_regs(void)
 * Expect a pending external interrupt. Load known caller-saved GPR values,
 * enable interrupts, halt for delivery, then verify every register survived
 * the handler and iretq. Returns 1 on success, 2 if the handler ran but a
 * register changed. */
.global katana_test_ipi_regs
.type katana_test_ipi_regs, @function
katana_test_ipi_regs:
    movl $0x11223344, %eax
    movl $0x22334455, %ecx
    movl $0x33445566, %edx
    movl $0x44556677, %esi
    movl $0x55667788, %edi
    movl $0x66778899, %r8d
    movl $0x778899aa, %r9d
    movl $0x12345678, %r10d
    movl $0x23456789, %r11d
    sti
    hlt
    cli
    cmpq $0x11223344, %rax
    jne .Lipi_regs_bad
    cmpq $0x22334455, %rcx
    jne .Lipi_regs_bad
    cmpq $0x33445566, %rdx
    jne .Lipi_regs_bad
    cmpq $0x44556677, %rsi
    jne .Lipi_regs_bad
    cmpq $0x55667788, %rdi
    jne .Lipi_regs_bad
    cmpq $0x66778899, %r8
    jne .Lipi_regs_bad
    cmpq $0x778899aa, %r9
    jne .Lipi_regs_bad
    cmpq $0x12345678, %r10
    jne .Lipi_regs_bad
    cmpq $0x23456789, %r11
    jne .Lipi_regs_bad
    movl $1, %eax
    ret
.Lipi_regs_bad:
    movl $2, %eax
    ret
.size katana_test_ipi_regs, .-katana_test_ipi_regs
