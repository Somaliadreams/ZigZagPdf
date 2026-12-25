# 01 · Arquitectura general

> Capítulo de referencia sobre cómo está organizado `zpdf` (ZigZagPdf): módulos, API pública,
> recorrido de una página desde la API en C hasta los píxeles, modelo de hilos, estrategia de
> memoria, compilación, plataformas, variables de entorno, manejo de errores, visor de Windows,
> adaptador para pdf-arena y licencia. Basado en el código de la versión `0.1.6`
> (`src/zpdf.zig:14`).

Capítulos relacionados: [02 · Documento](02-documento.md) (sintaxis, xref, filtros, Deflate),
[03 · Intérprete](03-interprete.md), [04 · Rasterización](04-rasterizacion.md),
[05 · Fuentes](05-fuentes.md), [06 · Imágenes y color](06-imagenes-color.md),
[07 · Funciones y sombreados](07-funciones-sombreados.md), [08 · Texto](08-texto.md),
[09 · Pruebas y CI](09-pruebas-ci.md).

---

## Propósito y alcance

`zpdf` es un motor PDF escrito en Zig 0.15.2 desde la especificación ISO 32000, **sin ninguna
dependencia** (ni zlib, ni FreeType, ni libjpeg, ni MuPDF/PDFium). Todo lo que hace falta para
dibujar una página está en `src/`: analizador sintáctico, tabla xref, cifrado, Deflate (en serie y
en paralelo), LZW, intérprete de contenidos, rasterizador con suavizado por área, fuentes
(TrueType, CFF, Type 1, Type 3), imágenes (JPEG, JPEG 2000, JBIG2, CCITT), sombreados, patrones,
transparencia y un compilador/JIT de funciones PostScript (README.md).

El repositorio produce:

| Producto | Raíz | Para qué |
|---|---|---|
| `zpdf` (CLI) | `src/main.zig` | `info`, `render`, `text`, `search`, `outline`, `links` |
| `zpdf-arena` | `src/arena.zig` | Adaptador nativo del banco de pruebas pdf-arena (JSON por línea + PPM) |
| `libzpdf.a` / `zpdf.lib` + `zpdf.h` | `src/capi.zig`, `include/zpdf.h` | Biblioteca estática con API en C |
| `zpdf-view` (solo Windows) | `src/viewer_win32.zig` | Visor nativo Win32/GDI |
| `dbg-psc`, `dbg-inflate`, `dbg-jpeg` | `src/dbg_*.zig` | Herramientas de depuración |
| `a64host`, `a64test.elf` | `tools/a64test/` | Arnés del JIT AArch64 (ver [07](07-funciones-sombreados.md) y [09](09-pruebas-ci.md)) |
| `adaptador/zigzagpdf` | C + CMake | Adaptador en C para pdf-arena que descarga y compila el motor |

Este capítulo cubre el esqueleto: cómo encajan esas piezas y por qué. El detalle de cada
subsistema está en los capítulos 02–09.

---

## Mapa de ficheros

Ficheros que documenta este capítulo (líneas aproximadas a la versión 0.1.6):

| Fichero | Líneas | Responsabilidad |
|---|---:|---|
| `README.md` | 106 | Presentación, compilación, CLI, API en C, plataformas, licencia |
| `build.zig` | 201 | Pasos y opciones de compilación (`lib`, `arena`, `test`, `a64host`, `a64bare`), exclusión de SVE/SME |
| `src/zpdf.zig` | 42 | Raíz del módulo Zig `zpdf`: reexporta submódulos, versión, raíz de las pruebas |
| `src/capi.zig` | 342 | API en C (`export fn zpdf_*`), composición sobre blanco, hilo de 16 MB |
| `include/zpdf.h` | 82 | Cabecera pública en C |
| `src/main.zig` | 191 | CLI `zpdf` |
| `src/arena.zig` | 140 | `zpdf-arena`: adaptador Zig del banco pdf-arena |
| `src/platform.zig` | 299 | Capa de sistema: `mmap`/`MapViewOfFile`, liberar páginas, memoria ejecutable (Windows), núcleos, pila restante, hilos con pila propia |
| `src/heap.zig` | 24 | Selección de asignadores (`gpa`, `page`) y `freshZero` |
| `src/memtrack.zig` | 182 | Medición de memoria por pila de llamada (`-Dmemtrack=true`) |
| `src/parallel.zig` | 288 | Pool de hilos persistente: `forEach`, `forEachWorker`, `Async`, `helpOne` |
| `src/render/render.zig` | 33 | Punto de entrada del dibujo: reexporta `Renderer`, `Pixmap`; `writePPM` |
| `src/viewer_win32.zig` | 2105 | Visor: ventana, desplazamiento, zoom, caché LRU de mosaicos, búsqueda, índice |
| `src/viewer/engine.zig` | 507 | Hilo de trabajo del visor (único dueño del `Doc`) |
| `src/viewer/features.zig` | 137 | Enganches de búsqueda, índice y enlaces (sobre `textx`) |
| `src/viewer/win32.zig` | 423 | Declaraciones Win32 mínimas |
| `adaptador/zigzagpdf/zigzagpdf.c` | 124 | Adaptador en C para pdf-arena (usa `zpdf.h`) |
| `adaptador/zigzagpdf/CMakeLists.txt` | 157 | Descarga el motor y Zig 0.15.2, compila `zig build lib` y enlaza |
| `adaptador/zigzagpdf/README.md` | 52 | Notas del adaptador |
| `tests/capi_test.c` | 106 | Ejemplo/prueba de la API en C: dos documentos a la vez desde dos hilos |

Resto del motor (solo como orientación; cada bloque tiene su capítulo):

| Ficheros | Líneas | Capítulo |
|---|---:|---|
| `src/syntax.zig`, `src/doc.zig`, `src/crypt.zig`, `src/filters.zig`, `src/inflate.zig`, `src/pinflate.zig`, `src/symflate.zig` | ~7.000 | [02](02-documento.md) |
| `src/render/interp.zig`, `cstream.zig`, `ppar.zig`, `recs.zig`, `knockout.zig`, `pattern.zig` | ~12.000 | [03](03-interprete.md) |
| `src/render/raster.zig`, `geom.zig`, `canvas.zig`, `recorte.zig`, `bigpath.zig`, `nube.zig`, `solape.zig` | ~7.000 | [04](04-rasterizacion.md) |
| `src/render/text.zig`, `ttf.zig`, `cff.zig`, `type1.zig`, `encodings.zig`, `dingbats.zig`, `vmetrics.zig` | ~6.000 | [05](05-fuentes.md) |
| `src/render/image.zig`, `jpeg.zig`, `jpx*`, `jbig2.zig`, `ccitt.zig`, `color.zig` | ~9.000 | [06](06-imagenes-color.md) |
| `src/render/function.zig`, `ps.zig`, `psc.zig`, `psc_nan.zig`, `jit.zig`, `jit_a64.zig`, `shading.zig`, `trig.zig` | ~11.000 | [07](07-funciones-sombreados.md) |
| `src/textx.zig`, `src/textx/*` | ~2.700 | [08](08-texto.md) |
| `src/test_contenido.zig`, `tests/`, `ci/`, `.github/workflows/` | — | [09](09-pruebas-ci.md) |

En total, unas 65.000 líneas versionadas (`git ls-files | xargs wc -l`), de ellas ~59.700 de Zig
en `src/`.

---

## Cómo funciona

### 1. Capas

```
┌───────────────────────────────────────────────────────────────────────────────┐
│ Programas: zpdf (main.zig) · zpdf-arena (arena.zig) · zpdf-view (viewer_*)    │
│            programas en C (capi.zig + zpdf.h) · adaptador/zigzagpdf (C)        │
├───────────────────────────────────────────────────────────────────────────────┤
│ API Zig: módulo `zpdf` (zpdf.zig) → Doc, render.Renderer, textx, parallel...   │
├──────────────────────┬───────────────────────────────┬────────────────────────┤
│ Documento (02)       │ Dibujo (03–07)                │ Texto (08)             │
│ syntax, doc, crypt,  │ render/interp → raster,       │ textx: extract,        │
│ filters, inflate,    │ canvas, text, image, shading, │ search, nav            │
│ pinflate, symflate   │ function/psc/jit ...          │                        │
├──────────────────────┴───────────────────────────────┴────────────────────────┤
│ Infraestructura: platform (mmap, hilos, pila) · parallel (pool) ·              │
│                  heap (asignadores) · memtrack (medición opcional)            │
└───────────────────────────────────────────────────────────────────────────────┘
```

Reglas que se mantienen en todo el código:

- **Nada de estado global por documento.** Todo lo de un PDF cuelga de su `Doc` (análisis) y de su
  `Renderer` (cachés de dibujo). Lo global es infraestructura compartida y protegida: el pool, la
  caché de fuentes del sistema, la caché de globales JBIG2, el registro de proyecciones
  (`src/capi.zig:1-5`, ver «Estado global compartido» más abajo).
- **`Doc` no es seguro entre hilos** (`src/textx.zig:5`, `src/viewer/engine.zig:1-4`,
  `src/render/cstream.zig:7-8`). Las tareas paralelas del dibujo trabajan sobre bytes ya en memoria
  y estructuras propias, nunca sobre las cachés del `Doc`.
- **El paralelismo no cambia el resultado.** Lo que se reparte entre hilos debe dar lo mismo bit a
  bit que en serie (`src/render/ppar.zig:1-20`, `src/test_contenido.zig:1-2`, commit `01af06f`:
  «Las tandas de tinta se cortan donde en serie: el redondeo ya no depende de los hilos»). Lo mismo
  vale para el JIT respecto al intérprete (`src/render/jit.zig:8`).
- **Un PDF dañado no tumba la página.** Los errores de un operador o de una anotación se tragan y
  el dibujo sigue (ver §12).

### 2. Mapa de módulos y dependencias

Grafo de `@import` entre ficheros (simplificado; flechas = «importa a»):

```mermaid
graph TD
  capi[capi.zig] --> zpdf[zpdf.zig]
  main[main.zig] --> zpdf
  arena[arena.zig] --> zpdf
  viewer[viewer_win32.zig + viewer/*] --> zpdf
  zpdf --> doc[doc.zig]
  zpdf --> render[render/render.zig]
  zpdf --> textx[textx.zig]
  zpdf --> parallel[parallel.zig]
  zpdf --> platform[platform.zig]
  zpdf --> heap[heap.zig]
  render --> interp[render/interp.zig]
  render --> canvas[render/canvas.zig]
  interp --> doc
  interp --> cstream[render/cstream.zig]
  interp --> rasterz[render/raster.zig]
  interp --> text[render/text.zig]
  interp --> image[render/image.zig]
  interp --> shading[render/shading.zig]
  interp --> function[render/function.zig]
  interp --> recorte[render/recorte.zig]
  interp --> bigpath[render/bigpath.zig]
  cstream --> ppar[render/ppar.zig]
  cstream --> symflate[symflate.zig]
  function --> psc[render/psc.zig]
  psc --> jit[render/jit.zig]
  jit --> jita64[render/jit_a64.zig]
  jit --> platform
  text --> textxfonts[textx/fonts.zig]
  textx --> doc
  doc --> syntax[syntax.zig]
  doc --> crypt[crypt.zig]
  doc --> filters[filters.zig]
  doc --> pinflate[pinflate.zig]
  doc --> parallel
  filters --> inflate[inflate.zig]
  pinflate --> parallel
  parallel --> platform
  platform --> heap
  heap --> memtrack[memtrack.zig]
```

