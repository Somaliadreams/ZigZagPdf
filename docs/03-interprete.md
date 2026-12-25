# 03 · Intérprete de contenidos y composición

## Propósito y alcance

Este capítulo explica cómo zpdf convierte el **flujo de contenidos** de una página (los
operadores `q`, `cm`, `re`, `f`, `Tj`, `Do`…) en píxeles: desde que se pide `renderPage` hasta
que sale un `Pixmap` RGBA. Cubre:

- el ciclo de vida de una página (preparación, léxico, interpretación, composición, salida);
- el estado gráfico y la pila `q`/`Q`;
- cómo se tokeniza el contenido (ventanas, rangos, rachas de trazado, plantillas) y por qué;
- cómo se reparte el trabajo de **una sola página** entre núcleos (`cstream.zig`, `ppar.zig`, y
  las bandas y colas del intérprete);
- los XObjects de formulario, la protección contra recursión y la caché de texturas de grupos;
- el modelo de transparencia: grupos aislados y no aislados, knockout, modos de fusión, máscaras
  suaves, la página como grupo aislado, y la precisión numérica (8/16 bits, coma flotante);
- recortes (máscara, semiplanos, recorte incremental) y la espera al fondo blanco;
- suavizado y la reducción 4×4 de los lienzos de muestras;
- qué errores se ignoran dentro de una página, límites y rendimiento.

Lo que **no** cubre (solo se describe la interfaz):

| Tema | Capítulo |
|---|---|
| API pública, pool de hilos (`parallel.zig`), hilos por documento | [01-arquitectura.md](01-arquitectura.md) |
| Lectura del PDF, `Doc`, `decodeStreamRaw`, filtros, `inflate`/`symflate` | [02-documento.md](02-documento.md) |
| Aplanado y rasterización (`raster.zig`), `geom.zig`, paths gigantes (`bigpath.zig`), nubes de agujas (`nube.zig`), el recorte incremental por dentro (`recorte.zig`), solapes (`solape.zig`) | [04-rasterizacion.md](04-rasterizacion.md) |
| Carga de fuentes | [05-fuentes.md](05-fuentes.md) |
| Imágenes (`image.draw`) y espacios de color (`color.zig`) | [06-imagenes-color.md](06-imagenes-color.md) |
| Funciones, sombreados, patrones de mosaico (`pattern.zig`, `fillTiling*`) | [07-funciones-sombreados.md](07-funciones-sombreados.md) |
| Texto (`text.show`, `text.splat`, Type 3) | [08-texto.md](08-texto.md) |
| CI, ThreadSanitizer, la arena de pruebas | [09-pruebas-ci.md](09-pruebas-ci.md) |

## Mapa de ficheros

| Fichero | Líneas aprox. | Responsabilidad |
|---|---:|---|
| `src/render/render.zig` | 33 | Punto de entrada: reexporta `Renderer` y `Pixmap`; `writePPM` compone sobre blanco y escribe P6. |
| `src/render/interp.zig` | 9 074 | `Renderer` (por documento: cachés, colas, aplazamientos), `Ctx` (por flujo de contenido: estado gráfico, operandos), `GState`, léxico (`lexWindow`/`lexRange`/`lexPathRun`, `Tok`, `PathRuns`), ejecución (`runWindow`, `execTokens`, `opPlain`), pintado (`paint`, `fillWith`), recortes, formularios, grupos y su caché de texturas, máscaras suaves, cola de tinta (splats), rellenos aplazados, reducción `reduce4`, imágenes en línea. |
| `src/render/cstream.zig` | 536 | Contenidos grandes (≥ 2 MB comprimidos): tubería de tres etapas (inflate en un hilo, léxico por bloques en el pool, intérprete en orden). |
| `src/render/ppar.zig` | 1 324 | Ejecución especulativa por trozos de una ventana de tokens (`execSlices`) y ejecución adelantada en los lectores (`Pred`, `Spec`). Resultado idéntico bit a bit al de la ejecución en serie. |
| `src/render/recs.zig` | 485 | Plantillas de registros: reconoce con SIMD secuencias de operadores que se repiten con otros números y convierte sus números de cuatro en cuatro. |
| `src/render/canvas.zig` | 808 | `Pixmap` (RGBA premultiplicado, 8 bits), `Mask`, los 16 modos de fusión, composición (`compositeRow`, `compositeSolid`, `compositePremul`, `lerpPremul`, `removeBackdrop`), destinos de cobertura (`FillSink`, `FloatSink`, `MaskSink`), umbral ordenado (Bayer). |
| `src/render/knockout.zig` | 435 | Grupos de transparencia con `/K true` y "relleno y trazo como un solo objeto" (`B`, `b`, modos de texto 2 y 6). |
| `src/test_contenido.zig` | 592 | Pruebas de regresión: cada contenido se dibuja con y sin reparto entre hilos y tiene que salir idéntico; casos de transparencia, recursión, recortes con el fondo pintándose. |

## Cómo funciona

### Vista general

```mermaid
flowchart TD
  A["renderPage / renderRect"] --> B["Lienzo RGBA; blanco en tareas del pool (WhiteJob)"]
  B --> C["pageMatrix: CropBox, /Rotate, escala"]
  C --> D{"pageBlends: ¿algún modo de mezcla no neutro sobre blanco?"}
  D -- "sí" --> E["lienzo 'top' transparente (página = grupo aislado); sin cola de tinta ni cstream"]
  D -- "no" --> F["se pinta directamente sobre el blanco; cola de tinta activa"]
  E --> G{"/Contents"}
  F --> G
  G -- "≥ 2 MB, sin cifrar, no aislada" --> H["cstream.run: inflate ∥ léxico ∥ intérprete (+ ppar)"]
  G -- "un stream" --> I["Ctx.run → runWindow (bytes → operandos)"]
  G -- "array" --> J["inflate de los trozos en paralelo, unión con '\n', Ctx.run"]
  H --> K["preDirect: cierra recorte incremental, vacía colas y aplazados"]
  I --> K
  J --> K
  K --> L{"¿aislada?"}
  L -- "sí" --> M["compositeTexture(top) sobre el papel"]
  L -- "no" --> N
  M --> N["drawAnnots: apariencia /AP /N de cada anotación"]
  N --> O["Pixmap RGBA premultiplicado"]
```

Dos ideas atraviesan todo el capítulo:

1. **El lienzo es perezoso.** Muchas escrituras no se hacen al ejecutar el operador sino que van
   a colas (tinta de glifos y polígonos diminutos, rellenos aplazados, recorte incremental, el
   propio blanco de la página) que se vacían en paralelo. Cualquier código que vaya a leer o
   escribir el lienzo por otra vía debe pasar antes por una **barrera** (`preDirect`,
   `canvasReady`, `flushSplats`, `flushDeferred`).
2. **El resultado no depende del número de hilos.** Todo reparto (bandas, trozos especulativos,
   colas) está construido para dar exactamente los mismos bytes que la ejecución en serie, y
   `src/test_contenido.zig` lo comprueba con `ZPDF_NOPPAR` activado y desactivado.

### Objetos principales

#### `Renderer` (uno por documento)

`Renderer` (`src/render/interp.zig:1362`) vive lo que viva el documento abierto (la API en C lo
guarda en `CDoc.renderer`, `src/capi.zig:180`; el visor lo recicla cada 400 páginas o 256 MB de
arena, `src/viewer/engine.zig:397`). No es seguro entre hilos: un documento admite una llamada a
la vez (cabecera de `include/zpdf.h`). Guarda:

| Campo | Qué es | Vida |
|---|---|---|
| `fns`, `shadings`, `fonts`, `patterns` | Funciones, sombreados, fuentes y mosaicos cargados, por número de objeto. Se inserta `null` antes de cargar para cortar ciclos (`getFunction`, `interp.zig:1570`). | Documento |
| `contents` | Contenidos ya descomprimidos (en la arena), por número de objeto (`getContent`, `:3424`). | Documento |
| `tok_cache` | Tokens de contenidos que se ejecutan varias veces (`runCached`, `:4135`). | Documento |
| `groups` | Texturas de grupos de transparencia por (objeto, escala, estado heredado) (`:1416`). | Documento |
| `count_free`, `backdrop_dep`, `inherits`, `blend_seen` | Resultados memoizados de análisis estáticos de formularios. | Documento |
| `tile_avg`, `tile_tex`, `img_cache` | Medias y texturas de celdas de mosaico, imágenes reducidas (esta última se vacía por página, `:3624`). | Doc./página |
| `path`, `edges`, `big` | El trazado en curso y sus aristas, **compartidos** por todos los `Ctx`. | Operador |
| `sq`, `sq_bg`, `splat_*` | Cola de tinta de doble búfer (véase más abajo). | Página |
| `dfills`, `dlines`, `dplanes` (+ `…2`), `defer_*`, `g*` | Rellenos aplazados y grabaciones compartidas. | Lienzo |
| `white` | El blanco inicial pintándose en el pool. | Página |
| `depth`, `forms_left`, `active[128]` | Protecciones contra recursión y explosión de formularios. | Página |
| `ss`, `os`, `avg_all`, `shape_only`, `alpha_only`, `rec` | Modo de dibujo en curso (muestras, sobremuestreo de textura, solo forma, solo alfa, grabación). | Dinámico |
| `cancel` | Bandera atómica: el visor la pone para abortar (`error.Cancelled`). | Página |
| `target` | Búfer del llamador: si mide justo el rectángulo RGBA se dibuja ahí sin copiar (`:1493`). | Página |

#### `Ctx` (uno por flujo de contenido)

`Ctx` (`interp.zig:3854`) ejecuta *un* flujo: la página, cada formulario, cada grupo, cada
máscara suave, cada celda de mosaico, cada glifo Type 3 y cada anotación tienen el suyo. Contiene
el destino (`dst: *Pixmap`), los recursos (`res`), el estado gráfico actual (`gs`), la pila
(`stack`), la matriz base (`base`, para los patrones), el objeto de texto (`t`), los operandos
(`args[48]`), una arena de paso que se vacía tras cada operador (`resetScratch`, `:4665`) y los
estados especiales: recorte de texto pendiente, recorte incremental (`onion`), contexto de
knockout (`ko`), contenido opcional oculto (`oc_hide_at`).

Un `Ctx` hijo **hereda** una copia del estado del padre (`childState`, `:4034`) y lo descarta al
terminar (`finish`, `:3918`), de modo que un `q` sin `Q` dentro de un formulario no se filtra
afuera.

#### `GState` y la pila `q`/`Q`

`GState` (`interp.zig:124`) contiene: `ctm`, recorte (`clip: ?*Clip`, `clip_box: IRect`,
`cvx: ?*const Cvx`), pintura de relleno y trazo (`PaintState`: espacio de color, componentes,
patrón), grosor, remates, uniones, inglete, guiones, `ca`/`CA`, `/AIS`, modo de fusión, máscara
suave (dibujada `smask` o pendiente `smask_pend`) y los parámetros de texto (fuente, tamaño,
`Tc`, `Tw`, `Tz`, `TL`, `Ts`, `Tr`). La matriz de texto **no** forma parte de él (va en
`Ctx.t`), como manda la norma.

