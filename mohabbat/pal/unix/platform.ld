ENTRY(unix_platform_entry)

HIDDEN(__abi_base     = -0x20000);
HIDDEN(__globals_base = -0x10000);

SECTIONS
{
    . = 0;
    .payload :
    {
        HIDDEN(__payload_start = .);
        KEEP(*(.text.unix_platform_entry))
        *(.text*)
        *(.rodata*)
        . = ALIGN(16384);
        HIDDEN(__relro_start = .);
        *(.data.rel.ro .data.rel.ro.*)
        . = ALIGN(16384);
        HIDDEN(__relro_end = .);
        HIDDEN(__payload_end = .);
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