Observaciones:

- `platform`, `parallel`, `heap` y `memtrack` son las hojas de infraestructura: casi todo depende
  de ellas y ellas no dependen del motor (salvo `platform → heap`, para leer `ZPDF_THREADS` con
  `heap.page`, `src/platform.zig:218-226`).
- `doc.zig` ya usa el pool (`src/doc.zig:8`): la xref y el índice de páginas se construyen en
  paralelo (`src/doc.zig:1139-1161`, `1776-1816`; ver [02](02-documento.md)).
- Hay una dependencia «hacia atrás» del dibujo hacia el texto: `render/text.zig` importa
  `textx/fonts.zig` para compartir la lógica de fuentes ([05](05-fuentes.md), [08](08-texto.md)).
- `render/interp.zig` es el centro de gravedad (9.051 líneas): importa casi todo `render/`.
- Algunos módulos se importan entre sí en ciclo (`interp ↔ cstream ↔ ppar`, `function ↔ interp`,
  `jit ↔ jit_a64`), algo que Zig permite porque resuelve las declaraciones de forma perezosa.

### 3. La raíz del módulo Zig: `src/zpdf.zig`

`src/zpdf.zig` (42 líneas) es lo que ven los programas Zig como `@import("zpdf")` (lo crea
`build.zig:24-30` y lo inyecta `addImport("zpdf", zpdf_mod)`, p. ej. `build.zig:38`). Reexporta: `syntax`, `inflate`, `pinflate`,
`filters`, `doc`, `crypt`, `platform`, `parallel`, `heap`, `textx`, `geom`, `raster`, `canvas`,
`ps`, `psc`, `jit`, `function`, `render`, `recorte`, el alias `Doc = doc.Doc` y
`version = "0.1.6"` (`src/zpdf.zig:2-30`). Sus bloques `test { _ = ... }` hacen que
`zig build test` compile y ejecute las pruebas de esos módulos (`src/zpdf.zig:16-22`, `32-42`).

La **API Zig de facto** (la que usan `main.zig`, `arena.zig` y el visor) es:

```zig
const d = try zpdf.Doc.openFile(gpa, "a.pdf");      // o Doc.openMemory(gpa, bytes)
defer d.close();
const page = try d.getPage(0);                       // PageInfo: media, crop, rotate, user_unit, resources
var r = zpdf.render.Renderer.init(gpa, d);           // cachés de dibujo del documento
defer r.deinit();
var pix = try r.renderPage(page, wpx, hpx);          // Pixmap RGBA premultiplicado
defer pix.deinit(gpa);
try zpdf.render.writePPM(gpa, &pix, "p.ppm");        // compuesto sobre blanco
```

No hay una API Zig «estable» declarada: es la superficie interna. La API estable y documentada es
la de C.

### 4. La API en C (`include/zpdf.h`, `src/capi.zig`)

#### 4.1 Superficie

| Función | Implementación | Notas |
|---|---|---|
| `const char *zpdf_version(void)` | `src/capi.zig:36` | `"0.1.6"` |
| `zpdf_doc *zpdf_open_file(path, err, err_size)` | `src/capi.zig:48` | Proyecta el fichero en memoria. En Windows, si la ruta no es WTF-8/UTF-8 válida, se interpreta en la página de códigos ANSI (`CP_ACP`) con `MultiByteToWideChar` (`src/capi.zig:56-63`, `80-88`) |
| `zpdf_doc *zpdf_open_memory(data, len, err, err_size)` | `src/capi.zig:90` | **No copia**: `data` debe vivir hasta `zpdf_close` (`include/zpdf.h:56`) |
| `int zpdf_page_count(const zpdf_doc *)` | `src/capi.zig:117` | 0 si `NULL`; recortado a `INT_MAX` |
| `int zpdf_get_page_info(doc, index, out)` | `src/capi.zig:154` | Caja efectiva (CropBox dentro de MediaBox), `UserUnit`, `Rotate` normalizado, tamaño visible en puntos (612×792 si no es finito y positivo, `src/capi.zig:135-152`) |
| `int zpdf_render_page(doc, index, w, h, format, buf, stride)` | `src/capi.zig:249` | `ZPDF_RGB` (3) o `ZPDF_RGBA` (4), fondo blanco opaco, lado máximo 65536 |
| `const char *zpdf_error_string(int)` | `src/capi.zig:277` | Textos en español |
| `void zpdf_close(zpdf_doc *)` | `src/capi.zig:110` | `NULL` no hace nada |

Códigos de retorno (`include/zpdf.h:26-31`, `src/capi.zig:16-20`): `ZPDF_OK` 0, `ZPDF_ERR_ARG`
−1, `ZPDF_ERR_PAGE` −2, `ZPDF_ERR_MEM` −3, `ZPDF_ERR_RENDER` −4.

El tipo opaco `zpdf_doc` es en realidad `CDoc` (`src/capi.zig:31-34`):

```zig
const CDoc = struct {
    doc: *zpdf.Doc,
    renderer: ?Renderer = null,   // se crea en el primer zpdf_render_page y vive hasta zpdf_close
};
```

`zpdf_page_info` se declara dos veces, en C (`include/zpdf.h:36-46`) y como `extern struct` en Zig
(`src/capi.zig:123-132`), con el mismo orden de campos. No hay comprobación automática de que
coincidan: si se toca una hay que tocar la otra.

En `zpdf_open_*`, el texto de `err` es el **nombre del error de Zig** (`@errorName(e)`:
`FileNotFound`, `NotPdf`, `Damaged`, `Encrypted`, `OutOfMemory`…; `src/capi.zig:64-66`,
`src/doc.zig:17`), no un texto traducido; `zpdf_error_string`, en cambio, devuelve frases en
español. Con éxito, `err` queda como cadena vacía (`src/capi.zig:74`).

#### 4.2 Contrato de hilos

- Cada `zpdf_doc` es independiente; documentos distintos pueden usarse a la vez desde hilos
  distintos (`include/zpdf.h:5-8`, `src/capi.zig:3-5`).
- **Un mismo documento: una llamada a la vez.** No hay cerrojo interno; llamar a la vez con el
  mismo `zpdf_doc` es una carrera de datos (las cachés de `Doc` y `Renderer` se modifican al leer).
  `Doc` tiene un campo `mutex` (`src/doc.zig:137`) que **ningún código usa**.
- `zpdf_render_page` usa el pool propio para repartir el trabajo y puede ejecutarse en un hilo
  nuevo con 16 MB de pila (§8.5).

#### 4.3 Ejemplo mínimo

El de `README.md` («API en C») y, completo, `tests/capi_test.c`: abre dos PDFs, dibuja la página 0
de cada uno en RGBA (`stride` 0) y en RGB (con 13 bytes de relleno por fila), primero en serie y
luego **a la vez desde dos hilos**, y comprueba que (a) RGB y RGBA coinciden y A = 255, (b) el
resultado concurrente es idéntico byte a byte al secuencial (`tests/capi_test.c:62-104`). También
prueba los errores: fichero inexistente, página fuera de rango, formato no válido. En CI se compila
con ThreadSanitizer (`.github/workflows/carreras.yml:29-44`; ver [09](09-pruebas-ci.md)).

Enlace: `-lpthread -lm` en Unix; `ntdll` en Windows (README, `adaptador/zigzagpdf/CMakeLists.txt:140-145`).

### 5. Recorrido completo de `zpdf_render_page`

Diagrama de secuencia de alto nivel:

```mermaid
sequenceDiagram
  participant C as Programa C
  participant API as capi.zig
  participant P as platform.zig
  participant R as Renderer (interp.zig)
  participant Pool as parallel.zig
  participant Ctx as Ctx (intérprete)
  C->>API: zpdf_render_page(doc, i, w, h, fmt, buf, stride)
  API->>API: validar argumentos, construir Job
  API->>P: stackLeft()
  alt quedan >= 4 MB de pila
    API->>API: renderJob(&job) en el hilo que llama
  else
    API->>P: runWithStack(16 MB, &job, renderJob)
  end
  API->>R: doc.getPage(i); Renderer.init (1ª vez)
  API->>R: r.target = buf (si RGBA sin relleno)
  API->>R: renderPage → renderRect
  R->>Pool: WhiteJob: blanco en tareas Async
  R->>R: pageMatrix, pageBlends (¿grupo aislado?)
  R->>Ctx: Ctx.init; runStreamed / ctx.run(getContent)
  Ctx->>Pool: rellenos por bandas, cola de tinta, ppar, cstream...
  R->>R: preDirect, (composición del grupo de página), drawAnnots
  R-->>API: Pixmap (RGBA premultiplicado)
  API->>Pool: forEach por bandas de 32 filas: aplanar sobre blanco / pasar a RGB
  API-->>C: ZPDF_OK o código de error
```

Paso a paso, con los nombres reales:

1. **Validación** (`src/capi.zig:249-258`): `doc` y `buf` no nulos; `format` ∈ {3, 4};
   `1 ≤ width, height ≤ 65536` (`MAX_SIDE`, `src/capi.zig:29`); `stride` 0 significa
   `width·format`, y si es menor que eso es `ZPDF_ERR_ARG`; índice fuera de rango →
   `ZPDF_ERR_PAGE`. Se rellena un `Job` en la pila (`src/capi.zig:163-172`).

2. **Elección del hilo** (`src/capi.zig:267-273`): `platform.stackLeft()` (`src/platform.zig:251`)
   mide la pila que le queda al hilo actual (Windows: `GetCurrentThreadStackLimits`; macOS:
   `pthread_get_stackaddr_np`/`pthread_get_stacksize_np`; Linux con libc: `pthread_getattr_np`).
   Si quedan al menos `inline_stack` = 4 MB (`src/capi.zig:26`), se dibuja allí mismo; si no (o si
   no se sabe), `platform.runWithStack(platform.render_stack, …)` crea un hilo de 16 MB, lo espera
   y vuelve (`src/platform.zig:279-299`). Si ni siquiera se puede crear el hilo, se dibuja en el
   hilo actual de todos modos.

3. **Página y renderer** (`renderNow`, `src/capi.zig:178-180`): `doc.getPage(index)` resuelve el
   nodo de página con sus atributos heredados (MediaBox, CropBox, Rotate, Resources, UserUnit;
   `src/doc.zig:989`, ver [02](02-documento.md)). El `Renderer` del documento se crea la primera
   vez (`Renderer.init`, `src/render/interp.zig:1494`) y se reutiliza en las siguientes páginas:
   sus cachés (fuentes, funciones, sombreados, patrones, contenidos decodificados, texturas de
   grupos) sobreviven entre llamadas.

4. **Dibujo directo** (`src/capi.zig:182-188`): si el formato es RGBA y `stride == width·4`, se pone
   `r.target = buf`; `renderRect` usa entonces la memoria del llamante como lienzo y no reserva
   ni copia nada (`src/render/interp.zig:3623-3625`). En RGB o con relleno, el renderer reserva su
   propio lienzo RGBA de `w·h·4` bytes.