- `q` copia `gs` a la pila e incrementa el contador de referencias de las máscaras de recorte y
  de máscara suave (`pushState`/`retainState`, `:4021`, `:3957`).
- `Q` descarta el estado actual (liberando sus referencias) y recupera el de la pila
  (`popState`, `:4027`). Un `Q` con la pila vacía no hace nada.
- Las máscaras (`Clip`, `:41`) se comparten entre estados con un contador `rc`; se liberan al
  llegar a 0 (`releaseClip`, `:3962`). Copiar un estado cuesta lo mismo con o sin recorte.
- No hay tope explícito de profundidad de `q`: la pila es un `ArrayList`.

### Ciclo de vida de una página

`renderPage` llama a `renderRect` con el rectángulo completo (`interp.zig:3615`). `renderRect`
(`:3621`) sirve también para los mosaicos de zoom del visor (solo un trozo de la página):

1. **Reinicio por página**: contador de operadores, `forms_left = MAX_FORMS`, caché de imágenes.
2. **Lienzo**: si `target` mide justo el rectángulo se usa esa memoria; si no, se reserva
   *sin borrar* (`:3627`).
3. **Blanco en paralelo**: `WhiteJob` (`:880`) parte el lienzo en hasta 8 trozos de ≥ 512 KB y
   los pinta de 255 en tareas sueltas del pool mientras el hilo de la página sigue (descomprimir,
   interpretar). Motivo, en el comentario de `:876`: en páginas de pocos milisegundos las faltas
   de página de los ~4 MB se notan. Quien vaya a tocar el lienzo llama a `canvasReady(dst)`
   (`:3127`), que espera si `dst` está dentro de la memoria que se está pintando.
4. **Matriz de página** (`pageMatrix`, `:3524`): CropBox, `/Rotate` (0/90/180/270) e inversión del
   eje Y. Si las medidas en píxeles solo difieren de las proporciones de la página por el
   redondeo del lado menor, se usa la escala del mayor en los dos ejes (commit 39c5f66: la
   página no se estira; prueba en `:9066`).
