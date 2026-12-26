OUTPUT_FORMAT(elf64-x86-64)
OUTPUT_ARCH(i386:x86-64)
ENTRY(_start)

PHDRS
{
    /* Writable: the bootloader updates the base revision tag in place. */
    limine_requests PT_LOAD FLAGS((1 << 1) | (1 << 2));
    text    PT_LOAD FLAGS((1 << 0) | (1 << 2));
    rodata  PT_LOAD FLAGS((1 << 2));
    data    PT_LOAD FLAGS((1 << 1) | (1 << 2));
}

SECTIONS
{
    /* Start mapping at the higher-half kernel base: -2 GiB */
    . = 0xffffffff80000000;

    __kernel_start = .;

    . = ALIGN(8);
    __limine_requests_start = .;

    .limine_requests : {
        KEEP(*(.limine_requests_start))
        KEEP(*(.limine_requests))
        KEEP(*(.limine_requests_end))
    } :limine_requests

    __limine_requests_end = .;

    . = ALIGN(CONSTANT(MAXPAGESIZE));
    __text_start = .;

    .text : {
        *(.text .text.*)
    } :text

    __text_end = .;

    /* Align to page boundary for Read-Only data */
    . = ALIGN(CONSTANT(MAXPAGESIZE));
    __rodata_start = .;

    .rodata : {
        *(.rodata .rodata.*)
    } :rodata

    __rodata_end = .;

    /* Align to page boundary for Writable data */
    . = ALIGN(CONSTANT(MAXPAGESIZE));
    __data_start = .;

    .data : {
        *(.data .data.*)
    } :data

    .bss (NOLOAD) : {
        *(.bss .bss.*)
        *(COMMON)
    } :data

    __data_end = .;
    __kernel_end = .;

    . = ALIGN(CONSTANT(MAXPAGESIZE));

    /* Discard unnecessary metadata sections */
    /DISCARD/ : {
        *(.eh_frame*)
        *(.note .note.*)
        *(.comment)
    }
}
