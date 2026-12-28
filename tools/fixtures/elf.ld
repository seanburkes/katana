ENTRY(_start)

SECTIONS {
    . = 0x0000008000000000;
    .text : ALIGN(0x1000) {
        *(.text*)
    }
    . = ALIGN(0x1000);
    .rodata : {
        *(.rodata*)
    }
    . = ALIGN(0x1000);
    .data : {
        *(.data*)
    }
    .bss : ALIGN(8) {
        *(.bss*)
        *(COMMON)
    }
    /DISCARD/ : {
        *(.comment)
        *(.note*)
        *(.eh_frame*)
    }
}