5. **`Renderer.renderPage` → `renderRect`** (`src/render/interp.zig:3613-3744`):
   - reinicia contadores de la página (`ops_count`, `forms_left = MAX_FORMS`) y vacía la caché de
     imágenes reducidas (`img_cache.clear`, `:3620-3622`);
   - **pinta el lienzo de blanco en segundo plano**: `WhiteJob` reparte el `memset(255)` en hasta 8
     tareas `parallel.Async` (`:880-906`, `:3627-3633`) mientras este hilo sigue descomprimiendo
     e interpretando. Quien vaya a escribir en el lienzo llama antes a `canvasReady`, que espera
     al blanco (`:3125-3131`);
   - calcula la matriz página → dispositivo con `pageMatrix` (`:3522-3547`): recorte, giro de
     `/Rotate` y escala; si las proporciones solo difieren por el redondeo del lado menor, usa la
     misma escala en los dos ejes para no estirar la página;
   - `pageBlends` (`:3749`) decide si la página necesita tratarse como **grupo aislado** (solo si
     hay modos de fusión en los que el blanco no es neutro): entonces se dibuja sobre un lienzo
     transparente `top` y el papel se compone al final (ISO 32000-1 §11.4.7; `:3635-3639`,
     `:3734-3741`);
   - crea el contexto del intérprete `Ctx.init(r, dst, resources, m)` (`:3640`, `:3907`) y prepara
     la **cola de tinta** (glifos y polígonos diminutos de color liso que se componen luego por
     bandas en paralelo; `:3642-3658`, ver [03](03-interprete.md));
   - ejecuta el contenido:
     - si los streams de `/Contents` suman ≥ 2 MB comprimidos y no hay cifrado, va por
       `runStreamed` → `cstream.run`: un hilo descomprime, tareas del pool trocean en tokens y el
       intérprete ejecuta en orden, con ejecución adelantada por trozos (`ppar.zig`)
       (`:3552-3593`, `:3677-3680`; ver [03](03-interprete.md));
     - si no, un stream único va por `ctx.run(r.getContent(s))` (`:3683`), y un array de streams
       se concatena con `\n` entre trozos, descomprimiendo en paralelo los trozos Flate simples
       cuando hay entre 2 y 16 y suman ≥ 16 KB (`:3684-3730`);
   - `ctx.preDirect()` vuelca lo aplazado (`:3733`), se cierra el grupo de página si lo hubo, y
     `drawAnnots` dibuja las apariencias `/AP /N` de las anotaciones encima (`:3742`, `:3793`);
   - los `defer` garantizan que nada aplazado sobrevive a la página, también con error: se vacía
     la cola de tinta (`flushSplats`), se espera al blanco (`waitWhite`), se resetea el path y el
     «path gigante» (`:3655-3676`).

   Dentro de `ctx.run` → `runWindow` (`:4170`) el intérprete lee tokens, apila operandos y, en cada
   palabra clave, llama a `op` → `opK` (`:4672-4676`), que despacha a rellenos (`fillWith`,
   `fillEdges` → `raster.fill`/`fillRows`), texto (`showText`), formularios (`drawForm`), imágenes,
   sombreados, etc. Todo eso se documenta en [03](03-interprete.md)–[07](07-funciones-sombreados.md).

6. **Composición final** (`src/capi.zig:189-222`): el lienzo es RGBA **premultiplicado**
   (`src/render/canvas.zig:1`, `:10`). Se recorre por bandas de 32 filas con `parallel.forEach`:
   - RGB: `c' = min(255, c + 255 − a)` por canal (composición sobre blanco) escribiendo en `buf`
     con su `stride`;
   - RGBA directo: `flattenRow` en su sitio; comprueba 16 píxeles a la vez con un vector de 16×u32
     y salta los bloques ya opacos (lo normal), y solo aplana los que no lo son
     (`src/capi.zig:227-247`);
   - RGBA con relleno: copia la fila y la aplana.

7. Devuelve `ZPDF_OK`, `ZPDF_ERR_MEM` (si algo devolvió `OutOfMemory`), `ZPDF_ERR_PAGE` (si
   `getPage` falló) o `ZPDF_ERR_RENDER` (cualquier otro error que escape del renderer)
   (`src/capi.zig:179`, `188`).

### 6. La CLI `zpdf` (`src/main.zig`)

Usa `zpdf.heap.gpa` y la API Zig directamente (`src/main.zig:19-79`):

| Orden | Qué hace |
|---|---|
| `info F [P]` | Versión PDF, nº de objetos (`xref.len`), páginas, cifrado, si la xref se reconstruyó, tiempo de apertura; para la página P (1 por defecto): objeto, MediaBox, Rotate, UserUnit, nº de recursos (`:29-45`) |
| `render F P SALIDA.ppm [LADO]` | Lado mayor a LADO px (1000 por defecto), PPM P6 compuesto sobre blanco (`:46-69`) |
| `text F [P\|all]` | Texto UTF-8 por `textx.Session`; páginas separadas por FF; libera cada página tras escribirla (`:100-131`) |
| `search F "q" [-c]` | Coincidencias con rectángulos; repite la búsqueda para medir la caché (`:133-160`) |
| `outline F` | Marcadores con nivel, página y `y` (`:162-175`) |
| `links F P` | Enlaces de la página: rectángulo, URI o destino (`:177-191`) |

Las páginas de la CLI empiezan en **1**; las de la API en C, en **0**. La CLI dibuja en el hilo
principal (no usa `runWithStack`).

### 7. `zpdf-arena` (`src/arena.zig`)

Implementa el protocolo de pdf-arena: `zpdf-arena FICHERO LADO_PX PREFIJO PAGINA...`. Emite una
línea JSON por paso (`motor`, `abrir`, `pagina` con tiempo en segundos, tamaño en puntos y en
píxeles, o `error`) y escribe `PREFIJO_pN.ppm` **fuera del tiempo medido** (`src/arena.zig:1-6`,
`:129-136`). Un único `Renderer` para todas las páginas pedidas (`:74`). El lado se limita a
16384 (`:10`). En compilación `Debug` usa `std.heap.DebugAllocator` en lugar de `heap.gpa` (`:29-33`).
Con `ZPDF_PROF` imprime por página los tiempos por categoría del intérprete y contadores de la cola
de tinta y del rasterizador (`:120-128`); con `-Dmemtrack=true` y `ZPDF_MEMREP` imprime el pico de
memoria (`:138`).

`adaptador/zigzagpdf/zigzagpdf.c` hace lo mismo pero a través de la API en C (§14).

### 8. Modelo de hilos

#### 8.1 El pool (`src/parallel.zig`)

- **Creación perezosa y única**: `init_once = std.once(initPool)` (`:30`). Se crea en la primera
  llamada a `forEach`, `threadCount` o `Async.start`.
- **Tamaño**: `pool_threads = platform.cpuCount()` (`:33`), que es `ZPDF_THREADS` si es un entero
  > 0, o `std.Thread.getCpuCount()`, o 4 si eso falla (`src/platform.zig:218-226`). El hilo que
  llama cuenta como uno: se crean `pool_threads − 1` trabajadores. Con 1 no hay pool y todo corre
  en el hilo que llama.
- **Arranque escalonado**: `initPool` crea un único hilo «arrancador» que crea los demás
  (`pool_threads − 2`) y luego se convierte él mismo en trabajador (`:32-52`). Motivo (comentario
  en `:35-37`): cada creación cuesta decenas de µs y así quien llama sigue con lo suyo; mientras
  faltan hilos, las tareas que nadie coge las hace el que espera, así que el resultado no cambia.
- **Hilos permanentes y desacoplados** (`detach`): no hay apagado del pool; viven hasta que acaba
  el proceso.
- **Cola**: una lista enlazada FIFO intrusiva protegida por un `Mutex` (`:22-24`, `:76-110`). Las
  tareas (`Task { run, next }`) **viven en la pila de quien las lanza**: no se reserva memoria por
  tarea (`:4-5`). `pushChain` encola una cadena entera con un solo cerrojo y un único `Futex.wake`.
- **Espera de los trabajadores**: leen el contador `seq`, intentan sacar tarea, giran 128 veces
  (`SPIN_ITERS`, `:54`) mirando si `seq` cambia y, si no, duermen en `Futex.wait(&seq, s)`
  (`:56-74`). Ese giro corto evita el coste de dormir/despertar entre ráfagas de tareas pequeñas.
- **Pila de los trabajadores**: `platform.thread_stack` (`src/platform.zig:238`): 16 MB en POSIX
  (reservados, sin comprometer: el sistema solo da las páginas que se tocan) y 256 KB de
  *compromiso* inicial en Windows, donde la reserva es la del ejecutable (16 MB en los de Zig,
  según el comentario `src/parallel.zig:12-14`).

#### 8.2 `forEach` y `forEachWorker`

`forEach(n, ctx, func)` ejecuta `func(ctx, i)` para `i ∈ [0, n)` (`:265`); `forEachWorker` pasa
además el número de hilo (0 = el que llama) para usar memoria de trabajo propia por hilo (`:271`).
Implementación (`runShared`, `:199-261`):

1. Un `Shared` en la pila con un contador atómico `next`: cada participante hace
   `next.fetchAdd(1)` y procesa ese índice hasta agotarlos (reparto dinámico: «los hilos rápidos
   cogen más trabajo», `:1-2`).
2. Se encolan `min(pool_threads − 1, n − 1, 255)` «ayudantes» (`MAX_HELPERS`, `:197`, `:233`)
   como una cadena, y el que llama trabaja también.
3. Al acabar sus índices, el que llama espera a que terminen los ayudantes. Mientras espera,
   **solo ejecuta sus propios ayudantes que nadie haya empezado** (`pop(range)` con el rango de
   direcciones de su array `hs`, `:241-249`): acaban al instante porque ya no quedan índices.
   Nunca ejecuta una tarea ajena, que podría ser larga y depender de él (`:5-6`).

Esa regla hace que los `forEach` **anidados** no se bloqueen: un trabajador que dentro de una tarea
llama a `forEach` encola sus ayudantes, trabaja, y si nadie los coge los «consume» él mismo
(prueba `forEach anidado`, `:275-288`). `func` no puede fallar (no devuelve error): los errores se
señalan por el contexto (p. ej. un `atomic.Value(bool)`).

#### 8.3 `Async` y `helpOne`

- `Async` (`:144-195`) es trabajo suelto: `start` lo encola y vuelve; `wait` lo espera o, si nadie
  lo ha empezado, lo ejecuta él mismo (`pop` de su propia dirección). `startBatch` encola varios
  de una vez. Lo usan el blanco de la página (`WhiteJob`), la composición en segundo plano de la
  cola de tinta (`splat_bg`, `src/render/interp.zig:1474`), los lectores de bloques de `cstream`,
  los trozos de `ppar`, `recorte` y `symflate`.
- `helpOne` (`:129-134`) permite a un hilo que espera dentro de una tarea larga (los
  descompresores de `pinflate`, `src/pinflate.zig:987-999`) ejecutar tareas en cola, para que un
  `forEach` anidado encuentre hilos libres. Junto con `signal`/`kick`/`idleWait` (`:115-126`)
  forman una espera «sin perder avisos».

