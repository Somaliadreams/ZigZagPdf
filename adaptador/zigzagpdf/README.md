# ZigZagPdf

Motor PDF propio en **Zig 0.15.2**, escrito desde la especificación (ISO 32000), sin MuPDF, PDFium
ni otras bibliotecas: analizador, Deflate (también en paralelo para flujos enormes), intérprete de
contenidos, rasterizador por área, fuentes (TrueType, CFF, Type 1, Type 3), imágenes (JPEG, JPEG
2000, JBIG2, CCITT), sombreados, patrones y transparencia. Reparte el dibujo de cada página entre
todos los núcleos con un pool de hilos propio.

Esta carpeta solo tiene el adaptador (`zigzagpdf.c`, con el protocolo de `comun.h`) y un
`CMakeLists.txt` que descarga el motor de su repositorio en la etiqueta fijada, compila su
biblioteca estática con `zig build lib` (API en C: `zpdf.h`) y enlaza el adaptador.

## Cómo se compila

    cmake -S medir/adaptadores/zigzagpdf -B lectores/zigzagpdf -DCMAKE_BUILD_TYPE=Release
    cmake --build lectores/zigzagpdf

- **Zig 0.15.2**: `-DZIG=/ruta/a/zig`, o el primero de esa versión en el PATH o en `lectores/zig`.
  Si no hay ninguno, CMake descarga el binario oficial de `ziglang.org` para el sistema (macOS y
  Linux, ARM64 y x86-64), comprueba su SHA-256 (fijado en `CMakeLists.txt`, sacado de
  `https://ziglang.org/download/index.json`) y lo deja en la carpeta de compilación. No usa brew.
- **El motor**: `ZPDF_GIT` y `ZPDF_REF` (repositorio y etiqueta); `-DZPDF_FUENTE=/ruta/al/codigo`
  compila una copia local en lugar de descargarla.
- Se compila con `-Doptimize=ReleaseFast -Dcpu=native`. La caché de Zig queda dentro de la
  carpeta de compilación.

## Qué hace el adaptador

Abre el PDF una vez (`zpdf_open_file`, fichero proyectado en memoria), lee la geometría de cada
página pedida (`zpdf_get_page_info`: caja visible con `/UserUnit` y `/Rotate`) y la dibuja en RGBA
directamente sobre el búfer del adaptador (`zpdf_render_page`). El tiempo de la página incluye la
geometría y el dibujo; el PPM se escribe fuera.

## Notas

- **Funciones tipo 4**: zpdf las compila a un núcleo vectorial (8 carriles en doble precisión).
  Además tiene un JIT a código máquina, pero solo para x86-64 con AVX en Windows; en macOS ARM
  usa el núcleo sin JIT (mismo resultado bit a bit, más lento en el oráculo).
- **Fuentes sin incrustar** (los rótulos de Helvetica del abismo): usa las del sistema (Arial,
  Times New Roman y Courier New de `/System/Library/Fonts/Supplemental` en macOS; en Linux, las de
  `msttcorefonts` o Liberation).
- Variables de entorno: `ZPDF_THREADS=N` fija el número de hilos; `ZPDF_NOJIT=1` desactiva el JIT.
