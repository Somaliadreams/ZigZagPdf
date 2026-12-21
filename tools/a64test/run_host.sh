#!/bin/sh
# Pruebas del JIT AArch64 en esta máquina (sin ARM): emulador propio contra la referencia y
# codificación contrastada con el ensamblador de LLVM (zig cc). Mismos argumentos que run.sh.
set -e
cd "$(dirname "$0")/../.."
Z=${ZIG:-zig}
PDFS=${1:-out}
OUT=zig-out/a64
mkdir -p "$OUT"
FILES=""
if [ -f "$PDFS/singularidad_oraculo.pdf" ]; then
  python tools/a64test/extract.py "$PDFS/singularidad_oraculo.pdf" "$OUT/oraculo.ps"
  python tools/a64test/extract.py "$PDFS/singularidad_firmamento.pdf" "$OUT/firmamento.ps"
  FILES="$OUT/oraculo.ps $OUT/firmamento.ps"
fi
"$Z" build a64host -Doptimize=ReleaseSafe --cache-dir zc
zig-out/bin/a64host --n "${N:-3000}" --asm "$OUT/enc.s" "$OUT/enc.bin" $FILES
"$Z" cc -target aarch64-linux-none -c "$OUT/enc.s" -o "$OUT/enc.o"
python tools/a64test/cmp_enc.py "$OUT/enc.o" "$OUT/enc.bin" "$OUT/enc.s"