#### 8.4 Hilos fuera del pool

No todo el paralelismo usa el pool; algunos componentes crean hilos propios porque necesitan un
productor que no compita con las tareas del pool o que pueda bloquearse:

| Dónde | Para qué |
|---|---|
| `src/render/cstream.zig:396` | Productor que descomprime el contenido mientras el intérprete consume |
| `src/render/interp.zig:2003` (`kickDeferred`) | Dibuja un lote grande de rellenos aplazados mientras se sigue interpretando (si no se puede crear el hilo, lo hace en el sitio) |
| `src/render/bigpath.zig:344` | Trabajador de «paths gigantes» |
| `src/pinflate.zig:576` | Hilo de *prefetch* (64 KB de pila) que adelanta la lectura de flujos > 64 MB |
| `src/platform.zig:296` | Hilo de 16 MB de `runWithStack` (API en C) |
| `src/viewer/engine.zig:153` | Hilo de trabajo del visor (16 MB) |

Consecuencia: `ZPDF_THREADS=1` desactiva el pool, pero **no** hace el motor estrictamente
monohilo.

#### 8.5 El hilo propio de 16 MB

`zpdf_render_page` comprueba la pila restante antes de dibujar (§5, paso 2). Motivo
(`src/capi.zig:267-269`, `src/platform.zig:276-278`): los hilos secundarios de macOS tienen 512 KB
de pila y los ejecutables de MSVC 1 MB, y «abrir un PDF ya pide más»; el intérprete es recursivo
(formularios dentro de formularios, Type 3, patrones…). La alternativa de crear siempre un hilo
cuesta ~0,5 ms por página y pierde las cachés por hilo ya calientes, así que solo se hace cuando
hace falta. En Windows el hilo se crea con `STACK_SIZE_PARAM_IS_A_RESERVATION` (se reserva, no se
compromete, `src/platform.zig:290-291`).

> Nota: la cabecera dice que `zpdf_render_page` «lo hace en un hilo propio con pila de 16 MB»
> (`include/zpdf.h:8-9`); el código solo lo hace si quedan menos de 4 MB. El README sí describe el
> comportamiento real.

#### 8.6 Estado global compartido

| Estado | Fichero | Protección |
|---|---|---|
| Cola y contadores del pool | `src/parallel.zig:22-30` | `Mutex` + atómicos + `std.once` |
| Registro de proyecciones (64 huecos) y trozo pendiente de liberar | `src/platform.zig:39-41`, `:113-118` | `regions_mu` |
| Caché de fuentes del sistema (64 entradas, nunca se liberan) | `src/render/text.zig:713-715` | `sys_mutex` |
| Caché de globales JBIG2 (4 entradas) | `src/render/jbig2.zig:1959-1961` | `gcache_mutex` |
| Variables `ZPDF_PROF`, `ZPDF_DEBUG`, `ZPDF_NOPPAR` | `src/render/interp.zig:825-837` | `std.once` (`env_once`; una carrera real corregida en `01af06f`) |
| Contadores de perfiles | `interp.zig:838-839`, `raster.zig`, `pinflate.zig` | atómicos `.monotonic` |
| `memo_uid` del compilador PostScript | `src/render/psc.zig:2224` | atómico |
| Memorias de trabajo por hilo (`threadlocal`) | `raster.zig:674`, `psc.zig:1357/2195-2196/2223/3894`, `shading.zig:819-820`, `pinflate.zig:91` | una por hilo |
| Estado de `memtrack` | `src/memtrack.zig:12-23` | `lock` (solo con `-Dmemtrack`) |

#### 8.7 Dónde se reparte el trabajo

A modo de índice (el detalle, en cada capítulo):

- **Apertura**: xref y object streams en paralelo, índice de páginas (`doc.zig`, [02](02-documento.md)).
- **Descompresión**: `pinflate` (Deflate en paralelo para flujos enormes), `symflate` (dos etapas:
  símbolos en paralelo, salida en orden) ([02](02-documento.md)).
- **Contenido**: `cstream` (tubería descomprimir → trocear → ejecutar) y `ppar` (ejecución
  adelantada por trozos con verificación del estado) ([03](03-interprete.md)).
- **Rasterización**: rellenos por bandas de filas, cola de tinta por bandas, rellenos aplazados por
  bandas, recortes, paths gigantes, «nubes de agujas» ([04](04-rasterizacion.md)).
- **Imágenes**: JPEG, JPEG 2000 (DWT y bloques), reducción ([06](06-imagenes-color.md)).
- **Sombreados**: evaluación por bandas, mallas ([07](07-funciones-sombreados.md)).
- **Salida**: blanco inicial (`WhiteJob`) y composición final de la API en C.

### 9. Estrategia de memoria

#### 9.1 Asignadores (`src/heap.zig`)

```zig
pub const gpa  = if (tracking) memtrack.smp  else if (tsan) std.heap.c_allocator else std.heap.smp_allocator;
pub const page = if (tracking) memtrack.page else if (tsan) std.heap.c_allocator else std.heap.page_allocator;
```
(`src/heap.zig:12-13`)

- **`heap.gpa`** = `std.heap.smp_allocator`: el asignador multihilo de Zig, rápido, sin coste añadido.
  Es el que pasan la CLI, la API en C y `zpdf-arena` (en Release) a `Doc` y `Renderer`.
- **`heap.page`** = `std.heap.page_allocator`: directo al sistema (`mmap`/`VirtualAlloc`). Se usa
  para tablas grandes que conviene que lleguen a cero sin `memset` y cuyas páginas solo cuentan al
  escribirse: la xref con ≥ 65536 entradas (`src/doc.zig:50-63`), memorias por hilo del compilador
  PostScript y de los sombreados, arenas locales de la apertura (`src/doc.zig:2287`).
- **Con ThreadSanitizer** ambos pasan a `c_allocator` (malloc): los de la biblioteca estándar
  agrandan bloques con `mremap`, que TSan no ve, y da falsos positivos al reutilizar direcciones
  (`src/heap.zig:9-11`, commit `0b5a11f`).
- **Con `-Dmemtrack=true`** pasan por `memtrack` (§9.6).

**`freshZero(a, n)`** (`src/heap.zig:15-24`): `smp_allocator` pide al sistema cada bloque mayor que
`max(página, 64 KB)` y lo devuelve al liberarlo, así que esos bloques **llegan ya a cero**. Quien lo
sabe se ahorra el `memset` (p. ej. `Pixmap.init`, `src/render/canvas.zig:21-25`), y las páginas que
nunca se tocan ni siquiera se materializan (se nota en macOS, con páginas de 16 KB y fallos de
página caros en máquinas virtuales). Devuelve `false` con `memtrack`, en compilaciones con
comprobaciones de seguridad (`Allocator.alloc` rellena con `0xAA`) y en `single_threaded`.

#### 9.2 Tres niveles de arena

| Arena | Dueño y vida | Qué contiene |
|---|---|---|
| `Doc.arena_state` | El `Doc`, hasta `close` (`src/doc.zig:122`, `:140`, `:174`) | Objetos PDF analizados (diccionarios, arrays, cadenas), `Stream` resueltos |
| `Renderer.arena_state` | El `Renderer`, hasta `deinit` (`src/render/interp.zig:1364`, `:1552`, `:1564`) | Fuentes, programas de fuentes, funciones, espacios de color, sombreados, patrones y **contenidos decodificados** (`getContent`, `:3422-3428`) |
| `Ctx.scratch` | Cada `Ctx`; se resetea tras **cada operador** (`resetScratch`, `:4666-4670`) | Operandos compuestos (arrays/dicts en línea) y temporales de un operador |

Fuera de las arenas, con `gpa` y liberación explícita: lienzos (`Pixmap`), tablas xref, object
streams descomprimidos, mapas hash de las cachés, listas de rellenos aplazados, colas de tinta,
texturas de grupos y de mosaicos.

Implicación importante: **las cachés del `Renderer` crecen sin límite mientras viva**. En la API en
C el `Renderer` vive lo que el `zpdf_doc`, así que dibujar todas las páginas de un libro acumula,
entre otras cosas, el contenido decodificado de cada página. El visor lo resuelve reciclando el
`Renderer` cuando su arena pasa de 256 MB o tras 400 dibujos (`src/viewer/engine.zig:394-401`); la
API en C no ofrece esa operación (la única forma es cerrar y volver a abrir el documento).

#### 9.3 El fichero proyectado (`platform.MappedFile`)

`Doc.openFile` → `MappedFile.open` (`src/platform.zig:153-216`):

- **Windows**: `CreateFileMappingW` + `MapViewOfFile` de solo lectura.
- **POSIX**: `mmap(PROT_READ, MAP_PRIVATE)`; si falla, se lee entero en memoria
  (`readToEndAlloc`, `:177-180`). Se duplica el descriptor (`dup`) y se apunta la región en una
  tabla global de 64 huecos (`addRegion`), porque `releasePages` solo debe tocar memoria de
  fichero proyectado (en memoria de montón se perderían datos).
- Fichero vacío: `data = &.{}` sin proyectar.
- `openMemory` usa `MappedFile.fromMemory` (no copia ni libera).

Todos los streams del documento son *slices* del fichero proyectado: no hay copia de los datos
comprimidos (`Stream.raw` apunta dentro de `Doc.data`).

**`releasePages`** (`src/platform.zig:63-133`) saca del conjunto de trabajo del proceso páginas ya
leídas de un fichero proyectado: siguen en la caché del sistema operativo y, si se vuelven a leer,
vuelven del fichero con el mismo contenido. Así, descomprimir un stream de 1 GB no deja 1 GB de RSS.

- Linux: `madvise(MADV_DONTNEED)` (en una proyección privada sin escrituras solo suelta páginas).
- macOS: `DONTNEED` no saca las páginas del proceso; se vuelve a proyectar el mismo trozo encima con
  `MAP_FIXED` (sustitución atómica) — por eso hace falta el descriptor duplicado.
- Windows: `VirtualUnlock` sobre páginas no bloqueadas, que las retira del conjunto de trabajo.
- Agrupación: en POSIX cada llamada cuesta (en macOS rehace la proyección bajo el cerrojo), así que
  los trozos cercanos se acumulan y se sueltan de 4 MB en 4 MB (`RELEASE_MIN`, `:86-113`).

Lo usan la lectura de la xref (`src/doc.zig:386`), los object streams (`:2294`), `cstream`,
`symflate`, `pinflate` y las mallas de sombreado (`src/render/shading.zig:1346`).

#### 9.4 Memorias por hilo

Varias rutinas calientes guardan un búfer `threadlocal` que se reutiliza entre llamadas y **no se
libera nunca**: el rasterizador por bandas (hasta 4 M `f32` = 16 MB por hilo,
`src/render/raster.zig:673-675`; el comentario explica que pedir un búfer nuevo cada vez costaba
~45 MB de fallos de página en un fondo de 4000 px), el compilador PostScript, los sombreados y la
búsqueda de inicios de bloque Deflate. Con hilos del pool permanentes es exactamente lo que se
quiere; ver «Límites conocidos» para el caso de los hilos de `runWithStack`.

