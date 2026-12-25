# ZigZagPdf

El motor se llama `zpdf` por dentro (biblioteca, cabecera `zpdf.h` y ejecutables).

Motor PDF escrito en **Zig 0.15.2** a partir de la especificación (ISO 32000), sin dependencias:
analizador (xref clásica y por streams, object streams, cifrado), Deflate propio (también en
paralelo para flujos enormes), LZW, intérprete de contenidos, rasterizador por área con suavizado,
fuentes (TrueType, CFF, Type 1, Type 3), imágenes (JPEG, JPEG 2000, JBIG2, CCITT), sombreados
(tipos 1 a 7), patrones de mosaico, grupos de transparencia, modos de fusión y máscaras suaves. Las
funciones PostScript (tipo 4) se compilan a un núcleo vectorial y a código máquina (JIT nativo en
x86-64 con AVX y en AArch64 con NEON en macOS/Linux; `-Da64jit=false` o `ZPDF_NOJIT=1` para
desactivarlo). El dibujo de cada página se reparte entre todos los núcleos.

Funciona en Windows, Linux y macOS, en x86-64 y ARM64 (ver «Plataformas»).

Documentación técnica (cómo funciona cada parte y sus tradeoffs): [`docs/`](docs/README.md).

## Compilar

Hace falta Zig 0.15.2 (https://ziglang.org/download/).

    zig build -Doptimize=ReleaseFast            # zpdf, zpdf-arena y herramientas, en zig-out/bin
    zig build lib -Doptimize=ReleaseFast        # biblioteca estática y cabecera, en zig-out/lib y zig-out/include
    zig build test -Doptimize=ReleaseFast       # pruebas

Opciones: `-Dtarget=aarch64-macos` (o `x86_64-linux-gnu`, `aarch64-linux-gnu`, ...) para compilar
para otro sistema; `-Dcpu=native` para la CPU de la máquina; `-Dmemtrack=true` para medir la memoria
(lento).

## Línea de órdenes

    zpdf info FICHERO.pdf [PAGINA]
    zpdf render FICHERO.pdf PAGINA SALIDA.ppm [LADO_PX]
    zpdf text FICHERO.pdf [PAGINA|all]
    zpdf search FICHERO.pdf "consulta" [-c]
    zpdf outline FICHERO.pdf
    zpdf links FICHERO.pdf PAGINA

`zpdf-arena FICHERO LADO_PX PREFIJO PAGINA...` es el adaptador del banco pdf-arena (una línea JSON
por paso y un PPM por página). En Windows hay además un visor, `zpdf-view`.

## API en C

`zig build lib` deja `lib/libzpdf.a` (`zpdf.lib` en Windows) e `include/zpdf.h`. Enlazar también con
`-lpthread -lm` en Linux; en Windows, con `ntdll`.

```c
#include "zpdf.h"

char err[256];
zpdf_doc *doc = zpdf_open_file("a.pdf", err, sizeof err);   // NULL y motivo en err si falla
int n = zpdf_page_count(doc);
zpdf_page_info pi;
zpdf_get_page_info(doc, 0, &pi);       // caja, UserUnit, Rotate y tamaño visible en puntos
int w = 1000, h = (int)(1000 * pi.height / pi.width + 0.5);
unsigned char *rgba = malloc((size_t)w * h * 4);
int rc = zpdf_render_page(doc, 0, w, h, ZPDF_RGBA, rgba, 0);  // fondo blanco; también ZPDF_RGB
if (rc != ZPDF_OK) puts(zpdf_error_string(rc));
zpdf_close(doc);
```

- Páginas desde 0. `stride` 0 = filas seguidas; con `ZPDF_RGBA` y `stride` 0 se dibuja directamente
  en el búfer.
- Sin estado global por documento: varios documentos a la vez desde hilos distintos; un mismo
  documento, una llamada a la vez.
- El dibujo usa un pool de hilos propio (`ZPDF_THREADS=N` para fijar cuántos). Si al hilo que llama
  le queda poca pila, dibuja en un hilo propio de 16 MB.
- `tests/capi_test.c` es un ejemplo completo (dos documentos dibujados a la vez desde dos hilos).

## Plataformas

| Sistema | Estado |
|---|---|
| Windows x86-64 | Probado (ejecutable, pruebas, API en C con `zig cc` y con MSVC). JIT de funciones tipo 4 |
| macOS ARM64, Linux ARM64 | Probado. JIT AArch64 NEON activado por defecto (`-Da64jit=false` o `ZPDF_NOJIT=1` lo apagan). La CI pasa las pruebas en un Mac con Apple Silicon en cada push y, a mano, en Linux ARM64 |
| Linux x86-64 | Compila (ejecutables y biblioteca). Sin JIT: mismo resultado, más lento con funciones tipo 4 |

Las fuentes que el PDF no incrusta se buscan en el sistema: Arial, Times New Roman y Courier New
(`C:\Windows\Fonts`, `/System/Library/Fonts/Supplemental` en macOS) o, en Linux, `msttcorefonts` y
Liberation (mismas métricas).

Variables de entorno útiles: `ZPDF_THREADS`, `ZPDF_NOJIT=1`, `ZPDF_DEBUG=1` (errores que se tragan),
`ZPDF_PROF=1` (tiempos por categoría en zpdf-arena).

## Licencia

ZigZagPdf se distribuye bajo la [GNU Affero General Public License v3.0](LICENSE) o posterior
(AGPL-3.0-or-later). Si lo modificas y lo ofreces a otros, también por red, tienes que publicar tus cambios
bajo la misma licencia.

## English (short)

**zpdf** is a dependency-free PDF engine written in Zig 0.15.2 from the ISO 32000 specification:
parser, parallel Deflate, content interpreter, anti-aliased area rasterizer, TrueType/CFF/Type 1/
Type 3 fonts, JPEG/JPEG 2000/JBIG2/CCITT images, shadings, tiling patterns and transparency. Type 4
(PostScript) functions are compiled to a vector kernel (plus native JIT on x86-64 AVX and AArch64
NEON). Pages are rendered on all cores.

Build with Zig 0.15.2: `zig build -Doptimize=ReleaseFast` (CLI tools), `zig build lib` (static
library + `include/zpdf.h`), `zig build test`. Cross-compile with `-Dtarget=aarch64-macos`,
`x86_64-linux-gnu`, etc.

C API (`include/zpdf.h`): `zpdf_open_file`, `zpdf_page_count`, `zpdf_get_page_info` (effective box,
UserUnit, Rotate, visible size in points), `zpdf_render_page` (RGB or RGBA on white, multithreaded),
`zpdf_close`. 0-based page indices; independent documents can be used from different threads. See
`tests/capi_test.c`. Comments and documentation are in Spanish.

License: [GNU AGPL v3.0 or later](LICENSE).
