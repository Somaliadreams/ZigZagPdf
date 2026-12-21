#!/bin/sh
# Arnés del JIT AArch64 en QEMU, en un comando:
#   tools/a64test/run.sh [carpeta con singularidad_oraculo.pdf y singularidad_firmamento.pdf]
# Variables: ZIG, QEMU (qemu-system-aarch64), A64CPU (CPU de LLVM para el arnés, apple_m1) y
# QCPU (CPU de QEMU, max). Sale con el código del arnés (0: todo igual bit a bit).
set -e
cd "$(dirname "$0")/../.."
Z=${ZIG:-zig}
QEMU=${QEMU:-qemu-system-aarch64}
PDFS=${1:-out}
OUT=zig-out/a64
mkdir -p "$OUT"
PROGS=""
if [ -f "$PDFS/singularidad_oraculo.pdf" ] && [ -f "$PDFS/singularidad_firmamento.pdf" ]; then
  python tools/a64test/extract.py "$PDFS/singularidad_oraculo.pdf" "$OUT/oraculo.ps"
  python tools/a64test/extract.py "$PDFS/singularidad_firmamento.pdf" "$OUT/firmamento.ps"
  PROGS="-Da64progs=$OUT"
else
  echo "sin los PDF en $PDFS: el arnés va sin oraculo ni firmamento"
fi
"$Z" build a64bare $PROGS -Da64cpu="${A64CPU:-apple_m1}" --cache-dir zc
ELF=zig-out/bin/a64test.elf
if [ ! -f "$QEMU" ] && ! command -v "$QEMU" >/dev/null 2>&1; then
  echo "QEMU no está ($QEMU): el arnés queda en $ELF. Para lanzarlo:"
  echo "  qemu-system-aarch64 -M virt -cpu ${QCPU:-max} -m 1G -nographic -nic none -semihosting -kernel $ELF"
  exit 2
fi
# -m 1G: bare.zig supone la RAM en 0x40000000..0x80000000
exec "$QEMU" -M virt -cpu "${QCPU:-max}" -m 1G -nographic -nic none -semihosting -kernel "$ELF"