#### 9.5 El lienzo

`Pixmap` (`src/render/canvas.zig:7-19`) es RGBA de 8 bits premultiplicado, con un rectángulo de
dispositivo `r` (permite dibujar solo un trozo de página: `renderRect`, que usa el visor para los
mosaicos). Puede llevar una copia en `f32` para medias exactas y un modo de muestras 4×4
(*dither*), detalles en [04](04-rasterizacion.md). La API en C, en RGBA sin relleno, presta el
búfer del llamante como lienzo (§5, paso 4).

#### 9.6 `memtrack` (`-Dmemtrack=true`)

Envoltorio de `smp_allocator` y `page_allocator` (`src/memtrack.zig:152-156`) que:

- cuenta bytes vivos (atómicos) y, para bloques ≥ 32 KB (`BIG`), guarda en una tabla hash abierta
  de 65536 entradas la dirección, el tamaño y la pila de quien lo pidió (10 marcos con
  `RtlCaptureStackBackTrace` en Windows; fuera de Windows, solo la dirección de retorno;
  `:7-9`, `:71-83`);
- cada vez que el total marca un pico nuevo con +2 MB respecto a la última foto, agrupa los bloques
  grandes por pila (`takeSnap`, `:53-69`, `:85-94`);
- `report()` imprime esa foto ordenada por bytes con la línea de código de cada marco (`:158-182`).
  `zpdf-arena` lo llama con `ZPDF_MEMREP=1`.

Es lento (un cerrojo global por reserva) y solo sirve para diagnóstico.

### 10. Compilación (`build.zig`)

Requisito: **Zig 0.15.2 exactamente** (el adaptador CMake rechaza otras versiones,
`adaptador/zigzagpdf/CMakeLists.txt:46-53`).

| Paso | Qué produce |
|---|---|
| `zig build` (instalación por defecto) | `zpdf`, `zpdf-arena`, `dbg-psc`, `dbg-inflate`, `dbg-jpeg` y, en Windows, `zpdf-view` en `zig-out/bin` |
| `zig build lib` | `zig-out/lib/libzpdf.a` (`zpdf.lib` en Windows) e `zig-out/include/zpdf.h` (`build.zig:107-123`) |
| `zig build arena` | Solo `zpdf-arena` (`:61-62`) |
| `zig build test` | Pruebas de `src/zpdf.zig` y de `src/capi.zig` (que incluye `test_contenido.zig`) (`:183-200`) |
| `zig build a64host` / `a64bare` | Arnés del JIT AArch64 (`:125-185`) |

Recomendado siempre `-Doptimize=ReleaseFast` (el modo por defecto de Zig es `Debug`, mucho más
lento). `-Dtarget=...` compila para otro sistema; `-Dcpu=native` usa las extensiones de la CPU de la
máquina (el adaptador lo usa, `adaptador/zigzagpdf/CMakeLists.txt:118`).

Opciones propias:

| Opción | Por defecto | Efecto |
|---|---|---|
| `-Dmemtrack=true` | `false` | `build_options.memtrack`: los asignadores pasan por `memtrack` (`build.zig:16-20`, `src/heap.zig:8`) |
| `-Da64jit=bool` | `true` | `build_options.a64jit`: JIT AArch64 en macOS/Linux (`build.zig:21-22`, `src/render/jit_a64.zig:1499-1501`) |
| `-Dtsan=true` | `false` | ThreadSanitizer en el módulo `zpdf`, en `zpdf-arena` (con libc) y en la biblioteca (`build.zig:55-60`, `:117`) |
| `-Dstack=BYTES` | — | Reserva de pila del ejecutable `zpdf-arena` («para medir cuánta hace falta», `build.zig:51-52`) |
| `-Da64cpu=CPU` | `apple_m1` | CPU del arnés QEMU (`build.zig:140`) |
| `-Da64progs=DIR` | — | Incrusta `oraculo.ps` y `firmamento.ps` en el arnés (`build.zig:156-160`) |

Detalles de la biblioteca (`build.zig:107-123`):

- `linkage = .static`, `pic = true` (se puede meter en un ejecutable PIE o en otra biblioteca).
- `bundle_compiler_rt = true`: las rutinas de compiler-rt que use el código van dentro, porque el
  enlazador de C no las pone.
- Fuera de Windows, `link_libc = true`: «hilos y variables de entorno van por la libc del programa
  en C» (comentario en `build.zig:112`). Así los hilos se crean con `pthread` (compatibles con la TLS y con
  la libc del programa anfitrión) y `getenv` ve el entorno real del proceso.

**Exclusión de SVE/SME en AArch64** (`build.zig:4-14`): para cualquier destino AArch64 se restan del
conjunto de extensiones todas las que empiezan por `sve` o `sme`. El comentario y el commit
`708eaea` lo justifican: con ellas (CPUs Neoverse, p. ej. con `-Dcpu=native` en servidores ARM) Zig
0.15.2 genera código que da resultados incorrectos — las pruebas de `pinflate` fallaban y en la
misma máquina sin ellas pasaban. Es un rodeo de un fallo del compilador, no una limitación del
motor: el código vectorial está escrito con `@Vector` genérico y NEON basta. Coste: no se aprovecha
SVE en esas máquinas; revisarlo al cambiar de versión de Zig.

### 11. Plataformas

| Sistema | Estado (README) | Particularidades en el código |
|---|---|---|
| Windows x86-64 | Probado: ejecutables, pruebas, API en C con `zig cc` y con MSVC | JIT x86-64 AVX de funciones tipo 4; memoria ejecutable con `VirtualAlloc`/`VirtualProtect` (`src/platform.zig:135-150`); visor `zpdf-view`; rutas ANSI en la API en C |
| macOS ARM64, Linux ARM64 | Compila; JIT AArch64 NEON activado por defecto (probado en emulador) | `MAP_JIT` + `pthread_jit_write_protect_np` en Apple Silicon, `mmap` RW→RX y limpieza de la caché de instrucciones en Linux (`src/render/jit_a64.zig:1494-1580`); sin SVE/SME |
| Linux x86-64 | Compila; sin JIT (mismo resultado, más lento con funciones tipo 4) | — |
| macOS x86-64 | No figura en la tabla del README | El código tiene ramas `is_darwin` genéricas y el CMake del adaptador sabe descargar Zig para él; no está claro si se prueba |

Por qué el JIT x86-64 solo existe en Windows: genera código con la convención de llamada de
Windows x64 (`src/platform.zig:135-136`), y además exige AVX **en tiempo de compilación**:
`is_x86 = x86_64 and windows and featureSetHas(builtin.cpu.features, .avx)`
(`src/render/jit.zig:17-20`). Compilando para la CPU nativa (lo que hace `zig build` sin `-Dtarget`)
se activa si la máquina tiene AVX; con `-Dtarget=x86_64-windows` y la CPU base, no.

