/*
 * The boot ROM: 4 KB of block RAM at 0x000000 (rtl/bootrom.v). Code and
 * constants only: it keeps no variables outside its stack (bootrom.c).
 */
ENTRY(_start)

MEMORY
{
    ROM (rx) : ORIGIN = 0x00000000, LENGTH = 4K
}

SECTIONS
{
    .text : {
        KEEP(*(.text.start))
        *(.text*)
        *(.rodata*)
        *(.srodata*)
    } > ROM

    .data : { *(.data*) *(.sdata*) *(.bss*) *(.sbss*) *(COMMON) } > ROM
    ASSERT(SIZEOF(.data) == 0, "the boot ROM can't have .data or .bss")
}
