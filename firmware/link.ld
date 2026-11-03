/*
 * Linker script for the m20 firmware.
 *
 * The boot ROM copies the image (code, read-only data and .data's initial
 * values) from the SPI flash to 0xF00000 in SDRAM (mkimage.py writes the
 * header it reads; m20_image.h) and jumps to its start. Writable data,
 * .bss and the stack live in the top 128 KB of SDRAM: crt0.S copies .data
 * there and clears .bss. Between them, at 0xF80000, is the boot screen's
 * framebuffer (boot.c). Programs load from the start of SDRAM (loader.h:
 * LOAD_BASE, up to the firmware at +7 MB) and, once started, have all of
 * it: their own stack takes the top 128 KB again.
 */
ENTRY(_start)

MEMORY
{
    IMAGE (rx)  : ORIGIN = 0x00F00000, LENGTH = 512K
    RAM   (rwx) : ORIGIN = 0x00FE0000, LENGTH = 128K
}

SECTIONS
{
    .text : {
        KEEP(*(.text.start))
        *(.text*)
    } > IMAGE

    .rodata : {
        *(.rodata*)
        *(.srodata*)
    } > IMAGE

    .data : ALIGN(4) {
        _data_start = .;
        *(.data*)
        *(.sdata*)
        . = ALIGN(4);
        _data_end = .;
    } > RAM AT > IMAGE
    _data_load = LOADADDR(.data);

    .bss (NOLOAD) : ALIGN(4) {
        _bss_start = .;
        *(.sbss*)   /* small variables: GCC puts these apart on RISC-V */
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } > RAM

    _stack_top = ORIGIN(RAM) + LENGTH(RAM);
}
