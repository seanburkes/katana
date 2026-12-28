ENTRY(_start)

SECTIONS {
    . = 0x0000008000000000;
    .text : ALIGN(0x1000) {
        *(.text*)
        *(.ltext*)
    }
    . = ALIGN(0x1000);
    .rodata : {
        *(.rodata*)
        *(.lrodata*)
    }
    . = ALIGN(0x1000);
    .data : {
        *(.data*)
        *(.ldata*)
    }
    .bss : ALIGN(8) {
        *(.bss*)
        *(.lbss*)
        *(COMMON)
    }
    /DISCARD/ : {
        *(.comment)
        *(.note*)
        *(.eh_frame*)
    }
}
