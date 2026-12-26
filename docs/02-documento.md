# 02 · Lectura del documento

> Capítulo de referencia sobre cómo zpdf convierte los bytes de un fichero PDF en objetos, páginas
> y streams decodificados: análisis léxico y sintáctico, tabla xref, object streams, reparación de
> ficheros rotos, cifrado, filtros y descompresión Deflate (secuencial, paralela y en dos etapas).
>
> Capítulos relacionados: [01-arquitectura.md](01-arquitectura.md) (API, hilos, memoria), [03-interprete.md](03-interprete.md)
> (intérprete de contenidos, que consume los streams que aquí se decodifican), [06-imagenes-color.md](06-imagenes-color.md)
> (decodificadores DCT/JPX/JBIG2/CCITT), [07-funciones-sombreados.md](07-funciones-sombreados.md), [09-pruebas-ci.md](09-pruebas-ci.md). Si el nombre
> exacto de un fichero de capítulo difiere, búsquese por su número.

---

## 1. Propósito y alcance

Esta capa es la base de todo lo demás: el intérprete, el rasterizador, la extracción de texto y el
visor solo ven `Obj`, `Dict`, `Stream` y `PageInfo`, y piden bytes decodificados con
`Doc.decodeStream*`. Sus objetivos de diseño, que se repiten en todo el código, son:

1. **Abrir casi cualquier cosa.** Un PDF con la xref rota, desplazamientos contados desde otro
   origen, miles de `trailer` corruptos, un `/Pages` que apunta a una página o un Deflate sin
   bloque final debe abrirse y dar lo que se pueda. Casi ninguna función de lectura devuelve error:
   `resolve` "nunca falla" y da `.null` (`src/doc.zig:699`).
2. **Ficheros gigantes con memoria acotada.** Xref de decenas de millones de objetos, árboles de
   páginas degenerados con millones de nodos, streams de cientos de MB. De ahí la tabla xref de
   32 bits, la xref en flujo, el índice de páginas en paralelo y el inflate paralelo con memoria en
   vuelo limitada.
3. **Sin dependencias.** Deflate, LZW, ASCII85, RC4, el manejador de seguridad estándar: todo es
   código propio (solo se usan los primitivos criptográficos de `std.crypto`: MD5, SHA-2, AES).
4. **Copia cero cuando se puede.** El fichero se proyecta en memoria (`mmap`/`MapViewOfFile`) y
   los nombres, los datos crudos de los streams y las tablas leídas son *slices* sobre esa
   proyección.

Fuera de alcance de este capítulo: cómo se interpretan los operadores de contenido (03), cómo se
decodifican las imágenes (06) y la API pública y el modelo de hilos en general (01).

---

## 2. Mapa de ficheros

| Fichero | Líneas | Responsabilidad |
|---|---:|---|
| `src/syntax.zig` | 581 | Modelo de objetos (`Obj`, `Dict`, `Ref`, `Stream`), clases de caracteres, números, analizador léxico (`Lexer`), decodificación de cadenas/nombres y analizador de objetos (`Parser`). |
| `src/doc.zig` | 2583 | `Doc`: apertura, `startxref`, xref clásica y por streams (también en flujo y en paralelo), cadenas `/Prev`, ficheros híbridos, object streams, caché de objetos, reparación (`reconstruct`), preparación del cifrado, cadena de filtros, árbol de páginas (descenso por `/Count` e índice plano paralelo), herencia de atributos. |
| `src/crypt.zig` | 436 | Manejador de seguridad estándar: RC4 40–128 bits, AES-128 (AESV2), AES-256 (AESV3, R5/R6), filtros de cifrado con nombre (`/CF`), adjuntos (`/EFF`), modo "bloqueado". |
| `src/filters.zig` | 375 | Filtros no gráficos: ASCII85, ASCIIHex, RunLength, LZW, predictores TIFF y PNG, y la puerta de entrada a Flate (secuencial o paralelo). |
| `src/inflate.zig` | 1362 | Inflate (RFC 1951) propio: tablas de Huffman de consulta directa con pares de literales, camino rápido sin comprobaciones, salida genérica `u8`/`u16`, reanudable; descodificación de símbolos sin aplicar (base de `symflate`). |
| `src/pinflate.zig` | 1055 | Inflate paralelo para flujos enormes: búsqueda de inicios de bloque, descompresión especulativa con marcadores, anillo de casillas, encadenado de ventanas, entrega ordenada o desordenada. |
| `src/symflate.zig` | 262 | Inflate "en dos etapas": símbolos descodificados en paralelo y aplicados en serie directamente en los búferes del consumidor (contenidos de página enormes). |
| `src/dbg_inflate.zig` | 48 | Herramienta `dbg-inflate`: mide MB/s del inflate secuencial o paralelo sobre un trozo de un fichero. |
| `src/testdata/chunks.z`, `chunks.bin` | — | Flujo zlib de 248 KB y su salida de 472 KB, usados por las pruebas de `inflate`, `pinflate`, `symflate` y `filters`. |

Dependencias auxiliares que aparecen a menudo: `platform.zig` (fichero proyectado,
`releasePages`), `parallel.zig` (pool de hilos, `forEach`, `forEachWorker`), `heap.zig`
(asignadores `gpa` y `page`).

---

## 3. Cómo funciona

### 3.1 Vista general de la apertura

```mermaid
flowchart TD
    A[openFile / openMemory] --> B[MappedFile: mmap o copia]
    B --> C{"%PDF- en el 1er KB?"}
    C -- "en 1 MB no" --> X[Error.NotPdf]
    C -- sí --> D[findStartxref: últimos 2K..1M]
    D --> E[loadXrefChain: secciones + /XRefStm + /Prev]
    E -- ok --> F[setupCrypt]
    F --> G{rootValid?}
    E -- falla --> R[reconstruct]
    G -- no --> R
    R --> H[setupCrypt]
    G -- sí --> H
    H --> I[initPages: /Count o índice]
    I --> J[Doc listo; opening=false]
```

Código: `Doc.load` (`src/doc.zig:182-205`). Puntos finos:

- `base` es la posición de `%PDF-` si está en los primeros 1024 bytes; de ahí se copia la versión
  (`"1.7"` por omisión). Si `%PDF-` no aparece en el primer KB pero sí en el primer MB, el fichero
  se acepta con `base = 0` y versión por omisión; si no aparece en el primer MB → `Error.NotPdf`
  (`src/doc.zig:185-191`).
- El cifrado se prepara **antes** de comprobar el catálogo (`src/doc.zig:196-197`): el catálogo o
  el árbol de páginas pueden ir en object streams cifrados (commit 496564e).
- `initPages` puede fallar con `Error.Damaged` si no hay `/Pages`; eso aborta la apertura.

### 3.2 Modelo de objetos (`src/syntax.zig`)

```zig
pub const Ref = struct { num: u32, gen: u16 = 0 };                  // syntax.zig:4
pub const Entry = struct { key: []const u8, val: Obj };             // syntax.zig:12
pub const Dict = struct { entries: []const Entry = &.{} };          // syntax.zig:14
pub const Stream = struct { dict: Dict, raw: []const u8, ref: Ref }; // syntax.zig:28
pub const Obj = union(enum) {                                       // syntax.zig:36
    null, boolean: bool, int: i64, real: f64,
    name: []const u8, string: []const u8,
    array: []const Obj, dict: Dict, ref: Ref, stream: *const Stream,
};
```

Características:

- **`Dict` es un vector de pares, no una tabla hash.** `get` hace búsqueda lineal comparando
  claves (`src/syntax.zig:17-22`); con claves duplicadas gana la primera. Las entradas cuyo valor
  es `null` se omiten al analizar (`src/syntax.zig:538`), lo que coincide con la semántica PDF
  ("una clave con valor null equivale a no tenerla").
- **`Stream` va por puntero** (`*const Stream`) para que `Obj` no crezca: el `Stream` (diccionario
  + datos crudos + `Ref`) se reserva en la arena del documento.
- **`raw` es copia cero:** apunta a la proyección del fichero (`src/doc.zig:803`). El `ref` se
  guarda porque el descifrado por objeto necesita número y generación.
- **Nombres:** el léxico devuelve el nombre crudo; `decodeName` solo reserva memoria si contiene
  `#` (`src/syntax.zig:411-433`). Casi todos los nombres son *slices* de la proyección.
- **Cadenas:** siempre se decodifican a la arena (escapes de literales, pares hexadecimales; un
  dígito hexadecimal suelto final vale `h0`), y, si el objeto está cifrado, se descifran en el
  sitio con una retrollamada (`decrypt_fn`, `src/syntax.zig:443-455`).
- Accesores tolerantes: `asNum` acepta enteros y reales; `asInt` redondea reales finitos con
  |r| < 9e18 (`src/syntax.zig:48-61`); `getDict` acepta también un stream (su diccionario).

**Coste en memoria (64 bits).** Por las reglas de disposición de Zig (no medido con el
compilador en esta redacción): `Obj` ocupa 24 bytes (carga máxima de 16 —un *slice*— más la
etiqueta, alineado a 8); `Entry` 40 bytes (clave de 16 + `Obj`); `Ref` 8; `Stream` 40. Un
diccionario de página típico con 6 claves cuesta unos 240 bytes de entradas más las cadenas que
no sean copia cero. Todo se reserva en `Doc.arena_state` y **no se libera hasta `close`**.

#### Analizador léxico

`Lexer` (`src/syntax.zig:213-335`) trabaja sobre un *slice* y una posición; no reserva memoria.
Usa una tabla de clases de 256 entradas (espacio, delimitador, regular; `src/syntax.zig:107-112`).
Tokens: enteros, reales, nombre, cadena literal (cruda, con paréntesis equilibrados y escapes
saltados), cadena hexadecimal (cruda), `[ ] << >> { }` y palabra clave. Detalles de tolerancia:

- Un `)` o `>` suelto se devuelve como palabra clave de un carácter, no como error.
- Una cadena sin cerrar llega hasta el final del búfer.
- `peek` guarda y restaura la posición (es barato porque el léxico no tiene más estado).

#### Números

`parseNumber` (`src/syntax.zig:133-193`) es rápido y exacto: acumula hasta 19 dígitos
significativos en un `u64` y hace **una sola división** por una potencia de 10 exacta (`1e0..1e22`)
si la mantisa cabe en 53 bits; si no, limpia la cadena y usa `std.fmt.parseFloat` (redondeo
correcto). Tolerancias deliberadas, todas vistas en ficheros reales:

- signos repetidos (`+-5`, `--5`): se alternan;
- `0-1`: se ignora desde el segundo signo;
- un signo suelto vale 0 (`(v)-(e)` en un `TJ`; commit 07da8b1);
- `.` sola vale 0.0; sin exponente (PDF no los tiene).

#### Analizador de objetos

`Parser` (`src/syntax.zig:439-563`) construye `Obj` recursivamente:

- **Referencias** `n g R` por adelantamiento de dos tokens con vuelta atrás si no hay `R`
  (`src/syntax.zig:465-479`); `num` se satura a `u32` y `gen` a 65535.
- **Profundidad** máxima 200 de arrays/diccionarios anidados → `ParseError.TooDeep`.
- **Recuperación:** un array o diccionario sin cerrar termina al ver `endobj`, `stream`, `>>`
  (en arrays) o el final, y deja la posición antes de la palabra clave para que el llamador la
  vea. Claves que no son nombres y basura se ignoran.

### 3.3 La tabla xref compacta

La xref es una tabla indexada por número de objeto con **una palabra por objeto**
(`src/doc.zig:19-49`):

| Valor `v` | Significado |
|---|---|
| `0` | libre o ausente |
| impar | en el fichero, desplazamiento `v >> 1` |
| par ≠ 0 | dentro del object stream nº `(v >> 1) - 1` |

```zig
inline fn xFile(off: u64) u64 { return (off << 1) | 1; }     // doc.zig:26
inline fn xStm(stm: u64) u64 { return (stm + 1) << 1; }      // doc.zig:29
```

`XrefTab` guarda `[]u32` si el fichero mide menos de 2 GiB y `[]u64` si no (`wide`,
`src/doc.zig:235`). **No se guardan** ni la generación (se lee del propio objeto) ni el índice
dentro del object stream (se busca el número en la cabecera del stream ya descomprimida,
`ObjStm.find`, `src/doc.zig:73-75`). El comentario de `src/doc.zig:23-25` lo justifica: así cabe
en 32 bits y ocupa la mitad que antes en ficheros con millones de objetos.

Salvaguardas de codificación:

- `fileEntry` satura desplazamientos imposibles al final del fichero: caben en la tabla y fallan
  igual al leerlos (`src/doc.zig:251-253`).
- `stmEntry` satura el número de stream a `2^31 - 2` para que `(stm+1) << 1` quepa en `u32`
  (`src/doc.zig:254-257`).
- `ensureXrefSize` rechaza más de 50 millones de objetos (`Error.Damaged`, `src/doc.zig:233`).
- Las tablas de ≥ 65 536 entradas se piden directamente al sistema (`heap.page`): llegan a cero
  sin `memset` y sus páginas solo cuentan en memoria cuando se escriben (`src/doc.zig:51-63`).

**Regla de precedencia: gana la primera escritura.** `setEntry` solo escribe donde la tabla está a
cero (`src/doc.zig:259-262`), igual que `XrefCore.applySubT` (`src/doc.zig:1474`). Como la cadena
se recorre de la sección más nueva a la más antigua, la más nueva manda. En la reconstrucción la
regla se invierte (gana la última aparición en el fichero; ver 3.6).

### 3.4 Localizar y leer la xref

#### `startxref`

`findStartxref` (`src/doc.zig:215-229`) busca la **última** aparición de `startxref` en ventanas
crecientes desde el final: 2 KiB, 16 KiB, 128 KiB y 1 MiB. Más allá de 1 MiB desiste (y la
apertura pasa a reconstruir).

#### Cadena de secciones

`loadXrefChain` (`src/doc.zig:264-299`):

1. Carga la sección en el desplazamiento dado; el trailer de la **primera** (la más nueva) se
   convierte en `Doc.trailer`.
2. **Ficheros híbridos:** si el trailer tiene `/XRefStm`, se carga ese xref stream justo después
   de la tabla de su misma sección. Como "gana la primera escritura", las entradas de la tabla
   clásica tienen prioridad y el xref stream completa los huecos (las entradas `f` de la tabla no
   se escriben, así que no tapan nada). El trailer y el `/Prev` del xref stream híbrido se ignoran.
3. Sigue `/Prev`. Un conjunto `visited` evita ciclos y hay un tope de 2000 secciones.
4. Si la primera sección no se puede leer devuelve `false` (→ reconstrucción); si falla una
   posterior, se queda con lo leído.