5. **¿Página aislada?** `pageBlends` (`:3753`) recorre los `ExtGState` de la página, de sus
   formularios no aislados y de sus fuentes Type 3 buscando un `/BM` que no sea `Normal` ni
   `Multiply`. Si lo hay, la página se dibuja en un lienzo transparente aparte (`top`) y el papel
   se pone al final (ver [la página como grupo aislado](#la-página-como-grupo-aislado)).
6. **Cola de tinta**: se dimensionan los índices por casilla de las dos colas (`:3648`) y, si la
   hay memoria para ellos, se activa `splat_dst` sobre el lienzo de la página, `cv` (`:3643`): el
   normal o, si la página va aparte, `top`.
7. **Contenido** (`:3688`–`:3738`), uno de tres caminos:
   - `runStreamed` (`:3554`): si la suma de los `/Contents` comprimidos pasa de 2 MB y el
     documento no está cifrado → `cstream.run` (tubería en paralelo).
   - Un solo stream → `ctx.run(getContent(s))`.
   - Un array: si tiene entre 2 y 16 trozos Flate "simples" (sin predictor ni cifrado) que suman
     ≥ 16 KB, se descomprimen a la vez en el pool (`:3698`); todos se unen con un `'\n'` entre
     ellos (los cortes caen entre tokens) y se ejecuta el conjunto. Un trozo que no se puede
     decodificar se salta.
8. **Barrera final**: `ctx.preDirect()` (`:4112`) termina el recorte incremental, espera al
   blanco, vacía la cola de tinta y los rellenos aplazados.
9. **Página aislada**: `compositeTexture(top)` sobre el papel en un `Ctx` nuevo
   (`:3739`).
10. **Anotaciones** (`drawAnnots`, `:3792`): apariencia `/AP /N` (con `/AS` si hay varias), sin
    las ocultas (`/F` con Hidden o NoView), sin `Popup`, respetando `/OC`; la BBox transformada
    por `/Matrix` se lleva a `/Rect` (`drawAnnot`, `:3800`). Un fallo en una no impide las demás.
11. **Limpieza garantizada** (`defer`, `:3659`, `:3672`): vaciar la cola de tinta, esperar al
    blanco, soltar el path gigante en curso y el aplazamiento perezoso, incluso con error.

**Salida**: un `Pixmap` (`canvas.zig:7`) con `r` = rectángulo pedido y `data` RGBA premultiplicado
de 8 bits. Sobre el blanco inicial el alfa es siempre 255 salvo en la ruta aislada antes de
componer. `writePPM` (`render.zig:10`) y la API en C (`capi.zig:191`) aplanan sobre blanco por
si acaso.

### Léxico del flujo de contenidos

#### Dos maneras de ejecutar

| Camino | Función | Cuándo se usa |
|---|---|---|
| **Directo desde los bytes** | `Ctx.runWindow` (`interp.zig:4169`) | Página pequeña o mediana, primera ejecución de un formulario, máscara o celda, ventanas en "modo bruto" de cstream. |
| **Tokens ya leídos** | `lexWindow`/`lexFrom` → `Ctx.execTokens` (`:303`, `:605`, `:4257`) | Contenidos que se repiten desde su 2.ª ejecución (`runCached`) y todo lo que pasa por `cstream` (la lectura la hacen tareas del pool). |

`runWindow` usa el `syn.Lexer` general: cada número, nombre o cadena se apila en `args` como
`Arg` (`:3841`); los arrays y diccionarios se analizan con `syn.Parser` en la arena de paso; al
llegar a una palabra clave se ejecuta el operador. El parámetro `final` permite ejecutar
**ventanas** parciales: con `final = false` se para antes del primer token que podría estar
cortado al final de la ventana y devuelve hasta dónde ejecutó (justo tras el último operador);
los operandos pendientes se descartan y se volverán a leer en la ventana siguiente. Una imagen en
línea (`BI … ID … EI`) tiene que estar entera en la ventana (`inlineImageComplete`, `:4637`).

#### El token `Tok`

`Tok` (`interp.zig:183`) es un `extern struct` de 16 bytes: `kind` (u8), `len` (u32), `val`
(u64). Para un número, `val` lleva los bits del `f64` ya convertido; para nombres y cadenas, la
posición en la ventana; para un operador, `len` es su **clave**: `opKey` (`:712`) empaqueta la
longitud y hasta tres caracteres en un `u32` (`K("re") = 2 | 'r'<<8 | 'e'<<16`), de modo que el
intérprete despacha con un `switch` sobre enteros sin volver a leer bytes. Las palabras de más de
tres letras no son operadores PDF: clave `0xFF`, que `opPlain` ignora (`:4702`).

Los números cortos van por `fastNum` (`:622`), que lee 8 bytes de golpe y cuenta y convierte
dígitos con aritmética SWAR (`digitRun`, `digits8`); el valor es el mismo que el de
`syn.parseNumber` (hasta 15 cifras; con más, el camino general).

#### `lexRange`: ventanas, `soft_end` y `safe`

`lexRange` (`:346`) es el lector de tokens común. Devuelve un `LexRes` (`:309`):

- `safe` / `safe_n`: posición y número de tokens justo tras el último operador (todo lo que va
  después puede estar incompleto y se recorta de `out`).
- `stop`: se encontró `BI` (imagen en línea). El lector no sabe saltar sus datos binarios, así
  que deja de leer y el resto lo lee el intérprete en modo bruto.
- `soft_end`/`next`: con `soft_end`, se detiene ante el primer token que *empiece* en esa
  posición o después, sin recortar los operandos pendientes. cstream lo usa para leer "la cabeza"
  de un bloque hasta donde empezó la lectura especulativa.
- `first`: inicio del primer token (para comprobar la sincronía en cstream).
- `clean`: con `PathRuns.stop_clean`, se para tras el primer operador que deja el path vacío y
  fuera de un `BT` (`cleanOp`, `:238`: `f F f* n S s B B* b b* ET`). Es el "punto limpio" donde
  el estado de la página es conocido salvo por el estado gráfico.

#### Rachas de trazado (`PathRun`)

Los contenidos enormes (planos, mapas) son casi todo `m l c h re`. En cuanto el lector ve
`RUN_MIN = 32` operadores de trazado seguidos, cada uno con sus operandos justos, empezando por
un `m` o un `re` (`:413`), convierte esos tokens en un `PathRun` (`:195`) y sigue leyendo
**directamente** a ese path (`lexPathRun`, `:500`), sin crear tokens. En la lista queda un solo
token `.path` con el puntero al `PathRun`. Que la racha empiece por `m` o `re` garantiza que no
depende de lo anterior (fijan el punto actual y el inicio del subtrayecto).

El intérprete añade la racha de una vez (`appendRun`, `:4364`), pero reproduciendo exactamente lo
que habría hecho operador a operador: sustituye un `move` final del path por el primero de la
racha, y el path sale por bloques hacia `bigpath` en los **mismos puntos de corte**
(`bigpath.SPILL_PTS`), contando los rectángulos (`rects`) como unidades de cinco verbos. Así la
salida es idéntica (commit 3d15d7b). `PathRuns` (`:249`) reutiliza las rachas de una lista a la
siguiente.

#### Plantillas de registros (`recs.zig`)

`recs.zig` va más allá: un *registro* es lo que va de un operador de pintado al siguiente (o un
subtrayecto). Del primero se aprende la forma (qué bytes son cifras y cuáles no, `learnIn`,
`recs.zig:164`); los siguientes que la repiten se reconocen comparando vectores de 32 bytes con
máscaras (`Templ.match`, `:87`) y sus números, cuyas posiciones ya se saben, se convierten de
cuatro en cuatro con SIMD (`numbers`, `:105`). `Cache` (`:379`) guarda las 4 últimas plantillas
(LRU) y deja de aprender si casi nada se repite (`learned > 64 + 2·hits`). Se usa en dos sitios:
dentro de las rachas de trazado (`runRecords`, `interp.zig:572`) y en la ejecución adelantada de
`ppar` (`ppar.zig:1296`). La prueba de `recs.zig` comprueba que da los mismos tokens y posiciones
que el lector general.

#### `execTokens`: atajos de ejecución

`execTokens` (`interp.zig:4257`) recorre la lista; los operandos se quedan en la lista hasta su
operador. Atajos, todos equivalentes a `opK`:

- `fastOp` (`:4456`): los operadores más frecuentes con operandos numéricos exactos (`m l c re h
  w g G rg RG k K sc scn SC SCN cm Tm Td BT ET`) sin copiar a `args`.
- `pathRun` (`:4538`): tras un `m`/`l`/`h`, sigue con la racha aquí mismo.
- `f` sin operandos: directo a `paint` (miles de polígonos diminutos).
- `textFast` (`:4568`): `Tj`/`TJ` con su operando tal cual; las cadenas se decodifican en la pila
  (1 KB) y el array de `TJ` se recorre sin construir objetos.
- Lo demás: `pushTok` a `args` y `opK`.

#### Caché de tokens (`runCached`)

`runCached` (`:4135`) se usa para formularios, grupos, máscaras y celdas. La primera ejecución va
por `run`; a partir de la segunda, el contenido se tokeniza una vez y se guarda en `tok_cache`
(clave: la dirección de los datos de `getContent`, que no se mueven). No se usa para contenidos
menores de 16 bytes, mayores de 16 MB, con imágenes en línea (`bad`) ni dentro de un grupo de
knockout (allí todos los operadores pasan por `knockout.op`).

### Interpretación de operadores (`opPlain`)

`opK` (`:4675`) manda a `knockout.op` si el `Ctx` está en un grupo de knockout; si no, a
`opPlain` (`:4701`). Antes del `switch`, `opPlain` aplica cuatro **barreras** según el operador:

1. Si hay recorte incremental en curso y el operador no está en `keepsClip` (`:4683`), se
   termina (`onionEnd`).
2. Si hay tinta en cola y el operador puede escribir por otra vía, `flushSplats`.
3. Si el blanco se está pintando y el operador toca el lienzo, `canvasReady`.
4. Si hay rellenos aplazados y el operador es `Do sh Tj TJ ' " ID EI`, `preDirect`.

Las listas de operadores "inocuos" están escritas explícitamente en `:4685`, `:4712` y `:4717`.

| Grupo | Operadores | Notas |
|---|---|---|
| Estado | `q Q cm w J j M d gs ri i` | `ri` e `i` se ignoran. `J`/`j` se acotan a 0..2. |
| Trazado | `m l c v y h re` | Tras cada uno, si el path pasa de `SPILL_PTS` puntos, `spillPath` lo manda por bloques a `bigpath` ([04-rasterizacion.md](04-rasterizacion.md)). |
| Pintado | `S s f F f* B B* b b* n` | `paint`; `B`/`b` con transparencia → `knockout.fillStroke`. |
| Recorte | `W W*` | Solo marca `pending_clip`; se aplica en el siguiente operador de pintado. |
| Color | `CS cs SC SCN sc scn G g RG rg K k` | `setCS` carga el espacio ([06-imagenes-color.md](06-imagenes-color.md)); `scn` con nombre fija el patrón. |
| Objetos | `sh Do BI` | `paintShading`, `doXObject`, `inlineImage`. Antes, `flushCvx`. |
| Texto | `BT ET Tc Tw Tz TL Ts Tr Tf Td TD Tm T* Tj TJ ' "` | `Tf` cachea el último nombre por diccionario de recursos (`:4830`). Pintar es `text.show` ([08-texto.md](08-texto.md)). |
| Type 3 | `d0 d1` | Se ignoran aquí. |
| Contenido marcado | `BMC BDC EMC MP DP BX EX` | `BDC /OC` puede ocultar (véase abajo). |

**Operandos**: `push` (`:4042`) admite 48 (`MAXARGS`); si llegan más se descarta el más antiguo.
Los operadores leen con `numBack(k, n)` (el k-ésimo de los n últimos): un número de operandos
erróneo no desplaza el significado. Un operando que falta vale 0.

**`gs`** (`applyExtGState`, `:4907`) entiende `LW LC LJ ML D CA ca BM SMask Font AIS`. `SMask`
no dibuja la máscara: la deja pendiente con la matriz, los recursos y la región de ese momento
(`:4940`). En un dibujo "solo forma" (knockout) se ignoran `CA`, `ca` y `SMask` salvo con `/AIS`.

**Contenido opcional**: `BDC /OC /nombre` consulta `ocVisible` (`:3391`), que lee
`/OCProperties /D` (`BaseState`, `ON`, `OFF`) y las políticas de los `OCMD` (`AnyOn`, `AllOn`,
`AnyOff`, `AllOff`). Mientras `oc_hide_at != 0`, `paint` descarta el path (pero aplica el recorte
pendiente), `sh`, `Do` e imágenes no pintan, y el texto se "muestra" con modo 3/7 para que el
avance y el recorte de texto sigan valiendo (`showText`, `:8418`).

### Pintado de trazados

`paint(fill, stroke, close)` (`interp.zig:5031`) es la puerta de todo relleno y trazo. La cadena
de decisiones, de la más barata a la más general:

**Relleno**:

1. Oculto por OC → se descarta.
2. Path gigante (`r.big`) → `paintBig` (`:5247`), interfaz con `bigpath.zig`.
3. Recorte incremental en curso y relleno opaco que cubre toda su zona → `onionFill` (dos
   asignaciones, sin recorrer píxeles).
4. `first_clip`: si este relleno cubre entero el primer recorte, se anota para que un recorte
   incremental posterior arranque de la geometría (véase [Recortes](#recortes)).
5. `fillTiny` (`:5500`): polígono de rectas de 3–64 puntos menor que un píxel → su área en el
   centroide como **splat** (`text.splat`).
6. `queueSmallFill` (`:5392`): relleno liso de ≤ 128 verbos y ≤ 64 px de lado sin recorte ni
   máscara → a la cola de tinta como `QFill`, que se aplana y rellena luego en paralelo.
7. Rectángulo que cubre la zona entera (`rectCoverage`, `:7042`, decidido en espacio de usuario
   para no perder precisión con escalas enormes) → relleno de la región con aristas exactas; si
   no la toca, nada.
8. Nube de agujas (≥ 4 000 verbos, no nulo, color liso) → `nube.fill` ([04-rasterizacion.md](04-rasterizacion.md)).
9. Caso general: `raster.flattenPath` → `fillEdges` (`:5520`).

**Trazo**:

1. `dotSplat` (`:8946`): subtrayecto de longitud cero con remate redondo → un punto como splat
   (directo a la cola, 16 bits).
2. `strokeTiny` (`:5445`): trazo que cabe en un píxel → su área como splat (sin esto, miles de
   trazos de milésimas de píxel se redondean a nada en 8 bits; prueba en
   `test_contenido.zig:370`).
3. Trazo más fino que `thinLimit` (¼ de píxel de dispositivo, `:5198`) con color liso y sin
   guiones → `raster.thinStroke` (tinta directa sin polígonos).
4. General: `raster.strokePath` → `fillEdges`. Si la tinta media de los guiones es menor que un
   píxel (`ink < 1`), se muestrea el centro del píxel (`center_mode`) y, en el lienzo de la
   página, se activa el aplazamiento "perezoso" que compone en coma flotante (`:5177`).

El grosor no tiene mínimo (`strokeWidth`, `:5192`; commit 7939581): engordar los trazos
finísimos oscurecía el contenido muy reducido.

#### `fillEdges` y `fillWith`

`fillEdges` (`:5520`) resuelve la pintura: con patrón de mosaico, intenta `fillTiling`
([07-funciones-sombreados.md](07-funciones-sombreados.md)) protegiendo el path y las aristas del renderizador (el patrón
ejecuta contenido anidado que los usa) y entrando en la lista de objetos activos (un mosaico no se
pinta consigo mismo). Con color liso o sombreado, `resolvePaint` (`:5000`) da un `canvas.Paint`
(`.solid` RGB o `.shader`) y llama a `fillWith`.

`fillWith` (`:6641`):

1. Recorte convexo pendiente (`gs.cvx`): solo cuentan los semiplanos que cortan la caja de las
   aristas; si alguno la deja fuera, no se pinta; si va aplazado, el recorte se hace al pintar
   cada fila (`PlaneSink`, `:1202`); si no, `raster.clipHalfPlanes`.
2. Modo de cobertura: `.center` en lienzos de muestras o guiones sub-píxel; `.solape` si las
   aristas son una "nube fina" (`Edges.isThinCloud`); `.normal` (área exacta) en el resto.
3. Grabaciones activas sobre este destino: el relleno se añade a ellas (o las invalida si no es
   liso, opaco y con el mismo recorte).
4. Aplazamiento: en un lienzo con `defer_dst`, los rellenos lisos por centro sin máscara se
   encolan (`deferFill`).
5. `FillSink` con color, alfa, máscara de recorte, **máscara suave** (`smaskFor`, solo de la
   zona que toca el relleno) y modo de fusión.
6. Reparto por bandas de filas en el pool si compensa: relleno grande y simple (≥ 128 K px, ≤ 256
   aristas, área real grande: bandas de 32 filas) o relleno de muchas aristas sobre zona grande
   (bandas de 16 filas con `raster.fillRows`, que recorre todas las aristas y guarda solo sus
   filas: los mismos píxeles que en un hilo; commit a530792).

### Recortes

El recorte se representa en **tres capas** que se combinan:

| Capa | Campo | Coste | Cuándo |
|---|---|---|---|
| Caja entera | `gs.clip_box: IRect` | Nada | Siempre; rectángulos alineados a píxeles enteros solo la encogen (`clipPath`, `:6908`). |
| Semiplanos | `gs.cvx: ?*const Cvx` (≤ 32) | Al pintar, por arista | Rectángulos de usuario girados o no enteros de formularios y patrones (`pushCvxRect`, `:7119`). |
| Máscara | `gs.clip: ?*Clip` (u8, compartida) | Una máscara por recorte | Lo demás (`clipEdges`, `:7072`). |

- `clipPath` (`:6892`) decide: rectángulo que contiene toda la página visible (`coversPage`, `:7025`)
  o cubre toda la zona → nada; que no toca nada →
  `clip_box` vacío; alineado a píxeles → caja; recorte incremental posible → `Onion`; si no,
  aplanar y `clipEdges`.
- `clipEdges` comprueba primero con `raster.regionCoverage` si alguna arista cruza la zona (si
  no, el recorte la cubre entera o nada). Si hace falta máscara, se rasteriza en una nueva y se
  multiplica por la anterior (intersección).
- `flushCvx` (`:7168`) convierte los semiplanos pendientes en máscara antes de pintar algo que no
  va por aristas (`sh`, `Do`, texto, imágenes en línea), muestreando por centro de píxel
  (`clip_center`) para que copias contiguas de mosaico no dejen costuras.
- **Texto como recorte** (`Tr` 4–7): los contornos de los glifos se acumulan desde `BT` y `ET`
  corta el recorte con su unión (`applyTextClip`, `:3950`; commit f2b1e91).

#### Recorte incremental (`Onion`) y `first_clip`

Patrón típico de ciertos generadores: `W n … re f` miles de veces sin `q`/`Q`, con recortes que
solo encogen y rellenos opacos entre ellos. Multiplicar máscaras u8 colapsa exponencialmente los
bordes con cobertura parcial y recorrer la máscara entera en cada relleno es lento.
`recorte.Onion` ([04-rasterizacion.md](04-rasterizacion.md)) mantiene por píxel 4×4 subpíxeles vivos y el color
acumulado, y solo recorre lo que muere en cada recorte nuevo.

Interfaz con el intérprete:

- `onionOk`/`onionPaintOk` (`:6790`): solo sobre el lienzo de la página (`page_pix`, que en una página
  aislada es `top`: el `Onion` lleva también el alfa), sin muestreo, sin
  semiplanos, sin aplazamientos ni grabación, sin copia en coma flotante ni umbral, y con la
  máscara no compartida (`rc == 1`) para recortar en su sitio.
- `keepsClip` (`:4683`): el recorte incremental sobrevive a cualquier operador que no escriba ni
  cambie el recorte. `q` no cuenta; `Q` solo si repone el mismo recorte (commit 3504489).
- `first_clip` (`FirstClip`, `:1348`): el primer recorte con máscara guarda su path (≤ 128 verbos,
  ≤ 256 puntos); si luego empieza un `Onion` sobre esa misma máscara, arranca de la geometría
  exacta (`takeInitClip`, `:6804`) en lugar de la máscara u8.
- Al crear el `Onion` se llama a `canvasReady`: lee el lienzo y lo reescribe al terminar aunque
  no se pinte nada dentro. Antes de los commits 6892104 y 3338ac4 esto corría contra el blanco
  que se estaba pintando en el pool y dejaba zonas sin blanco; la prueba
  `test_contenido.zig:194` lo repite 60 veces a 1000 px.

### El lienzo perezoso: colas, aplazamientos y barreras

#### Invariante

Hay cuatro escrituras diferidas sobre un lienzo, cada una con su barrera:

| Diferido | Barrera | Qué hace la barrera |
|---|---|---|
| Blanco inicial (`white`) | `canvasReady(dst)` (`:3127`) | Espera a las tareas del blanco si `dst` es ese lienzo. |
| Cola de tinta (`splat_dst`) | `flushSplats` (`:3157`, `:4654`) | Espera al lote que se compone en el pool y compone el actual. |
| Rellenos aplazados (`defer_dst`) | `flushDeferred` (`:1950`) | Espera al lote en otro hilo y pinta el resto por bandas. |
| Recorte incremental (`onion`) | `onionEnd` (`:4842`) | Aplica lo pendiente y lo vuelca a la máscara y al lienzo. |

`Ctx.preDirect` (`:4112`) es la barrera completa: se llama antes de cualquier escritura que no
pase por `fillWith` (imágenes, grupos con fondo, knockout, nubes, trazos finos, el final de la
página). `recBad` (`:3980`) es la barrera equivalente para las grabaciones: algo se pinta sin ser
un relleno liso, la grabación deja de valer.

#### Cola de tinta (splats)

Para el texto diminuto, los polígonos y trazos menores que un píxel y los rellenos pequeños, cada
objeto se reduce a un `Splat` (`:1242`: un bloque de 2×2 píxeles con cuatro alfas y un color) o a
un `QFill` (`:1266`: un relleno liso pequeño con su path). Van a la cola `sq` con un peso (1 por
splat, 16 por relleno, `SPLAT_FILL_W`). Con `canQueueSplat` (`:4659`): solo sobre el lienzo de la
página, sin máscara de recorte ni suave, modo Normal, sin grabación ni aplazamiento.

- Al llegar a `SPLAT_MAX = 32 768` de peso, `kickSplats` (`:2984`) intercambia `sq` y `sq_bg` y
  compone `sq_bg` en el pool mientras la interpretación sigue llenando `sq`. Solo un lote a la
  vez y en orden.
- `compositeBuf` (`:3175`) reparte por casillas de 16 filas × 128 columnas (el contenido suele
  llegar en franjas finas); dentro de cada casilla, en orden de llegada: el resultado es el de
  componer uno a uno.
- Los `QFill` se aplanan y rellenan **enteros** en cada casilla (las mismas cuentas que `paint`)
  y se escriben solo sus filas (`compositeEntry`, `:3301`).
- Los puntos de trazo (`queueSplatDirect`) activan un acumulador de **16 bits** por canal
  (`beginSplatHi`/`endSplatHi`, `:3024`, `:3049`; `compositeSplatHi`, `:3337`): muchas capas de
  baja opacidad en 8 bits se estancan por redondeo (commit ae08f2b; prueba `:8998`).

#### Rellenos aplazados (`defer_dst`)

Un lienzo con `defer_dst` no recibe sus rellenos lisos por centro al momento: se acumulan aristas
(`dlines`), descripciones (`DFill`, `:1040`) y semiplanos (`dplanes`) y se pintan después por
bandas de filas en paralelo, cada banda con sus rellenos en orden (`drawDeferred`, `:2022`). Las
bandas se equilibran por coste estimado (suma de anchos que cruzan cada fila) para `4 ×
threadCount()` bandas. Tres variantes:

1. **Lienzo de muestras** de un mosaico (`r.ss = 4`): si el lote pasa de 65 536 aristas y hay más
   de dos hilos, `kickDeferred` (`:1991`) lo pinta en un hilo aparte (doble búfer) mientras se
   sigue interpretando; a los 4 M de aristas se vacía en el acto.
2. **Lienzo virtual** (`defer_virtual`): el lienzo de muestras aún no tiene memoria; todo se
   aplaza y al final `drawReduce` (`:2585`) pinta bandas de 32 filas de muestras en un búfer por
   hilo que cabe en caché y las reduce 4×4 directamente al destino. Si algo necesita el lienzo de
   verdad (o la lista pasa de 32 MB), `flushDeferred` lo crea y se sigue normal.
3. **Perezoso** (`defer_lazy`): en el lienzo de la página, los guiones sub-píxel se aplazan y
   `flushFloat` (`:2690`) compone cada banda en coma flotante y redondea una sola vez (capas
   semitransparentes superpuestas sin error acumulado).

Las grabaciones compartidas del lienzo virtual (`GFill`, `:1065`) pueden partirse en
**trapecios** (`trapezoids`, `:1788`): una tanda de hasta 32 rellenos opacos (≤ 128 aristas) se
corta en franjas donde las aristas no cambian de orden, de modo que cada fila de cada trapecio es
un tramo de un solo color (el del relleno de más arriba). Al pintar (`trapsFill`, `:2250`) no hay
que ordenar cortes. Solo se usa en lienzos con umbral ordenado (`dither`).

### Paralelismo dentro de una página

El estado gráfico de PDF es secuencial: cada operador depende de los anteriores. zpdf no parte la
página en bandas reinterpretando todo el contenido en cada una, ni construye una lista de
visualización. Combina paralelismo **de datos** en cada operación costosa con paralelismo
**especulativo** en la interpretación de contenidos enormes:

| Mecanismo | Dónde | Granularidad | Sincronización |
|---|---|---|---|
| Blanco inicial | `WhiteJob` (`interp.zig:880`) | ≤ 8 trozos de ≥ 512 KB | `canvasReady` |
| Inflate de los trozos de `/Contents` | `renderRect` (`:3698`) | Un trozo por tarea | `parallel.forEach` |
| Descompresión de mosaicos anidados | `prefetchTilings` (`:3437`) | Un contenido por tarea | `forEach` |
| Relleno grande | `fillWith` (`:6750`) | Bandas de 16/32 filas | `forEach` |
| Rellenos aplazados | `drawDeferred`, `drawReduce`, `kickDeferred` | Bandas por coste / hilo aparte | `waitDeferred` |
| Cola de tinta | `kickSplats`, `compositeBuf` | Casillas 16×128 | `waitSplatBg` |
| Composición de texturas | `compositeTexture` (`:7966`) | Bandas de 8 filas (≥ 8 K px, o 2 K con bicúbica) | `forEach` |
| Grupo no aislado | `drawGroupBackdrop` (`:7842`) | Filas | `forEach` |
| Knockout | `knockout.Merge` | Bandas de 16 filas | `forEach` |
| Máscara de sombreado | `shadingMask` (`:8264`) | Bandas de 8 filas | `forEach` |
| Paths gigantes, nubes, recorte incremental | `bigpath`, `nube`, `recorte` | Ver [04-rasterizacion.md](04-rasterizacion.md) | — |
| Contenido enorme | `cstream.run` + `ppar` | Bloques de ≤ 512 KB / trozos de tokens | Colas, `Async`, mutex |

#### `cstream`: tubería de tres etapas

Para contenidos de más de 2 MB comprimidos (`runStreamed`, `interp.zig:3573`), sin cifrado y en
páginas no aisladas, `cstream.run` (`cstream.zig:376`) monta:

```
 hilo productor (produce)         pool: lexTask por bloque          hilo de la página (run)
 ─────────────────────────        ────────────────────────          ─────────────────────────
 inflate → bloque k (≤512 KB) ──▶ tokens desde el 1er salto  ──▶   cabeza = resto anterior +
 (o symflate si ≥ 16 MB)          de línea del bloque (+ rachas,     inicio del bloque hasta el corte
 historial de 32 KB delante       plantillas y ejecución             ¿empieza donde el lector? ──┐
 18 bloques en vuelo (NBUF)       adelantada: Spec)                  sí: usa sus tokens          │
                                                                     no: relee el bloque ◀───────┘
                                                                     ppar.execSlices(cabeza, cuerpo)
                                                                     Spec.adopt / publish(Pred)
```

- **Productor** (`produce`, `:134`): solo hace inflate sobre bytes ya en memoria (no toca el
  `Doc`, que no es seguro entre hilos). Los primeros bloques son de 128 KB y doblan hasta 512 KB
  para que el intérprete empiece antes. Cada bloque tiene delante un hueco de 1 MB (`PREFIX`)
  donde el intérprete copia el resto sin ejecutar del bloque anterior: cada ventana es contigua
  sin copiar el bloque entero. Libera las páginas del fichero proyectado ya leídas
  (`platform.releasePages`). Corta las bombas: más de 32 MB de salida y más de 200 veces lo
  leído (64 MB con `symflate`).
- **Lectores** (`lexTask`, `:291`): cada bloque se lee *especulativamente* desde su primer salto
  de línea o blanco (`findCut`, `:339`), sin saber cómo acabó el anterior. Funciona porque el
  léxico no tiene estado entre tokens salvo dentro de cadenas y comentarios.
- **Intérprete**: lee la cabeza con `soft_end = cut` y comprueba que el siguiente token empieza
  justo donde empezó el lector (`h.next == b.res.first`, `:458`). Si no (una cadena que cruza el
  corte), relee él el bloque (`n_resync`). Si el resto sin operador supera 1 MB, o aparece una
  imagen en línea, pasa a **modo bruto** (`RawState`, `:348`: `runWindow` sobre resto + bloque).

#### `ppar`: trozos especulativos de una ventana

`ppar.execSlices` (`ppar.zig:953`) recibe las listas de tokens de una ventana (cabeza y cuerpo).
Si hay al menos 1 024 tokens, dos o más hilos y el estado lo permite (`eligible`, `:916`: sin path
gigante, recorte pendiente, cancelación, grabación, aplazamiento, OC oculto, recorte incremental,
muestreo, semiplanos, máscara suave, modo de fusión, Type 3 ni recorte de texto), la reparte:

1. **Cortes** en puntos limpios (`cleanPoint`, `:930`: tras un operador de pintado o `ET`), en
   hasta 16 trozos (`MAXC`); el primero más corto para que el hilo principal acabe pronto. Con
   menos de 3 trozos, en serie.
2. **Resúmenes** en paralelo (`summarize`, `:669`): de cada trozo, los últimos operadores de cada
   grupo de estado (color de relleno y de trazo con su espacio, grosor, remates, parámetros de
   texto, fuente). Un trozo con `q`, `Q`, `cm`, `gs`, recortes o XObjects es opaco: lo que sigue
   va en serie.
3. **Estado previsto** de cada trozo (hilo principal): el del anterior más su resumen
   (`applySum`, `:794`). Las fuentes de los `Tf` se resuelven aquí (`Par.addFont`): los otros
   hilos no pueden tocar el documento ni crear la tabla de tinta de una fuente.
4. **Ejecución** en el pool de cada trozo con un intérprete reducido (`W`, `:112`; `W.exec`,
   `:309`) que solo sabe construir paths, cambiar estado y poner tinta de polígonos, puntos y
   textos diminutos en una lista propia, con **las mismas funciones** que el intérprete
   (`tinyPoly`, `dotSplat`, `text.showTiny`…). Ante cualquier otra cosa se para y anota dónde.
5. El **primer trozo** lo ejecuta el hilo principal en serie mientras tanto.
6. **Entrega en orden** (`:1066`): para cada trozo se comprueba que el estado real al empezar es
   el previsto (`same(GState, …)`); si no, el trozo se ejecuta en serie. Si sí, se pasa su tinta a
   la cola tal cual la habría puesto el intérprete (`deliver`, `:1114`) y se sigue en serie desde
   donde se paró. Mientras espera, el hilo principal ayuda con trozos posteriores sin empezar
   (`tryRun`).

**Ejecución adelantada** (`Pred`, `:1148`; `Spec`, `:1215`): el intérprete publica tras cada
bloque su estado real si es "suponible" (`publish`); el lector del bloque siguiente, tras su
primer punto limpio, ejecuta ya los registros con plantilla con ese estado supuesto
(`Spec.run`). Al llegar ahí, el intérprete adopta su tinta y su estado si el estado era el
supuesto (`Spec.adopt`, `:1271`; el color de relleno heredado se puede sustituir), o relee esa
parte (`n_miss`).

Fallos históricos corregidos en esta maquinaria (commit 01af06f): relleno heredado confundido con
el color de trazo, `TJ` antes de `Tf`, capas ocultas que se dibujaban al repartir, nombres de
fuente que apuntaban a un bloque ya devuelto, tabla de tinta creada mientras otro hilo la leía, y
tandas de tinta cortadas en otro sitio que en serie (el redondeo dependía de los hilos). Cada uno
tiene su prueba en `src/test_contenido.zig`.

### XObjects de formulario

`doXObject` (`interp.zig:7238`) descarta lo oculto por `/OC` y despacha: `Image` → `image.draw`
([06-imagenes-color.md](06-imagenes-color.md)); `Form` → `drawForm` (`:7273`):

1. Protecciones: `depth > 48` → nada; `forms_left` (2²⁰ por página, `MAX_FORMS`, `:853`) agotado →
   nada; **el objeto ya se está dibujando más afuera** → nada (`enter`, `:3143`).
2. Matriz `/Matrix × ctm` (si no es finita, nada), `/BBox` obligatoria, `/Resources` propios o
   los de quien llama (PDF antiguos).
3. Con `/Group /S /Transparency`: no aislado y con mezclas dentro → `drawGroupBackdrop`; si no →
   `drawGroup`.
4. Sin grupo: `Ctx` hijo sobre el **mismo** lienzo con el estado heredado, recortado a la BBox,
   ejecutando con `runCached`. Hereda también el contexto de knockout (sus elementos lo son del
   grupo de fuera) y la profundidad de Type 3.

#### Protección contra recursión

`active[128]`/`enter`/`leave` (`:1454`, `:3143`) guardan los números de objeto de los formularios
y mosaicos que se están dibujando, de fuera a dentro. La norma prohíbe que un formulario se
contenga a sí mismo, también a través de otros (ISO 32000-1, 8.10.1). Cortar solo por
profundidad no basta (comentario de `:3141`): con un formulario que se llama dos veces a sí mismo
son 2ⁿ dibujos hasta la profundidad máxima. Commit f12b135; prueba en `test_contenido.zig:337`
(un mosaico que se pinta con él mismo y un formulario que se llama dos veces; debe terminar en
menos de 20 s). `MAX_FORMS` cubre el caso de cadenas de objetos *distintos* que se llaman dos
veces cada uno (unos pocos piden 2⁴⁸ dibujos); los grupos repetidos se dibujan una vez y no
gastan.

### Grupos de transparencia y su caché de texturas

`drawGroup` (`interp.zig:7415`) dibuja un grupo aislado (o no aislado sin mezclas, que da lo
mismo) en un lienzo transparente del tamaño de su caja en dispositivo y lo compone con `ca`, el
recorte, la máscara suave y el modo de fusión del estado (`compositeTexture`). Dentro del grupo,
el estado empieza con `ca = CA = 1`, modo Normal, sin recorte ni máscara (`resetGroupState`,
`:7914`): eso se aplica al componer.

**Caché por escala proyectada**. Si el grupo es un objeto indirecto y la caché está activa:

```
clave = GroupKey{ num, q, st }
  q  = ⌈4·log2(escala / os)⌉ + up          (pasos de 2^(1/4), redondeo hacia arriba)
  up = sobremuestreo: hasta 4 cuartos de octava (2 texeles/px) sin pasar de 640 texeles de lado
  st = huella del estado heredado (0: no hereda nada)
```

- La **primera** vez que se pide una clave el grupo se dibuja directamente; a partir de la
  **segunda** se construye una textura (`buildTexture`, `:7925`) alineada con los ejes del grupo y
  se reutiliza. Así un grupo que aparece una sola vez no paga la textura.
- Texturas mínimas de 32 texeles de lado (`MIN_TEX`): el contenido diminuto se dibuja con detalle
  y se reduce con la pirámide. Máximo 4096×4096; si no cabe, la entrada queda `failed` y se
  dibuja siempre directo.
- Si la textura queda en el tamaño mínimo y el formulario no depende de la caché (`countFree`,
  `:7321`: en su árbol no hay grupos, fuentes, patrones ni máscaras que llamen a formularios),
  todas esas escalas comparten una sola textura (`TEX_MIN_Q`).
- **Pirámide**: `Texture` (`:738`) guarda niveles 2×2 (`level`) y versiones prefiltradas con una
  caja de 2×2 texeles desplazada medio texel (`prefiltered`). Al componer se elige el nivel por
  los texeles por píxel (`fp`): con más de 1,5, nivel con 1,5–3 texeles por píxel y caja 2×2 antes
  de la bilineal (evita escalones y moiré).
- **Filtro de composición** (`compositeTexture`, `:7966`): copia exacta si el mapa es la
  identidad; Catmull-Rom si la textura se compone casi a su escala (< 1,5 texeles/px), porque con
  grupos anidados cada nivel remuestrea el anterior y la bilineal acumula emborronado; bilineal en
  el resto. Solo se procesa el tramo de cada fila cuyas muestras pueden caer en la textura.

#### Estado heredado (commit b233f66)

Un formulario puede pintar con el color, el grosor, los guiones o la fuente de **quien lo llama**
(no los fija él). Antes la textura guardaba el dibujo con el estado de la primera llamada y las
demás salían con ese color. Ahora:

- `inheritsOf`/`inheritsCalc` (`:7713`, `:7726`) recorren el contenido con el `Lexer`, siguiendo
  `q`/`Q`, y calculan qué partes del estado (`Inh`, `:722`: relleno, trazo, grosor, remate, unión,
  inglete, guiones, fuente, texto) se **usan sin haberse fijado**, incluidos formularios llamados,
  máscaras suaves de sus `gs` e imágenes-máscara (que pintan con el color de relleno). Ante la
  duda, de más (`Inh.all`): solo cuesta aciertos de caché.
- `inheritedState` (`:7658`) hace un hash Wyhash de esas partes del estado actual. Devuelve 0 si
  todas están como al empezar una página y el formulario tiene recursos propios (una sola
  textura); `null` si se hereda un **patrón** (va anclado a la página: no se cachea).
- La huella entra en la clave (`key.st`), así que hay una textura por cada estado distinto.

Prueba: `test_contenido.zig:257` ("un grupo repetido toma el color, el grosor y los guiones de
cada llamada").

### Modelo de transparencia

#### Lienzo y fórmulas

El lienzo es **RGBA premultiplicado de 8 bits** (`Pixmap`, `canvas.zig:7`). La composición se
calcula en `f32` y se redondea al escribir. `compositeRow`/`compositeRowT` (`canvas.zig:220`,
`:280`) implementan la fórmula general de ISO 32000-1, 11.3.5–11.3.6 con colores sin
premultiplicar:

```
co = (1 − αb)·αs·Cs + (1 − αs)·αb·Cb + αs·αb·B(Cb, Cs)      (premultiplicado)
αo = αs + αb − αs·αb
```

Los 16 modos (`Blend`, `canvas.zig:97`): los separables con versión vectorial (`Normal Multiply
Screen Darken Lighten Difference Exclusion`), los demás separables escalares (`Overlay ColorDodge
ColorBurn HardLight SoftLight`) y los no separables (`Hue Saturation Color Luminosity`, con
`setLum`/`setSat`/`clipColor`). `Compatible` y cualquier nombre desconocido → Normal.
`compositePremul` (`:351`) hace lo mismo con la fuente premultiplicada en planos y una cobertura
por píxel, de ocho en ocho píxeles (texturas y grupos).

#### La página como grupo aislado

La página es un grupo aislado: su fondo es transparente y el papel se pone al final (ISO
32000-1, 11.4.7). Solo se nota si algo se mezcla con un modo en el que el blanco no es neutro: en
`Difference`, por ejemplo, pintar sobre el papel daría el color invertido. `pageBlends` decide si
hace falta; si no, se pinta directamente sobre el blanco, que es equivalente para Normal y
Multiply (commit ae08f2b; prueba `test_contenido.zig:354`).

El lienzo aparte pasa por las mismas rutas que el normal: `renderRect` llama `cv` al que toque y lo pone
en `page_pix` y `splat_dst`. En la 0.1.6 se apagaban la cola de tinta, `runStreamed` y el `Onion`, y con
un solo modo de mezcla en los recursos los contenidos enormes tardaban el triple y los de miles de
recortes anidados pasaban de un segundo a dos minutos (commit e294287). La prueba de `test_contenido.zig:569` exige que las dos formas
den la misma imagen, con el margen del redondeo a 8 bits.

#### Grupos no aislados

Con todo en Normal, un grupo no aislado da lo mismo que uno aislado (11.4.8). `needsBackdrop`
(`interp.zig:7585`, memoizado por formulario y recursos) mira si el contenido usa *de verdad* algún
`gs` con modo no Normal, él o los formularios no aislados que llama (y fuentes Type 3 con mezclas
en sus recursos). Solo entonces `drawGroupBackdrop` (`:7842`, commit 9a26827):

1. Copia el fondo (la zona del lienzo bajo el grupo) a un lienzo y dibuja el grupo encima.
2. Modo de composición Normal con peso `k` (ca × recorte × máscara suave): quitar la contribución
   del fondo y componer se reduce, en premultiplicado, a `k·Pn + (1 − k)·P0` (`lerpPremul`).
3. Otros modos: se dibuja el grupo **otra vez**, aislado y solo por su alfa (`alpha_only`), para
   tener αg; `removeBackdrop` (`canvas.zig:376`) aplica `C = Cn + (Cn − C0)·(α0/αg − α0)` y se
   compone como un grupo aislado.

#### Knockout (`/K true`)

`knockout.zig` (commit 82b1f83): cada elemento se compone con el **fondo inicial** del grupo, no
con lo que pintaron los anteriores:

```
C_i = (1 − fs)·C_{i−1} + αs·Cs + (fs − αs)·C_0
```

con `fs` la forma (cobertura) y `αs` la opacidad. Un elemento opaco sobre fondo transparente es la
composición Normal de siempre y se pinta directo. Los demás se pintan opacos en un lienzo de paso
(`Ko.elem`) y se combinan con `Merge` (`knockout.zig:367`); los que llevan transparencia propia
(grupos, mosaicos, imágenes con `/SMask`) se dibujan además **sin ninguna opacidad**
(`Renderer.shape_only`, `execShape`, `:346`) para conocer su forma, desactivando mientras tanto
las cachés de grupos y celdas (guardan la versión con opacidad). En un grupo no aislado con
mezclas, `C_0` es el fondo por píxel (`Ko.back`).

**Relleno y trazo como un solo objeto** (`B`, `B*`, `b`, `b*` y los modos de texto 2 y 6): con
transparencia es un grupo de knockout no aislado de dos elementos (11.7.4.4): donde se solapan solo
se ve el trazo sobre el fondo (`fillStroke`, `both`, `knockout.zig:128`, `:141`). `oneObject`
(`:121`) evita el coste cuando no se nota (trazo opaco Normal sin máscara, o `/AIS true` en modo
Normal). Un path gigante que ya salió por bloques se rehace entero (`wholePath`,
`interp.zig:5230`) salvo que ya vaya por acumuladores de trazo fino.

#### Máscaras suaves

- **Diferidas** (commit 768b8fe y `smaskFor`, `interp.zig:4003`): `gs /SMask` solo guarda
  `SmaskPend` (`:116`) con la matriz, los recursos y la región máxima (recorte ∩ lienzo) de ese
  momento. La máscara se dibuja al pintar el primer objeto que la necesita, solo en la zona que
  toca; si después hace falta otra zona, se dibuja la región entera. Como mucho dos veces.
- `makeSoftMask` (`:8160`): `/S /Luminosity` (por defecto) u `/Alpha`; `/BC` en el espacio del
  grupo de la máscara como fondo y como valor fuera de la caja; `/TR` como función de
  transferencia. Luminosidad = 0,3 R + 0,59 G + 0,11 B. El contenido se dibuja con **su propio**
  path y aristas (no los del relleno que la pide, que siguen en `Renderer`) y siempre con colores
  y opacidades, aunque se pida durante un dibujo "solo forma" o "solo alfa".
- **Atajo de sombreado** (`shadingMask`, `:8264`): si el grupo de la máscara solo es `[q] /nombre
  sh [Q]` (el degradado de fundido habitual) con matriz sin giro, se calcula la luminosidad
  directamente del sombreado sobre `BC`, por filas y en paralelo, sin lienzo intermedio.
- Si la máscara no se puede construir, el objeto se pinta **sin** máscara (`smaskFor` devuelve
  `null` y borra el pendiente).

#### `/AIS`, `shape_only`, `alpha_only`

`/AIS true` hace que `ca` y la máscara suave sean forma y no opacidad; solo cambia algo en grupos
de knockout (`GState.ais`, `knockout.element`). `shape_only` (dibujo de la forma de un elemento de
knockout) ignora `ca`, `CA` y máscaras. `alpha_only` (segunda pasada de un grupo no aislado) evita
la copia de fondo de los no aislados anidados.

#### Precisión numérica

El lienzo es de 8 bits, pero hay escapes en los sitios donde el redondeo se acumula:

| Caso | Precisión | Dónde |
|---|---|---|
| Composición de cada píxel | `f32`, redondeo único al escribir | `canvas.zig` |
| Puntos de trazo superpuestos | Acumulador `u16` por canal | `compositeSplatHi` (`interp.zig:3337`) |
| Guiones sub-píxel en la página | Bandas `f32`, redondeo único | `flushFloat` (`:2690`), `FloatSink` (`canvas.zig:700`) |
| Media de celdas de mosaico | Copia `f32` del lienzo (`fdata`) | `FillSink.span`, `tileAverage` |
| Lienzos de muestras 4×4 | Umbral ordenado Bayer en vez de redondeo | `compositeSolidDither` (`canvas.zig:765`) |
| Recorte incremental | 4×4 subpíxeles y color acumulado `u16` | `recorte.zig` |
| Máscaras (recorte, suave) | `u8` | `canvas.Mask` |

### Suavizado y la reducción 4×4

El suavizado normal es **analítico**: `raster.fill` en modo `.normal` calcula el área exacta
cubierta en cada píxel ([04-rasterizacion.md](04-rasterizacion.md)). Hay otros dos modos: `.solape` (nubes de piezas
finas, mide los solapes en la geometría) y `.center` (muestreo por centro de píxel, sin suavizar).

`.center` se usa cuando la media ya la hace otro: en los **lienzos de muestras** de los mosaicos
(`r.ss = SS_K = 4`, `interp.zig:1030`): el mosaico se dibuja a 4×4 muestras por píxel con
recortes binarios (copias contiguas sin costuras) y luego cada bloque de 4×4 se promedia con
`reduce4` (`:977`): suma con vectores de 64 × u16 cuatro píxeles a la vez y redondea `(s + 8) >>
4`, igual que la versión escalar. Para que la media de las 16 muestras no arrastre el redondeo de
cada una, los rellenos lisos de esos lienzos cuantizan cada muestra con un umbral ordenado según
su sitio dentro del píxel (`Pixmap.dither`, `BAYER4`). Los mosaicos con otros dentro se dibujan además en
hasta 16 pasadas con desplazamientos de submuestra en orden de Bayer (`TILE_ORDER`, `:1037`), con un
tope de trabajo contado (no de tiempo: el dibujo no puede depender de lo ocupada que esté la
máquina; `fillTilingSS`, `:6122`). El detalle de los mosaicos está en
[07-funciones-sombreados.md](07-funciones-sombreados.md).

`RedOut` (`:912`) escribe el resultado reducido a un pixmap pequeño o directamente al lienzo
cuando componer es copiar (`directOut`, `:6266`).

### Grabaciones de copias (`Recording`)

`Recording` (`interp.zig:54`) es una optimización de los mosaicos: la primera copia de celda
entera dentro del recorte se dibuja **grabando** sus rellenos lisos (aristas, regla, color, caja);
las demás copias interiores los repiten desplazados sin interpretar ni recortar
(`drawTileCopies`, `:5682`; `replay`, `:6002`). Cualquier cosa que no sea un relleno liso sobre el
mismo destino con el mismo recorte invalida la grabación (`recBad`, `fillWith`). Variantes:
grabación "en seco" en un lienzo aparte que se tira (`recordAside`, `:5842`), grabaciones
anidadas (`parent`), y en el lienzo virtual, copias como **referencias** a una grabación compartida
(`replayInst`, `:5957`) que los hilos despliegan al pintar (`drawItems`, `:2188`). Desactivable con
`ZPDF_NOREC`.

## Decisiones de diseño y tradeoffs

### 1. Interpretar desde los bytes en el camino normal; tokens solo donde se amortizan

- **Qué**: una página normal se ejecuta directamente con `runWindow` (léxico y ejecución
  intercalados). Los tokens compactos (`Tok`) se usan para contenidos repetidos (2.ª ejecución en
  adelante) y para contenidos enormes, donde la lectura la hacen otros hilos.
- **Alternativas**: tokenizar siempre (dos pasadas), o un *display list* por página.
- **Por qué**: tokenizar cuesta memoria (≈ 2,5 veces los bytes del bloque, `cstream.zig:30`) y
  una pasada extra; solo compensa si se reutiliza o si se hace en paralelo.
- **Coste**: dos caminos de ejecución que deben comportarse igual (`runWindow`/`opPlain` y
  `execTokens`/`fastOp`/`textFast`/`pathRun`). Cada atajo lleva el comentario "hace lo mismo que
  opK", pero la equivalencia es responsabilidad del desarrollador.

### 2. Claves de operador enteras y números convertidos en el léxico

- **Qué**: `opKey` empaqueta el operador en un `u32`; los números se convierten al leer (SWAR).
- **Alternativas**: comparar cadenas en el intérprete; una tabla hash de operadores.
- **Por qué**: el `switch` sobre enteros es una tabla de saltos; los operadores PDF tienen ≤ 3
  letras. En los contenidos enormes la conversión de números domina.
- **Coste**: palabras de más de 3 letras se confunden en `0xFF` (no hay operadores así, se
  ignoran). `fastNum` solo acepta hasta 15 cifras; con más, camino general.

### 3. Rachas de trazado y plantillas a cambio de complejidad

- **Qué**: el lector construye directamente los paths de rachas largas y reconoce registros
  repetidos por plantilla.
- **Alternativas**: un lector más rápido sin semántica.
- **Por qué**: en "abismo" (millones de polígonos) el coste por operador es lo que importa
  (commit 3d15d7b: 378 → 342 ms a 1000 px).
- **Coste**: el lector conoce parte de la semántica (qué operadores son de trazado, puntos
  limpios) y `appendRun` tiene que reproducir los cortes por bloques de `bigpath` exactamente.
  Cualquier cambio en `bigpath.SPILL_PTS` o en `Path.moveTo` debe reflejarse en `lexPathRun` y
  `appendRun`.

### 4. Path y aristas en el `Renderer`, no en cada `Ctx`

- **Qué**: `r.path` y `r.edges` son únicos y los usan todos los contextos.
- **Por qué**: se reutiliza su memoria entre millones de operadores sin reservar.
- **Coste**: todo lo que ejecuta contenido anidado *en mitad de un relleno* debe guardarlos y
  restaurarlos: los patrones (`fillEdges`, `:5529`) y las máscaras suaves (`makeSoftMask`,
  `:8208`). El commit 768b8fe corrigió precisamente que la máscara salía con el objeto añadido.

### 5. Recorte en tres capas (caja, semiplanos, máscara u8 compartida)

- **Qué**: caja entera siempre; semiplanos para rectángulos; máscara solo para lo demás, compartida
  por contador de referencias.
- **Alternativas**: una máscara por recorte siempre; recorte geométrico de los polígonos.
- **Por qué**: los BBox de formularios y celdas son rectángulos; recortar sus aristas (o filtrar
  filas con `PlaneSink`) es más barato que una máscara del tamaño de la zona. Compartir las
  máscaras hace `q` gratis.
- **Coste**: hay que convertir los semiplanos en máscara (`flushCvx`) antes de todo lo que no va
  por aristas, y el muestreo por centro de esa conversión no es idéntico al de una máscara
  suavizada. Las máscaras u8 encadenadas pierden precisión en los bordes (lo que motivó el
  recorte incremental).

### 6. Recorte incremental (`Onion`) con lista blanca de operadores

- **Qué**: los recortes que solo encogen con rellenos opacos entre ellos se llevan con subpíxeles
  exactos; el estado sobrevive a los operadores que no pintan.
- **Por qué**: precisión (la multiplicación de máscaras u8 colapsa los bordes) y velocidad (18×
  más rápido a 992 px tras arreglar la cobertura de un fondo que acaba en el borde, commit
  3b25c87).
- **Coste**: muchas condiciones de entrada (`onionPaintOk`), una lista de operadores que hay que
  mantener (`keepsClip`) y una barrera más. Si se añade un operador que escribe en el lienzo y no
  se excluye de la lista, el resultado será incorrecto.

### 7. El lienzo perezoso con barreras explícitas

- **Qué**: blanco, tinta diminuta, rellenos de lienzos de muestras y recorte incremental se
  difieren y se vacían en paralelo.
- **Alternativas**: pintar en el acto (simple, sin barreras) o un *display list* completo
  reproducido por bandas.
- **Por qué**: el texto diminuto y los polígonos de un píxel son millones de escrituras pequeñas
  y dispersas; agrupadas se componen en paralelo por casillas. Un *display list* completo
  duplicaría memoria y obligaría a reproducir todo el estado.
- **Coste**: un **invariante frágil**: toda escritura o lectura del lienzo por otra vía debe pasar
  por la barrera adecuada. Los fallos son carreras intermitentes (commits 6892104 y 3338ac4: el
  recorte incremental escribía el lienzo sin esperar al blanco). Las pruebas repiten estos casos
  muchas veces (`test_contenido.zig:207`).

### 8. Blanco inicial en el pool

- **Qué**: el `memset` de 4 MB va en tareas sueltas mientras el hilo de la página descomprime e
  interpreta.
- **Por qué**: en páginas de pocos ms las faltas de página son una parte apreciable.
- **Coste**: `canvasReady` en cada camino que toca el lienzo; las listas de "operadores que no
  tocan el lienzo" de `opPlain`.

### 9. Paralelismo de datos más especulación, sin bandas de contenido

- **Qué**: cada operación costosa se reparte por bandas; los contenidos enormes se interpretan
  por trozos especulativos con el estado previsto, verificado en orden.
- **Alternativas**: (a) dividir la página en bandas y reinterpretar todo el contenido en cada una
  (multiplica la interpretación por el número de bandas); (b) construir una lista de visualización
  y repartir su rasterizado (memoria y doble pasada).
- **Por qué**: la mayoría de páginas pasan su tiempo en pocas operaciones grandes (rellenos,
  composición de grupos, imágenes) que se reparten bien; los contenidos enormes de operadores
  sencillos tienen estado casi constante y la predicción acierta.
- **Coste**: `ppar` solo sabe hacer operadores sencillos y se rinde ante `q`, `Q`, `cm`, `gs`,
  recortes o XObjects; un trozo mal previsto se reejecuta en serie (trabajo tirado). La
  complejidad (dos intérpretes, `W` y `Ctx`, que deben coincidir bit a bit) es alta y ha tenido
  carreras (commit 01af06f).

### 10. Resultado idéntico bit a bit con independencia de los hilos

- **Qué**: bandas que recorren todas las aristas (`fillRows`), colas compuestas en orden por
  casilla, tandas de tinta cortadas donde se cortarían en serie, tope de trabajo contado en vez
  de tiempo.
- **Por qué**: reproducibilidad (CI, comparación con referencia, depuración).
- **Coste**: renuncia a algunas optimizaciones (p. ej. componer la tinta fuera de orden o
  recortar aristas por banda). La única excepción documentada es la caché de grupos: la primera
  copia de un grupo se dibuja directa y las demás desde la textura, con bordes no idénticos
  (`test_contenido.zig:15`).

### 11. Página aislada solo cuando se nota

- **Qué**: `pageBlends` decide si la página necesita un lienzo transparente aparte.
- **Alternativas**: tratar siempre la página como grupo aislado (lo que dice la norma) o nunca.
- **Por qué**: casi ninguna página usa modos en los que el blanco no es neutro; dibujar sobre el
  blanco ahorra ese lienzo y permite escribir directamente en el búfer del llamador.
- **Coste**: un análisis de recursos por página (memoizado por diccionario) que mira los recursos, no
  el uso real; y en las páginas aisladas, un lienzo más y una composición final. Todo lo que escriba en
  el lienzo de la página tiene que llevar bien el alfa, no solo el color.

### 12. Grupos no aislados: análisis estático y doble dibujo

- **Qué**: `needsBackdrop` mira si el contenido usa mezclas; solo entonces se copia el fondo. En
  modo Normal basta una interpolación; en otros modos el grupo se dibuja dos veces.
- **Por qué**: lo habitual (todo Normal) sigue por el camino rápido, con caché de texturas y los
  mismos píxeles de antes (commit 9a26827).
- **Coste**: doble dibujo y lectura del lienzo (que obliga a vaciar todo lo diferido) en los
  grupos que de verdad mezclan; las fuentes Type 3 se cuentan por sus recursos, sin mirar qué
  glifos los usan.

### 13. Caché de texturas por escala cuantizada, activada al segundo uso

- **Qué**: una textura por (objeto, escala en pasos de 2^¼, estado heredado), sobremuestreada
  hasta 2×, con pirámide prefiltrada y bicúbica.
- **Alternativas**: dibujar siempre directo; cachear por escala exacta; cachear vectorialmente.
- **Por qué**: los documentos repiten logotipos, sellos y símbolos de mapa miles de veces; la
  cuantización hace que escalas casi iguales compartan textura.
- **Coste**: memoria que **no se libera hasta destruir el `Renderer`** (no hay expulsión entre
  páginas; el visor recicla el `Renderer`); remuestreo (aunque mitigado); la primera copia difiere
  ligeramente de las siguientes; formularios que heredan un patrón no se cachean nunca.

### 14. Huella del estado heredado, conservadora

- **Qué**: análisis léxico de qué partes del estado usa un formulario sin fijarlas; hash de esas
  partes en la clave.
- **Alternativas**: no cachear formularios sin recursos o que pinten sin fijar color; cachear
  siempre con el estado completo (casi ningún acierto).
- **Por qué**: correcto (commit b233f66) sin perder los aciertos de los grupos que fijan todo.
- **Coste**: un recorrido extra del contenido (memoizado); ante cualquier duda (nombres con `#`
  que no se pueden decodificar, pila de `q` > 64) se asume que hereda todo.

### 15. Protección contra recursión por lista de activos

- **Qué**: un formulario o mosaico no se dibuja si ya se está dibujando más afuera; además
  profundidad 48 y 2²⁰ formularios por página.
- **Alternativas**: solo profundidad (2ⁿ dibujos), solo contador global.
- **Por qué**: la norma lo prohíbe y los ficheros malintencionados lo explotan (commits f12b135,
  7cd9e57).
- **Coste**: lista lineal de hasta 128 (despreciable); un contenido que la norma prohíbe se
  dibuja "a medias" (sin la parte recursiva), no se rechaza.

### 16. Máscaras suaves diferidas y por región

- **Qué**: se dibujan al primer uso y solo donde hacen falta (dos veces como mucho).
- **Por qué**: muchos `gs` con máscara se fijan y no pintan nada, o pintan un objeto pequeño
  dentro de una máscara de página entera.
- **Coste**: la región y la matriz se fijan al hacer `gs` (correcto según la norma); si la segunda
  petición sale de la primera zona se dibuja la región entera además de la parcial ya hecha.

### 17. Knockout con pasada de forma

- **Qué**: los elementos con transparencia propia se dibujan una vez más sin opacidad para tener
  la forma.
- **Alternativas**: llevar canales separados de forma y opacidad en todo el rasterizador.
- **Por qué**: knockout es raro; no penaliza el camino común.
- **Coste**: doble dibujo de esos elementos, cachés desactivadas durante la pasada de forma, y
  dos lienzos de paso del tamaño del grupo (o de la región con `tight`).

### 18. 8 bits con escapes puntuales

- **Qué**: lienzo de 8 bits; coma flotante, 16 bits o umbral ordenado solo donde el redondeo se
  acumula visiblemente.
- **Alternativas**: lienzo de 16 bits o `f32` completo.
- **Por qué**: memoria y ancho de banda (4 bytes/píxel frente a 8 o 16) y composición final
  directa en el búfer RGBA del llamador.
- **Coste**: cada caso de acumulación (puntos, guiones, medias de celda, mosaicos) se trata
  aparte; un caso nuevo de muchas capas casi transparentes puede estancarse en 8 bits.

### 19. Trazos sin grosor mínimo

- **Qué**: un trazo más fino que el píxel deja la tinta de su área (`strokeWidth`), por
  `thinStroke`, `strokeTiny` o splats.
- **Alternativas**: el "hairline" de muchos lectores (mínimo un píxel o 1/25 de píxel).
- **Por qué**: al sumarse muchos, el contenido muy reducido salía más oscuro (commit 7939581).
- **Coste**: las líneas de grosor 0 o casi 0 pueden verse más claras que en otros lectores.

### 20. Tolerancia a errores por operador

- **Qué**: un operador que falla se registra con `dbg` y se sigue; solo se propagan
  `OutOfMemory` y `Cancelled`.
- **Por qué**: los PDF reales están llenos de contenidos dañados; dibujar lo que se pueda es más
  útil que fallar la página.
- **Coste**: errores silenciosos salvo con `ZPDF_DEBUG`.

## Límites conocidos, casos no soportados y robustez

### Qué se ignora o tolera dentro de una página

| Situación | Comportamiento | Referencia |
|---|---|---|
| Operador que devuelve error (no OOM) | Se registra (`ZPDF_DEBUG`) y se sigue | `runWindow` `:4241`, `execTokens` `:4315` |
| Operador desconocido o de más de 3 letras | Se ignora | `opPlain` `:4702`, `:4901` |
| Faltan operandos | Valen 0; operadores con mínimo (`cm`, `d`, `Tm`, `"`…) no hacen nada | `numBack`, `:4729` |
| Más de 48 operandos | Se descarta el más antiguo | `push` `:4042` |
| Array o diccionario mal formado | Se descartan los operandos y se avanza | `:4196` |
| Imagen en línea dañada | Se ignora | `:4239` |
| Recurso que no existe (`gs`, `Do`, `sh`, `Tf`, patrón) | No hace nada | `resource` `:4104` |
| `Q` sin `q` | No hace nada; `q` sin `Q` se descarta al terminar el `Ctx` | `popState`, `finish` |
| Stream de contenido que no se decodifica | Contenido vacío (o se salta el trozo del array) | `getContent` `:3428`, `:3727` |
| Flujo Flate cortado | Se ejecuta lo que se descomprimió | commit 89317ad, `cstream.zig:230` |
| Fuente, sombreado o función que no cargan | El texto o el objeto no se pinta | `getFont` `:3498`, `getShading` `:1583` |
| Máscara suave que no se construye | El objeto se pinta sin máscara | `smaskFor` `:4013` |
| Textura de grupo que no se puede crear | Se dibuja directo siempre | `drawGroup` `:7476` |
| Matriz no finita en formulario o anotación | No se dibuja | `:7286`, `:3833` |
| El estado cambia a mitad de un path gigante | Se pinta con el estado del principio | `paintBig` `:5274` |
| Anotación que falla | Las demás se dibujan | `drawAnnots` `:3796` |
| Cancelación (`r.cancel`) | Se comprueba cada 1 024 operadores; `error.Cancelled` | `checkCancel` `:4126` |

La API en C devuelve `ERR_MEM` con `OutOfMemory` y `ERR_RENDER` con otro error (`capi.zig:188`);
el visor, si `renderRect` falla, reintenta con `renderRegion`, que ignora los errores del contenido
y conserva lo ya dibujado (`viewer/engine.zig:464`).

### Topes

| Tope | Valor | Dónde |
|---|---|---|
| Profundidad de formularios / máscaras | 48 | `drawForm` `:7275`, `makeSoftMask` `:8196` |
| Objetos activos (formularios y mosaicos anidados) | 128 | `active` `:1454` |
| Formularios dibujados por página | 2²⁰ | `MAX_FORMS` `:853` |
| Profundidad de Type 3 | 4 | `text.zig:1221` |
| Operandos por operador | 48 | `MAXARGS` `:3839` |
| Semiplanos de recorte convexo | 32 | `Cvx` `:158` |
| Textura de grupo | 4096 × 4096 | `buildTexture` `:7934` |
| Stream de contenido decodificado (`getContent`) | 256 MB | `:3428` |
| Contenido cacheado como tokens | 16 B – 16 MB | `runCached` `:4138` |
| Recorte incremental | máscara ≤ 16 M px, ≤ 20 000 aristas | `onionPaintOk` `:6800`, `recorte.MAX_CLIP_EDGES` |
| Acumulador de 16 bits de la cola de tinta | lienzo ≤ 4 M px | `beginSplatHi` `:3028` |
| Rellenos aplazados | 4 M aristas (vaciado), 32 MB en lienzo virtual | `deferredGrew` `:1620` |
| Texturas de celda de mosaico | 256 MB | `pattern.zig:121` |
| Bombas de inflate en cstream | > 32 MB y > 200 × lo leído (64 MB con symflate) | `cstream.zig:236`, `:180` |
| Resto sin operador en cstream | 1 MB → modo bruto | `cstream.zig:429` |
| Análisis: `pageBlends`, `needsBackdrop`/`inheritsOf`, `countFree` | 16, 48, 64 niveles | `:3754`, `:7586`, `:7714`, `:7323` |

### No soportado (según el código leído)

- **Sobreimpresión** (`/OP`, `/op`, `/OPM`), **funciones de transferencia** y **semitonos** del
  estado gráfico (`/TR`, `/TR2`, `/HT`), `/BG`, `/UCR`, `/SA`, `/TK`: `applyExtGState` no los lee.
  (`/TR` sí se usa dentro de las máscaras suaves.)
- `ri` (intento de reproducción) e `i` (planitud): se ignoran.
- **Espacio de color del grupo** (`/Group /CS`): la composición se hace siempre en RGB de
  dispositivo; `/CS` solo se usa para interpretar `/BC` de las máscaras suaves (`:8182`).
- Expresiones de visibilidad `/VE` de los `OCMD`: solo se usan las políticas `/P`.
- Anotaciones sin `/AP`, y las `Popup`: no se dibujan.

## Rendimiento

### Datos de los commits

- Contenidos enormes ("abismo", millones de polígonos y textos sub-píxel) a 1000 px: 378 → 342 ms
  con todos los núcleos tras las rachas de trazado en los lectores (commit 3d15d7b).
- Recortes anidados a 992 px: 18 veces más rápidos al reconocer que un fondo que acaba justo en el
  borde cubre la zona (commit 3b25c87; prueba `interp.zig:9051`).
- Reutilizar la memoria de trabajo por hilo en los rellenos por bandas ahorró ~4 ms de faltas de
  página en un fondo de página a 4000 px (commit a530792).

### Umbrales de reparto

| Decisión | Umbral |
|---|---|
| Contenido por cstream | ≥ 2 MB comprimidos, sin cifrado, página no aislada |
| Inflate paralelo de trozos de `/Contents` | 2–16 trozos Flate simples, ≥ 16 KB |
| `symflate` en cstream | flujo Flate ≥ 16 MB |
| `ppar` | ≥ 1 024 tokens en la ventana, ≥ 3 trozos, ≥ 2 hilos; resúmenes en paralelo desde 8 192 tokens |
| Rachas de trazado | 32 operadores seguidos |
| Relleno por bandas | ≥ 128 K px y ≤ 256 aristas (área real grande), o > 256 aristas con zona ≥ 64 K px y ≥ 64 px por arista |
| Lote aplazado en otro hilo | > 65 536 aristas y > 2 hilos |
| Cola de tinta | 32 768 de peso por lote |
| Composición de textura en paralelo | > 8 192 px (2 048 con bicúbica) |
| Máscara de sombreado en paralelo | ≥ 16 384 px |

### Perfilado

Con `ZPDF_PROF`, `prof_ns` acumula tiempo por categoría (`PROF_NAMES`, `interp.zig:855`:
`media, ss, estampar, texto, relleno, mascara, trazo, decodificar, cvx/grupo-init,
aplazar/componer, textura-grupo, patron`) y `qstat` las cuentas de la cola de tinta; los imprime
`zpdf-arena` (`src/arena.zig:122`). `cstream` imprime espera, ejecución, relecturas y adelantos
fallidos; `bigpath` y los mosaicos sus propias cifras. El reloj solo se lee con `ZPDF_PROF` o
`ZPDF_DEBUG` (`tnow`, `:848`): en los caminos de cada relleno no es gratis.

## Opciones y variables de entorno

Se leen una vez por proceso (`readEnv`, `interp.zig:832`) o al crear el `Renderer`
(`Renderer.init`, `:1496`).

| Variable | Efecto |
|---|---|
| `ZPDF_PROF` | Perfiles de tiempo y contadores (véase arriba). |
| `ZPDF_DEBUG` | Mensajes `zpdf: …` por stderr: operadores que fallan, rellenos lentos (> 2 ms), sombreados, anotaciones, paths gigantes anómalos. |
| `ZPDF_NOPPAR` | Sin reparto especulativo (`ppar`) ni ejecución adelantada; la referencia en serie de las pruebas. |
| `ZPDF_NOCACHE` | Sin caché de texturas de grupos. |
| `ZPDF_NODEFER` | Sin rellenos aplazados ni aplazamiento perezoso, **y sin el reparto por bandas de `fillWith`** (`:6750`). |
| `ZPDF_NOREC` | Sin grabación y repetición de copias de mosaico. |
| `ZPDF_NOSS` | Mosaicos sin lienzo de muestras 4×4. |
| `ZPDF_TEX` | Fuerza la vía de textura para celdas pequeñas dentro de mosaicos por muestras (`:5621`; experimental). |
| `ZPDF_AVGK` | Multiplicador del umbral por debajo del cual una celda se pinta con su color medio (`:5606`). |
| `ZPDF_LEXONLY` | Lee los contenidos sin ejecutar los operadores (mide el coste del léxico). |
| `ZPDF_THREADS` | Número de hilos del pool ([01-arquitectura.md](01-arquitectura.md)). |

## Cómo depurar y puntos de extensión

### Depurar

- **Comparar serie y paralelo**: `ZPDF_NOPPAR=1` frente a sin ella; si difieren, el fallo está en
  `ppar`/`cstream` (estado previsto, `W.exec` frente a `opPlain`, entrega de tinta). El patrón de
  `test_contenido.zig` (`Doc.check`, `:49`) genera un PDF mínimo con un contenido y compara.
- **Aislar optimizaciones**: `ZPDF_NOCACHE`, `ZPDF_NODEFER`, `ZPDF_NOREC`, `ZPDF_NOSS` desactivan
  una a una las capas que más cambian el camino de pintado.
- **Carreras**: `zig build -Dtsan=true` compila con ThreadSanitizer (`build.zig:56`); las pruebas de
  carreras se repiten muchas veces porque dependen del momento.
- **Lienzo con zonas sin blanco o tinta que falta**: casi siempre una barrera olvidada
  (`canvasReady`, `flushSplats`, `flushDeferred`, `onionEnd`, `recBad`).
- **Grupos repetidos con colores equivocados**: revisar `inheritsCalc` (operadores que fijan o
  usan estado) y `inheritedState`.
- CLI: `zpdf render FICHERO.pdf PAGINA SALIDA.ppm [LADO_PX]` (`src/main.zig:9`).

### Extender

- **Nuevo operador**: añadirlo a `opPlain` (`:4724`) y decidir en qué listas de barreras va
  (`keepsClip`, las de `:4712`, `:4717`, `:4720`). Si pinta, debe pasar por `fillWith` o llamar a
  `preDirect` y `recBad`. Si cambia estado, tenerlo en cuenta en `inheritsCalc` (caché de grupos),
  en `ppar.summarize`/`W.stateOp` (si no, el resumen lo considerará opaco o, peor, lo ignorará) y,
  si es frecuente, en `fastOp`.
- **Nueva clave de `ExtGState`**: `applyExtGState` (`:4907`), y en `knockout`/`shape_only` si
  afecta a la opacidad.
- **Nuevo destino de pintura**: implementar `canFull`, `spanFull`, `span` como `FillSink`
  (`canvas.zig:585`).
- **Nuevo modo de fusión**: `Blend` y `sepBlend`/`nonSep` en `canvas.zig`, y sus versiones
  vectoriales (`sepBlendV`, `sepBlend8`) para que coincidan bit a bit.
- **Nueva cola diferida**: añadir su barrera a `preDirect` y a las listas de `opPlain`.

## Glosario

| Término | Significado |
|---|---|
| **Barrera** | Llamada que vacía o espera lo diferido sobre un lienzo antes de leerlo o escribirlo por otra vía (`preDirect`, `canvasReady`, `flushSplats`, `flushDeferred`, `onionEnd`). |
| **Splat** | Tinta de un objeto menor que un píxel, como cuatro alfas sobre un bloque de 2×2 píxeles. |
| **Cola de tinta** | Lista de splats y rellenos pequeños que se compone en paralelo por casillas. |
| **Racha de trazado** | ≥ 32 operadores de trazado seguidos que el lector convierte en un path ya construido. |
| **Registro / plantilla** | Secuencia de operadores entre dos pinturas; su forma aprendida para reconocer repeticiones. |
| **Punto limpio** | Posición tras un operador de pintado o `ET`: path vacío, fuera de un objeto de texto. |
| **Ejecución adelantada** | Ejecución de un bloque por su lector con un estado supuesto, adoptada si acierta. |
| **Lienzo de muestras** | Lienzo con 4×4 muestras por píxel (mosaicos), reducido luego con `reduce4`. |
| **Lienzo virtual** | Lienzo de muestras sin memoria: todo se aplaza y se pinta por bandas reduciendo. |
| **Recorte incremental (Onion)** | Recortes que solo encogen, llevados con subpíxeles exactos (`recorte.zig`). |
| **Grupo aislado / no aislado** | Grupo de transparencia cuyo fondo inicial es transparente / lo que hay debajo. |
| **Knockout** | Grupo en el que cada elemento se compone con el fondo inicial, no con los anteriores. |
| **Huella de estado heredado** | Hash de las partes del estado de quien llama que usa un formulario; parte de la clave de su textura. |
