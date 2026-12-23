#!/bin/sh
# Prueba del camino real de pdf-arena: compila el adaptador como lo haría `arena.py compilar` en una
# máquina limpia (CMake descarga el motor de GitHub en la etiqueta fijada y Zig 0.15.2 de ziglang.org,
# sin copia local ni Zig en el PATH) y pasa velocidad, estabilidad, conformidad e interactividad.
# Uso: ci/camino.sh [SEMILLA] [sin-velocidad] [REF del motor; vacío: la etiqueta fijada en el adaptador]
set -eu
SEMILLA=${1:-836952754}
echo "semilla: $SEMILLA"
ZZ=$(cd "$(dirname "$0")/.." && pwd)
A=$ZZ/../pdf-arena
[ -d "$A" ] || git clone --depth 1 https://github.com/devruso-php-caca/pdf-arena "$A"
cd "$A"
git log -1 --format='pdf-arena: %h %s'
B=$PWD/lectores/bin
mkdir -p "$B" "$ZZ/salida"
if command -v zig >/dev/null; then echo "ERROR: hay zig en el PATH; la prueba debe descargarlo"; exit 1; fi
mkdir -p medir/adaptadores/zigzagpdf
cp "$ZZ"/adaptador/zigzagpdf/* medir/adaptadores/zigzagpdf/
python3 "$ZZ/ci/registrar.py" . zigzagpdf
# la misma receta que las de kret-pdf-engine y BoquitaPDF en compilar()
cmake -S medir/adaptadores/zigzagpdf -B lectores/zigzagpdf -DCMAKE_BUILD_TYPE=Release \
  ${3:+-DZPDF_REF=$3} -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$B"
cmake --build lectores/zigzagpdf --parallel
git -C lectores/zigzagpdf/_deps/zpdf-src log -1 --format='motor descargado: %h %d %s' || true
ls -la "$B"
if [ "${2:-}" = sin-velocidad ]; then
  python3 generar.py abismo --semilla "$SEMILLA"
  python3 generar.py pergamino --semilla "$SEMILLA"
  python3 medir/referencia.py pergamino > /dev/null  # la pide interactividad.py
else
  python3 generar.py todos --semilla "$SEMILLA"
  python3 medir/referencia.py > /dev/null
  cat out/*.pdf > /dev/null
  : > medir/resultados.jsonl
  python3 medir/arena.py medir --lectores zigzagpdf --limite 300
  cp medir/resultados.jsonl "$ZZ/salida/"
  { echo "semilla: $SEMILLA"; python3 "$ZZ/ci/resumen.py" medir/resultados.jsonl out/medidas; } | tee "$ZZ/salida/resumen.txt"
fi
# corpus de estabilidad y conformidad
python3 hostil.py todos > /dev/null
python3 conforme.py todos > /dev/null
for f in estabilidad conformidad interactividad; do
  echo "== $f"
  : > medir/$f.jsonl
  python3 medir/$f.py medir --lectores zigzagpdf || echo "AVISO: $f medir terminó con error"
  cp medir/$f.jsonl "$ZZ/salida/" || true
  python3 medir/$f.py tabla 2>&1 | tee "$ZZ/salida/$f.txt" || true
done
