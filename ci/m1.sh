#!/bin/sh
# Integración continua en macOS ARM64: compila ZigZagPdf como lo haría pdf-arena (su CMake), con y
# sin el JIT AArch64, y lo mide con el propio arena.py junto a kret-pdf-engine y BoquitaPDF como
# referencia. Uso: ci/m1.sh [SEMILLA] [PDFS] [LECTORES] (listas separadas por espacios; vacío: todo)
set -eu
SEMILLA=${1:-860008013}
PDFS=${2:-}
LECTORES=${3:-zigzagpdf zigzagpdf-jit kret-pdf-engine boquitapdf}
ZZ=$(cd "$(dirname "$0")/.." && pwd)
A=$ZZ/../pdf-arena
[ -d "$A" ] || git clone --depth 1 https://github.com/devruso-php-caca/pdf-arena "$A"
cd "$A"
B=lectores/bin
mkdir -p "$B"
for n in zigzagpdf zigzagpdf-jit; do
  mkdir -p medir/adaptadores/$n
  cp "$ZZ"/adaptador/zigzagpdf/* medir/adaptadores/$n/
done
python3 "$ZZ/ci/registrar.py" . zigzagpdf zigzagpdf-jit
cmake -S medir/adaptadores/zigzagpdf -B lectores/zigzagpdf -DCMAKE_BUILD_TYPE=Release \
  -DZPDF_FUENTE="$ZZ" -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$PWD/$B"
cmake --build lectores/zigzagpdf --parallel
cmake -S medir/adaptadores/zigzagpdf-jit -B lectores/zigzagpdf-jit -DCMAKE_BUILD_TYPE=Release \
  -DZPDF_FUENTE="$ZZ" -DZZ_NOMBRE=zigzagpdf-jit -DZPDF_ZIG_EXTRA=-Da64jit=true \
  -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$PWD/$B"
cmake --build lectores/zigzagpdf-jit --parallel
for r in kret-pdf-engine boquitapdf; do
  case " $LECTORES " in *" $r "*) ;; *) continue ;; esac
  cmake -S medir/adaptadores/$r -B lectores/$r -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$PWD/$B" && cmake --build lectores/$r --parallel || echo "AVISO: $r no compila"
done
ls -la "$B"
if [ -n "$PDFS" ]; then
  for p in $PDFS; do python3 generar.py "$p" --semilla "$SEMILLA"; done
else
  python3 generar.py todos --semilla "$SEMILLA"
fi
# caché de disco caliente para todos: si no, el primer lector medido paga la lectura de los PDF
cat out/*.pdf > /dev/null
# solo los resultados de esta máquina (copia local de la arena)
: > medir/resultados.jsonl
python3 medir/arena.py medir --lectores $LECTORES ${PDFS:+--pdfs $PDFS} --limite 300
mkdir -p "$ZZ/salida"
cp medir/resultados.jsonl "$ZZ/salida/"
cp out/medidas/zigzagpdf*.ppm out/medidas/kret-pdf-engine_*.ppm "$ZZ/salida/" 2>/dev/null || true
python3 "$ZZ/ci/resumen.py" medir/resultados.jsonl out/medidas | tee "$ZZ/salida/resumen.txt"