`loadXrefSection` (`src/doc.zig:302-323`) prueba el desplazamiento tal cual y, si `base > 0`,
también `off + base` ("algunos ficheros cuentan los desplazamientos desde `%PDF` y no desde el
principio"). Distingue tabla clásica (`xref`) de xref stream (`n g obj`).

#### Tabla clásica

`loadXrefTable` (`src/doc.zig:325-393`): por cada subsección `inicio cuenta` (cuenta ≤ 50 M) lee
las filas con un **camino rápido** de posiciones fijas (`oooooooooo ggggg n`: dígitos en 0..9 y
11..15, espacios en 10 y 16, tipo en 17) y, si la fila no tiene esa forma, con el léxico general.
Solo las filas `n` con desplazamiento > 0 se escriben. Tras la tabla viene el `trailer`. Si la
tabla de texto mide más de 1 MiB, sus páginas se sueltan del conjunto de trabajo (`releaseRaw`):
no se volverá a leer.

#### Xref stream

`loadXrefStream` (`src/doc.zig:395-452`) lee `/Size`, `/W` (cada campo de 0 a 8 bytes),
`/Index` (subsecciones; por omisión `[0 Size]`). El tercer campo (generación o índice) no se
guarda. Campo 1 ausente (`W[0] = 0`) significa tipo 1. Tipo 0 y tipos desconocidos se saltan;
tipo 1 con desplazamiento 0 también. `XrefCore` (`src/doc.zig:1405-1495`) es el reparto común
de entradas; lee el segundo campo con una lectura big-endian de 8 bytes y un desplazamiento
cuando hay margen (`src/doc.zig:1466`).

Hay tres planes (`xrefStreamPlan`, `src/doc.zig:458-495`):

| Plan | Cuándo | Cómo |
|---|---|---|
| `.buffered` | streams pequeños, filtros distintos de Flate, cadenas de más de un filtro, predictor TIFF, filas PNG > 1 MiB, documento cifrado | `decodeStream` entero (tope 1 GiB) y `applyBuffer`, que reparte en paralelo por bloques de 65 536 entradas |
| `.raw` | sin filtro y ≥ 64 KiB | `applyBuffer` directamente sobre la proyección |
| `.flate` | Flate (con o sin predictor PNG) y crudo ≥ 256 KiB o ≥ 1 MiB de entradas | en flujo, sin búfer del stream entero (`xrefStreamFlate`) |

`xrefStreamFlate` (`src/doc.zig:499-542`):

- **< 4 MiB comprimidos:** `Inflater(u8)` secuencial con una ventana deslizante de 32 KiB más
  256 KiB de salida; cada entrega va a `XrefOrdered`, que recompone entradas partidas entre
  entregas (`part`, hasta 24 bytes) y deshace el predictor PNG fila a fila
  (`src/doc.zig:1498-1596`). Un error de inflate se trata como fin: "dañado: vale lo leído".
- **≥ 4 MiB:** `pinflate` (3.10). Con predictor o con subsecciones solapadas (o más de 64
  subsecciones, que se asumen solapadas) se usa el modo **ordenado**; si no, el modo
  **desordenado**: `XrefUnordered.consumeAt` aplica las entradas enteras desde cualquier hilo y
  guarda los trozos de entradas partidas en un mapa protegido por un mutex hasta completarlas
  (`src/doc.zig:1600-1647`). Es seguro sin atómicas porque cada número de objeto aparece una sola
  vez si las subsecciones no se solapan. Trozo de entrada dimensionado para dar ~256 KiB de salida
  (32 KiB–2 MiB) y como mucho 8 MiB en vuelo (`src/doc.zig:530-531`).

### 3.5 Objetos indirectos, object streams y la caché

```mermaid
flowchart LR
    R["resolve(obj)"] -->|".ref (máx 32 saltos)"| G["getObj(ref)"]
    G -->|acierto| C[(cache: num → Obj)]
    G -->|fallo| L[loadObj]
    L -->|impar| P["parseIndirectAt(off, num)"]
    L -->|par| S["getObjStm(stm)"] --> F["ObjStm.find(num)"] --> Q[Parser sobre os.data]
    P -->|"Damaged y !reconstructed"| RC[reconstruct + reintento]
```

- `resolve` (`src/doc.zig:700-708`) sigue referencias hasta 32 saltos; si se pasa, `.null`.
- `getObj` (`src/doc.zig:710-726`) consulta la caché `AutoHashMapUnmanaged(u32, Obj)`; si falla,
  carga con un contador de profundidad (máx. 64: `/Length` indirecto, object streams que
  apuntan a object streams…). Un error que no sea falta de memoria dispara **una única**
  reconstrucción y reintenta. Cualquier fallo final se cachea como `.null`.
- `loadObj` (`src/doc.zig:728-742`) rechaza un objeto que diga estar en su propio object stream.
- `parseIndirectAt` (`src/doc.zig:745-822`) comprueba `n g obj` y, si se pide, que `n` sea el
  esperado; activa el descifrado de cadenas salvo para el diccionario `/Encrypt`. Para un stream:
  salta `\r\n`/`\n` tras `stream`, usa `/Length` (directo o indirecto) **solo si** tras los datos
  viene `endstream`; si no, busca `endstream` y recorta el salto de línea previo; si no lo hay,
  hasta el final del fichero. La búsqueda (`findEndstream`, `src/doc.zig:807-822`) recuerda la última
  (desde dónde buscó y dónde lo encontró, o que no había): con decenas de miles de streams sin
  `endstream`, buscarlos cada vez hasta el final del fichero era cuadrático (39 s; ahora, 1 s).

**Object streams.** `getObjStm` (`src/doc.zig:824-835`) decodifica el stream una vez y lo guarda
en `Doc.objstms` (asignador general, vive hasta `close`). `decodeObjStmWith`
(`src/doc.zig:2448-2473`) acota `/N` a 10 M y `/First` a 1 GiB, decodifica con tope de 1 GiB y lee
la cabecera `num off …` con `headerFast` (solo dígitos y espacios, sin reservar) o, si aparece
cualquier otra cosa, con el léxico. Los objetos de un object stream se analizan **sin**
descifrado de cadenas: el stream entero ya se descifró.

**La caché y la concurrencia.** `Doc` **no es seguro entre hilos**: la caché es un `HashMap` sin
cerrojo, la arena no admite hilos, `depth` es un contador compartido, y cualquier `getObj` puede
disparar una reconstrucción que vacía la tabla y la caché. El contrato es
el de `src/capi.zig:3-5` y el README: un mismo documento admite una llamada a la vez; documentos
distintos, a la vez desde hilos distintos. Los visores y la extracción de texto lo respetan
explícitamente (`src/viewer/engine.zig:1-2`, `src/textx.zig:5`).

El paralelismo interno de esta capa evita tocar el `Doc` desde los hilos:

- `pinflate`/`symflate` solo leen bytes ya en memoria.
- `buildPageIndex` carga en el hilo principal los diccionarios de todos los object streams
  **antes** de lanzar los hilos (`src/doc.zig:1142-1150`).
- `Crypt.streamMethod` no resuelve referencias precisamente porque se llama desde varios hilos
  (`src/crypt.zig:281`).
- `decodeObjStmWith` solo es seguro entre hilos si no tiene que resolver nada. Un object stream con
  `/N`, `/First`, `/Filter` o `/DecodeParms` indirectos (válido, aunque raro) no se reparte:
  `objStmHasRefs` lo detecta y `buildPageIndex` lo analiza después, en el hilo que llama. Antes se
  resolvían desde varios hilos a la vez, `getObj` rompía la caché de objetos y el proceso se caía.

### 3.6 Reparación de ficheros rotos

`reconstruct` (`src/doc.zig:568-662`) se ejecuta como mucho una vez (`reconstructed`). Se llama
desde `load` (sin `startxref`, cadena ilegible o raíz inválida) o, más tarde, desde `getObj`
cuando un desplazamiento resulta erróneo.

1. **Se vacía la xref y la caché:** "en un fichero dañado, lo escaneado manda".
2. **Escaneo de `obj`.** Busca cada aparición de `obj` seguida de delimitador y precedida de
   `num gen ` (espacios en blanco y dígitos hacia atrás). Descarta `num = 0` y `num > 50 M`.
   **Gana la última aparición** (`put`, no `setEntry`): en un fichero con actualizaciones
   incrementales, la versión más nueva está más al final. En los 200 bytes siguientes mira si
   aparece `/ObjStm` o `/XRef` para apuntar object streams y xref streams.
3. **Trailer.** Vale el último `trailer` con `/Root`, buscado **desde el final** y con un tope de
   intentos `16 + 128 MiB / tamaño` (`src/doc.zig:610`). Motivo (commit 3172faf): un trailer
   roto como `trailer(` hace que el analizador lea una cadena hasta el final del fichero; con
   miles de ellos el coste sería cuadrático. La prueba `src/doc.zig:2556-2573` añade 200 000
   `trailer(` y exige que abra en menos de 20 s. Si no hay trailer, vale el último xref stream con
   `/Root`, con el mismo tope.
4. Con trailer, **se prepara el cifrado ya**: los object streams pueden ir cifrados.
5. **Object streams.** Se decodifica cada uno y sus objetos rellenan solo los huecos (un objeto
   directo en el fichero tiene prioridad sobre uno en un object stream).
6. Si la raíz sigue sin valer, se recorre la tabla buscando un diccionario `/Type /Catalog` y se
   fabrica un trailer `<</Root n 0 R>>`.
7. Si nada funciona → `Error.Damaged`.

Nótese que el escaneo no necesita que el objeto esté bien formado: solo la secuencia `num gen obj`.
El análisis real se hace después, en `getObj`, y si falla da `.null`.

### 3.7 Cifrado (`src/crypt.zig`)

Solo el manejador **estándar** (`/Filter /Standard`); cualquier otro (`/Adobe.PubSec`, etc.)
→ `Error.Encrypted` (`src/crypt.zig:66`, `src/doc.zig:674-678`).

| `/V` | `/R` | Método | Clave |
|---|---|---|---|
| 1, 2 | 2, 3 | RC4 | 40 bits (R2) o `/Length` (5–16 bytes) |
| 4 | 4 | RC4 (`/CFM /V2`) o AES-128 (`/CFM /AESV2`) por filtro con nombre | MD5 + 50 rondas (R ≥ 3) |
| 5 | 5 | AES-256 (`/AESV3`) | SHA-256 simple (extensión de Adobe, obsoleta) |
| 5 | 6 | AES-256 (`/AESV3`) | algoritmo 2.B de ISO 32000-2 (`hash2B`, `src/crypt.zig:373-436`) |

- **Contraseña:** solo la vacía o la de la variable `ZPDF_PASSWORD`, leída una vez
  (`std.once`) y truncada a 128 bytes (`src/crypt.zig:172-185`). No hay API para pasar otra, ni
  normalización SASLprep para R6. Se prueba como contraseña de usuario y luego como de propietario
  (R ≤ 4: se recupera la de usuario descifrando `/O`; R ≥ 5: con `/O`, `/OE`).
- **Permisos (`/P`):** solo intervienen en el cálculo de la clave; no se aplican.
- **Clave por objeto** (RC4 y AESV2): MD5(clave ‖ num[3] ‖ gen[2] ‖ `"sAlT"` si AES), longitud
  `min(n + 5, 16)` (`src/crypt.zig:236-246`). AESV3 usa directamente la clave del fichero.
- **AES-CBC** (`src/crypt.zig:327-350`): los 16 primeros bytes son el IV; el relleno PKCS#7 se
  quita si es plausible; un bloque final incompleto se ignora; menos de 16 bytes → vacío.
- **Qué se descifra:** cadenas de objetos indirectos leídos del fichero (en el analizador), salvo
  las del propio diccionario `/Encrypt`; streams según `streamMethod` (`src/crypt.zig:282-302`):
  nunca `/Type /XRef`; `/Metadata` solo si `EncryptMetadata`; `/EmbeddedFile` con `/EFF`; un
  stream con `/Filter /Crypt` (o primer filtro `/Crypt`) usa el filtro de `/CF` que diga su
  `/DecodeParms /Name` (sin nombre, `/Identity`). En la cadena de filtros, `/Crypt` se salta
  porque el descifrado ya se hizo (`src/doc.zig:906-907`).
- **Cifrado y object streams.** Los objetos de un object stream no se descifran uno a uno (el
  stream ya va descifrado). Como `setupCrypt` puede ocurrir cuando ya se han decodificado object
  streams **sin** descifrar (por ejemplo, porque el propio `/Encrypt` o el `/ID` están en uno),
  al activar el cifrado se vacía la caché y, mientras se abre (`opening`), se tiran los object
  streams ya decodificados (`src/doc.zig:685-691`). Por la misma razón, `Crypt` copia los nombres
  de los filtros de `/CF` (`gpa.dupe`, `src/crypt.zig:86-87`): podían apuntar a datos de un
  object stream que se acaba de liberar (commit 3172faf). Tras la apertura los object streams ya
  no se liberan, porque otros pueden guardar punteros a ellos.
- **Modo bloqueado** (`locked`, `src/crypt.zig:53-55`): si la contraseña no vale pero `/StmF` y
  `/StrF` son `/Identity`, el documento se abre; solo quedan cerrados los streams con filtro
  propio (típicamente adjuntos). `decryptStream` devuelve `error.Encrypted` y `getPage` rechaza la
  página si su `/Contents` necesita descifrado (`src/doc.zig:1008-1022`). Prueba:
  `src/doc.zig:2528-2554`.
- `setupCrypt` es reentrante: resolver el diccionario `/Encrypt` puede disparar una
  reconstrucción que a su vez prepara el cifrado; en ese caso se descarta el segundo `Crypt`
  (`src/doc.zig:679-683`).

### 3.8 Cadena de filtros y predictores

`decodeStreamHint` (`src/doc.zig:852-925`) devuelve un `Decoded { data, image_filter,
image_parms }`:

```mermaid
flowchart LR
    raw[s.raw] --> dec{¿cifrado?}
    dec -- sí --> D[decryptStream copia] --> F1
    dec -- no --> F1[filtro 1] --> F2[filtro 2] --> Fn["... (máx 8)"]
    Fn --> out[data]
    F1 -. "filtro de imagen o desconocido" .-> img["data pendiente + image_filter"]
```

- Acepta nombres completos y abreviados (`/Fl`, `/LZW`, `/A85`, `/AHx`, `/RL`) y las claves
  `/F` y `/DP`. Como mucho 8 filtros encadenados; `/DecodeParms` puede ser un diccionario (se
  aplica al primero) o un array paralelo.
- **Flate y LZW** aplican el predictor de sus `DecodeParms`; el resto, no.
- **Cualquier otro nombre** (DCT, JPX, CCITTFax, JBIG2… **o un nombre desconocido**) corta la
  cadena: se devuelve lo decodificado hasta ahí con `image_filter` puesto. Los decodificadores de
  imagen de [06-imagenes-color.md](06-imagenes-color.md) continúan desde ahí (`src/render/image.zig:495-496`).
- `decodeStreamRaw` (`src/doc.zig:928-931`) devuelve `r.data` **sin comprobar** `image_filter`
  pese a su comentario ("exige que no quede filtro de imagen"): con un filtro desconocido, el
  llamador recibe datos aún codificados sin aviso. Ver §5.
- **`max_out`** limita la salida de Flate, LZW y RunLength (protección contra bombas, commit
  7cd9e57). Cada llamador elige el suyo: 64 MiB para fuentes, 256 MiB para contenidos de
  `textx`, 1 GiB para object streams, hasta 2^34 en algunos caminos del intérprete. ASCII85 y
  ASCIIHex no lo necesitan (su salida está acotada por la entrada: como mucho ×4 con `z`).
- `hint` (tamaño esperado de la salida del primer filtro) dimensiona la primera reserva de Flate.

Filtros (`src/filters.zig`):

| Filtro | Notas de implementación y tolerancia |
|---|---|
| ASCII85 (`:9`) | Acepta `<~` inicial, para en `~`, ignora caracteres fuera de `!`..`u`, `z` solo entre grupos, grupo final parcial con relleno `u`. Aritmética con desbordamiento envolvente (no falla con basura). |
| ASCIIHex (`:42`) | Para en `>`, ignora lo que no sea hexadecimal, nibble final suelto = `h0`. |
| RunLength (`:68`) | 128 = fin; longitudes truncadas al final de la entrada; tope `max_out`. |
| LZW (`:90`) | Tabla prefijo/sufijo/longitud/primer byte (4096 entradas) para emitir sin recursión; `EarlyChange` (1 por omisión); código 256 reinicia, 257 termina; un código imposible termina devolviendo lo ya emitido. |
| Predictor TIFF 2 (`:169`) | 8 bits por byte, 16 bits por muestra big-endian y < 8 bits por componente con `getBits`/`setBits`. |
| Predictores PNG 10–15 (`:210`) | Byte de tipo por fila (None/Sub/Up/Average/Paeth; tipo desconocido = copia); el valor concreto de `/Predictor` ≥ 10 no importa, manda el byte de cada fila. Una fila final incompleta se descarta. |
| Flate (`:282`) | ≥ 4 MiB comprimidos: `flateParallel` (pinflate); si falla por algo que no sea falta de memoria, cae al secuencial `inflateAlloc`, "más tolerante". |

`applyPredictor` (`src/doc.zig:933-942`) acota `Colors` a 1..32, `BitsPerComponent` a 1..16 y
`Columns` a 1..2^24; si el predictor falla devuelve los datos sin tocar.

### 3.9 Inflate secuencial (`src/inflate.zig`)

**Formato de entrada de tabla** (u32, `src/inflate.zig:36-51`):

```
bits 0..7   bits a consumir en total (código + extra; o los dos códigos de un par)
bits 8..11  longitud del código solo (en subtabla: bits de índice)
bit 13      par de literales
bit 14      excepcional: subtabla / fin de bloque (valor 0) / inválido (valor 1)
bit 15      literal (uno o dos)
bits 16..31 valor: lit1 | lit2<<8, base de longitud/distancia, o desplazamiento de subtabla
```

Claves del diseño:

- **Raíz de 11 bits para literales/longitudes y 9 para distancias** (`LIT_ROOT`, `DIST_ROOT`,
  `src/inflate.zig:31-32`), con subtablas para códigos más largos (tamaños máximos `ENOUGH` de
  zlib: 2342 y 592 entradas). Ojo: la cabecera del fichero dice "8 para distancias"; el código usa
  9.
- **Pares de literales** (`pairUp`, `src/inflate.zig:254-285`): si dos literales caben juntos en
  los 11 bits de la raíz, la entrada lleva los dos; una consulta escribe dos bytes.
- **Construcción por duplicación** (`src/inflate.zig:175-201`): los códigos de longitud `l` se
  escriben en una tabla de 2^l y se duplica por bloques hasta 2^11. Base y bits extra de cada
  símbolo vienen precalculados en `comptime` (`lit_sym_entry`, `dist_sym_entry`), y las tablas
  del bloque fijo se construyen enteras en `comptime` (`src/inflate.zig:308-321`).
- **Inversión de bits** por tabla de 8 bits en x86 y `@bitReverse` en AArch64.
- **Bit buffer de 64 bits** con recarga sin ramas (lee 8 bytes, avanza bytes enteros, deja 56–63
  bits; `src/inflate.zig:289-293`).
- **Camino rápido** (`src/inflate.zig:639-728`) mientras sobran ≥ 8 bytes de entrada y
  `258 + 2·16` de salida: estado del lector en variables locales (para que escribir en `out` no
  obligue a recargarlo de memoria), hasta 4 entradas de literal por recarga, consulta siguiente
  adelantada antes de la copia. **Camino lento** símbolo a símbolo con todas las comprobaciones
  cerca de los finales; si un símbolo no cabe en la salida, se restaura el lector y se devuelve
  `out_full`.
- **Copias** por vectores de 16/32 bytes; distancias menores que el vector, con un patrón repetido
  por `@shuffle` (`copyMatch`, `src/inflate.zig:577-625`). Pueden escribir hasta 2·16 elementos
  de más: el llamador deja margen.
- **Reanudable** (`run`, `src/inflate.zig:513-563`): para cuando la salida se llena (`out_full`),
  al final de cada bloque (`one_block`) o al llegar a un inicio de bloque exactamente en
  `stop_bit` (`stop_reached`). `out[0..o]` es la historia (ventana).
- **Genérico en el tipo de salida**: `u8` normalmente, `u16` para la descompresión especulativa
  de pinflate (valores ≥ 256 = marcadores de ventana desconocida). `retype` cambia de tipo a mitad
  de bloque (`src/inflate.zig:348-361`).

**Validación** (errores en `src/inflate.zig:20-29`): `BTYPE = 11` → `BadBlockType`;
`LEN != ~NLEN` → `BadStoredLen`; `HLIT > 286` o `HDIST > 30`, árboles sobresuscritos, árboles
incompletos (salvo un único código de longitud 1, como zlib), código de longitudes repetido sin
anterior, desbordamiento de repeticiones, o sin código para fin de bloque → `BadCodeLengths`;
símbolos 286/287 o distancias 30/31 → `BadSymbol`; distancia mayor que la salida → `BadDistance`;
leer más allá de unos pocos bytes virtuales a cero → `Truncated` (`checkOverrun`,
`src/inflate.zig:424-428`). **No se comprueba el Adler-32** de zlib, y un diccionario
preestablecido (`FDICT`) se salta pero no se aplica (`skipZlibHeader`,
`src/inflate.zig:1272-1282`): si la cabecera zlib no es válida, se asume Deflate crudo.

**`inflateAlloc`** (`src/inflate.zig:1286-1317`): capacidad inicial `hint + 300` o
`max(4 × entrada, 4096)`, acotada a `max_out + 300`, que se dobla. Ante un error se queda con lo
decodificado hasta el último punto válido (`inf.valid`) salvo que no haya nada (commit 89317ad:
hay generadores que acaban con un vaciado de sincronización `00 00 FF FF` sin bloque final; prueba
en `src/inflate.zig:1328-1336`).

**Símbolos sin aplicar** (`Syms`, `decodeSyms`, `applySyms`; `src/inflate.zig:788-1212`): en vez
de escribir la salida, se guardan los literales seguidos y las "secuencias" empaquetadas en un
`u32` (literales previos: 9 bits, longitud − 3: 8 bits, distancia − 1: 15 bits). Descodificar los
códigos no necesita la salida anterior; aplicarlos sí, pero cuesta mucho menos. `huffLanes` y
`decodeSyms2` (`src/inflate.zig:1004-1103`) intercalan dos flujos independientes en el mismo
bucle sin saltos dependientes de los datos, para solapar las latencias de las consultas a tablas
(commit eddebd3). Es la base de `symflate` (3.11).

### 3.10 Inflate paralelo (`src/pinflate.zig`)

Deflate es secuencial por naturaleza: los bloques no están alineados a bytes, no hay índice, y
cada copia puede referirse a los 32 KiB anteriores, que pertenecen al trozo previo. pinflate lo
paraleliza de forma **especulativa y siempre exacta**.

#### 1. Partir el flujo

El flujo comprimido se parte en trozos de tamaño fijo. Por omisión `CHUNK/4 = 512 KiB`; si se
conoce el tamaño de salida (`expect`), el trozo se elige para que cada uno dé ~1 MiB descomprimido
(`OUT_TARGET`), entre 64 KiB y 2 MiB (`chunkFor`, `src/pinflate.zig:416-425`). Así la memoria en
vuelo es aproximadamente casillas × 1 MiB.

#### 2. Encontrar un inicio de bloque en cada trozo

`findStart` (`src/pinflate.zig:93-124`) recorre el trozo **bit a bit**, 48 posiciones de golpe:

1. Máscara de candidatas con `BFINAL=0, BTYPE=10` (bits 0,0,1): `~w & ~(w>>1) & (w>>2)`. Solo se
   buscan **bloques dinámicos no finales**: los almacenados y fijos no tienen cabecera
   reconocible, y un trozo cuyo único inicio fuese el bloque final se une al anterior.
2. `plausibleHeader` (`src/pinflate.zig:56-78`): `HLIT ≤ 29`, `HDIST ≤ 29` y que el código de
   longitudes de código sea completo según la desigualdad de Kraft, evaluada con una tabla
   `kraft4` de 4096 entradas (cuatro longitudes de 3 bits por consulta) y **sin saltos** hasta la
   decisión final: los saltos imprevisibles eran lo caro.
3. Prueba real: descomprime con salida `u16` en un búfer por hilo de 32 K + 512 valores; si no da
   error (bloque entero, salida llena o fin), es un inicio. El comentario explica por qué basta una
   prueba corta: lo que filtra es que las tres tablas de Huffman salgan completas; un inicio falso
   solo cuesta que el trozo anterior siga hasta el siguiente.

#### 3. Descomprimir sin conocer la ventana: marcadores

`decodePiece` / `decodeFrom` (`src/pinflate.zig:313-410`): el primer bloque de salida `Block16`
lleva delante 32 768 valores `256 + i` (marcadores de "byte i de la ventana desconocida"). Se
descomprime con `Inflater(u16)`: un literal da su byte (< 256); una copia que alcanza la ventana
copia marcadores. Cada 32 K valores se mira si la cola de 32 K tiene marcadores (`hasMarkers`,
vectorial); en cuanto no los tiene, ninguna referencia futura puede alcanzar la ventana
desconocida y se **cambia a bytes** (`retype(u8)`), también a mitad de bloque.

La salida va en **bloques de tamaño fijo reutilizados** (`BlockOf`, `src/pinflate.zig:209-225`):
`Block` = 32 KiB de prefijo + 256 KiB de bytes; `Block16` = 32 K + 128 K valores `u16`. Cada
bloque lleva delante los 32 K valores que lo preceden en el flujo, copiados del anterior al
llenarse: así nada crece duplicándose ni se copia entero, y la memoria en vuelo se cuenta exacta.
Los bloques salen de una reserva con mutex (`Pool`), que reserva de antemano el hueco para
devolverlos, de modo que `put` nunca falla.

Un trozo se detiene cuando, en una cabecera de bloque, llega exactamente al bit de inicio del
trozo siguiente (`reached_stop`). Si lo **sobrepasa**, aquel inicio era falso: el trozo sigue
hasta el próximo inicio y la cadena salta los trozos intermedios (`tryDecode`,
`src/pinflate.zig:692-698`).

#### 4. Encadenar ventanas (resolver las referencias hacia atrás)

Un solo hilo a la vez (`chain_mu.tryLock`) recorre los trozos en orden (`tryChain`,
`src/pinflate.zig:773-837`):

1. Si el trozo no terminó bien (`!ok`, o ni acabó ni llegó a su parada), se rehace en
   **secuencial con la ventana real** (`fallback`, `src/pinflate.zig:711-770`) hasta caer
   exactamente en el inicio de un trozo posterior. Un error ahí se trata como fin del flujo
   dañado (se conserva lo descomprimido).
2. Se construye la tabla de traducción del trozo: `lut[0..256] = identidad`,
   `lut[256..256+32K] = ventana real` (los últimos 32 KiB de la salida encadenada).
3. La ventana siguiente es la cola del último bloque del trozo (traducida por la tabla si aún era
   `u16`).
4. Se fija la posición de su salida (`offset`) y su número de orden (`seq`); se avisa al hilo de
   lectura anticipada y, si procede, se sueltan las páginas de entrada ya encadenadas.

La traducción `u16 → u8` (`translateLut`, `src/pinflate.zig:129-142`) estrecha de golpe los
bloques de 32 valores sin marcadores y usa la tabla para el resto. Como la ventana real solo se
conoce tras encadenar, la traducción se hace después, **en paralelo**: en modo ordenado, cualquier
hilo libre traduce `b16 → t8` la casilla lista más antigua (`tryTranslate`); en modo desordenado,
se traduce al entregar, por ventanas de 128 KiB cortadas en múltiplos de `unit` de la posición
global (para que las filas de una imagen o las entradas de una xref no queden partidas entre
llamadas, `src/pinflate.zig:956-976`).

#### 5. El anillo de casillas

```mermaid
stateDiagram-v2
    [*] --> FREE
    FREE --> DECODING: tryDecode (turn == k)
    DECODING --> DECODED
    DECODED --> READY: tryChain (con b16)
    DECODED --> TRANSLATED: tryChain (ordenado, sin b16)
    DECODED --> FREE: vacía o saltada
    READY --> TRANSLATING: tryTranslate (ordenado)
    TRANSLATING --> TRANSLATED
    READY --> CONSUMING: tryConsume (desordenado)
    TRANSLATED --> CONSUMING: tryConsume (ordenado, seq == consume_seq)
    CONSUMING --> FREE: free (turn += nslots)
```

- `nslots = hilos + 4` casillas: "unas pocas más que hilos: la cadena no deja a nadie parado
  mientras espera al trozo más lento" (`src/pinflate.zig:550-552`). El trozo `k` usa la casilla
  `k % nslots`.
- **Turno** (`Slot.turn`, commit 12185ec, `src/pinflate.zig:527-530`): quien coge el trozo `k`
  (CAS sobre `next_decode`) lo hace antes de cambiar el estado de la casilla. Si el sistema
  operativo lo detiene justo ahí, otro hilo podía dar la vuelta al anillo con el trozo
  `k + nslots`, ver la casilla `FREE` y ocuparla también. Ahora una casilla solo se puede coger si
  su `turn` es exactamente `k`, y al liberarse (`free`) pasa a `k + nslots`. El orden de lectura
  importa: primero `turn`, luego `state` (`src/pinflate.zig:673-674`).
- El mismo commit añadió en `tryConsume` una segunda comprobación de `seq` tras el CAS: entre
  mirar la casilla y cogerla, otro hilo pudo entregarla y la casilla ya llevar un trozo posterior.
- **Memoria acotada:** `inflight` cuenta los bytes de salida aún sin entregar. Si supera
  `inflight_max` (32 MiB por omisión; 8 MiB en la xref), solo se empieza el trozo que espera la
  cadena (`k <= chain_at`). Con `opts.slots` se acota además el `backlog` de casillas listas, para
  consumidores lentos.
- **Bucle de cada hilo** (`worker`, `src/pinflate.zig:985-1002`), por prioridad: encadenar >
  entregar > traducir > ayudar al pool si hay ≥ 3 casillas esperando al consumidor > descomprimir
  un trozo nuevo > salir si todo está entregado > ayudar al pool > esperar 2 ms. No hay barreras.
- **Lectura anticipada** (`Prefetch`, `src/pinflate.zig:157-201`): en entradas de > 64 MiB y > 64
  trozos, un hilo con pila de 64 KiB toca las páginas en orden por delante de los descompresores
  ("en un disco mecánico, leer desordenado es muy lento") y suelta las ya pasadas. Duerme con
  `Futex.timedWait` de 20 ms porque en Windows `sleep` de menos de 1 ms es `Sleep(0)` y giraría.

#### 6. Arenas y asignadores

`pinflate` pide bloques desde todos los hilos a la vez. El commit 12185ec corrigió cierres con
fuentes incrustadas de más de 4 MiB: `filters.flate` recibía como asignador una **arena** (no
admite hilos) y la pasaba a pinflate, de modo que dos hilos podían recibir la misma memoria. Ahora
`flateParallel` usa la arena del llamador solo para la salida (que se entrega de uno en uno) y
`heap.gpa` para los bloques (`src/filters.zig:306-309`). La prueba
`src/filters.zig:331-375` usa un asignador que detecta llamadas simultáneas.

#### 7. Interfaces

| Función | Entrega | Uso |
|---|---|---|
| `run`, `runHint`, `runChunked`, `runOpts` | `sink.consume(bytes)` en orden | `filters.flateParallel`, xref con predictor, sombreados (`src/render/shading.zig:1334`) |
| `runUnordered*`, `runUnorderedOpts` | `sink.consumeAt(w, offset, bytes)` desde varios hilos, cada byte una vez | xref sin predictor, imágenes enormes (`src/render/image.zig:982`) |

### 3.11 Inflate en dos etapas (`src/symflate.zig`)

Variante para flujos enormes **consumidos en orden** por un único lector: los contenidos de página
de ≥ 16 MiB comprimidos (`PAR_MIN`, `src/render/cstream.zig:36`; ver [03-interprete.md](03-interprete.md)).

- Cada tarea toma un trozo de 256 KiB comprimidos, busca su primer inicio con
  `pinflate.findStart` y **descodifica símbolos** hasta el primer final de bloque en o después del
  límite del trozo, sin saber nada de la salida anterior.
- Un único hilo (el productor de `cstream`) los **aplica** en orden, con la ventana verdadera
  delante y directamente en los búferes del consumidor. Según `src/symflate.zig:6-8`, copiar
  cuesta una cuarta parte que descodificar, así que no frena a los demás. No hay marcadores ni
  salidas intermedias de 16 bits.
- Un trozo vale si empieza justo donde acabó el anterior; si no, ese hilo descodifica él mismo
  desde donde de verdad sigue el flujo (`src/symflate.zig:208-213`). El resultado es siempre el del
  inflate en serie.
- **Memoria:** listas de símbolos con presupuesto global de 40 MiB (`BUDGET`) repartido con un
  contador atómico; cada trozo crece hasta 4 M literales / 2 M secuencias y, si no puede crecer,
  para y el resto se descodifica al aplicarlo (commit 01af06f).
- **Dos carriles en AArch64** (`LANES = 2`, `src/symflate.zig:35-38`): cada tarea descodifica dos
  trozos a la vez con `decodeSyms2`. Según el comentario, en AArch64 dos cuestan hasta un 30 %
  menos que uno tras otro (Neoverse-V3, M1) o un 7 % más (Neoverse-N2); en x86-64 no se gana.
- La protección contra bombas está en el consumidor: `cstream` corta si la salida supera 64 MiB y
  200 veces lo comprimido leído **hasta ese punto** (`src/render/cstream.zig:177-183`).

### 3.12 Árbol de páginas

#### Recuento y casos especiales

`initPages` (`src/doc.zig:962-975`):

- Si `/Pages` es una referencia a un diccionario sin `/Kids` y con `/Type /Page`, el documento es
  esa página (`singlePage`, `src/doc.zig:979-997`); lo que no traiga lo hereda de sus `/Parent`
  (hasta 64 niveles). Prueba en `src/doc.zig:2516-2526`.
- Si el `/Count` de la raíz está en (0, 10^8), **se confía en él** sin recorrer nada: abrir es
  O(1) en el número de páginas.
- Si no (falta, 0, negativo o enorme), se construye el índice plano (`buildPageIndex`) y el
  recuento es el real.

#### Acceso a una página: descenso por `/Count`

`findPage` → `descend` (`src/doc.zig:1063-1097`): baja desde la raíz restando el `/Count` de cada
subárbol hermano que se salta, acumulando atributos heredables. Un nodo es `/Pages` por `/Type` o,
si falta, por tener `/Kids`; una hoja vale como página aunque no diga `/Type /Page`. Si el descenso
recorre más de 64 hijos o descomprime más de 16 object streams, devuelve `TooDeep` y se construye
el índice ("cada nodo de un árbol degenerado suele estar en otro object stream: si hay que
descomprimir muchos, el índice, en paralelo, sale más barato").

#### Índice plano en paralelo

`buildPageIndex` (`src/doc.zig:1130-1187`) está pensado para árboles con millones de nodos:

1. `objStmList` (`src/doc.zig:1191-1282`): mapa de bits de los object streams que usa la xref
   (en paralelo, con atómicas y "leer antes de escribir" para que la línea de caché no salte entre
   núcleos), su rango y, por stream, cuántas entradas de la xref apuntan a él (`xcount`) y la suma
   de `splitmix64(número)` de esas entradas (`xsum`).
2. Se cargan en el hilo principal los diccionarios de todos esos streams. Los que necesitan resolver
   alguna referencia para descomprimirse se apartan y se analizan al final, sin repartir.
3. `scanObjStm` en paralelo (`src/doc.zig:2304-2432`), cada hilo con una arena propia que se
   reinicia por stream (y suelta del conjunto de trabajo los datos comprimidos):
   - **Prefiltro vectorial** (`markCandidates`, `src/doc.zig:2249-2285`): solo los objetos con
     `/Ki…`, `/Pages` o `#` pueden ser nodos; el resto, si es un diccionario corriente, es hoja.
   - **Comparación de conjuntos por hash**: si el número de objetos distintos y la suma de
     `mix(num)` coinciden con `xcount`/`xsum`, todos los números del stream son suyos según la
     xref y no hace falta consultarla objeto a objeto (accesos al azar).
   - Lectura directa byte a byte de diccionarios sencillos (`fastRec`), con respaldo en el léxico
     (`quickRec`) y, para lo raro (nombres con `#`, `/Kids` indirecto, duplicados), la marca
     "otro", que se resolverá luego con el analizador completo.
   - Registros compactos por hilo en un `[]u32`: cabecera (4 bits de atributos heredables
     `MediaBox/CropBox/Rotate/Resources`, bit de visitado, nº de hijos `<< 5`), número de objeto
     solo si hereda algo, e hijos.
4. `finish` (`src/doc.zig:1763-1840`): descarta los streams que no cuadran con la xref, construye
   los mapas de bits por tramos de palabras (cada hilo escribe solo el suyo, sin atómicas), rangos
   cada 512 bits y traduce cada hijo a `T_PAGE | num`, `T_NODE | (hilo << shift | posición)` o
   `T_SLOW | num`.
5. `walkIndex` (`src/doc.zig:1284-1389`): recorrido en profundidad **sin recursión**, con pila
   explícita, eliminación de recursión de cola (árboles degenerados sin pila) y marca de visitado
   (ciclos). Produce `pages: []u32` y **tramos de atributos** (`AttrRun`): como los nodos de los
   que se hereda casi nunca cambian de una página a la siguiente, se guarda un tramo por cambio y
   se busca por bisección (`PageIndex.runOf`, `src/doc.zig:101-110`).

Lo que el índice dice coincide con lo que daría `resolve`: solo cuenta el object stream al que
apunta la xref y la primera copia de cada número (`src/doc.zig:1695-1698`).

#### Herencia y cajas

`makePage` (`src/doc.zig:1108-1125`):

- Heredables: `MediaBox`, `CropBox`, `Rotate`, `Resources`; lo de la página manda sobre lo
  heredado.
- `rect` normaliza las esquinas (min/max) y rechaza valores no finitos.
- `MediaBox` ausente, inválida o degenerada → Carta (`0 0 612 792`).
- `CropBox` se recorta a `MediaBox`; si queda vacía → `MediaBox`.
- `Rotate` se reduce a 0..359 y se redondea al múltiplo de 90 más cercano.
- `UserUnit` se lee solo de la página (no es heredable); ≤ 0 o no finito → 1.
- `PageInfo.width/height` = tamaño de la `CropBox` × `UserUnit`, antes de girar
  (`src/doc.zig:86-92`). `BleedBox`, `TrimBox` y `ArtBox` no se tratan aquí.

---

## 4. Decisiones de diseño y tradeoffs

### 4.1 `Dict` como vector de pares con búsqueda lineal

- **Qué:** `entries: []const Entry` y `get` lineal (`src/syntax.zig:14-26`).
- **Alternativas:** tabla hash por diccionario; claves internadas (enteros) con búsqueda binaria.
- **Por qué:** los diccionarios PDF tienen casi siempre menos de 10–15 claves; la búsqueda lineal
  sobre un bloque contiguo es más rápida que hashear la clave y no cuesta memoria extra. Las claves
  quedan como *slices* de la proyección (copia cero).
- **Coste:** O(n) por consulta en diccionarios grandes (por ejemplo `/CharProcs` de una fuente
  Type 3 o un `/Font` de recursos con cientos de entradas). Cada consulta compara cadenas, no
  enteros.

### 4.2 Arena por documento y caché sin desalojo

- **Qué:** todo `Obj` analizado vive en `Doc.arena_state`; la caché `num → Obj` nunca desaloja; los
  object streams decodificados se quedan en `objstms` hasta `close`.
- **Alternativas:** recuento de referencias, caché LRU con liberación, volver a analizar bajo
  demanda.
- **Por qué:** simplicidad y seguridad: cualquier `Obj`, `Dict` o `PageInfo` devuelto es válido
  hasta `close`, sin propiedad que gestionar, y se puede guardar en cachés de nivel superior
  (fuentes, recursos).
- **Coste:** la memoria crece con lo visitado. Recorrer un documento enorme página a página va
  acumulando diccionarios y object streams descomprimidos. Mitigaciones parciales: el índice de
  páginas no llena `objstms` (arenas por hilo reiniciadas), y los bytes ya leídos del fichero se
  sueltan con `releasePages`.

### 4.3 Caché indexada solo por número de objeto

- **Qué:** `cache: AutoHashMapUnmanaged(u32, Obj)`; la generación no interviene en la búsqueda ni
  en la xref.
- **Alternativas:** clave `(num, gen)` y comprobar la generación al leer.
- **Por qué:** la xref compacta no guarda generaciones, y en la práctica la generación casi nunca
  distingue nada útil (los generadores reutilizan números raramente y los ficheros rotos suelen
  tenerla mal).
- **Coste:** una referencia `n 1 R` a un objeto que en el fichero es `n 0 obj` se resuelve igual
  (la especificación diría `null`). La generación real del objeto sí se usa para el descifrado
  (`parseIndirectAt` la lee del propio objeto).

### 4.4 Xref de una palabra (u32/u64) sin generación ni índice

- **Qué:** codificación impar/par en `u32` si el fichero < 2 GiB (`src/doc.zig:19-49`).
- **Alternativas:** estructura `{tipo, desplazamiento, generación}` de 12–16 bytes; o guardar el
  índice dentro del object stream.
- **Por qué:** ficheros con decenas de millones de objetos: 4 bytes/objeto frente a 16 es la
  diferencia entre 200 MB y 800 MB. Las tablas grandes vienen a cero del sistema y solo ocupan las
  páginas tocadas.
- **Coste:** (a) localizar un objeto dentro de su object stream es una búsqueda lineal en `nums`
  (`indexOfScalar`); se hace una vez por objeto gracias a la caché, pero un object stream con N
  objetos todos visitados cuesta O(N²) comparaciones en total (N suele ser ≤ unos cientos);
  (b) sin generación (4.3); (c) la tabla se elige ancha o estrecha por el tamaño del fichero, no
  por los desplazamientos reales.

### 4.5 Las entradas libres no se registran

- **Qué:** filas `f` de la tabla clásica y tipo 0 de los xref streams se ignoran; la regla "gana
  la primera escritura" solo se aplica a entradas en uso.
- **Alternativa:** marcar explícitamente "libre" para que una sección nueva tape a las antiguas.
- **Por qué:** es lo que hace funcionar los ficheros híbridos (filas `f` en la tabla que el
  `/XRefStm` completa) y es tolerante con tablas que marcan como libres objetos que sí existen.
- **Coste:** un objeto borrado en una actualización incremental sigue siendo resoluble con su
  versión antigua. Rara vez importa para dibujar.

### 4.6 Confiar en `/Count` y descender; índice solo si hace falta

- **Qué:** `page_count = /Count` de la raíz si es plausible; cada página se busca descendiendo
  con `/Count`; el índice plano solo si el descenso es caro o el `/Count` no sirve.
- **Alternativas:** recorrer siempre el árbol al abrir (como hacen muchos lectores).
- **Por qué:** abrir un documento de un millón de páginas y dibujar la primera no debe recorrer el
  millón. El índice, cuando se necesita, se construye en paralelo y en un solo recorrido.
- **Coste:** si `/Count` miente, `page_count` es incorrecto: páginas "fantasma" que dan
  `PageNotFound` (en C, `ZPDF_ERR_PAGE`), o páginas reales inaccesibles si se queda corto. Si
  después se construye el índice (por `TooDeep` o por `textx/nav.zig:52`), `page_count` pasa a ser
  el real y puede cambiar durante la vida del documento.

### 4.7 Índice de páginas con lectura rápida de diccionarios y hash de conjuntos

- **Qué:** analizar object streams en paralelo con lectores especializados (`fastRec`,
  `quickRec`) y validar la pertenencia a la xref con `count + Σ splitmix64`.
- **Alternativas:** resolver cada nodo con `resolve` (serie, analizador completo, reserva memoria);
  consultar la xref por cada objeto.
- **Por qué:** en árboles degenerados el coste dominante era descomprimir y analizar; los lectores
  directos no reservan y el prefiltro SIMD descarta la mayoría de objetos sin mirarlos. La suma de
  hashes evita millones de accesos al azar a la tabla xref.
- **Coste:** mucha complejidad (≈ 1000 líneas de `doc.zig`); la comparación por suma de hashes es
  probabilística (una colisión de 64 bits haría aceptar un stream que no cuadra; improbable);
  tres caminos de análisis que deben coincidir con el analizador general. Los casos raros caen en
  `T_SLOW` y se resuelven con el analizador completo, lo que preserva la corrección.

### 4.8 Reparación por escaneo de `obj` con "gana el último"

- **Qué:** una pasada `indexOf("obj")` por todo el fichero; trailers buscados desde el final con
  tope de intentos.
- **Alternativas:** análisis completo de cada objeto durante el escaneo; heurísticas que validan
  cada candidato.
- **Por qué:** es lineal, barato y robusto frente a basura; los objetos se validan perezosamente
  al pedirlos. "Gana el último" refleja las actualizaciones incrementales.
- **Coste:** falsos positivos posibles (`12 0 obj` dentro de un stream sin comprimir o de una
  cadena se toma como objeto; si aparece después del real, lo sustituye). La detección de
  `/ObjStm` y `/XRef` mira solo 200 bytes tras `obj`. El tope de trailers
  (`16 + 128 MiB/tamaño`) puede, en teoría, no llegar al bueno si hay muchísimos rotos detrás; se
  acepta a cambio de no ser cuadrático. El trailer elegido es el último con `/Root`, aunque esa
  raíz no valga (entonces se busca un `/Catalog`).

### 4.9 Reconstrucción perezosa una sola vez

- **Qué:** también se reconstruye a mitad de uso si un desplazamiento resulta erróneo (`getObj`).
- **Alternativa:** reconstruir siempre al abrir si algo huele mal, o nunca después de abrir.
- **Por qué:** muchos ficheros tienen una xref casi bien con algún desplazamiento desviado; se
  abren rápido y solo se paga el escaneo si de verdad hace falta.
- **Coste:** una llamada inocente (`getObj`) puede tardar lo que tarda escanear el fichero entero
  y cambia el estado global del `Doc` (vacía tabla y caché), otra razón por la que `Doc` no puede
  compartirse entre hilos. Los objetos ya devueltos siguen siendo válidos (la arena no se libera),
  pero pueden no coincidir con lo que dé la nueva xref.

### 4.10 Errores que se tragan: `resolve` nunca falla

- **Qué:** casi toda la lectura devuelve `.null` u objetos vacíos ante datos corruptos; los
  filtros devuelven lo decodificado hasta el daño.
- **Alternativa:** propagar errores detallados.
- **Por qué:** el objetivo es dibujar lo que se pueda; un objeto roto no debe impedir ver el resto
  de la página.
- **Coste:** los fallos silenciosos son difíciles de diagnosticar (ver §8); no hay forma de
  distinguir "no existe" de "estaba roto" desde fuera.

### 4.11 `Doc` no es seguro entre hilos

- **Qué:** sin cerrojos en caché, arena ni xref; el paralelismo interno opera sobre bytes.
- **Alternativas:** mutex global, caché concurrente.
- **Por qué:** el dibujo de una página ya reparte el trabajo pesado (rasterización, inflate,
  imágenes) entre hilos sobre datos propios; poner un cerrojo en cada `resolve` penalizaría el
  camino más caliente del intérprete.
- **Coste:** dos páginas del mismo documento no se pueden dibujar a la vez desde hilos distintos
  (hay que abrir el documento dos veces); el código paralelo debe preparar en serie todo lo que
  necesite del `Doc` (como hace `buildPageIndex`).

### 4.12 Inflate propio en lugar de zlib/`std.compress`

- **Qué:** implementación con tablas de 11/9 bits, pares de literales, camino rápido y salida
  genérica.
- **Alternativas:** `std.compress.flate`, zlib, libdeflate.
- **Por qué:** sin dependencias; y sobre todo necesidades que ninguna biblioteca cubre a la vez:
  reanudar a mitad de bloque con salida llena, parar en un bit concreto (`stop_bit`), salida
  `u16` con marcadores, cambio de tipo a mitad de bloque, descodificación de símbolos sin aplicar,
  y tolerancia (conservar lo decodificado ante un error).
- **Coste:** código delicado (≈ 1400 líneas) que hay que mantener y probar; no se comprueba
  Adler-32 (un flujo corrupto que decodifica sin error de formato pasa como bueno); el diccionario
  preestablecido no se soporta.

### 4.13 Inflate paralelo especulativo con marcadores `u16`

- **Qué:** cortes arbitrarios, búsqueda de inicios por fuerza bruta, salida `u16` hasta 32 KiB
  limpios, encadenado en serie, traducción en paralelo, rescate secuencial.
- **Alternativas:** inflate en serie (limitado a un núcleo, ~cientos de MB/s); exigir flujos con
  puntos de vaciado completos (no se controla el generador); índice de bloques precalculado.
- **Por qué:** imágenes de gigapíxeles, xref de millones de entradas y sombreados enormes son
  Deflate de cientos de MB que dominarían el tiempo total.
- **Coste:** (a) la parte con marcadores usa el doble de memoria y ancho de banda; (b) el
  encadenado es serie (aunque barato); (c) buscar inicios cuesta CPU extra (`t_find` en el perfil);
  (d) flujos hechos solo de bloques almacenados o fijos no tienen inicios detectables: un trozo sin
  inicio queda vacío y el anterior lo atraviesa en serie, así que el paralelismo se pierde pero no
  la corrección; (e) la sincronización sin barreras (estados atómicos, turnos) es sutil: el fallo
  del turno del anillo (12185ec) es un ejemplo.

### 4.14 Dos motores paralelos (pinflate y symflate)

- **Qué:** pinflate para consumidores que aceptan bloques (ordenados o no); symflate para un
  consumidor en orden que quiere la salida directamente en sus búferes.
- **Por qué:** para contenidos de página, aplicar símbolos en el hilo productor evita los
  marcadores, la salida intermedia y la traducción; para imágenes y xref, la entrega desordenada
  de pinflate permite consumir en paralelo.
- **Coste:** dos implementaciones con lógica de trozos e inicios parecida; la aplicación de
  símbolos de symflate es estrictamente serie (cota de rendimiento: un núcleo copiando).

### 4.15 Tope `max_out` por llamador

- **Qué:** cada `decodeStream` recibe su límite de salida.
- **Alternativa:** un límite global o una razón máxima de compresión.
- **Por qué:** cada uso sabe qué es razonable (una fuente no mide 1 GiB; una imagen sí puede).
- **Coste:** la salida se trunca en silencio; el límite es aproximado (Flate puede pasarse hasta
  ~300 bytes del tope). La heurística por razón de compresión solo existe en `cstream`.

### 4.16 Cifrado preparado pronto y descarte de lo leído

- **Qué:** `setupCrypt` antes de validar la raíz, vaciado de caché y, durante la apertura, de los
  object streams decodificados.
- **Por qué:** documentos cuyo catálogo, árbol o incluso `/Encrypt` están en object streams
  cifrados (commits 496564e y 3172faf).
- **Coste:** se decodifican dos veces los object streams leídos antes de conocer el cifrado; hay
  que copiar los nombres de `/CF` para no apuntar a memoria liberada.

### 4.17 Proyección del fichero y liberación de páginas

- **Qué:** `mmap` privado de solo lectura y `releasePages` (Linux: `MADV_DONTNEED`; macOS: volver a
  proyectar encima con `MAP_FIXED`; Windows: `VirtualUnlock`), agrupando trozos de 4 MiB
  (`src/platform.zig:66-132`).
- **Por qué:** copia cero y memoria residente acotada al leer ficheros mayores que la RAM; el
  sistema vuelve a leer del fichero si hace falta.
- **Coste:** si el fichero cambia en disco mientras está abierto, el contenido observado cambia
  (comportamiento estándar de `mmap`); en macOS cada liberación rehace la proyección bajo un
  cerrojo global.

---

## 5. Límites conocidos y robustez frente a PDFs dañados

### Topes numéricos

| Límite | Valor | Dónde |
|---|---|---|
| Objetos en la xref | 50 000 000 | `src/doc.zig:233`, `335`, `400`, `597` |
| Secciones en la cadena `/Prev` | 2000 | `src/doc.zig:272` |
| Búsqueda de `startxref` | último 1 MiB | `src/doc.zig:215-229` |
| `%PDF-` | 1 KiB (base y versión) / 1 MiB (aceptación) | `src/doc.zig:185-191` |
| Saltos de referencia en `resolve` | 32 | `src/doc.zig:704` |
| Profundidad de `getObj` | 64 | `src/doc.zig:712` |
| Anidamiento de arrays/diccionarios | 200 | `src/syntax.zig:493`, `515` |
| Objetos por object stream (`/N`) | 10 000 000 | `src/doc.zig:2451` |
| Salida de object stream / xref stream decodificado | 1 GiB | `src/doc.zig:2453`, `435` |
| Campos `/W` | 0..8 bytes | `src/doc.zig:407` |
| Filtros encadenados | 8 | `src/doc.zig:865-876` |
| Descenso de páginas | 64 hijos o 16 object streams | `src/doc.zig:1077` |
| `/Count` aceptado | (0, 10^8) | `src/doc.zig:970` |
| Cadena `/Parent` de `singlePage` | 64 | `src/doc.zig:982` |
| Hijos por nodo en el índice | < 2^26 | `src/doc.zig:2416` |
| Trailers probados al reconstruir | `16 + 128 MiB / tamaño` | `src/doc.zig:610` |
| Filtros de cifrado con nombre (`/CF`) | 8 | `src/crypt.zig:48` |
| Contraseña | 128 bytes (127 en R6) | `src/crypt.zig:174`, `373` |
| Inflate paralelo | ≥ 4 MiB comprimidos (Flate genérico); ≥ 16 MiB (contenidos, symflate) | `src/filters.zig:284`, `src/render/cstream.zig:36` |
| Salida en vuelo de pinflate | 32 MiB (8 MiB en la xref) | `src/pinflate.zig:419`, `src/doc.zig:531` |
| Listas de símbolos de symflate | 40 MiB | `src/symflate.zig:33` |

### No soportado o con semántica simplificada

- Manejadores de seguridad distintos del estándar; contraseñas por API; aplicación de permisos.
- Generaciones: no distinguen objetos (4.3). Entradas libres: no tapan versiones antiguas (4.5).
- Adler-32 no verificado; diccionarios preestablecidos de zlib.
- Hint tables de documentos linealizados: no se usan (no hay referencias a `/Linearized` en esta
  capa); un documento linealizado se lee como cualquier otro.
- `decodeStreamRaw` no avisa si queda un filtro sin aplicar (imagen o desconocido).
- `BleedBox`/`TrimBox`/`ArtBox` no se calculan en `PageInfo`.
- Raíz de páginas como diccionario directo (no referencia) en el catálogo: si hace falta el índice
  plano, `walkIndex` devuelve `Error.Damaged` (`src/doc.zig:1292-1295`); el descenso por `/Count`
  sí funciona.

### Tolerancias explícitas (resumen)

- Desplazamientos contados desde `%PDF-`; desplazamientos imposibles saturados; filas de xref con
  formato irregular.
- `/Length` erróneo o indirecto roto: se busca `endstream`; miles de streams sin él, sin repetir la
  búsqueda.
- Números de 19 cifras o más que no caben en un `i64`: se leen como reales (`src/syntax.zig:171`).
- Subsección de xref cuyo inicio más su cuenta desborda un entero: se descarta esa tabla
  (`src/doc.zig:337`).
- Números con signos repetidos o sueltos; cadenas y arrays sin cerrar; claves basura.
- `/Pages` que apunta a una página; `MediaBox` ausente o degenerada; `Rotate` no múltiplo de 90.
- Deflate cortado o sin bloque final, LZW con códigos imposibles, ASCII85 con basura: se conserva
  lo decodificado.
- Miles de `trailer` rotos (tope de intentos); trailers sin `/Root` (xref streams, luego
  `/Catalog`).
- Ficheros mal intencionados (commit 7cd9e57): topes de salida en LZW/RunLength, `/Length` de
  cifrado negativo o cero; `/O` de menos de 32 bytes, completada con ceros.

### Errores (`Error` de `src/doc.zig:17`)

| Error | Cuándo |
|---|---|
| `NotPdf` | menos de 8 bytes o sin `%PDF-` en el primer MiB |
| `Damaged` | sin xref recuperable ni catálogo; `/Pages` ausente; xref > 50 M; `n g obj` mal formado o con número inesperado (interno, provoca reconstrucción); object stream sin `/N` o `/First` |
| `Encrypted` | manejador no estándar, contraseña incorrecta (salvo modo bloqueado), página o stream que necesita una clave que no se tiene |
| `PageNotFound` | índice fuera de rango, `/Count` mentiroso, nodo sin `/Kids` |
| `OutOfMemory` | sin memoria |
| `Unsupported`, `BadData` | declarados en el conjunto pero no generados en `doc.zig`; los filtros devuelven su propio `filters.Error.BadData` cuando un Flate no produce nada |

La API en C convierte los errores de apertura en texto con `@errorName` y los de página en
`ZPDF_ERR_PAGE` o `ZPDF_ERR_MEM` (`src/capi.zig:64-66`, `158`).

---

## 6. Rendimiento

No hay cifras medidas en el código de esta capa salvo las de los comentarios citados; lo que sigue
describe dónde está el coste y cómo se ha atacado.

- **Apertura:** con una xref sana y `/Count` válido, abrir es leer las secciones de xref y el
  catálogo: no se recorre el árbol de páginas. Las tablas clásicas grandes se leen con un camino
  de posiciones fijas; los xref streams grandes, en flujo y en paralelo, sin búfer del stream
  entero.
- **Xref enorme:** `applyBuffer` reparte por bloques de 65 536 entradas en paralelo; la tabla de
  `u32` llega a cero del sistema sin `memset`.
- **Árbol de páginas degenerado:** índice en paralelo, prefiltro SIMD de 32 bytes, lectores sin
  reservas y comparación de conjuntos por hash; recorrido iterativo con tramos de atributos.
- **Inflate secuencial:** el comentario de cabecera resume las técnicas (consulta directa de 11
  bits con pares, recarga sin ramas, camino rápido con 4 literales por recarga, copias
  vectoriales). `dbg-inflate` mide MB/s sobre un trozo concreto de un fichero.
- **Inflate paralelo:** escala con los núcleos mientras el flujo tenga bloques dinámicos
  frecuentes; el encadenado y (en symflate) la aplicación son las partes serie. Con
  `ZPDF_PROF=1` se imprimen: trozo y número, tiempos sumados de buscar/descomprimir/entregar/
  esperar, número de rescates secuenciales, pico de memoria en vuelo y bloques usados
  (`src/pinflate.zig:1022-1027`).
- **Conjunto de trabajo:** `releaseRaw`/`releasePages` sacan de la memoria del proceso los bytes
  del fichero que ya no se leerán (tablas de xref de texto, object streams escaneados, entrada de
  pinflate y symflate ya encadenada).
- **Coste oculto:** la primera llamada que encuentre un desplazamiento erróneo paga un escaneo
  completo del fichero (4.9).

---

## 7. Opciones y variables de entorno

| Variable | Efecto en esta capa |
|---|---|
| `ZPDF_PASSWORD` | Contraseña (de usuario o propietario) para documentos cifrados. Se lee una vez por proceso. |
| `ZPDF_PROF` | Tiempos por consola: lectura de xref (`xref: … KB (plan), plan … ms, entradas … ms`), `initPages`, `descenso`, construcción del índice (lista, diccionarios, escaneo, mapas, recorrido, MB descomprimidos) y estadísticas de pinflate. |
| `ZPDF_THREADS` | Número de hilos del pool (`src/platform.zig:219`): afecta a pinflate, symflate, el índice de páginas y el reparto de la xref. |

Parámetros internos relevantes (constantes, no configurables en tiempo de ejecución): umbral de
Flate paralelo 4 MiB (`src/filters.zig:284`), `CHUNK`, `OUT_TARGET`, `CHUNK_MIN`, `INFLIGHT_MAX`
(`src/pinflate.zig:31`, `416-419`), `CHUNK`, `BUDGET`, `LANES` de symflate
(`src/symflate.zig:22-38`), `XREF_BIG` (`src/doc.zig:53`). `pinflate.Opts`
(`src/pinflate.zig:444-460`) permite a cada llamador ajustar `expect`, `chunk`, `inflight_max`,
`release_input`, `slots`, `workers` y `prefetch`.

---

## 8. Cómo depurar y puntos de extensión

### Depurar

- **¿Se reconstruyó la xref?** `Doc.reconstructed` lo dice. Para forzar el camino, basta con
  quitar o corromper el `startxref` de una copia del fichero.
- **Errores tragados:** `resolve` devuelve `.null` y `getObj` lo cachea; no hay registro. Para
  investigar, se puede llamar a `parseIndirectAt(off, num)` directamente con el desplazamiento de
  `xref.get(num) >> 1` y ver el error. `ZPDF_DEBUG=1` existe en otras capas (ver
  [01-arquitectura.md](01-arquitectura.md)), no en esta.
- **Xref:** `xref.get(n)`: impar → desplazamiento `>> 1`; par → object stream `(v >> 1) - 1`.
- **Streams:** comprobar `Decoded.image_filter` tras `decodeStream` para detectar filtros no
  aplicados; comparar con el tamaño esperado si se sospecha de truncado por `max_out`.
- **Inflate:** `zig build` instala `dbg-inflate`: `dbg-inflate fichero desplazamiento longitud`
  descomprime en serie e imprime MB/s; con un cuarto argumento cualquiera usa `pinflate.run`
  (`src/dbg_inflate.zig`). Para aislar un fallo del paralelo, compárese con `inflateAlloc`; el
  número de "rescates" en `ZPDF_PROF` indica inicios falsos o trozos fallidos.
- **Carreras:** la CI ejecuta las pruebas con ThreadSanitizer (commit 01af06f; ver
  [09-pruebas-ci.md](09-pruebas-ci.md)). Las pruebas de pinflate/symflate/filters cubren varios tamaños de trozo con
  `src/testdata/chunks.z`.
- **Pruebas de esta capa:** `src/syntax.zig:565` (números), `src/inflate.zig:1319-1362`,
  `src/pinflate.zig:474`, `1033`, `src/symflate.zig:238`, `src/filters.zig:313-375` y las de
  `src/doc.zig:2516-2573` (`/Pages` a página, cifrado solo de adjuntos, miles de trailers rotos).
  Duda abierta: el bloque `test` de `src/zpdf.zig` enumera `syntax`, `inflate`, `pinflate`,
  `symflate` y `filters`, no `doc`; no se ha comprobado aquí (sin compilador disponible) si las
  pruebas de `doc.zig` entran en `zig build test` por estar el fichero importado desde otros
  módulos analizados.

### Extender

- **Nuevo filtro no gráfico:** añadir la función en `filters.zig` (respetando `max_out` si puede
  expandir) y una rama en `decodeStreamHint` (`src/doc.zig:890-914`), antes del `else` que trata
  todo lo desconocido como filtro de imagen pendiente.
- **Nuevo filtro de imagen:** no se toca esta capa: llega como `image_filter` (ver
  [06-imagenes-color.md](06-imagenes-color.md)).
- **Otro manejador de seguridad o contraseña por API:** `Crypt.init`/`authenticate` y
  `password()` (`src/crypt.zig:64-185`); `setupCrypt` (`src/doc.zig:664-695`) traduce sus errores.
  Una API de contraseña requeriría pasarla desde `openFile`/`openMemory` hasta `Crypt.init`.
- **Atributos heredables adicionales:** `Inherited`/`takeInherited` (`src/doc.zig:1053-1060`),
  `AttrRun`, los bits `F_*` y los tres lectores del índice (`fastRec`, `quickRec`,
  `recFromDict`), que deben mantenerse coherentes.
- **Consumidor de inflate paralelo:** implementar `consume(bytes)` (ordenado) o
  `consumeAt(w, offset, bytes)` (desordenado, seguro entre hilos; `w` identifica al hilo y nunca
  se usa en dos a la vez) y usar `pinflate.runOpts`/`runUnorderedOpts` con un asignador seguro
  entre hilos (nunca una arena).

---

## 9. Glosario

| Término | Significado |
|---|---|
| **xref** | Tabla de referencias cruzadas: dónde está cada objeto. Clásica (texto) o xref stream (binaria, comprimida). |
| **Sección / `/Prev`** | Cada actualización incremental añade una sección de xref que apunta a la anterior con `/Prev`. |
| **Fichero híbrido** | Tabla clásica cuyo trailer apunta además a un xref stream con `/XRefStm`. |
| **Object stream** | Stream (`/Type /ObjStm`) que contiene varios objetos sin stream, comprimidos juntos; cabecera `num off …` y `/First`. |
| **Reconstrucción** | Recuperar la xref escaneando el fichero cuando la declarada no sirve. |
| **Trozo** | En pinflate/symflate, porción del flujo comprimido asignada a una tarea. |
| **Inicio de bloque** | Bit donde empieza un bloque Deflate dinámico; se busca por fuerza bruta en cada trozo. |
| **Marcador** | Valor `u16` ≥ 256 que representa un byte aún desconocido de la ventana de 32 KiB anterior a un trozo. |
| **Ventana** | Los últimos 32 KiB de salida, a los que pueden referirse las copias de Deflate. |
| **Encadenar** | Recorrer los trozos en orden fijando para cada uno su ventana real y su posición en la salida. |
| **Casilla / anillo** | `Slot` de pinflate; hay `hilos + 4`, reutilizadas en círculo (`k % nslots`), con turno. |
| **En vuelo** | Salida descomprimida aún no entregada al consumidor; acotada por `inflight_max`. |
| **Símbolos sin aplicar** | Literales y copias (`Syms`) descodificados sin escribir la salida (symflate). |
| **Tramo de atributos** | `AttrRun`: rango de páginas consecutivas que heredan `MediaBox`/`CropBox`/`Rotate`/`Resources` de los mismos nodos. |
| **Modo bloqueado** | Documento cifrado cuya contraseña no se conoce pero con `/StmF` y `/StrF` `/Identity`: se lee todo salvo los streams con filtro de cifrado propio. |
