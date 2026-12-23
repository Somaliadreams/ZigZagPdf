#!/bin/sh
# PDFs reales de pdf-arena en un Mac, con sus cuatro jueces (MuPDF, PDFium, Poppler y PDFKit) y su
# propio medir/reales.py. Los jueces se usan como programas, con los adaptadores de la arena.
# Uso: ci/reales.sh   (macOS arm64, con Homebrew; compila el motor de esta copia)
set -eu
ZZ=$(cd "$(dirname "$0")/.." && pwd)
A=$ZZ/../pdf-arena
S=$ZZ/salida
mkdir -p "$S"
[ -d "$A" ] || git clone -q --depth 1 https://github.com/devruso-php-caca/pdf-arena "$A"
cd "$A"
git log -1 --format='pdf-arena: %h %s'
cp medir/reales_corpus.json "$S/corpus_oficial.json"
B=$PWD/lectores/bin
D=$PWD/medir/adaptadores
mkdir -p "$B" lectores/mupdf lectores/pdfium
(
  cd lectores/mupdf
  curl -fsSLo m.tgz https://mupdf.com/downloads/archive/mupdf-1.28.7-source.tar.gz
  tar xzf m.tgz
  cd mupdf-1.28.7-source
  make -j"$(sysctl -n hw.ncpu)" build=release HAVE_X11=no HAVE_GLUT=no libs > "$S/mupdf.log" 2>&1
)
M=$PWD/lectores/mupdf/mupdf-1.28.7-source
cc -O2 -I "$D" -I "$M/include" "$D/mupdf.c" "$M/build/release/libmupdf.a" "$M/build/release/libmupdf-third.a" -lm -o "$B/mupdf"
curl -fsSL https://github.com/bblanchon/pdfium-binaries/releases/download/chromium%2F8206/pdfium-mac-arm64.tgz | tar xz -C lectores/pdfium
P=$PWD/lectores/pdfium
cc -O2 '-DPDFIUM_VERSION="8206"' -I "$D" -I "$P/include" "$D/pdfium.c" -L "$P/lib" -lpdfium "-Wl,-rpath,$P/lib" -o "$B/pdfium"
install_name_tool -change ./libpdfium.dylib "$P/lib/libpdfium.dylib" "$B/pdfium" 2>/dev/null || true
c++ -O2 -std=c++17 -I "$D" "$D/poppler.cpp" $(pkg-config --cflags --libs poppler-cpp) -o "$B/poppler"
swiftc -O "$D/pdfkit.swift" -o "$B/pdfkit"
mkdir -p medir/adaptadores/zigzagpdf
cp "$ZZ"/adaptador/zigzagpdf/* medir/adaptadores/zigzagpdf/
cmake -S medir/adaptadores/zigzagpdf -B lectores/zigzagpdf -DCMAKE_BUILD_TYPE=Release \
  -DZPDF_FUENTE="$ZZ" -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$B" > /dev/null
cmake --build lectores/zigzagpdf --parallel
ls -la "$B"
python3 medir/reales.py consenso
: > medir/reales.jsonl
python3 medir/reales.py medir --lectores zigzagpdf mupdf pdfium poppler pdfkit
cp medir/reales.jsonl "$S/"
cp medir/reales_corpus.json "$S/corpus_ci.json"
cp -r out/reales/bloques "$S/"
python3 "$ZZ/ci/reales_resumen.py" "$S" "$PWD/medir" "$B" "$PWD/out/reales/pdfjs/test/pdfs" | tee "$S/resumen.txt"
