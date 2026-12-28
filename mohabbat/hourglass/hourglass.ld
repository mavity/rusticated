ENTRY(hourglass_entry)

HIDDEN(__abi_base     = -0x20000);
HIDDEN(__globals_base = -0x10000);

SECTIONS
{
    . = 0;
    .payload :
    {
        KEEP(*(.text.hourglass_entry))
        *(.text*)
        *(.rodata*)
        *(.data.rel.ro .data.rel.ro.*)
        . = ALIGN(16);
        HIDDEN(hourglass_code_end = .);
    }

    /DISCARD/ :
    {
        *(.comment*)
        *(.eh_frame*)
        *(.note*)
        *(.data .data.*)
        *(.bss*)
        *(COMMON)
        *(.got*)
        *(.plt*)
    }
}
