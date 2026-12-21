/* Arnés del JIT AArch64 en qemu-system-aarch64 -M virt: la RAM empieza en 0x40000000; el
   código va un poco más arriba (QEMU deja el árbol de dispositivos al principio). */
ENTRY(_start)
SECTIONS
{
  . = 0x40200000;
  .text : {
    KEEP(*(.text.boot))
    *(.text.vectors)
    *(.text .text.*)
  }
  .rodata : ALIGN(16) { *(.rodata .rodata.*) }
  .data : ALIGN(16) { *(.data .data.*) *(.got .got.*) }
  .bss (NOLOAD) : ALIGN(16) {
    __bss_start = .;
    *(.bss .bss.*)
    *(COMMON)
    __bss_end = .;
  }
  . = ALIGN(16);
  . += 0x1000000;
  __stack_top = .;
  . = ALIGN(4096);
  __heap_start = .;
}
