# 09 · Pruebas, CI y herramientas

## Propósito y alcance

Este capítulo explica **cómo se comprueba que zpdf funciona**: las pruebas en Zig (`zig build test`),
el adaptador del banco de pruebas externo *pdf-arena* (`zpdf-arena`), los cinco workflows de GitHub
Actions y los guiones de `ci/` que los mueven, la detección de carreras con ThreadSanitizer, la
medición de memoria y pila, y las pequeñas herramientas de depuración `src/dbg_*.zig`.

Queda fuera el arnés del JIT AArch64 (`tools/a64test`), que se documenta en
[07 · Funciones, JIT, sombreados y patrones](07-funciones-sombreados.md#5-arnés-toolsa64test); aquí
solo se cita dónde encaja. La arquitectura general está en [01](01-arquitectura.md); la lectura del
PDF en [02](02-documento.md); el intérprete en [03](03-interprete.md); la rasterización en
[04](04-rasterizacion.md); las fuentes en [05](05-fuentes.md); imágenes y color en
[06](06-imagenes-color.md); el texto en [08](08-texto.md).

Todas las referencias `fichero:línea` son del código de la versión 0.1.7 (commit `0c0f1a5`). Las cifras de
pruebas y tiempos de compilación de este capítulo se han medido ejecutando `zig build test` con Zig
0.15.2 en una máquina Linux x86-64 de 4 núcleos; donde algo se deduce y no se ha podido comprobar,
se dice.

## Mapa de ficheros

| Fichero | Líneas | Qué es |
|---|---:|---|
| `build.zig` (182-200) | 201 | Paso `test`: dos binarios de prueba (raíz `src/zpdf.zig` y raíz `src/capi.zig`). Opciones `-Dmemtrack`, `-Dtsan`, `-Dstack`, `-Da64jit` |
| bloques `test` en `src/**` | — | 122 pruebas con nombre + 7 bloques `test {}` que solo arrastran ficheros |
| `src/test_contenido.zig` | 620 | 29 pruebas de regresión de página completa: en serie contra repartido entre hilos, y colores en puntos concretos |
| `src/testdata/chunks.{z,bin}` | — | Flujo Deflate de 248 KB y su descompresión (472 KB), incrustados con `@embedFile` en las pruebas de inflate, pinflate, symflate y filters |
| `src/render/jpx/testdata.zig` | 263 | Vectores JPEG 2000 pequeños «generados con un codificador externo» |
| `tests/capi_test.c` | 106 | Prueba de la API en C: dos documentos dibujados a la vez desde dos hilos |
| `src/arena.zig` | 140 | `zpdf-arena`: adaptador del protocolo de pdf-arena (una línea JSON por paso, un PPM por página) |
| `src/memtrack.zig`, `src/heap.zig` | 182, 24 | Contabilidad de memoria con `-Dmemtrack=true`; asignadores alternativos con TSan |
| `src/dbg_psc.zig` | 36 | `dbg-psc`: compila una función tipo 4 y la cronometra |
| `src/dbg_inflate.zig` | 48 | `dbg-inflate`: velocidad de inflate secuencial o paralelo sobre un trozo de fichero |
| `src/dbg_jpeg.zig` | 21 | `dbg-jpeg`: decodifica un JPEG a muestras crudas |
| `src/dbg_jpx.zig` | 56 | `dbg-jpx`: decodifica JPEG 2000 a PGM/PPM/PAM, con `--reduce` y `--bench` |
| `src/dbg_cff.zig` | 207 | `dbg-cff`: `info`, `render`, `stress`, `fuzz` de fuentes CFF |
| `src/dbg_type1.zig` | 238 | `dbg-t1`: glifos Type 1 a un volcado binario para comparar con FreeType; `fuzz` |
| `src/dbg_bilevel.zig` | 85 | `dbg-bilevel`: CCITT y JBIG2 a PBM |
| `.github/workflows/m1.yml` | 67 | **M1**: pruebas en macOS ARM64 en cada push; arena completa a mano |
| `.github/workflows/verificar.yml` | 40 | **Verificar**: pruebas en Linux x86-64 e imágenes base contra nuevo |
| `.github/workflows/carreras.yml` | 46 | **Carreras**: ThreadSanitizer en Linux x86-64 y ARM64 |
| `.github/workflows/camino.yml` | 56 | **Camino real**: compila como lo hará pdf-arena y calcula la nota |
| `.github/workflows/reales.yml` | 29 | **PDFs reales**: corpus de pdf.js contra cuatro jueces en macOS |
| `ci/verificar.sh` | 53 | Compila BASE y actual, dibuja PDFs de la arena y compara PPM byte a byte |
| `ci/m1.sh` | 51 | Arena en Mac: ZigZagPdf con y sin JIT junto a otros dos motores |
| `ci/camino.sh` | 67 | Camino limpio de pdf-arena: descarga motor y Zig, mide todo y saca la nota |
| `ci/reales.sh` | 44 | Compila MuPDF, PDFium, Poppler y PDFKit como jueces y mide los PDFs reales |
| `ci/ovillo.py` | 174 | Banco del ovillo: el de la arena con varias semillas y siete variantes con otras formas de aguja, reglas y transparencia, comparadas con su cobertura calculada. A mano; necesita numpy y Pillow |
| `ci/contenidos.py` | 107 | Genera PDFs enormes de una página para estresar el reparto entre hilos |
| `ci/nota.js` | 69 | Calcula la nota de la arena a partir de los `docs/*.js` que escribe pdf-arena |
| `ci/resumen.py` | 39 | Tabla de tiempos y comprobación «con JIT = sin JIT» |
| `ci/reales_resumen.py` | 30 | Resumen de PDFs reales: fallos, distancia a cada juez, imágenes |
| `ci/registrar.py` | 31 | Da de alta ZigZagPdf en una copia local de pdf-arena |
| `ci/fuentes.py` | 19 | Inventario de las fuentes del sistema de macOS que usa el motor |
| `ci/jitprobe.zig` | 25 | Diagnóstico de `MAP_JIT` y W^X en macOS ARM64 |
| `adaptador/zigzagpdf/` | — | Adaptador en C y `CMakeLists.txt` que usa pdf-arena (ver [01](01-arquitectura.md)) |
| `tools/a64test/` | — | Arnés del JIT AArch64 (ver [07](07-funciones-sombreados.md#5-arnés-toolsa64test)) |

## Cómo funciona

### 1. Estrategia de calidad: cinco capas

El proyecto no tiene una sola red de seguridad sino varias, cada una con un oráculo distinto (qué
se toma por «correcto»):

```mermaid
flowchart TB
  subgraph local["En cualquier máquina"]
    U["zig build test<br/>169 pruebas (42 + 127)<br/>oráculo: valores esperados,<br/>intérprete de referencia,<br/>serie = paralelo"]
  end
  subgraph ci["GitHub Actions"]
    M1["M1 (cada push, macOS ARM64)<br/>pruebas ReleaseSafe + ReleaseFast"]
    V["Verificar (a mano, Linux x86-64)<br/>oráculo: la imagen de BASE<br/>(byte a byte, con y sin JIT)"]
    C["Carreras (ramas revision, carreras-control)<br/>oráculo: TSan sin avisos<br/>+ hilos = serie (API en C)"]
    A["M1 arena / Camino (a mano)<br/>oráculo: jueces de pdf-arena<br/>(referencia, hostiles, conformidad,<br/>interactividad, corrientes) → nota"]
    R["Reales (rama reales-mac, a mano)<br/>oráculo: consenso de MuPDF,<br/>PDFium, Poppler y PDFKit"]
  end
  U --> M1
  U --> V
  U -.-> C
  V -.-> A
  A -.-> R
```

| Capa | Qué detecta | Qué no detecta | Dónde |
|---|---|---|---|
| Pruebas en Zig | Errores de lógica en piezas aisladas, regresiones de casos que ya fallaron, fugas (con `std.testing.allocator`), desbordamientos en ReleaseSafe | Cualquier cosa que no tenga un caso escrito; fidelidad visual global | `zig build test` |
| Imagen base contra nuevo | **Cualquier** cambio en los píxeles de 10 PDFs de la arena, comparando base y nuevo en los dos modos (con y sin JIT) | Si el cambio es mejora o empeora (solo dice «distinta») | `ci/verificar.sh` |
| Carreras | Accesos a memoria compartida sin sincronizar; con `capi_test`, imágenes que cambian al dibujar dos documentos a la vez | Carreras en caminos que esos PDFs no recorren | `carreras.yml` |
| Arena | Velocidad, fidelidad frente a imágenes de referencia, cierres/cuelgues con PDFs hostiles, conformidad con la norma; en M1, además, JIT = sin JIT byte a byte | Documentos «de verdad» (son PDFs generados) | `ci/m1.sh`, `ci/camino.sh` |
| Reales | Fallos en PDFs del mundo real (corpus de pdf.js) según el voto de cuatro motores maduros | Casos donde los cuatro jueces fallan igual | `ci/reales.sh` |

### 2. `zig build test`

#### 2.1 Qué compila

El paso `test` de `build.zig` crea **dos binarios de prueba** (`build.zig:182-200`):

1. Raíz `src/zpdf.zig` (`build.zig:183-192`). Zig solo recoge los bloques `test` de los ficheros que
   llega a analizar, y `zpdf.zig` arrastra explícitamente unos cuantos módulos con dos bloques
   anónimos (`src/zpdf.zig:16-22` y `32-42`): `syntax`, `inflate`, `pinflate`, `symflate`,
   `filters`, `geom`, `raster`, `canvas`, `ps`, `psc`, `jit`, `function`, `render`, `recorte`.
2. Raíz `src/capi.zig` (`build.zig:193-200`). `capi.zig` importa `zpdf.zig` (`src/capi.zig:7`) y
   además `test_contenido.zig` (`src/capi.zig:288-290`), y al usar el motor entero (documento,
   intérprete, fuentes, imágenes) hace que se analicen muchos más ficheros.

Resultado medido (ReleaseFast, x86-64):

```
Build Summary: 6/6 steps succeeded; 169/169 tests passed
+- run test 39 passed 443ms MaxRSS:7M          (raíz zpdf.zig; compilar: 3 min)
+- run test 111 passed 4s MaxRSS:273M          (raíz capi.zig; compilar: 5 min)
```

El binario de `capi.zig` es un **superconjunto**: incluye las 42 del primero. Las 122 pruebas con
nombre del árbol se ejecutan todas en él (127 = 122 con nombre + 5 bloques anónimos). Los bloques
`test {}` de `src/textx.zig:135` y `src/dbg_jpx.zig:54` no se alcanzan desde ninguna raíz, pero no
arrastran ninguna prueba con nombre (el directorio `src/textx/` no tiene pruebas).

Ninguno de los dos pasos admite filtros (`build.zig` no expone `filters` de `addTest`); cómo
ejecutar una sola prueba se explica en [Cómo reproducir localmente](#cómo-reproducir-localmente).

#### 2.2 Inventario

`grep -rn '^test "' src | wc -l` → **122**; `grep -rn '^test ' src | wc -l` → 129 (incluye los 7
bloques anónimos). Por fichero (solo pruebas con nombre):

| Zona | Fichero | Pruebas | Tipo dominante |
|---|---|---:|---|
| Regresión de página | `test_contenido.zig` | 29 | Serie = paralelo; colores en puntos |
| Funciones tipo 4 | `render/psc.zig` | 10 | Diferencial contra el intérprete `ps.run`, bit a bit |
| | `render/ps.zig` | 3 | Intérprete; anidamiento sin fin acotado |
| | `render/jit.zig`, `render/jit_a64.zig` | 1 + 2 | JIT = cálculo directo; codificación AArch64 |
| | `render/function.zig`, `render/trig.zig` | 1 + 1 | No escribir de más; precisión minimax |
| Imágenes binivel | `render/ccitt.zig` | 8 | Vectores de libtiff (vía PIL), basura |
| | `render/jbig2.zig` | 7 | Tablas Huffman, plantillas, basura |
| JPEG 2000 | `render/jpx.zig` + `jpx/t1.zig` + `jpx/dwt.zig` | 5 + 2 + 2 | Vectores externos, ida y vuelta de la DWT, datos cortados |
| Fuentes | `render/cff.zig` | 7 | Fuente mínima construida a mano, corruptos, recursión |
| | `render/type1.zig` | 4 | Operadores, PFB, corruptos |
| | `render/ttf.zig`, `render/dingbats.zig`, `render/text.zig` | 1 + 2 + 1 | Casos de fallos reales |
| Rasterizado | `render/raster.zig` | 7 | Norma ISO (trazo de longitud 0), recorte, bandas = de una vez, guiones fuera de la vista |
| | `render/bigpath.zig`, `render/nube.zig`, `render/solape.zig` | 2 + 2 + 1 | Caminos alternativos = camino de referencia |
| | `render/recorte.zig` | 2 | `FailingAllocator`: OOM se propaga sin fugas |
| | `render/interp.zig`, `render/image.zig`, `render/recs.zig` | 3 + 3 + 1 | Medias exactas, rápido = lento |
| Documento | `doc.zig` | 6 | Árbol de páginas raro, índice de páginas con object streams raros, cifrado, reconstrucción, streams sin `endstream` |
| Compresión | `inflate.zig`, `pinflate.zig`, `symflate.zig`, `filters.zig` | 3 + 2 + 1 + 3 | Paralelo = secuencial sobre `testdata/chunks.z` |
| Otros | `syntax.zig`, `parallel.zig`, `capi.zig` | 1 + 1 + 1 | Números; `forEach` anidado; API en C |

Ficheros grandes **sin ninguna prueba propia**: `render/shading.zig` (1975 líneas),
`render/ppar.zig` (1324), `render/jpx/cs.zig` (1317), `textx/*` (unas 2600 en total),
`render/canvas.zig` (808), `render/jpeg.zig` (694), `render/cstream.zig` (536),
`render/color.zig` (446), `render/knockout.zig` (435), `crypt.zig` (436), `viewer*`. Algunos se
ejercitan indirectamente (`cstream` y `ppar` en `test_contenido.zig`; `crypt` en
`doc.zig:2528`; sombreados y patrones en dos casos de `test_contenido.zig`), otros no se ejercitan
en absoluto en `zig build test` (JPEG, extracción de texto, visor).

`render/interp.zig`, con 9074 líneas, tiene 3 pruebas; la mayor parte del intérprete solo se
comprueba de forma indirecta (`test_contenido.zig`, la arena).

#### 2.3 Patrones de prueba que se repiten

- **Diferencial contra una implementación de referencia.** Es el patrón más fuerte del proyecto.
  `checkSame` (`src/render/psc.zig:4769-4788`) compila un programa tipo 4, lo evalúa por lotes y
  compara **bit a bit** (`@bitCast` a `u64`) con el intérprete `ps.run`. Lo mismo hacen
  `pinflate`/`symflate` contra el inflate secuencial, `bigpath` «por bloques propios y por bandas»,
  `recs` contra el lector de tokens, `ImgShader` contra el cálculo píxel a píxel, y el JIT contra el
  cálculo directo (`src/render/jit.zig:1419`).
- **Aleatorio pero reproducible.** Las entradas aleatorias usan `std.Random.DefaultPrng` con semilla
  fija (p. ej. `src/render/psc.zig:4802`): una prueba que falla vuelve a fallar igual.
- **Vectores externos incrustados.** CCITT con flujos codificados por libtiff a través de PIL
  (`src/render/ccitt.zig:566-578`), JPEG 2000 con `jpx/testdata.zig`, Deflate con
  `testdata/chunks.z`. El codificador externo **no** forma parte del repositorio: los vectores son
  datos fijos.
- **Robustez: «datos basura no revientan».** `ccitt`, `jbig2`, `jpx`, `cff`, `type1` tienen una
  prueba que pasa bytes estropeados o cortados y solo exige que no haya pánico ni bucle sin fin.
  En ReleaseSafe, cualquier desbordamiento de índice o aritmético es pánico, por eso M1 y Camino
  ejecutan también las pruebas en ese modo.
- **Fugas y OOM.** `std.testing.allocator` falla la prueba si queda memoria sin liberar.
  `recorte.zig:1145-1199` usa `std.testing.FailingAllocator` para forzar un `OutOfMemory` en una
  reserva concreta y comprobar que se propaga sin fugas.
- **Tiempo como aserción.** `test_contenido.zig:338-351` exige que un mosaico que se contiene a sí
  mismo termine en menos de 20 s: el fallo original era una recursión exponencial.

### 3. `src/test_contenido.zig`: regresiones de página completa

Cabecera (`src/test_contenido.zig:1-2`): *«Contenidos grandes dibujados repartiendo el trabajo entre
hilos (cstream, ppar) y en serie: tiene que salir lo mismo. Cada caso es un fallo que hubo.»*

Mecánica (`Doc`, `src/test_contenido.zig:11-74`):

1. El caso escribe el **flujo de contenido** con `d.add(fmt, args)` (a menudo con bucles de
   100 000–150 000 operaciones, para que el contenido supere los cortes de bloque del lector
   paralelo).
2. `d.pdf(res, cat, extra)` envuelve ese contenido en un PDF mínimo de una página 600×600 con xref
   correcta; `res` son los recursos de la página, `cat` entradas extra del catálogo (p. ej.
   `/OCProperties`) y `extra` los objetos 5, 6… (fuentes, patrones, formularios).
3. `d.check(...)` abre el PDF **por la API en C** (`capi.zpdf_open_memory`) y lo dibuja a 200×200
   RGB:
   - primero con `interp.env_noppar = true` (sin repartir el contenido entre hilos,
     `src/test_contenido.zig:56-63`; la variable es la misma que activa `ZPDF_NOPPAR`,
     `src/render/interp.zig:828-838`);
   - después tres veces con reparto (`:66-71`), porque *«qué se adelanta depende de los hilos»*, y
     cada pasada tiene que ser **idéntica byte a byte** a la de serie.
   - Con `.cached = true` (`:258`) las pasadas posteriores salen de la caché de grupos repetidos,
     cuyos bordes no son idénticos; entonces no se comparan y se devuelve la última imagen.
4. El caso puede además mirar colores concretos: `at(img, x, y)` en coordenadas de página
   (`:154-157`) o `expectRgb(img, x, y, rgb)` en píxeles de la imagen de 200×200, fila 0 arriba, con
   tolerancia de ±2 por canal (`:213-219`).

Los casos corresponden a commits concretos (`git log -- src/test_contenido.zig`): relleno
heredado del mismo color que el trazo y capas ocultas que cruzan bloques (01af06f, «Fallos de la
0.1.2: dibujo, carreras y memoria»), máscaras pintadas con patrón (6925da2), recortes anidados con
el fondo pintándose (6892104), espacios CalRGB y `/BBox` de degradados (3338ac4), grupos repetidos
que heredan estado (b233f66), mosaicos con celda mayor que el paso y predictor TIFF (3172faf),
mosaicos que se contienen a sí mismos (f12b135), la página como grupo aislado (ae08f2b)… Los de la
0.1.7: ficheros dañados y mosaicos en una pasada (b05fad2), recortes anidados con 1, 2, 3 y todos los
hilos (0b0064d, con `parallel.limit`), aciertos de la caché de imágenes (d8c537e), recorte a la página
entera (31822cf), y líneas de ida y vuelta, listas de `/BM` y página aparte = página normal (e294287).

### 4. `tests/capi_test.c`: la API en C con hilos

`capi_test A.pdf B.pdf` (`tests/capi_test.c:1-3`) comprueba lo que promete el README: varios
documentos a la vez desde hilos distintos.

1. Abrir un fichero que no existe debe devolver `NULL` y un mensaje (`:76`).
2. Página inexistente → `ZPDF_ERR_PAGE`; formato 5 → `ZPDF_ERR_ARG` (`:82-83`).
3. Dibuja la página 1 de cada documento **en serie** en RGBA y en RGB con relleno de 13 bytes entre
   filas (`LADO = 400, RELLENO = 13`, `:24`) y exige que RGB y RGBA coincidan con alfa 255
   (`coherente`, `:61-70`).
4. Abre otra vez los dos documentos y los dibuja **a la vez** en dos hilos (`:91-94`); las imágenes
   deben ser idénticas a las de serie (`memcmp`, `:97`).
5. `zpdf_close(NULL)` no debe fallar (`:103`).

No forma parte de `zig build test`: solo lo compila y ejecuta el workflow Carreras, con
ThreadSanitizer (`carreras.yml:40-46`). Funciona también en Windows (`:10-15`).

### 5. `zpdf-arena`: el adaptador de pdf-arena

pdf-arena (`https://github.com/devruso-php-caca/pdf-arena`, externo) mide motores PDF a través de
adaptadores con un protocolo común (`medir/adaptadores/comun.h` en ese repositorio). El motor tiene
**dos** adaptadores: el de C en `adaptador/zigzagpdf/zigzagpdf.c` (el que usa pdf-arena en la
práctica, compilado por su `CMakeLists.txt`) y el ejecutable `zpdf-arena` de `src/arena.zig`, que
usan `ci/verificar.sh` y Carreras.

```
zpdf-arena FICHERO.pdf LADO_PX PREFIJO PAGINA [PAGINA...]
```

- Valida argumentos: menos de 5 → uso y código 2; `LADO_PX` fuera de 1..16384 → código 2
  (`src/arena.zig:39-53`, `MAX_LADO` en `:10`).
- Emite una línea JSON por paso (`:54-57`, `:69`, `:129`):

```json
{"paso":"motor","nombre":"zpdf","version":"0.1.7"}
{"paso":"abrir","s":0.000053,"paginas":1}
{"paso":"pagina","n":1,"s":0.049745,"pt":[600.000,600.000],"px":[500,500]}
{"paso":"pagina","n":2,"error":"la página no existe"}
```

  (salida real con un PDF de `ci/contenidos.py`). Los errores de apertura o de página van como
  `"error"` con el nombre del error de Zig.
- El lado mayor de la página (tras `/Rotate`) se escala a `LADO_PX`; medidas no finitas o ≤ 0 se
  sustituyen por 612×792 (`:93-110`).
- `s` es el tiempo de pared de `getPage` + `renderPage`. **Escribir el PPM queda fuera del tiempo**
  (`:131-134`): `PREFIJO_pN.ppm`.
- Sale con 1 si alguna página falló (`:139`).
- Asignador: en Debug, `DebugAllocator` con `retain_metadata` (detecta dobles liberaciones; como
  nunca se llama a `deinit`, no informa de fugas); en los demás modos, `zpdf.heap.gpa` (`:29-33`),
  que es el que contabiliza `-Dmemtrack`.
- `ZPDF_PROF=1` imprime en stderr, tras cada página, los tiempos por categoría del intérprete, las
  cuentas de la cola de tinta y del rasterizador (`:120-128`). Otras partes del motor imprimen sus
  propias líneas con la misma variable (`initPages`, `xref`, `descenso` en `src/doc.zig:204`,
  `:450`, `:1028`; `cstream:` en `src/render/cstream.zig:420`). Ejemplo real:

```
initPages 0 ms
descenso 0 ms
cstream: espera 3 ms, ejecuta 103 ms, relecturas 0, adelantos fallidos 20
prof media: 0 ms
...
cola de tinta: entradas 1400000, en bandas 1481597, rellenos 0, lotes 43
cola de tinta: espera al pool 7 ms, vaciados síncronos 0 ms
rellenos centro: 0, filas 0, px 0
```

- `ZPDF_MEMREP=1`, solo si se compiló con `-Dmemtrack=true`, imprime el pico de memoria al terminar
  (`:138`; ver §10).

### 6. Los workflows

| Workflow | Disparo | Máquina | Qué hace | Artefacto |
|---|---|---|---|---|
| **M1** (`m1.yml`) | **cada push** a cualquier rama; a mano con semillas/PDFs/lectores | `macos-15` (Apple Silicon) | `jitprobe`, pruebas ReleaseSafe y ReleaseFast; a mano, además, la arena por semilla | `arena-N` (solo a mano) |
| **Verificar** (`verificar.yml`) | solo a mano (`base`, `pdfs`) | `ubuntu-latest` (x86-64) | Pruebas ReleaseFast, compilación cruzada a ARM, imágenes base contra nuevo | `verificar` |
| **Carreras** (`carreras.yml`) | push a `revision` o `carreras-control`; a mano | `ubuntu-latest` (x86-64) y `ubuntu-24.04-arm` | `zpdf-arena` y `libzpdf.a` con TSan sobre PDFs enormes; `capi_test` | ninguno |
| **Camino real** (`camino.yml`) | solo a mano (`semilla`, `sin_velocidad`, `ref`, `maquina`) | `macos-15` o `ubuntu-24.04-arm` | Compila como pdf-arena desde cero, mide todo, calcula la nota | `camino` |
| **PDFs reales** (`reales.yml`) | push a `reales-mac`; a mano | `macos-15` | Corpus de pdf.js juzgado por MuPDF, PDFium, Poppler y PDFKit | `reales` |

Los trabajos que llaman a `zig` directamente lo descargan de `ziglang.org` y comprueban su SHA-256
(p. ej. `m1.yml:21-26`); los que compilan por CMake (arena de M1, Camino, Reales) dejan que lo
descargue `adaptador/zigzagpdf/CMakeLists.txt`, también con SHA-256 fijado. La excepción es la
entrada ARM64 de Carreras, que tiene `sha: ''` y se salta la comprobación
(`carreras.yml:14`, `:25`), aunque el mismo SHA de aarch64-linux sí está en `camino.yml:31`.

#### 6.1 M1 (`m1.yml`): la única CI de cada push

Trabajo `pruebas` (`m1.yml:16-34`), en `macos-15`, 30 min:

1. `sysctl` imprime CPU, núcleos y memoria (`:27`).
2. **Memoria ejecutable**: `zig run -O ReleaseSafe ci/jitprobe.zig -lc` (`:28-29`). `jitprobe`
   (`ci/jitprobe.zig`) consulta `pthread_jit_write_protect_supported_np`, reserva 16 KB con
   `mmap(... MAP_JIT)`, escribe `mov w0,#42; ret` alternando la protección W^X del hilo, invalida la
   caché de instrucciones y llama al código: debe imprimir 42. Si el runner prohibiera `MAP_JIT`,
   falla aquí con un mensaje claro y no en mitad de una prueba del JIT.
3. **Pruebas** en ReleaseSafe **y después** en ReleaseFast (`:32`). Desde 61a5d42 las dos son
   obligatorias (antes ReleaseSafe solo se ejecutaba si ReleaseFast fallaba, para tener la traza
   del pánico).
4. **Pruebas con el JIT AArch64** (`:33-34`): `-Da64jit=true`. Como el JIT ya está activado por
   defecto (`build.zig:22`), este paso repite la configuración del anterior; es redundante en el
   estado actual.

Con `workflow_dispatch`, además:

- `semillas` (`:35-44`) convierte la lista de semillas (por defecto
  `836952754 aleatoria aleatoria`) en una matriz JSON.
- `arena` (`:45-67`), una tarea por semilla en `macos-15`, 150 min, ejecuta
  `ci/m1.sh SEMILLA PDFS LECTORES` y sube `salida/` como `arena-N`.

`ci/m1.sh`:

1. Clona pdf-arena (`--depth 1`, sin fijar commit) junto al repositorio (`ci/m1.sh:13-14`).
2. Copia el adaptador dos veces, como `zigzagpdf` y `zigzagpdf-jit`, y los registra con
   `ci/registrar.py` (`:18-22`).
3. Compila los dos con el `CMakeLists.txt` del adaptador usando **la copia local**
   (`-DZPDF_FUENTE="$ZZ"`): uno con `-Da64jit=false` y otro con `-Da64jit=true` (`:23-29`). Compila
   también los rivales `kret-pdf-engine` y `boquitapdf` si se piden (`:30-34`).
4. Genera los PDFs con `generar.py` de la arena y la semilla dada (`:36-40`). `SEMILLA=aleatoria`
   elige una al azar (`:8`): *«el resultado no debe depender de cómo se escribe el PDF»*.
5. Genera las respuestas correctas (`medir/referencia.py`, no dependen de la semilla), calienta la
   caché de disco (`cat out/*.pdf`) para que el primer lector no pague la lectura (`:41-44`).
6. Mide con `medir/arena.py medir --lectores ... --limite 300` (`:47`).
7. Copia `resultados.jsonl` y los PPM de ZigZagPdf y kret a `salida/`, y ejecuta `ci/resumen.py`
   (`:48-51`).

`ci/resumen.py` imprime una tabla prueba×lector con `segundos MB` (suma de pasos, separando
`abrir`; RSS) y compara **byte a byte** cada `zigzagpdf_*.ppm` con su `zigzagpdf-jit_*.ppm`; sale
con 1 si alguna difiere (`ci/resumen.py:27-39`). Es la comprobación, sobre los PDFs (sintéticos) de la
arena, de que el JIT AArch64 da el mismo resultado bit a bit que el núcleo vectorial.

#### 6.2 Verificar (`verificar.yml`): base contra nuevo

En `ubuntu-latest` (x86-64; el comentario `minutos x1` en `:13` recuerda que los minutos de Linux
cuestan la décima parte que los de macOS en GitHub), 90 min, con `fetch-depth: 0` para poder crear
un *worktree* de cualquier commit (`:17-18`):

1. `nproc`, `zig build test -Doptimize=ReleaseFast` (`:25-27`).
2. «Pruebas en ARM (compilación cruzada)» (`:28-29`): `zig build` para `aarch64-macos` con
   `-Da64jit=true` y para `aarch64-linux`. **Solo compila**, no ejecuta nada: detecta errores de
   compilación específicos de ARM (código `comptime` por arquitectura), no fallos en ejecución.
3. `ci/verificar.sh BASE 836952754 PDFS` (`:35`).

`ci/verificar.sh`:

```mermaid
flowchart LR
  B["git worktree BASE<br/>zig build ReleaseFast"] --> BB["../verif/b/bin/zpdf-arena"]
  N["copia actual<br/>zig build ReleaseFast"] --> NB["../verif/n/bin/zpdf-arena"]
  G["pdf-arena generar.py<br/>semilla 836952754"] --> P["out/*_PDF.pdf"]
  P --> BB & NB
  BB --> I1["b_PDF_MODO_pN.ppm"]
  NB --> I2["n_PDF_MODO_pN.ppm"]
  I1 & I2 --> CMP["cmp -s (byte a byte)"] --> R["salida/resumen.txt"]
```

- Trabaja en `$ZZ/../verif` (fuera del repositorio), que borra al empezar (`ci/verificar.sh:11-12`).
- PDFs por defecto: `fractal gigapixel abismo malla infinito babel oraculo firmamento guiones
  ovillo`; `cebolla` y `enigma` solo si se piden porque *«tardan minutos»* (`:9`).
- Páginas: `infinito` dibuja la 1, la 999999 y una «aleatoria» que reproduce la de la arena,
  `random.Random('pdf-arena').randrange(2, 1_000_000)` (`:19`, `:31`); `babel` las páginas 1 y 2;
  el resto la 1 (`:30-34`).
- Cada PDF se dibuja a 1000 px en dos modos: `jit` y `nojit` (`ZPDF_NOJIT=1 ZPDF_NOREGJIT=1`,
  `:36-37`), con BASE y con el código nuevo, cronometrando cada orden con un límite de 200 s
  (`cronometro`, `:21-26`; usa `timeout` y `date +%s.%N` de GNU).
- Resultado por fila: `igual`, `DISTINTA (pN)`, `FALTA (pN)` (la nueva no produjo imagen), `solo la
  nueva (la base no terminó)`, `sin imagen (los dos)` (`:40-47`). Solo `DISTINTA` y `FALTA` cuentan
  como fallo; el guion sale con 1 si hay alguno (`:53`).
- El artefacto `verificar` contiene **solo** `resumen.txt` (`:52`); las imágenes quedan en
  `../verif/img` del runner y se pierden.

El nombre del workflow puede engañar: no verifica que la imagen sea **correcta**, sino que **no ha
cambiado**. Un cambio intencionado (una mejora de fidelidad) también sale como `DISTINTA`; el
resumen sirve para revisar que solo cambian los PDFs que se esperaba y para comparar tiempos de
base y nuevo.

#### 6.3 Carreras (`carreras.yml`): ThreadSanitizer

Matriz x86-64 + ARM64 en Linux, 60 min, `fail-fast: false` (`carreras.yml:9-16`). Entorno:
`TSAN_OPTIONS: exitcode=66 history_size=4` y `ZPDF_THREADS: '4'` (`:17-19`): cuatro hilos aunque el
runner tenga menos núcleos, para que haya reparto.

1. `sudo sysctl -w vm.mmap_rnd_bits=28` (`:28`). El commit no lo explica; es el ajuste habitual para
   que TSan funcione en kernels recientes con más entropía de ASLR, que chocan con su mapa de
   memoria fijo.
2. `zig build arena lib -Doptimize=ReleaseFast -Dtsan=true` (`:29`). `-Dtsan` activa
   `sanitize_thread` y `link_libc` en el módulo del motor y en el de `zpdf-arena`
   (`build.zig:55-60`), y `sanitize_thread` en la biblioteca (`build.zig:117`).
3. Con TSan, `src/heap.zig:9-13` cambia los asignadores del motor por `std.heap.c_allocator`
   (malloc): *«los de la biblioteca estándar agrandan los bloques con mremap, que el detector no ve,
   y da por compartida una dirección que solo se ha vuelto a usar»* (commit 0b5a11f). Es decir, sin
   este cambio había falsos positivos.
4. `python3 ci/contenidos.py pdfs 3 8 10 17 69 79 230` (`:30`) genera los PDFs de estrés (§7.1):
   `01`–`07` fijos y siete `azarN.pdf` con esas semillas.
5. **Un documento** (`:31-39`): cada PDF a 200 y 800 px con `zpdf-arena`; falla si el código de
   salida no es 0 **o** si stderr contiene `WARNING: ThreadSanitizer` (se cuenta con `grep -c`), y
   muestra las 60 primeras líneas del informe.
6. **Dos documentos a la vez** (`:40-46`): compila `tests/capi_test.c` con
   `zig cc -fsanitize=thread` contra `libzpdf.a` y lo ejecuta con los pares `01 01`, `02 03`,
   `06 04` (el mismo PDF dos veces, y dos distintos).

El workflow nació en 01af06f junto con la corrección de tres carreras reales (*«nombres de fuente
que apuntaban a un bloque ya devuelto, tabla de tinta de la fuente creada mientras otro hilo la
leía, y globales de perfiles y de entorno»*) y con un cambio de diseño: *«Las tandas de tinta se
cortan donde en serie: el redondeo ya no depende de los hilos»*, que es lo que permite exigir
igualdad byte a byte entre serie y paralelo en `test_contenido.zig` y en `capi_test`.

No ejecuta `zig build test` con TSan (aunque la opción dice «y las pruebas», `build.zig:56`, el
módulo de pruebas no recibe `sanitize_thread`).

#### 6.4 Camino real (`camino.yml`): «¿funcionará en la máquina de la arena?»

**Qué mide.** «Camino» es el *camino real* por el que pdf-arena obtiene y compila el motor: el
`CMakeLists.txt` del adaptador descarga el motor de GitHub **en la etiqueta fijada**
(`ZPDF_REF v0.1.7`, `adaptador/zigzagpdf/CMakeLists.txt:16`) y Zig 0.15.2 de `ziglang.org` con
SHA-256 fijado (`:70-108`), sin copia local y sin Zig en el PATH. Las demás comprobaciones usan la
copia local (`-DZPDF_FUENTE`); esta es la única que prueba exactamente lo que verá pdf-arena:
etiqueta publicada, descarga, compilación con `-Dcpu=native` (`:118`), y después todas las
pruebas de la arena y la nota.

Entradas (`camino.yml:4-17`): `semilla` (836952754), `sin_velocidad` (salta las 16 pruebas de
velocidad), `ref` (commit del motor; vacío = la etiqueta del adaptador), `maquina` (`macos-15`, o
`ubuntu-24.04-arm` *«si no hay Macs libres»*).

- `unidades` (`:19-37`): solo en Linux ARM64 (en Mac ya las pasa M1), `zig build test` ReleaseFast
  y, aunque falle, ReleaseSafe (*«límites y desbordamientos»*). Usa `ref` para el checkout.
- `camino` (`:38-56`): Python 3.12 + numpy + pillow; en Linux instala `fonts-liberation` (las
  fuentes métricamente compatibles que el motor busca cuando el PDF no incrusta las suyas;
  ver [05](05-fuentes.md)); ejecuta `ci/camino.sh`; sube `salida/` como `camino`.

`ci/camino.sh`:

1. **Aborta si hay `zig` en el PATH** (`ci/camino.sh:16`): la prueba debe descargarlo.
2. Copia el adaptador, lo registra (`registrar.py . zigzagpdf`) y compila con la receta de
   `compilar()` de pdf-arena; `ref` se pasa como `-DZPDF_REF` (`:17-23`). Imprime el commit
   descargado (`:24`).
3. Con velocidad: genera **todos** los PDFs, las referencias, mide con `arena.py medir --limite 300`
   y resume con `resumen.py` (`:30-37`). Sin velocidad: solo `abismo` y `pergamino` y la referencia
   del pergamino, que la pide `interactividad.py` (`:26-29`, commit b65824f).
4. Genera los corpus de páginas corrientes (`corrientes.py --semilla`), hostiles (`hostil.py`) y de
   conformidad (`conforme.py`) y pasa `estabilidad`, `conformidad`, `interactividad` y
   `paginas_corrientes` (`medir/<f>.py medir` + `tabla`) (`:39-49`). Un error en un `medir` solo
   imprime `AVISO` aquí; quien decide es la nota.
5. Con velocidad, **calcula la nota** (`:50-67`, desde 3172faf): quita de `medir/veredictos.json`
   las entradas `zigzagpdf:*` (*«los N/A que la arena puso a mano a versiones anteriores»*), genera
   las páginas web de la arena (`medir/<f>.py web` → `docs/*.js`), las copia a `salida/docs/` y
   ejecuta `node ci/nota.js docs zigzagpdf 814/815`. **El código de salida del workflow es el de
   `nota.js`.**

#### 6.5 PDFs reales (`reales.yml`): los cuatro jueces

En `macos-15`, 60 min (`reales.yml:8-10`). Antes del guion, vuelca qué fuentes hay en
`/System/Library/Fonts` (`fuentes.txt`) y, con `ci/fuentes.py` (fontTools), qué caras, estilos,
tablas y `cmap` tienen Times, Helvetica, Courier, ZapfDingbats, Symbol, Arial Narrow, Times New
Roman y Wingdings (`tablas.txt`, `:17-22`). Instala Poppler con Homebrew (`:23`).

`ci/reales.sh`:

1. Clona pdf-arena y guarda su corpus publicado (`medir/reales_corpus.json`) como
   `corpus_oficial.json` (`ci/reales.sh:10-13`).
2. Construye los **cuatro jueces** como programas, con los adaptadores de la propia arena
   (`medir/adaptadores/*`):
   - **MuPDF 1.28.7**, compilado desde el tarball de `mupdf.com` (`:17-25`);
   - **PDFium** `chromium/8206`, binario de `bblanchon/pdfium-binaries` (`:26-29`);
   - **Poppler** (el de Homebrew, sin versión fijada) con `poppler-cpp` (`:30`);
   - **PDFKit**, el de macOS, con un adaptador en Swift (`:31`).
3. Compila ZigZagPdf con el `CMakeLists.txt` del adaptador y la copia local (`:32-36`).
4. `medir/reales.py consenso` recalcula el consenso de los jueces **en esta máquina**, y
   `medir/reales.py medir --lectores zigzagpdf mupdf pdfium poppler pdfkit` mide (`:38-40`).
5. Guarda `reales.jsonl`, `corpus_ci.json` (el consenso local) y los «bloques» `.npz` de cada lector
   (`:41-43`), y ejecuta `ci/reales_resumen.py` (`:44`).

`ci/reales_resumen.py` compara cuántas páginas son *juzgables* en el corpus publicado y en el local
(y cuáles solo están en uno), y para cada fallo de ZigZagPdf (y cada página que solo es juzgable
en el corpus publicado) imprime la distancia a cada juez (`reales.distintos`) y qué jueces la
juzgan; además dibuja esa página a 800 px con los cinco lectores en `salida/img/` para mirarla
(`ci/reales_resumen.py:21-30`).

Por qué en macOS: PDFKit solo existe allí, y las fuentes del sistema (que el motor usa para las no
incrustadas, commit 8ebde12) son las del Mac donde corre la arena. El algoritmo de consenso y la
métrica `distintos` están en `medir/reales.py` de pdf-arena, **no en este repositorio**; este
capítulo no puede describirlos con precisión.

### 7. Guiones auxiliares de `ci/`

#### 7.1 `ci/contenidos.py`: PDFs de estrés para el reparto entre hilos

Genera PDFs de una página 600×600 con contenidos de 12 a 59 MB que obligan al lector paralelo
(`cstream`) y al reparto (`ppar`) a cortar en bloques. Cada uno reproduce un fallo:

| PDF | Contenido | Fallo que provocaba |
|---|---|---|
| `01.pdf` | Un único trazo de 400 000 subtrayectos con curvas de vez en cuando, cerrado con `B` | Paths gigantes rehechos por bandas |
| `02.pdf` | 700 000 triángulos + trazos, cambiando el color cada 60 000 | Relleno heredado confundido con el color de trazo |
| `03.pdf` | Bloques dentro de una capa opcional oculta (`/OC ... BDC`) | Capas ocultas que se dibujaban al repartir |
| `04.pdf` | `TJ` con desplazamiento antes de `Tf`, con tamaños que cambian | Desplazamiento calculado con el tamaño equivocado |
| `06.pdf` | 12 fuentes estándar cambiando cada 30 000 textos | Más fuentes de las preparadas al empezar |
| `07.pdf` | Fuente nueva justo antes de cada corte de bloque del lector (128, 256 y luego 512 KB) | Commit 2da216e |
| `azarN.pdf` | Mezcla aleatoria de 3–8 MB por semilla: colores, grosores, `BDC`/`EMC` desequilibrados, `q`/`Q`, `/MCID`, huecos de espacios, a veces comprimido (60 %) y a veces **cortado** (10 %) | Fuzzing de estructura del contenido |

(No hay `05.pdf`.) Las semillas se pasan en la línea de órdenes (`ci/contenidos.py:107`).

#### 7.2 `ci/registrar.py`

Da de alta lectores en la copia local de pdf-arena (*«solo en la integración continua, no se
publica»*). Soporta dos versiones de la arena: con registro por lector crea
`medir/contrincantes/<id>.json` con `comando: estandar` (`ci/registrar.py:14-19`); con el
`arena.py` antiguo edita el diccionario `LECTORES` y la lista de adaptadores en C, y falla con
`assert` si no encuentra las anclas (`:20-30`).

#### 7.3 `ci/nota.js` y `ci/resumen.py`

Se describen en §8 y §6.1.

### 8. La nota de la arena (`ci/nota.js`, commit 3172faf)

`nota.js` recalcula la nota que publicaría pdf-arena, **con lo medido en esta máquina**. Carga en un
contexto `vm` aislado los ficheros `docs/datos.js`, `conformidad.js`, `estabilidad.js`,
`interactividad.js` y `corrientes.js` que generan los `medir/*.py web` de la arena
(`ci/nota.js:5-12`); esos ficheros definen `window.ARENA`, `ARENA_CONFORMIDAD`,
`ARENA_ESTABILIDAD`, `ARENA_INTERACTIVIDAD` y `ARENA_CORRIENTES`.

Cada parte es una fracción en [0, 1] que se multiplica por 100 (`parte`, `:15-21`; si el valor no es
un número ≥ 0, la parte cuenta como «sin medida»):

| Parte | Cálculo (para el lector `id`) | Línea |
|---|---|---|
| **rendimiento** | Fracción de sesiones de todas las pruebas de velocidad con `clase === 'ok'` | `:24-28` |
| **fidelidad** | Media, sobre las sesiones con imagen de referencia, de `max(0, 1 − dif/16)`; 0 si no es `ok` o no hay `dif`. Exige al menos 14 páginas con referencia | `:29-38` |
| **estabilidad** | Fracción de casos hostiles cuyo estado no es `cierre`, `cuelgue` ni `memoria` y sin aviso de sanitizer | `:39-47` |
| **conformidad** | Fracción de pruebas de conformidad con `clase === 'bien'` | `:48-55` |
| **interactividad** | El valor `inter` que calcula la arena, tal cual | `:56` |
| **corrientes** | Páginas corrientes bien / total | `:57-61` |

`dif` es la diferencia media absoluta por canal (0–255) frente a la imagen de `medir/referencia.py`
(así lo calculaba `ci/resumen.py` antes de 3172faf, que movió ese cálculo a la arena y a `nota.js`):
una diferencia media de 16 niveles o más vale 0 en esa página.

La nota final (`:63-67`) solo se imprime si se pasa `REALES_BIEN/REALES` y existen las seis partes:

```
NOTA = media(rendimiento, fidelidad, estabilidad, conformidad, interactividad)
       × media(corrientes / 100, reales_bien / reales)
```

Es decir, la media de cinco partes (0–100) multiplicada por un factor de «documentos corrientes»
(0–1) que pondera a medias las páginas corrientes generadas y los PDFs reales.
`ci/camino.sh:64` pasa `814/815`: **es una constante escrita a mano**, no se mide en ese workflow
(f12b135 la cambió de `814/816` a `814/815`). Presumiblemente sale del workflow Reales o de la web
de la arena; el repositorio no lo dice.

Política de errores (`:9`, `:68-69`): cualquier sesión que no sea `ok`, página sin comparar,
caso hostil mal, prueba de conformidad que no esté `bien`, página corriente mal o fichero `docs/*.js`
ausente añade una línea `MAL ...` y hace que el proceso salga con 1: *«una parte que no se mide no
se da por buena»*. En la práctica, Camino solo pasa en verde con un 100 % en rendimiento, estabilidad,
conformidad y corrientes; fidelidad e interactividad son continuas y no generan `MAL` por sí
mismas (salvo páginas sin comparar o menos de 14 con referencia).

### 9. Herramientas de depuración `src/dbg_*.zig`

Son programas pequeños, sin pulir (casi no validan argumentos), para aislar un decodificador y
medir su velocidad. Solo tres están en `build.zig` y se instalan con `zig build`:

| Ejecutable | Fuente | En `build.zig` | Uso |
|---|---|---|---|
| `dbg-psc` | `dbg_psc.zig` | sí (`:64-72`) | `dbg-psc programa.ps`: analiza el programa tipo 4, lo compila con 2 entradas y 3 salidas (`zpdf.psc.compile(gpa, code, 2, 3)`), imprime el tiempo de compilación y `count`, evalúa 5 puntos fijos y cronometra un lote de 1000×1000 puntos en [−2,1; 0,7]×[−1,4; 1,4] (la forma de los fractales de la arena). Ver [07](07-funciones-sombreados.md) |
| `dbg-inflate` | `dbg_inflate.zig` | sí (`:73-80`) | `dbg-inflate FICHERO DESPLAZAMIENTO LONGITUD [p]`: descomprime los bytes `[off, off+len)` del fichero (salta la cabecera zlib) y da MB/s; con un cuarto argumento cualquiera usa `pinflate` (paralelo). Para en 2 GB. Ver [02](02-documento.md) |
| `dbg-jpeg` | `dbg_jpeg.zig` | sí (`:81-87`) | `dbg-jpeg ENTRADA.jpg SALIDA.raw`: imprime tamaño, componentes, si es Adobe invertido y ms; escribe `u32 w, h, nc` + muestras |
| `dbg-jpx` | `dbg_jpx.zig` | no | `dbg-jpx ENTRADA SALIDA [--reduce N] [--bench K]`: PGM/PPM/PAM según canales; con `--bench`, el mejor de K |
| `dbg-cff` | `dbg_cff.zig` | no | `info` (glifos, nombres, avances, codificación), `render fuente tam dir nombre\|#gid...` (un PGM por glifo, con el origen donde lo pone el guion de comparación con FreeType/PIL), `stress fuente [vueltas]`, `fuzz fuente [vueltas]` (semilla `0xC0FFEE`) |
| `dbg-t1` | `dbg_type1.zig` | no | `dbg-t1 fuente px_por_em salida.bin`: volcado `T1DB` con la cobertura de cada glifo de la codificación para comparar con FreeType; `dbg-t1 fuente fuzz [rondas]` (semilla 42) |
| `dbg-bilevel` | `dbg_bilevel.zig` | no | `ccitt ENTRADA SALIDA.pbm K COLUMNAS FILAS [aebn]` y `jbig2 ENTRADA GLOBALES\|- SALIDA.pbm [repeticiones]`; `ZPDF_JB2PROF=1` da el tiempo por segmento; en Windows mide también ciclos de CPU del hilo |

**Los cuatro que no están en `build.zig` no compilan tal cual con `zig run`**, salvo `dbg_type1`:
`dbg_cff`, `dbg_jpx` y `dbg_bilevel` llegan a `src/heap.zig`, que importa el módulo
`build_options` (`src/heap.zig:5`), y fallan con *«no module named 'build_options'»*. Se pueden
compilar dándoles ese módulo a mano (comprobado con Zig 0.15.2):

```sh
printf 'pub const memtrack = false;\npub const a64jit = true;\n' > /tmp/opts.zig
zig build-exe -O ReleaseFast --dep build_options -Mroot=src/dbg_cff.zig -Mbuild_options=/tmp/opts.zig
zig build-exe -O ReleaseFast src/dbg_type1.zig        # este no lo necesita
```

Los guiones de comparación con FreeType que mencionan `dbg_cff.zig:8-9` y `dbg_type1.zig:2-3` no
están en el repositorio. Los modos `fuzz` son mutadores sencillos (bytes cambiados al azar y cortes)
con semilla fija; no hay integración con un fuzzer guiado por cobertura.

### 10. Medir memoria, pila y tiempos

#### 10.1 `-Dmemtrack=true` y `ZPDF_MEMREP`

`build.zig:16-20` añade la opción `memtrack` a `build_options`. Con ella, `zpdf.heap.gpa` y
`zpdf.heap.page` pasan a ser envoltorios de `memtrack` (`src/heap.zig:12-13`); sin ella son los de
la biblioteca estándar, sin coste.

`src/memtrack.zig`:

- Cuenta los bytes vivos (atómicos) y, para cada bloque de **32 KB o más** (`BIG`, `:7`), guarda
  dirección, tamaño y pila en una tabla hash abierta de 65 536 entradas con lápidas (`:9`, `:25-45`).
- Cada vez que el total vivo marca un pico nuevo que supera en 2 MB la última foto, fotografía los
  bloques grandes agrupados por pila (`after`, `:85-94`; `takeSnap`, `:53-69`).
- `report()` (`:158-182`) imprime el pico y los grupos de 1 MB o más (hasta 14), con la línea de
  código de cada dirección de la pila.
- La pila: en Windows, 10 marcos con `RtlCaptureStackBackTrace`; **fuera de Windows, una sola
  dirección** (`:71-83`), la de retorno del envoltorio, que cae en la capa de `std.mem.Allocator`;
  lo que identifica al llamador es el nombre de la función en la que esa capa quedó enlinada
  (`in decodeStream`, `in renderRect`…), no la línea de código.

Salida real en Linux (ReleaseSafe, `-Dmemtrack=true`, `02.pdf` de `contenidos.py` a 2000 px):

```
{"paso":"pagina","n":1,"s":112.650115,"pt":[600.000,600.000],"px":[2000,2000]}

=== pico de memoria del asignador: 132 MB (pequeños <32K: 0 MB) ===
--- 56 MB en 1 bloques
.../lib/std/mem/Allocator.zig:129:26: 0x10a4124 in decodeStream (zpdf-arena)
--- 32 MB en 18 bloques
.../lib/std/mem/Allocator.zig:141:26: 0x12bb160 in remap__anon_134354 (zpdf-arena)
--- 27 MB en 18 bloques
.../lib/std/mem/Allocator.zig:129:26: 0x10cdd46 in run (zpdf-arena)
--- 15 MB en 1 bloques
.../lib/std/mem/Allocator.zig:129:26: 0x10df477 in renderRect (zpdf-arena)
```

(El mismo PDF, a 800 px en ReleaseFast sin `memtrack`, tardó 0,13 s en esa máquina: los tiempos
medidos con esta opción y en ReleaseSafe no sirven como medida de velocidad.)

Uso:

```sh
zig build arena -Doptimize=ReleaseSafe -Dmemtrack=true --prefix /tmp/mt
ZPDF_MEMREP=1 /tmp/mt/bin/zpdf-arena fichero.pdf 2000 /tmp/salida 1
```

Notas: es *lento* (`build.zig:18`: un cerrojo global en cada reserva); en Debug `zpdf-arena` usa
`DebugAllocator` para el asignador que pasa al motor (`src/arena.zig:33`) y entonces `memtrack` solo
ve lo que el motor pide directamente a `heap.gpa`/`heap.page`, así que conviene ReleaseSafe o
ReleaseFast. La medida es del asignador, no el RSS del proceso: no incluye el fichero proyectado en
memoria ni las pilas. El RSS lo da la arena (`rss_mb`, que muestra `ci/resumen.py:25`).

#### 10.2 `-Dstack=BYTES`

`build.zig:51-52` fija `stack_size` de `zpdf-arena` (*«para medir cuánta hace falta»*): compilando
con reservas cada vez menores y viendo con cuál deja de terminar se acota la pila que necesita el
hilo principal con un PDF dado. Solo afecta a `zpdf-arena`, no a la biblioteca. Contexto: los hilos
del pool usan 16 MB en POSIX y 256 KB comprometidos en Windows (`src/platform.zig:238`), y la API
en C dibuja en un hilo propio de 16 MB si al hilo que llama le queda poca pila
(`src/capi.zig:267-273`, `src/platform.zig:241`), porque *«los secundarios de macOS tienen 512 KB y
abrir un PDF ya pide más»*. No hay ninguna medida automática de pila en la CI. Cómo se aplica la
reserva depende de la plataforma y del enlazador; el código no lo documenta.

#### 10.3 `-Dtsan=true`

Ver §6.3. Funciona en Linux y macOS (`build.zig:55`). Localmente:

```sh
zig build arena lib -Doptimize=ReleaseFast -Dtsan=true
ZPDF_THREADS=4 TSAN_OPTIONS=exitcode=66 zig-out/bin/zpdf-arena "$PWD/pdfs/02.pdf" 800 /tmp/s 1
```

#### 10.4 Interruptores de entorno útiles para aislar un fallo

Leídos en distintos puntos del motor (se documentan en sus capítulos); aquí, solo para qué sirven
al depurar:

| Variable | Efecto | Dónde |
|---|---|---|
| `ZPDF_THREADS=N` | Número de hilos del pool | `src/platform.zig:218-226` |
| `ZPDF_NOPPAR` | Sin repartir el contenido entre hilos (la «serie» de `test_contenido`) | `src/render/interp.zig:828-838` |
| `ZPDF_NOJIT`, `ZPDF_NOREGJIT` | Sin JIT; sin el JIT con registros | `src/render/psc.zig:709-736` |
| `ZPDF_NOMASK`, `ZPDF_NOBATCH`, `ZPDF_NOMOD` | Desactivan caminos rápidos del compilador tipo 4 | `src/render/psc.zig:1904`, `:3696-3769` |
| `ZPDF_NOCACHE`, `ZPDF_NOSS`, `ZPDF_NODEFER`, `ZPDF_NOREC`, `ZPDF_LEXONLY`, `ZPDF_TEX`, `ZPDF_AVGK` | Caché de grupos, sobremuestreo, aplazamiento, grabación de mosaicos, solo análisis léxico… | `src/render/interp.zig:1498` |
| `ZPDF_DEBUG=1` | Imprime los errores que el motor se traga | `src/render/interp.zig:855-859` |
| `ZPDF_PROF=1` | Tiempos por categoría (§5) | varios |

Para encontrar qué optimización rompe una imagen basta con dibujar con y sin cada interruptor y
comparar los PPM con `cmp`.

## Decisiones de diseño y tradeoffs

### D1. Igualdad byte a byte como oráculo principal

**Qué se hizo.** Casi todas las comprobaciones automáticas exigen igualdad exacta: serie = paralelo
(`test_contenido.zig`, `capi_test.c`), JIT = sin JIT (`ci/resumen.py`, `verificar.sh` en dos modos,
`checkSame` con `@bitCast`), base = nuevo (`verificar.sh` con `cmp`).

**Alternativas.** Tolerancias (PSNR, diferencia media por debajo de un umbral), o comparación
perceptual.

**Por qué.** Es la única forma de que una prueba distinga «otro redondeo» de «un fallo pequeño»; una
tolerancia esconde justo los fallos de reparto entre hilos (un bloque mal heredado puede cambiar unos
pocos píxeles). Además elimina cualquier discusión sobre umbrales.

**Qué cuesta.** Obliga al motor a ser **determinista**: el commit 01af06f tuvo que cortar las tandas
de tinta donde en serie para que *«el redondeo ya no dependa de los hilos»*, y el JIT debe
reproducir bit a bit el núcleo vectorial (incluidos ceros con signo y NaN, ver
[07](07-funciones-sombreados.md)). Hay excepciones documentadas que rompen la regla (la caché de
grupos repetidos, `cached`, `test_contenido.zig:12-15`). Y en `verificar.sh` cualquier mejora
intencionada sale como fallo y hay que juzgarla a mano.

### D2. La base es otro commit, no un conjunto de imágenes guardadas

**Qué se hizo.** `verificar.sh` compila `BASE` (por defecto `HEAD~1`) en un *worktree* y compara con
el código actual; no hay imágenes de referencia en el repositorio.

**Alternativas.** Guardar PPM «dorados» en el repositorio (o en LFS) y compararlos.

**Por qué.** Los PDFs de la arena pesan decenas de MB y sus imágenes a 1000 px, otro tanto; el
repositorio entero pesa 3,6 MB. Comparar contra el commit anterior además responde la pregunta
práctica de una revisión: *¿qué ha cambiado con este commit?*, y mide de paso el tiempo de base y
nuevo en la misma máquina.

**Qué cuesta.** Compilar dos veces (unos minutos cada una), depender de que pdf-arena genere los
mismos PDFs para la misma semilla, y no tener una historia de qué imagen era «buena». Si BASE ya era
incorrecta, la comparación no lo ve. Las imágenes diferentes no se suben como artefacto.

### D3. Pruebas de regresión como PDFs sintéticos escritos en código

**Qué se hizo.** `test_contenido.zig` y `ci/contenidos.py` construyen los PDFs en tiempo de prueba
con xref calculada, en vez de guardar ficheros `.pdf`.

**Alternativas.** Un directorio de PDFs mínimos que reproducen cada fallo.

**Por qué.** Los fallos de reparto solo aparecen con contenidos de decenas de MB (para cruzar los
cortes de bloque de 128/256/512 KB), que no conviene versionar; generarlos cuesta poco y el caso
queda legible (se ve el operador que fallaba). El generador es parametrizable (semillas en
`contenidos.py`).

**Qué cuesta.** Solo se prueban estructuras que el autor sabe escribir: no hay casos con fuentes
incrustadas reales, imágenes reales ni estructura de fichero corrupta compleja. Para eso están la
arena y el corpus de pdf.js, que viven fuera del repositorio.

### D4. Solo M1 corre en cada push

**Qué se hizo.** Las pruebas unitarias se ejecutan en cada push únicamente en macOS ARM64 (M1).
Linux x86-64 solo con Verificar (a mano); Linux ARM64 solo con Camino en ARM o Carreras
(sin `zig build test`); Windows no está en la CI.

**Alternativas.** Matriz completa en cada push (Linux, macOS y Windows, x86-64 y ARM64).

**Por qué.** La plataforma objetivo de la arena es un Mac Apple Silicon, y es donde corre el JIT
AArch64, el código más arriesgado. Compilar las pruebas cuesta unos 5 minutos de reloj por modo
(medido en x86-64 con 4 núcleos: los dos binarios se compilan en paralelo, 3 y 5 min), y M1
compila dos modos (el tercer paso reutiliza la configuración por defecto). El comentario `minutos x1` de
`verificar.yml:13` muestra que el coste en minutos de GitHub se tiene presente.

**Qué cuesta.** Un fallo que solo aparece en x86-64 (el JIT AVX, por ejemplo) o en Windows no se
detecta hasta que alguien lanza Verificar o prueba a mano. El README declara Windows «probado» y
Linux x86-64 «compila», sin CI que lo sostenga en cada cambio.

### D5. Las pruebas, en ReleaseSafe **y** en ReleaseFast

**Qué se hizo.** M1 y el trabajo `unidades` de Camino ejecutan las pruebas en los dos modos
(708eaea, 61a5d42).

**Por qué.** ReleaseSafe convierte desbordamientos e índices fuera de rango en pánico con traza; es
el modo que encuentra la mayor parte de fallos de robustez. ReleaseFast es el modo con el que se
publica y mide, y donde aparecen los fallos del optimizador: build.zig quita SVE/SME en AArch64
porque con ellas *«Zig 0.15.2 genera código que da resultados malos (las pruebas de pinflate
fallan)»* (`build.zig:4-12`), un fallo que apareció al ejecutar las pruebas en una CPU Neoverse
(presumiblemente el runner `ubuntu-24.04-arm` del trabajo `unidades`, añadido justo en el commit
anterior, b74c78d).

**Qué cuesta.** El doble de compilación. Debug no se prueba en CI (sería mucho más lento con estos
contenidos; las fugas ya las detecta `std.testing.allocator` en cualquier modo).

### D6. Un adaptador propio en Zig además del de C

**Qué se hizo.** `zpdf-arena` (Zig) implementa el mismo protocolo que el adaptador en C de
pdf-arena.

**Por qué.** Se compila con `zig build` sin CMake, admite `-Dtsan`, `-Dmemtrack`, `-Dstack` y
`ZPDF_PROF`, y permite que `verificar.sh` compare dos commits sin tocar pdf-arena.

**Qué cuesta.** Dos caminos que pueden divergir: el de C llama a `zpdf_get_page_info` y dibuja RGBA
directamente sobre su búfer (ver `adaptador/zigzagpdf/README.md`), mientras que `zpdf-arena` calcula
la geometría por su cuenta (`src/arena.zig:93-110`) y usa `Renderer` directamente. Un fallo en la
capa de la API en C solo lo ven `capi_test`, la prueba `API en C` y las ejecuciones con CMake (M1,
Camino, Reales).

### D7. Camino descarga todo como lo haría la arena

**Qué se hizo.** `camino.sh` exige que no haya `zig` en el PATH, deja que CMake descargue Zig y el
motor en la etiqueta publicada, y mide con los scripts de la arena.

**Alternativas.** Confiar en que lo que funciona con `-DZPDF_FUENTE` funciona también descargado.

**Por qué.** Lo que se puntúa es lo que la arena compila: etiqueta publicada, binario oficial de Zig,
`-Dcpu=native`, la red de la máquina. Errores como una etiqueta sin publicar, un SHA-256 desfasado o
un fichero que no está en el commit etiquetado solo se ven así.

**Qué cuesta.** Hasta 150 minutos de macOS por ejecución, y por eso solo a mano. La etiqueta
(`v0.1.7`) debe actualizarse en `CMakeLists.txt` en cada versión.

### D8. La nota como puerta: «una parte que no se mide no se da por buena»

**Qué se hizo.** `nota.js` sale con 1 ante cualquier medida ausente o no perfecta.

**Alternativas.** Informar la nota y dejar que una persona decida; o umbral mínimo de nota.

**Por qué.** Una ejecución donde un script de la arena falla sin ruido (un `medir` con error que
solo imprime `AVISO` en `camino.sh:46`) daría una nota engañosamente alta o un hueco; exigir que
todo esté medido convierte la nota en una señal fiable.

**Qué cuesta.** Workflow rojo por cualquier caso no `ok`, aunque sea un tiempo límite puntual de la
máquina. La constante `814/815` de PDFs reales está escrita a mano y puede quedar desfasada. La
fórmula copia la de la arena: si la arena cambia la suya, `nota.js` divergirá en silencio (ninguna
prueba compara ambas).

### D9. Jueces externos en lugar de referencias propias para PDFs reales

**Qué se hizo.** Reales compila MuPDF, PDFium, Poppler y PDFKit en el runner y usa el consenso que
calcula la arena.

**Por qué.** Para PDFs del mundo real no hay «respuesta correcta» sin un motor maduro; el consenso de
cuatro motores independientes es lo más cercano. Recalcularlo en la misma máquina
(`reales.py consenso`) hace que las fuentes del sistema y las versiones sean las del juicio.

**Qué cuesta.** Dependencias pesadas y externas (descarga y compilación de MuPDF, binarios de
PDFium, Homebrew, Xcode/swiftc), Poppler sin versión fijada, y un oráculo que se equivoca donde
los cuatro jueces se equivocan igual. `reales_resumen.py` informa de las diferencias entre el
corpus publicado y el local precisamente porque pueden no coincidir.

### D10. pdf-arena sin fijar

**Qué se hizo.** Todos los guiones clonan pdf-arena con `--depth 1` en su rama por defecto
(`ci/verificar.sh:16`, `ci/m1.sh:14`, `ci/camino.sh:11`, `ci/reales.sh:10`) e imprimen el commit
usado (`git log -1`).

**Por qué.** Se quiere medir contra la arena tal como está, que es contra lo que se puntúa.

**Qué cuesta.** Reproducibilidad: dos ejecuciones del mismo commit del motor pueden dar resultados
distintos si la arena cambió. `registrar.py` ya tiene dos ramas para dos formatos de la arena, señal
de que esto ha pasado. Para reproducir una ejecución antigua hay que mirar el commit impreso en el
registro y clonar ese.

### D11. TSan con malloc y con hilos forzados

**Qué se hizo.** Con `-Dtsan`, el motor usa `c_allocator`; la CI fija `ZPDF_THREADS=4`.

**Por qué.** `smp_allocator`/`page_allocator` crecen con `mremap`, que TSan no intercepta, y daban
falsos positivos (0b5a11f). Cuatro hilos garantizan reparto aunque el runner tenga dos núcleos.

**Qué cuesta.** Con TSan no se prueba el asignador de producción: una carrera que solo exista en la
interacción con `smp_allocator` (o en `heap.freshZero`, que con malloc nunca devuelve `true`,
`src/heap.zig:19-24`) queda fuera.

### D12. Herramientas `dbg-*` mínimas y fuera de las pruebas

**Qué se hizo.** Programas de un solo fichero, con `args[N]` sin validar, la mayoría sin paso en
`build.zig`.

**Por qué.** Son instrumentos de trabajo para aislar un decodificador y medirlo; mantenerlos
pequeños los hace fáciles de cambiar.

**Qué cuesta.** Se pudren: tres de ellos no compilan hoy sin ayuda (§9), y nadie lo nota porque
ninguna CI los compila. Sus `fuzz` no se ejecutan en CI.

## Límites conocidos

- **Cobertura desigual.** Sin pruebas propias: decodificador JPEG, sombreados, espacios de color,
  `canvas`, `knockout`, cifrado (salvo un caso), extracción de texto y búsqueda (`textx/*`), visor
  de Windows, CLI (`main.zig`). `interp.zig` (9074 líneas) tiene 3 pruebas.
- **No hay medida de cobertura de código** ni fuzzing guiado (los `fuzz` de `dbg-cff`/`dbg-t1` son
  manuales y con semilla fija; los casos «basura» de las pruebas son pocos y fijos).
- **Plataformas sin CI de cada push:** Linux x86-64, Linux ARM64 y Windows. Windows no aparece en
  ningún workflow. La compilación cruzada de Verificar no ejecuta nada.
- **Paso redundante en M1:** «Pruebas con el JIT AArch64» repite la configuración por defecto.
- **El binario de `capi.zig` vuelve a ejecutar las 42 pruebas del de `zpdf.zig`**: este último no
  añade cobertura (solo una señal algo más temprana si falla algo básico) y cuesta su compilación.
- **No se puede filtrar** desde `zig build test`.
- **Verificar no sube las imágenes** distintas; hay que reproducir en local para verlas.
- **Dependencias de red** en casi toda la CI: `ziglang.org`, GitHub (pdf-arena, pdfium-binaries),
  `mupdf.com`, PyPI (numpy, pillow, fonttools), Homebrew, apt (`fonts-liberation`). Si una cae,
  el workflow falla sin que el motor tenga culpa.
- **836952754 no es un artefacto** sino la semilla por defecto de `generar.py` de pdf-arena
  (`camino.yml:7`, `m1.yml:8`, `ci/verificar.sh:7`): fija qué variante de cada PDF sintético se
  genera. Cambiarla genera PDFs equivalentes escritos de otra forma (M1 añade dos semillas
  aleatorias para comprobar que el resultado no depende de eso).
- **Carreras** solo cubre los caminos que recorren sus PDFs sintéticos (contenido, fuentes estándar,
  capas), no imágenes, fuentes incrustadas, JBIG2 con diccionarios globales compartidos, etc.
- **TSan no ejecuta las pruebas unitarias**, aunque la descripción de la opción lo sugiera.
- **El arnés `tools/a64test` no está en ninguna CI**: `zig build a64host`/`a64bare` y sus guiones
  solo se ejecutan a mano. En CI, el JIT AArch64 se comprueba con las pruebas de M1 y con la
  comparación con/sin JIT de `ci/resumen.py`.
- **No hay medida automática de memoria ni de pila** en la CI más allá del RSS que da la arena;
  `memtrack` y `-Dstack` son manuales, y `memtrack` fuera de Windows guarda un solo marco.
- **`verificar.sh` es Linux-only** en la práctica (`timeout`, `date +%s.%N`), y
  **`reales.sh` macOS-only** (`sysctl hw.ncpu`, `install_name_tool`, `swiftc`, PDFKit).
- **La constante `814/815`** de `camino.sh` se actualiza a mano.

## Cómo reproducir localmente

Requisitos comunes: Zig 0.15.2 en el PATH (los workflows lo descargan de
`https://ziglang.org/download/0.15.2/` y comprueban el SHA-256).

**Pruebas unitarias** (como M1 / Verificar):

```sh
zig build test -Doptimize=ReleaseSafe --summary all
zig build test -Doptimize=ReleaseFast --summary all
```

**Una sola prueba o un solo grupo** (no hay filtro en `build.zig`; se llama a `zig test` dándole el
módulo `build_options` a mano):

```sh
printf 'pub const memtrack = false;\npub const a64jit = true;\n' > /tmp/opts.zig
# pruebas alcanzables desde zpdf.zig
zig test -O ReleaseFast --dep build_options -Mroot=src/zpdf.zig -Mbuild_options=/tmp/opts.zig --test-filter "psc"
# las de página completa (test_contenido) cuelgan de capi.zig
zig test -O ReleaseFast --dep build_options -Mroot=src/capi.zig -Mbuild_options=/tmp/opts.zig --test-filter "mosaico"
```

(Comprobado: con el filtro `ps basic` el primero compila y pasa en ~10 s; el segundo tarda unos
5 minutos porque compila el motor entero.) Para ver el fallo con traza, `-O ReleaseSafe`
o `-O Debug`.

**Compilación cruzada** (como Verificar):

```sh
zig build -Doptimize=ReleaseFast -Dtarget=aarch64-macos -Da64jit=true
zig build -Doptimize=ReleaseFast -Dtarget=aarch64-linux
```

**Imágenes base contra nuevo** (Linux; necesita Python 3 con numpy para `generar.py` de la arena,
red para clonarla, y que el repositorio tenga el commit BASE):

```sh
sh ci/verificar.sh HEAD~1                       # PDFs por defecto
sh ci/verificar.sh v0.1.5 836952754 "ovillo malla"
cat salida/resumen.txt; ls ../verif/img/        # las imágenes quedan aquí
```

Atención: crea `../verif` y `../pdf-arena`… junto al repositorio, y `salida/` dentro (está en
`.gitignore`).

**Carreras:**

```sh
zig build arena lib -Doptimize=ReleaseFast -Dtsan=true
mkdir -p pdfs && python3 ci/contenidos.py pdfs 3 8 10 17 69 79 230
for p in pdfs/*.pdf; do
  ZPDF_THREADS=4 zig-out/bin/zpdf-arena "$PWD/$p" 800 /tmp/s 1 >/dev/null 2>log.txt
  echo "$p: rc $?, avisos $(grep -c 'WARNING: ThreadSanitizer' log.txt)"
done
zig cc -fsanitize=thread -Izig-out/include tests/capi_test.c zig-out/lib/libzpdf.a -lpthread -lm -o capi_test
./capi_test pdfs/02.pdf pdfs/03.pdf
```

En Linux con kernels recientes puede hacer falta `sudo sysctl -w vm.mmap_rnd_bits=28`. Los PDFs de
`contenidos.py` ocupan unos 175 MB los seis fijos, más los aleatorios.

**`capi_test` sin TSan** (comprobación rápida de la API en C):

```sh
zig build lib -Doptimize=ReleaseFast
zig cc -O2 -Izig-out/include tests/capi_test.c zig-out/lib/libzpdf.a -lpthread -lm -o capi_test
./capi_test a.pdf b.pdf                          # imprime «bien»
```

**Arena en Mac** (como M1 a mano; macOS ARM64 con CMake, Python 3 + numpy + pillow):

```sh
sh ci/m1.sh 836952754 "fractal abismo" "zigzagpdf zigzagpdf-jit"
cat salida/resumen.txt
```

**Camino real** (sin `zig` en el PATH; necesita además Node para `nota.js`):

```sh
sh ci/camino.sh 836952754 "" ""                  # todo, con nota
sh ci/camino.sh 836952754 sin-velocidad ""       # solo estabilidad, conformidad, interactividad, corrientes
```

**PDFs reales** (macOS con Homebrew, Xcode y `brew install poppler pkg-config`,
`pip install numpy pillow fonttools`): `sh ci/reales.sh`. Compila MuPDF desde fuente (varios
minutos).

**Memoria y perfiles:**

```sh
zig build arena -Doptimize=ReleaseSafe -Dmemtrack=true
ZPDF_MEMREP=1 zig-out/bin/zpdf-arena f.pdf 2000 /tmp/s 1
ZPDF_PROF=1 zig-out/bin/zpdf-arena f.pdf 1000 /tmp/s 1
zig build arena -Doptimize=ReleaseFast -Dstack=1048576   # reserva de pila de 1 MB
```

**JIT AArch64 sin ARM:** `tools/a64test/run_host.sh` y `tools/a64test/run.sh` (QEMU); ver
[07](07-funciones-sombreados.md#5-arnés-toolsa64test).

## Cómo añadir pruebas

**Prueba unitaria de una pieza.** Añadir un bloque `test "descripción en español"` en el propio
fichero, usando `std.testing.allocator` (detecta fugas). Comprobar que el fichero es alcanzable
desde alguna raíz: si es un módulo nuevo que nadie importa desde el motor, añadirlo a un bloque
`test {}` (`src/zpdf.zig:16-42`, o el `test {}` del módulo padre, como hace `render/jpx.zig:325-329`
con sus submódulos). Si no aparece en el recuento de `--summary all`, no se está ejecutando.

**Prueba diferencial.** Si la pieza tiene un camino rápido y uno de referencia (JIT/intérprete,
paralelo/secuencial, plantillas/tokens), compararlos bit a bit sobre entradas generadas con
`std.Random.DefaultPrng.init(<semilla fija>)`, siguiendo `checkSame` (`src/render/psc.zig:4769`).

**Caso de regresión de página** (lo habitual tras un fallo visto en la arena). En
`src/test_contenido.zig`:

```zig
test "contenido: <qué fallaba, en una frase>" {
    var d = Doc{};
    try d.add("0 0 1 rg 0 0 300 600 re f\n", .{});      // mitad izquierda azul (página 600x600 pt)
    for (0..100000) |i| try tri(&d, i);                // contenido grande si el fallo depende del reparto
    const img = try d.check("/Font<</F1 5 0 R>>", "",   // recursos de la página, catálogo extra
        &.{"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"}); // objetos 5, 6...
    defer gpa.free(img);
    try expectRgb(img, 50, 150, .{ 0, 0, 255 });       // píxel (x, y) de la imagen de 200x200
}
```

`check` ya garantiza que serie y paralelo coinciden; las aserciones de color comprueban además que
la imagen es la correcta. Si el caso usa grupos repetidos (cuyos bordes cambian al salir de la
caché), usar `Doc{ .cached = true }`. Si el fallo era un bucle sin fin o exponencial, medir con
`std.time.Timer` y acotar (`:338-351`). Si el fallo solo aparece con contenidos de decenas de MB,
añadir además un generador en `ci/contenidos.py` para que lo recorra Carreras.

**Robustez ante datos malos.** Seguir el patrón «datos basura no revientan» de `ccitt.zig:580`,
`cff.zig:1829` o `jpx.zig:373-394`: mutar o cortar un vector válido y exigir solo que no haya pánico;
ejecutar en ReleaseSafe.

**PDFs de la arena en `verificar.sh`.** Añadir el nombre a la lista por defecto
(`ci/verificar.sh:9`) y, si necesita páginas concretas, al `case` (`:30-34`).

**Carreras.** Para que TSan recorra un camino nuevo, añadir un PDF a `ci/contenidos.py` (o una
semilla a `carreras.yml:30`); para una nueva pareja de documentos simultáneos, a `carreras.yml:43`.

**Comprobar el commit antes de subirlo:** `zig build test` en ReleaseSafe y ReleaseFast y, si toca
el dibujo, `ci/verificar.sh HEAD` contra el árbol con los cambios para ver qué imágenes cambian.

## Glosario

- **pdf-arena**: banco de pruebas externo que genera PDFs sintéticos (`generar.py`), los dibuja con
  varios motores mediante adaptadores y publica tiempos, fidelidad y una nota.
- **Adaptador**: programa que implementa el protocolo de la arena (JSON por paso, PPM por página).
- **Semilla**: parámetro de `generar.py`; misma semilla, mismo PDF. 836952754 es la de referencia.
- **dif**: diferencia media absoluta por canal frente a la imagen de referencia de la arena.
- **Jueces**: motores maduros (MuPDF, PDFium, Poppler, PDFKit) cuyo consenso decide si la página de
  un PDF real es correcta.
- **Juzgable**: página de un PDF real en la que los jueces están de acuerdo lo bastante como para
  servir de referencia (el criterio está en pdf-arena).
- **Hostil**: PDF malformado a propósito (corpus `hostil.py`) para medir estabilidad: no cerrarse,
  no colgarse, no agotar la memoria.
- **Corrientes**: páginas «normales» generadas por `corrientes.py`, que entran en la nota junto a
  los PDFs reales.
- **Serie / reparto**: dibujar el contenido en un hilo (`ZPDF_NOPPAR`) o repartirlo entre hilos
  (`cstream`, `ppar`; ver [03](03-interprete.md)).
- **Base**: commit de referencia con el que `verificar.sh` compara las imágenes.