Fuentes no incrustadas: se buscan en el sistema (Arial, Times New Roman, Courier New y algunas
familias corrientes) en `C:\Windows\Fonts\`, en `/System/Library/Fonts/Supplemental/`,
`/Library/Fonts/` y `/System/Library/Fonts/` en macOS, y en Linux en los directorios de
`msttcorefonts` y Liberation (`src/render/text.zig:826-831`). Sin esas fuentes, el texto con fuentes
no incrustadas cambia de aspecto ([05](05-fuentes.md)).

Endianness: el código supone *little-endian* en varios sitios (p. ej. el `@bitCast` de 64 bytes a
`@Vector(16, u32)` de `flattenRow`, `src/capi.zig:231-232`, interpreta el byte alto como alfa). Todas
las plataformas soportadas lo son; no hay soporte declarado para big-endian.

### 12. Manejo de errores

El motor distingue dos tipos de fallo:

1. **Fallos estructurales** al abrir o al localizar la página: se propagan como errores de Zig
   (`Doc.Error = NotPdf, Damaged, OutOfMemory, Encrypted, Unsupported, BadData, PageNotFound`,
   `src/doc.zig:17`, más los de E/S). En la API en C se convierten en `NULL` + nombre del error, o en
   `ZPDF_ERR_PAGE`/`ZPDF_ERR_MEM`. Antes de rendirse, la apertura intenta **reconstruir la xref**
   recorriendo el fichero (`src/doc.zig:181-200`, [02](02-documento.md)).
2. **Fallos dentro del contenido**: se **tragan** para dibujar todo lo posible. El patrón central
   está en `runWindow` (`src/render/interp.zig:4241-4245`):

   ```zig
   c.op(kw) catch |e| switch (e) {
       error.OutOfMemory => return e,              // la falta de memoria sí aborta la página
       else => dbg("op {s}: {s}", .{ kw, @errorName(e) }),
   };
   ```

   Un operador mal formado, una fuente rota o una imagen corrupta afectan solo a ese operador. Lo
   mismo con las imágenes en línea (`inlineImage(...) catch {}`, `:4240`), con cada anotación
   (`:3797`), con los trozos de `/Contents` que no se pueden descomprimir (`catch continue`,
   `:3722`), con las fuentes que no cargan (se recurre a las del sistema) y con un sinfín de
   recursos opcionales (`catch null`, `catch return`, ~150 casos de `catch return` en `src/`).
   En el visor, si `renderRect` falla, `renderRegion` reintenta de forma tolerante y, en último
   caso, entrega un mosaico en blanco (`src/viewer/engine.zig:367-381`, `:461-492`).

**`ZPDF_DEBUG=1`** hace visibles esos errores tragados: `interp.dbg` (`src/render/interp.zig:856-859`)
imprime en stderr con el prefijo `zpdf: ` los errores de operadores, anotaciones, sombreados y
formas de knockout, y además mensajes de diagnóstico y tiempos (rellenos lentos > 200 ms, mosaicos,
mallas, compilación PostScript; ~20 puntos de llamada). `psc.zig` imprime también estadísticas del
compilador con `ZPDF_DEBUG` (`src/render/psc.zig:3777`, `:4722`).

Cancelación: `Renderer.cancel` (puntero a `atomic.Value(bool)`) hace que el intérprete devuelva
`error.Cancelled` comprobándolo cada 1024 operadores (`src/render/interp.zig:1483`, `:4127-4132`).
La usa el visor; la API en C no la expone.

### 13. El visor de Windows (`src/viewer_win32.zig`, `src/viewer/*`)

Arquitectura en dos hilos (`src/viewer_win32.zig:1-12`, `src/viewer/engine.zig:1-4`):

```
 Hilo de interfaz (WndProc)                     Hilo de trabajo (Engine.run, 16 MB)
 ─────────────────────────                     ───────────────────────────────────
 disposición, desplazamiento, zoom              único dueño de Doc y Renderer
 caché LRU de mosaicos (512 MB por defecto)     abrir · dibujar mosaicos · buscar ·
 búfer trasero DIB + GDI                        índice · enlaces (features.zig → textx)
        │  setWants(lista de Job) / requestOpen / startSearch   ▲
        └────────── mutex + Condition (mu, cv) ─────────────────┘
        ▲  PostMessage(WM_OPENED / WM_TILE / WM_HITS / WM_OUTLINE / WM_LINKS, puntero)
        └───────────────────────────────────────────────────────
```

- La interfaz nunca toca el `Doc`: publica la lista de mosaicos que quiere (`setWants`), y el hilo
  de trabajo responde con `PostMessageW` pasando la propiedad del resultado en `lParam`
  (`src/viewer/engine.zig:126-245`).
- Mosaicos de 1024 px; una página de más de 12 Mpx va por mosaicos con `renderRect`
  (`src/viewer_win32.zig:22-23`). Mientras cambia el zoom se muestra lo que haya en caché escalado
  y luego se redibuja nítido.
- Lo que deja de interesar se cancela con `cancel_flag` (§12). El `Renderer` se recicla a los 256 MB
  de arena o a los 400 dibujos (§9.2). Resultados en BGRA para GDI (`toBgra`, `src/viewer/engine.zig:497-507`).
- Configuración persistente (zoom y última página por fichero) en
  `%LOCALAPPDATA%\zpdf\viewer.cfg` (`src/viewer_win32.zig:231-246`).
- Usa `std.heap.smp_allocator` directamente, no `heap.gpa` (`src/viewer_win32.zig:20`), así que no
  pasa por `memtrack`.
- Se enlaza con `user32`, `gdi32` y `comdlg32` y subsistema Windows (`build.zig:89-103`).

### 14. El adaptador `adaptador/zigzagpdf`

Adaptador en C para pdf-arena, pensado para vivir en `medir/adaptadores/zigzagpdf` del repositorio
de la arena (no en este). Contiene:

- `zigzagpdf.c`: mismo protocolo que `zpdf-arena` pero sobre la API en C: `zpdf_open_file` una
  vez, por página `zpdf_get_page_info` + `encajar` (de `comun.h`) + `malloc` RGBA +
  `zpdf_render_page(..., ZPDF_RGBA, rgba, 0)` (dibujo directo, sin copia) y PPM fuera del tiempo
  medido. El tiempo de página incluye geometría y dibujo (`zigzagpdf.c:69-120`).
- `CMakeLists.txt`: **no hay copia del motor** en la arena. `FetchContent` descarga el repositorio
  `ZPDF_GIT` en la etiqueta `ZPDF_REF` (`v0.1.6` por defecto) o usa una copia local
  (`-DZPDF_FUENTE`); busca Zig 0.15.2 (`-DZIG`, `PATH`, `lectores/zig`) y, si no lo hay, descarga el
  binario oficial comprobando su SHA-256 fijado (macOS/Linux, ARM64/x86-64). Compila con
  `zig build lib -Doptimize=ReleaseFast -Dcpu=native` con las cachés de Zig dentro de la carpeta de
  compilación, más `ZPDF_ZIG_EXTRA` (p. ej. `-Da64jit=false`, que usa `ci/m1.sh`) y
  `-Dtarget=native-windows-msvc` con MSVC (`CMakeLists.txt:118-125`). Enlaza `Threads::Threads m`
  o `ntdll`.
- Implicación de mantenimiento: al publicar una versión hay que subir a la vez `version` en
  `src/zpdf.zig:14`, la etiqueta git y `ZPDF_REF` en `adaptador/zigzagpdf/CMakeLists.txt:15`.

### 15. Licencia: AGPL-3.0-or-later

`LICENSE` es la GNU Affero GPL v3; el README declara «v3.0 o posterior». Implicaciones prácticas
(resumen orientativo, no asesoría legal):

- Usar el motor sin modificarlo y sin distribuirlo no impone obligaciones.
- **Distribuir** un programa que incluya `zpdf` (y la biblioteca es estática, así que el programa en
  C enlazado forma una obra combinada) obliga a ofrecer el código fuente correspondiente de la obra
  bajo AGPL.
- La cláusula de red (sección 13 de la AGPL): si se **modifica** y se ofrece a usuarios a través de
  una red (p. ej. un servicio web que dibuja PDFs), hay que ofrecerles el código de la versión
  modificada, aunque el binario no se distribuya. Es la diferencia clave con la GPL.
- No hay excepción de enlace (tipo LGPL o *classpath*): integrarlo en un producto cerrado exige
  otra licencia del titular.
- El adaptador de la arena descarga el código de un repositorio público en una etiqueta fija, lo
  que facilita cumplir con «ofrecer el código correspondiente».

---

## Decisiones de diseño y tradeoffs

### D1. Sin dependencias, todo escrito desde la especificación

- **Qué**: Deflate, JPEG, JPEG 2000, JBIG2, CCITT, TrueType/CFF/Type 1, cifrado (RC4/AES con
  `std.crypto`), todo propio (README; `src/inflate.zig:1`).
- **Alternativas**: zlib/libdeflate, FreeType, libjpeg-turbo, OpenJPEG, o directamente
  MuPDF/PDFium.
- **Por qué**: compilación cruzada trivial con `zig build` a cualquier destino, un solo lenguaje, y
  control total para optimizaciones que una biblioteca externa no permite (Deflate en paralelo,
  JIT de funciones, contenidos por tubería, liberar páginas del fichero proyectado mientras se
  descomprime).
- **Coste**: enorme superficie propia que mantener y endurecer contra ficheros malintencionados
  (ver commit `7cd9e57`), riesgo de fallos de compatibilidad que las bibliotecas maduras ya
  resolvieron, y licencia AGPL que limita su adopción.

### D2. Zig 0.15.2 fijado exactamente

- **Qué**: la versión se exige en README, CI y CMake (que rechaza otras versiones).
- **Alternativas**: admitir un rango de versiones.
- **Por qué**: Zig aún cambia la biblioteca estándar entre versiones (la API de `std.Io.Writer`,
  `std.heap.smp_allocator`, `std.Thread`…), y el código usa detalles finos (`smp_allocator.vtable`
  en `freshZero`, `DebugAllocator`).
- **Coste**: actualizar Zig es un trabajo explícito; además hay rodeos de fallos del compilador
  (SVE/SME) que habrá que revisar en cada salto.

### D3. API en C mínima: abrir, contar, geometría, dibujar, cerrar

- **Qué**: 8 funciones (§4). Ni texto, ni búsqueda, ni índice, ni cancelación, ni dibujo de un
  rectángulo, aunque el motor lo sabe hacer (`textx`, `renderRect`, `Renderer.cancel`).
- **Alternativas**: exportar toda la superficie de `textx` y del visor.
- **Por qué**: estabilidad (lo que se exporta hay que mantenerlo) y el caso de uso principal es el
  banco de pruebas (`adaptador/zigzagpdf`).
- **Coste**: quien quiera texto o mosaicos desde C tiene que escribir su propia capa en Zig.

### D4. Un `Renderer` persistente por documento

- **Qué**: `CDoc.renderer` se crea en la primera página y vive hasta `zpdf_close`; `zpdf-arena` y la
  CLI hacen lo mismo dentro de una ejecución.
- **Alternativas**: un `Renderer` por página (memoria acotada) o cachés con límite.
- **Por qué**: fuentes, funciones compiladas (incluido el JIT), patrones y grupos se comparten
  entre páginas; reconstruirlos por página costaría mucho en documentos con recursos comunes.
- **Coste**: memoria que solo crece (§9.2). El visor la acota reciclando; la API en C no, y no hay
  forma de resetear salvo cerrar y reabrir.

### D5. «Una llamada a la vez por documento», sin cerrojo interno

- **Qué**: `Doc` y `Renderer` no son seguros entre hilos; el contrato lo traslada al llamante.
- **Alternativas**: un `Mutex` por documento (el campo `Doc.mutex` existe pero no se usa), o un
  `Doc` inmutable tras la apertura con cachés concurrentes.
- **Por qué**: las cachés perezosas (objetos, object streams, contenidos) se escriben al leer;
  protegerlas con cerrojos finos penalizaría el camino caliente, y el paralelismo ya se obtiene
  *dentro* de cada página.
- **Coste**: para dibujar varias páginas del mismo PDF a la vez hay que abrirlo varias veces (cada
  apertura repite el análisis, aunque el fichero proyectado comparte la caché del sistema) o
  serializar las llamadas.

### D6. Paralelismo dentro de la página, no entre páginas

- **Qué**: el pool reparte el trabajo de **una** página entre todos los núcleos (bandas, trozos,
  tubería de contenido), con resultados idénticos a la ejecución en serie.
- **Alternativas**: una página por núcleo (lo habitual en motores que pueden dibujar páginas
  independientes en paralelo).
- **Por qué**: la latencia de una página es lo que mide el banco y lo que nota un visor; y una
  página enorme (mapas, planos, gigapíxeles) no se beneficia de paralelismo entre páginas.
- **Coste**: mucha complejidad (ejecución adelantada con verificación, colas de tinta, rellenos
  aplazados por bandas con el mismo orden, cortes de tandas donde en serie) y pruebas específicas
  de equivalencia (`src/test_contenido.zig`) y de carreras (TSan en CI).

### D7. Pool propio en lugar de `std.Thread.Pool`

- **Qué**: `parallel.zig` (288 líneas): cola intrusiva con tareas en la pila del llamante, reparto
  por contador atómico, giro corto + futex, regla de no ejecutar tareas ajenas al esperar.
- **Alternativas**: `std.Thread.Pool` + `WaitGroup` de Zig, o un *work-stealing* con colas por hilo.
- **Por qué**: cero reservas por tarea, `forEach` anidable sin interbloqueos, `Async` que se ejecuta
  en el sitio si nadie lo cogió, y arranque escalonado que no penaliza la primera página.
- **Coste**: una cola global con un único `Mutex` es un punto de contención con muchísimas tareas
  diminutas (se mitiga encolando cadenas con `pushChain` y con el reparto por índices dentro de cada
  tarea); los hilos no se pueden apagar (no hay `deinit` del pool) ni cambiar de número tras el
  primer uso.

### D8. Hilo de 16 MB solo cuando hace falta

- **Qué**: se mide la pila restante y solo si quedan < 4 MB se crea un hilo con pila propia.
- **Alternativas**: dibujar siempre en un hilo propio (más simple, era lo que dice la cabecera), o
  exigir al llamante una pila grande.
- **Por qué**: crear un hilo cuesta ~0,5 ms por página y pierde las memorias por hilo calientes;
  pero sin él, los hilos secundarios de macOS (512 KB) o de MSVC (1 MB) desbordan la pila.
- **Coste**: comportamiento distinto según la plataforma y el hilo; si no se puede medir la pila
  (`stackLeft` devuelve `null`), siempre se crea el hilo. Ver «Límites» sobre las memorias por hilo.

### D9. Fichero proyectado en memoria + `releasePages`

- **Qué**: el PDF se proyecta y nunca se copia; los trozos ya descomprimidos se sacan del conjunto
  de trabajo.
- **Alternativas**: leer el fichero entero (`read`), o E/S por bloques con búfer propio.
- **Por qué**: apertura casi instantánea en ficheros de gigabytes (solo se tocan las páginas que se
  leen), `Stream.raw` son *slices* sin copia, y la memoria residente no crece con el tamaño del
  fichero.
- **Coste**: el fichero no debe cambiar mientras está abierto (una proyección privada de un fichero
  truncado por otro proceso puede producir `SIGBUS`; el código no lo trata). Lógica distinta por
  sistema (Linux/macOS/Windows), y la tabla de regiones tiene 64 huecos: a partir del documento 65
  abierto a la vez, `releasePages` deja de soltar páginas de los nuevos (funciona, pero con más RSS).

### D10. Asignadores de la biblioteca estándar + arenas, sin asignador propio

- **Qué**: `smp_allocator`, `page_allocator`, tres niveles de arena y `freshZero`.
- **Alternativas**: un asignador propio por documento con límite de memoria, o malloc.
- **Por qué**: rendimiento (smp es rápido y multihilo), liberaciones en bloque (arenas) y
  aprovechar que los bloques grandes llegan a cero del sistema.
- **Coste**: no hay límite global de memoria configurable: los topes son por estructura (ver
  «Límites»). `freshZero` depende de un detalle de implementación de `smp_allocator` en Zig 0.15.2
  (umbral `max(página, 64 KB)`) que puede cambiar.

### D11. Tragarse los errores del contenido

- **Qué**: un error en un operador se registra (solo con `ZPDF_DEBUG`) y se sigue; solo
  `OutOfMemory` aborta.
- **Alternativas**: abortar la página con error (más fácil de depurar), o informar de avisos al
  llamante.
- **Por qué**: los PDFs reales están llenos de pequeñas infracciones; los visores de referencia
  dibujan lo que pueden, y es lo que se espera.
- **Coste**: un fallo del propio motor puede pasar desapercibido como «el PDF estaba mal»; el
  llamante de la API en C no tiene forma de saber que la página salió incompleta.

### D12. Composición sobre blanco en la frontera de la API

- **Qué**: el motor trabaja en RGBA premultiplicado; la API en C entrega siempre opaco sobre blanco
  (A = 255) en RGB o RGBA.
- **Alternativas**: devolver la transparencia (útil para componer sobre otros fondos).
- **Por qué**: es lo que necesitan el banco y un visor; aplanar en el sitio es casi gratis porque
  casi todos los píxeles ya son opacos (comprobación de 16 en 16).
- **Coste**: no se puede obtener la página con fondo transparente desde C.

### D13. Variables de entorno como interruptores de depuración

- **Qué**: ~25 variables `ZPDF_*` activan perfiles, desactivan optimizaciones (JIT, reparto,
  aplazamiento, cachés) o fijan parámetros.
- **Alternativas**: opciones en la API, o en `build_options`.
- **Por qué**: permiten comparar caminos rápidos y lentos (p. ej. `ZPDF_NOJIT` en CI,
  `ci/verificar.sh:37`) sin recompilar ni cambiar la API.
- **Coste**: están dispersas por el código, algunas se leen en caminos frecuentes
  (`hasEnvVarConstant` en cada compilación de función PostScript) y su lectura no es uniforme:
  unas una vez por proceso (`env_once`), otras en cada `Renderer.init`, otras en cada uso.
  Cambiar el entorno a mitad de ejecución da resultados mezclados.

### D14. JIT nativo solo donde se ha podido verificar

- **Qué**: JIT x86-64 solo en Windows con AVX; AArch64 en macOS/Linux con interruptor de
  compilación (`-Da64jit`) y de ejecución (`ZPDF_NOJIT`).
- **Alternativas**: JIT en todas las plataformas x86-64 (habría que generar también la convención
  System V), o ninguno.
- **Por qué**: el contrato es «mismo resultado bit a bit que el intérprete» y cada destino requiere
  su verificación; Linux x86-64 sigue siendo correcto con el núcleo vectorial interpretado.
- **Coste**: Linux x86-64, la plataforma típica de servidor, es más lenta con funciones tipo 4. El
  README del adaptador habla de «x86-64 con AVX2», pero el código solo comprueba AVX y solo en
  Windows.

### D15. Visor con un único hilo dueño del documento

- **Qué**: el hilo de trabajo serializa todo lo que toca el `Doc`; la interfaz solo envía
  peticiones y recibe mensajes.
- **Alternativas**: cerrojo alrededor del `Doc` desde la interfaz, o varios `Doc` abiertos.
- **Por qué**: coherente con D5; la interfaz no se bloquea nunca, y la cancelación por bandera
  atómica permite descartar trabajo obsoleto al desplazarse.
- **Coste**: búsqueda y dibujo compiten por el mismo hilo (el bucle prioriza abrir > dibujar >
  índice > buscar, `src/viewer/engine.zig:226-260`).

### D16. Biblioteca estática con libc fuera de Windows

- **Qué**: `libzpdf.a` con `link_libc` en Unix, `bundle_compiler_rt`, PIC.
- **Alternativas**: biblioteca dinámica, o sin libc (Zig puede hacer llamadas al sistema directas).
- **Por qué**: dentro de un programa en C, los hilos y la TLS deben ser los de su libc, y `getenv`
  debe ver su entorno; la estática evita problemas de distribución.
- **Coste**: el binario del cliente incluye todo el motor; con AGPL, la obra combinada hereda la
  licencia (§15).

---

## Límites conocidos y casos no soportados / robustez

### Topes explícitos

| Tope | Valor | Dónde |
|---|---|---|
| Lado del lienzo en la API en C | 65536 px | `src/capi.zig:29` (el comentario dice «como el adaptador de la arena», pero ese es 16384) |
| Lado en `zpdf-arena` y en el adaptador C | 16384 px | `src/arena.zig:10`, `zigzagpdf.c:16` |
| Formularios dibujados por página | 2^20 | `MAX_FORMS`, `src/render/interp.zig:853` (evita la explosión 2^48 de formularios que se llaman dos veces cada uno) |
| Anidamiento de formularios/mosaicos activos | 128 | `active: [128]u32`, `src/render/interp.zig:1452` |
| Profundidad al buscar modos de fusión | 16 | `src/render/interp.zig:3750` |
| Contenido de página por stream (`getContent`) | 256 MB | `src/render/interp.zig:3426` |
| Contenido de página en array de streams | 2^34 bytes por trozo | `src/render/interp.zig:3698`, `:3722` |
| Programa de fuente incrustada | 64 MB | `src/render/text.zig:183-199` |
| Proyecciones con `releasePages` a la vez | 64 | `src/platform.zig:41` |
| Fuentes del sistema en caché | 64 | `src/render/text.zig:714` |
| Ayudantes por `forEach` | 255 | `src/parallel.zig:197` |
| Tabla de `memtrack` | 65536 bloques ≥ 32 KB | `src/memtrack.zig:9` |
| Xref de 32 bits por entrada | ficheros < 2 GB (si no, 64 bits) | `src/doc.zig:19-48` |

Otros topes contra ficheros malintencionados (PostScript anidado, LZW/RunLength, funciones, CMaps,
cajas de reducción de imágenes) se listan en el commit `7cd9e57` y se documentan en
[02](02-documento.md), [05](05-fuentes.md), [06](06-imagenes-color.md) y
[07](07-funciones-sombreados.md).

### Limitaciones y riesgos observados en el código

- **Concurrencia sobre el mismo documento**: no soportada (D5); no hay detección, simplemente
  carreras de datos.
- **Memoria de la API en C**: el `Renderer` acumula cachés hasta `zpdf_close` (D4).
- **Memorias por hilo con `runWithStack`**: los búferes `threadlocal` (§9.4) se reservan con
  `heap.gpa`/`heap.page` y no hay código que los libere al terminar un hilo. Con los hilos del pool,
  que son permanentes, es intencionado. Pero cuando `zpdf_render_page` crea un hilo de 16 MB por
  llamada (pila < 4 MB), el hilo 0 de cada `forEach` es ese hilo efímero, y lo que haya reservado en
  sus `threadlocal` (p. ej. hasta 16 MB del rasterizador) parece quedar sin liberar al salir. No está
  claro en el código si esto se ha medido; quien llame desde hilos con poca pila debería vigilar el
  RSS o llamar desde un hilo con ≥ 4 MB libres.
- **Pila de los trabajadores en Windows dentro de programas MSVC**: en Windows el pool pide 256 KB
  de compromiso y la reserva es «la del ejecutable» (`src/platform.zig:235-238`); en un ejecutable de
  MSVC la reserva por defecto es 1 MB, no los 16 MB de los ejecutables de Zig. No está claro en el
  código si 1 MB basta para las tareas del pool en todos los casos (la recursión profunda ocurre en el
  hilo que interpreta, no en las tareas).
- **Cifrado**: solo contraseña de usuario vacía o la de `ZPDF_PASSWORD` (`src/crypt.zig:1-2`); la
  API en C no tiene parámetro de contraseña.
- **`zpdf_open_memory`** no copia: liberar los datos antes de `zpdf_close` es un uso tras liberar.
- **Fichero modificado mientras está abierto**: no tratado (D9).
- **`-Dtsan=true` y pruebas**: la descripción de la opción dice «zpdf-arena, la biblioteca y las
  pruebas», pero los módulos de prueba (`test_mod`, `capi_test_mod`, `build.zig:183-200`) no reciben
  `sanitize_thread`; en CI TSan se aplica a `zpdf-arena` y a `capi_test` enlazado con la biblioteca.
- **Herramientas `dbg_*` sin paso de compilación**: `dbg_bilevel.zig`, `dbg_cff.zig`, `dbg_type1.zig`
  y `dbg_jpx.zig` existen en `src/` pero `build.zig` solo compila `dbg-psc`, `dbg-inflate` y
  `dbg-jpeg`.
- **Sin anotaciones sin apariencia**: las anotaciones sin `/AP /N` no se dibujan
  (`src/render/interp.zig:3790-3792`); no se generan apariencias de formularios.

### Robustez frente a PDFs dañados (vista de conjunto)

- Apertura: si la cadena de xref no carga o el catálogo no es válido, se reconstruye la xref
  buscando `n g obj` en todo el fichero (`src/doc.zig:191-197`); la cabecera `%PDF-` puede estar en
  el primer KB o, con tolerancia, en el primer MB (`:183-190`).
- Geometría: tamaños no finitos o no positivos → 612×792 pt en la API y en la arena
  (`src/capi.zig:140-141`, `src/arena.zig:97-98`).
- Contenido: errores por operador tragados (§12), ciclos de formularios cortados (commit `f12b135`:
  «Un mosaico o formulario no se dibuja dentro de sí mismo»), topes de dibujo.
- Inflate: un flujo cortado o sin bloque final conserva lo ya descomprimido (commit `89317ad`).

---

## Rendimiento

Lo que la arquitectura hace por el rendimiento (los números concretos de cada subsistema están en
su capítulo):

- **Latencia de la primera página**: pool creado perezosamente y con arranque escalonado (§8.1);
  blanco del lienzo en segundo plano mientras se descomprime el contenido (`WhiteJob`); apertura
  sobre el fichero proyectado sin leerlo entero.
- **Todo el hardware en una página**: bandas, tuberías y ejecución adelantada (§8.7). `ZPDF_THREADS`
  fija el número de hilos; con TSan en CI se usa 4 (`.github/workflows/carreras.yml:19`).
- **Sin copias innecesarias**: dibujo directo en el búfer del llamante (RGBA sin relleno), `Stream`
  como *slices* del fichero, composición final por bandas en paralelo con atajo vectorial para
  píxeles opacos.
- **Memoria residente baja en ficheros gigantes**: `releasePages` y tablas grandes con
  `page_allocator` que no se tocan si no se usan (§9).
- **Cachés por documento** (D4) y por hilo (§9.4) para no repetir trabajo ni fallos de página.
- **Mediciones disponibles**: `ZPDF_PROF=1` (por categoría en `zpdf-arena`: `media`, `ss`,
  `estampar`, `texto`, `relleno`, `mascara`, `trazo`, `decodificar`, `cvx/grupo-init`,
  `aplazar/componer`, `textura-grupo`, `patron`; `src/render/interp.zig:855`), más tiempos de apertura
  (`src/doc.zig:203`, `:448`, `:1009`, `:1114`), de `cstream` y de `pinflate`. `ZPDF_TPROF` mide
  `zpdf text`. `zpdf info` mide la apertura y `zpdf render` el dibujo.

Cuidado al medir: `ZPDF_PROF` y `ZPDF_DEBUG` activan lecturas del reloj en caminos calientes
(`tnow`, `src/render/interp.zig:846-851`) y contadores atómicos compartidos en el rasterizador
(`src/render/raster.zig:771`), así que el tiempo total con perfiles es mayor que sin ellos.

---

## Opciones y variables de entorno

### Variables de entorno (todas las que lee `src/`)

| Variable | Efecto | Dónde se lee | Cuándo |
|---|---|---|---|
| `ZPDF_THREADS=N` | Número de hilos del pool (N > 0) | `src/platform.zig:219` | Una vez, al crear el pool |
| `ZPDF_DEBUG` | Imprime errores tragados y diagnósticos (`zpdf: ...`) | `src/render/interp.zig:835`; `src/render/psc.zig:3777`, `:4722` | Una vez (`env_once`); en `psc`, en cada compilación |
| `ZPDF_PROF` | Tiempos por categoría y contadores | `interp.zig:833`, `pinflate.zig:25`, `doc.zig:203/448/1009/1114`, `cstream.zig:420`, `arena.zig:120` | Mixto |
| `ZPDF_NOJIT` | Desactiva el JIT nativo (queda el núcleo vectorial) | `src/render/psc.zig:709`, `:726`, `:888`, `:4664`, `:4702` | En cada compilación de función |
| `ZPDF_NOREGJIT` | Desactiva el bucle JIT con registros | `src/render/psc.zig:736` | Ídem |
| `ZPDF_NOMASK` | Sin máscaras de «sin cambios» en los bucles del compilador PS | `src/render/psc.zig:1904`, `:3757` | Ídem |
| `ZPDF_NOBATCH` | Sin paso por lotes en el compilador PS | `src/render/psc.zig:3769` | Ídem |
| `ZPDF_NOMOD` | Sin reconocimiento de cadenas modulares | `src/render/psc.zig:3696` | Ídem |
| `ZPDF_NOPPAR` | Sin ejecución adelantada de contenidos por trozos | `src/render/interp.zig:836` (usado en `ppar.zig:44`) | Una vez |
| `ZPDF_NOCACHE` | Sin caché de grupos/formularios repetidos | `src/render/interp.zig:1496` | En cada `Renderer.init` |
| `ZPDF_NODEFER` | Sin rellenos aplazados por bandas | `interp.zig:1496` | Ídem |
| `ZPDF_NOREC` | Sin grabación/repetición de copias de mosaico | `interp.zig:1496` | Ídem |
| `ZPDF_NOSS` | Sin mosaicos por muestras (`fillTilingSS`) | `interp.zig:1496` | Ídem |
| `ZPDF_TEX` | Variante de texturas pequeñas en mosaicos por muestras (`tex_small`) | `interp.zig:1496`, `:5630` | Ídem |
| `ZPDF_AVGK=f` | Factor del umbral para usar el color medio de una celda de mosaico | `interp.zig:1496`, `:5615` | Ídem |
| `ZPDF_LEXONLY` | Solo lee los tokens del contenido, sin ejecutar operadores (medir el lector) | `interp.zig:1496`, `:4226-4230` | Ídem |
| `ZPDF_PASSWORD` | Contraseña de usuario para PDFs cifrados | `src/crypt.zig:177` | Al abrir |
| `ZPDF_TPROF` | Tiempo y páginas/s de `zpdf text` | `src/main.zig:130` | CLI |
| `ZPDF_MEMREP` | Informe de `memtrack` al final de `zpdf-arena` (requiere `-Dmemtrack=true`) | `src/arena.zig:138` | Al salir |
| `ZPDF_JB2PROF` | Perfiles JBIG2 en la herramienta `dbg_bilevel` | `src/dbg_bilevel.zig:66` | Herramienta |
| `ZPDF_VIEW_LOG=fichero` | Registro de tiempos del visor | `src/viewer_win32.zig:2053` | Visor |
| `ZPDF_VIEW_SHOT=x.png` | Captura del búfer al terminar de dibujar | `src/viewer_win32.zig:2058` | Visor |
| `ZPDF_VIEW_AUTO=carpeta` | Recorrido de prueba automático con capturas, y sale | `src/viewer_win32.zig:2059` | Visor |
| `ZPDF_VIEW_CACHE_MB` | Presupuesto de la caché de mosaicos (mínimo 32; 512 por defecto) | `src/viewer_win32.zig:2060-2063` | Visor |
| `LOCALAPPDATA` | Carpeta de la configuración del visor | `src/viewer_win32.zig:237` | Visor |

El arnés `tools/a64test/bare.zig:273` simula `ZPDF_NOJIT=1` en su entorno propio. `ci/verificar.sh:37`
ejecuta la verificación con y sin `ZPDF_NOJIT ZPDF_NOREGJIT`.

### Opciones de compilación

Ver §10: `-Doptimize`, `-Dtarget`, `-Dcpu`, `-Dmemtrack`, `-Da64jit`, `-Dtsan`, `-Dstack`,
`-Da64cpu`, `-Da64progs`.

---

## Cómo depurar / puntos de extensión

### Depurar una página

1. `zpdf info F.pdf P` — ¿abre?, ¿se reconstruyó la xref?, ¿cifrado?, geometría de la página.
2. `zpdf render F.pdf P out.ppm 1000` — dibujo con la API Zig, sin la capa C.
3. `ZPDF_DEBUG=1 zpdf render ...` — errores tragados por operador, rellenos lentos, mosaicos,
   compilación de funciones.
4. Aislar optimizaciones: `ZPDF_THREADS=1` (sin pool), `ZPDF_NOPPAR=1`, `ZPDF_NODEFER=1`,
   `ZPDF_NOCACHE=1`, `ZPDF_NOJIT=1`, `ZPDF_NOSS=1`. Si el resultado cambia con alguna, el fallo está
   en ese camino (el resultado debería ser idéntico con y sin reparto entre hilos).
5. Tiempos: `ZPDF_PROF=1 zpdf-arena F.pdf 1000 /tmp/p 1 2 3`.
6. Memoria: `zig build -Doptimize=ReleaseFast -Dmemtrack=true` y `ZPDF_MEMREP=1 zpdf-arena ...`
   (en Windows con pila de 10 marcos; fuera, solo quien llamó).
7. Carreras: `zig build arena lib -Doptimize=ReleaseFast -Dtsan=true` y `capi_test` con
   `-fsanitize=thread` como en `.github/workflows/carreras.yml`.
8. Pila: `zig build arena -Dstack=BYTES` para averiguar cuánta pila necesita un PDF.
9. Herramientas específicas: `dbg-psc` (compilador PostScript), `dbg-inflate`, `dbg-jpeg`.

### Puntos de extensión

- **Nueva función en la API en C**: añadir `export fn zpdf_*` en `src/capi.zig` siguiendo el
  patrón (argumentos nulos → `ZPDF_ERR_ARG`, `OutOfMemory` → `ZPDF_ERR_MEM`), declararla en
  `include/zpdf.h` y probarla en el bloque `test` de `capi.zig` y en `tests/capi_test.c`. Si toca
  el `Doc` o el `Renderer`, documentar que hereda el contrato «una llamada a la vez». Candidatas
  naturales: texto (`textx.Session`), dibujo de un rectángulo (`renderRect`), cancelación
  (`Renderer.cancel`), reseteo del renderer, contraseña.
- **Nuevo trabajo paralelo**: usar `parallel.forEach`/`forEachWorker` con un contexto en la pila;
  no tocar el `Doc` desde las tareas; si el resultado depende del orden, garantizar el mismo que en
  serie y añadir un caso a `src/test_contenido.zig`.
- **Nueva plataforma**: `src/platform.zig` concentra lo dependiente del sistema (proyección,
  `releasePages`, pila restante, hilos con pila, memoria ejecutable); `text.zig` tiene las rutas de
  fuentes del sistema; `jit.zig`/`jit_a64.zig` deciden si hay JIT.
- **Nueva variable de depuración**: si se lee en un camino caliente o desde varios hilos, añadirla a
  `readEnv` (`src/render/interp.zig:832-837`) para leerla una sola vez con `env_once`.
- **Nuevo asignador o medición**: `src/heap.zig` es el único sitio que decide los asignadores.

---

## Discrepancias detectadas entre documentación y código

| Documentación | Código |
|---|---|
| `include/zpdf.h:8-9`: dibuja «en un hilo propio con pila de 16 MB» siempre | Solo si quedan < 4 MB de pila (`src/capi.zig:270-273`); el README lo dice bien |
| `src/capi.zig:28`: lado máximo «como el adaptador de la arena» | 65536 frente a 16384 de `arena.zig:10` y `zigzagpdf.c:16` |
| `adaptador/zigzagpdf/README.md`: JIT «x86-64 con AVX2» | `jit.zig:17-18` exige AVX y Windows |
| `build.zig:56`: TSan «en … las pruebas» | Los módulos de prueba no reciben `sanitize_thread` |
| `src/doc.zig:137`: campo `mutex` | No se usa en ningún sitio |

---

## Glosario

- **Arena**: asignador que libera todo de una vez (`std.heap.ArenaAllocator`). También, «la
  arena»: el banco de pruebas pdf-arena.
- **`CDoc`**: estructura tras el tipo opaco `zpdf_doc` (documento + renderer).
- **Cola de tinta (*splats*)**: glifos y polígonos diminutos de color liso que se acumulan y se
  componen por bandas en paralelo ([03](03-interprete.md)).
- **`Ctx`**: contexto del intérprete para un contenido (estado gráfico, pila, operandos).
- **`forEach`**: reparto de índices entre el hilo que llama y el pool.
- **`freshZero`**: comprobación de que un bloque recién pedido ya viene a cero del sistema.
- **Grupo aislado**: grupo de transparencia que se compone sobre fondo transparente; la página lo es
  cuando hay modos de fusión no neutros con el blanco.
- **JIT**: traducción a código máquina de las funciones PostScript tipo 4
  ([07](07-funciones-sombreados.md)).
- **`MappedFile`**: fichero proyectado en memoria de solo lectura.
- **Premultiplicado**: RGBA donde cada canal ya está multiplicado por alfa.
- **`releasePages`**: retirar del conjunto de trabajo páginas ya leídas de un fichero proyectado.
- **`Renderer`**: estado y cachés de dibujo de un documento (`src/render/interp.zig:1362`).
- **Pool**: conjunto persistente de hilos trabajadores de `parallel.zig`.
