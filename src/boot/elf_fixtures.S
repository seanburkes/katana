/* Embed the host-built ELF64 fixture images in kernel rodata for the loader
 * self-test. The fixture build runs before assembly compilation. */

.section .rodata.elf_fixtures,"a",@progbits
.p2align 4
.global katana_elf_parent_start
katana_elf_parent_start:
.incbin "build/elf-fixtures/parent.elf"
.global katana_elf_parent_end
katana_elf_parent_end:

.p2align 4
.global katana_elf_child_start
katana_elf_child_start:
.incbin "build/elf-fixtures/child.elf"
.global katana_elf_child_end
katana_elf_child_end:

.p2align 4
.global katana_elf_fault_start
katana_elf_fault_start:
.incbin "build/elf-fixtures/fault.elf"
.global katana_elf_fault_end
katana_elf_fault_end:
