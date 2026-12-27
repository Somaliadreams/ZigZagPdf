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

- **Funciones tipo 4**: zpdf las compila a un núcleo vectorial (8 carriles en doble precisión) y,
  encima, a código máquina con un JIT propio: AArch64 con NEON (macOS ARM, activado por defecto) y
  x86-64 con AVX2. El JIT da el mismo resultado bit a bit que el núcleo sin JIT (`ZPDF_NOJIT=1`).
- **Cadenas modulares**: si una función tipo 4, una vez normalizada, es una cadena de 64 o más pasos
  `(x, y) -> (y, (x + a·y² + c·y + k) mod d)` con `d` entero constante y `a` 0 o 1 (`a`, `c` y `k`
  pueden cambiar en cada paso), se evalúa con aritmética entera (i16 vectorial, o i32 exacto para
  `d < 2^24` si todos los pasos son `x + y² + k`). Se reconoce por su forma algebraica, no por bytes
  ni por la semilla. Al compilar se comprueban los límites de la aritmética, y el código del JIT,
  además, con muestras frente a la misma recurrencia en enteros exactos; si no cuadra, no se usa.
- **Contenidos muy repetitivos** (planos, mapas, gráficas; en la arena, el abismo): el lector aprende
  sobre la marcha la forma de cada registro (los operadores y dónde van las cifras) y reconoce por
  vectores los que la repiten con otros números; lo que no encaja va por el lector normal. No hay
  formas fijadas de antemano ni se omite nada: se dibujan todos los registros.
- **Lo que se aproxima**: en los trazados enormes (más de 16.000 tramos) de líneas de menos de un cuarto
  de píxel cruzadas en múltiples ángulos, la cobertura es una estimación, `1 - exp(-tinta)`; en tramas
  ordenadas y en los demás trazos finos, su área. Los mosaicos con celdas de hasta un píxel se pintan con
  su color medio. Los polígonos y textos de menos de un píxel dejan su área en los píxeles que tocan.
- **Fuentes sin incrustar y TrueType complejas**: para fuentes sin incrustar (Helvetica del abismo,
  CMaps Unicode y CMaps CJK predefinidos `EUC-H/V`, `*RKSJ-H/V`, `GBK-EUC-H/V`, `GBKp-EUC-H/V`,
  `Identity-H` + `Adobe-Japan1`) usa las del sistema (Times, Helvetica, Courier, Arial, Times New
  Roman, Courier New y fuentes TrueType CJK como PingFang/Songti/Arial Unicode en macOS;
  `msttcorefonts`/Liberation/Noto en Linux). En fuentes TrueType CJK «tricky» (DFKaiShu, MingLiU,
  etc.) ejecuta sus instrucciones de bytecode (`fpgm`/`prep`/`glyf`) con una VM propia.
- Variables de entorno: `ZPDF_THREADS=N` fija el número de hilos; `ZPDF_NOJIT=1` desactiva el JIT.
