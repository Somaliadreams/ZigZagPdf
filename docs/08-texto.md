# 08 · Texto, búsqueda, navegación y visor

## Propósito y alcance

Este capítulo explica cómo `zpdf` convierte el contenido de una página en **texto con posiciones**
(caracteres, palabras y líneas con su caja en la página), cómo **busca** en ese texto, cómo lee la
**navegación** del documento (índice o *outline*, destinos con nombre, anotaciones `/Link`) y cómo
el **visor de Windows** (`zpdf-view`) usa todo eso junto con el rasterizador.

Cubre:

- El módulo `zpdf.textx` (`src/textx.zig` y `src/textx/*`): extracción, mapeo a Unicode, orden de
  lectura, búsqueda y navegación.
- Las órdenes `text`, `search`, `outline` y `links` de la CLI (`src/main.zig`).
- El visor nativo de Windows: `src/viewer_win32.zig`, `src/viewer/engine.zig`,
  `src/viewer/features.zig` y `src/viewer/win32.zig`.

No cubre (véanse los otros capítulos):

- Lectura del fichero, xref, `Doc.getPage`, decodificación de streams → [02-documento.md](02-documento.md).
- El intérprete de dibujo y el `Renderer` que el visor usa para pintar → [03-interprete.md](03-interprete.md) y
  [04-rasterizacion.md](04-rasterizacion.md).
- Carga de programas de fuente y dibujo de glifos (contornos, sustitución por fuentes del sistema) →
  [05-fuentes.md](05-fuentes.md). Aquí solo se trata la parte de **métricas y Unicode** que necesita la extracción.
- La arquitectura general, la API pública y el modelo de hilos del motor → [01-arquitectura.md](01-arquitectura.md).

Convención de coordenadas de todo `textx` (`src/textx.zig:2-3`): **espacio de usuario por defecto de
la página**, antes de aplicar `/Rotate` y sin `/UserUnit`, con `y = 0` abajo. Quien muestre los
rectángulos (el visor) los lleva a pantalla con el CropBox, `/Rotate` y `/UserUnit`.

Restricción de hilos (`src/textx.zig:5-6`): `Doc` no es seguro entre hilos, así que todo `textx`
debe llamarse desde el hilo que use ese `Doc` o con el `Doc` protegido por el llamante. El visor lo
resuelve haciendo que un único hilo de trabajo sea dueño del `Doc` (ver «El visor»).

## Mapa de ficheros

| Fichero | Líneas | Responsabilidad |
|---|---:|---|
| `src/textx.zig` | 139 | Fachada pública: `extractPage`, `search`, `Session` (caché de texto por documento), reexporta tipos de `nav`, `extract` y `search`. |
| `src/textx/extract.zig` | 826 | Intérprete ligero de contenidos solo para texto, emisión de un carácter por glifo, agrupación en líneas y palabras, `PageText` (`charAt`, `rangeRects`, `textRange`), caché de fuentes y formularios. |
| `src/textx/fonts.zig` | 885 | Fuentes vistas desde la extracción: decodificación de códigos (simples, Type0 con CMaps), anchos, ascendente/descendente, **mapa a Unicode** (ToUnicode, codificaciones, nombres de glifo, CMaps Uni*, cmap inverso de TrueType). También exporta `parseToUnicode`, que usa el render. |
| `src/textx/names.zig` | 264 | Nombres de glifo → Unicode (complemento de `src/render/encodings.zig`), anchos aproximados de las 14 fuentes estándar y lectura de la codificación incorporada de un Type 1 incrustado. |
| `src/textx/order.zig` | 118 | Orden de lectura de las líneas: detección de desorden y cortes X‑Y. |
| `src/textx/search.zig` | 157 | Plegado (minúsculas, ligaduras, comillas, guiones, espacios), índice plegado por página y búsqueda con rectángulos. |
| `src/textx/nav.zig` | 364 | Outline, destinos (arrays, nombres en `/Dests` y en el árbol `/Names`), acciones GoTo/URI, anotaciones `/Link`, cadenas de texto PDF (UTF‑16/UTF‑8/PDFDocEncoding). |
| `src/main.zig` (parte) | ~90 de 191 | Órdenes `text`, `search`, `outline`, `links` (`src/main.zig:100-191`). |
| `src/viewer_win32.zig` | 2105 | Interfaz del visor: ventana, disposición continua, zoom, desplazamiento suave, caché LRU de mosaicos, pintado GDI, caja de búsqueda / ir a, panel de índice, enlaces, configuración persistente, recorrido automático de pruebas. |
| `src/viewer/engine.zig` | 507 | Hilo de trabajo del visor: único dueño de `Doc` y `Renderer`; cola de peticiones (abrir, mosaicos, índice, búsqueda), cancelación, respuesta por `PostMessage`. |
| `src/viewer/features.zig` | 137 | «Enganches» del visor hacia `textx`: búsqueda por página (con `Session` global del hilo de trabajo), índice y enlaces, convertidos a tipos propios del visor. |
| `src/viewer/win32.zig` | 423 | Declaraciones Win32 mínimas (la std de Zig 0.15 casi no trae), `shell32` cargado en tiempo de ejecución, DPI por monitor. |

Nota sobre la historia: el repositorio tiene un primer commit que importa el código ya hecho
(`3c89524`), así que el *porqué* de la mayoría de decisiones de este capítulo está en los
comentarios del código y no en mensajes de commit. Los commits posteriores que tocan estos ficheros
son pocos y se citan donde corresponde (`9539f99`, `7cd9e57`, `09258f7`, `b0b41ee`, `ca440a0`).

## Cómo funciona

### Vista general de la extracción

```mermaid
flowchart LR
    A[Contents de la página<br/>stream o array] --> B[Interp ligero<br/>extract.zig:218]
    F[Form XObjects<br/>doForm] --> B
    B -->|por glifo| C[emit: Raw<br/>caja, línea base, gap]
    C --> D[buildLines<br/>líneas y cortes de palabra]
    D --> E[readingOrder<br/>order.zig]
    E --> G[compose<br/>Char / Word / Line / text]
    G --> H[PageText]
    H --> S[search.zig<br/>índice plegado]
    H --> V[visor / CLI]
    FT[fonts.zig<br/>métricas + Unicode] -.-> B
```

La entrada pública es `extract.extractWith(gpa, doc, cache, page_index)`
(`src/textx/extract.zig:683`). `textx.extractPage` crea una `Cache` de un solo uso
(`src/textx.zig:33-37`); `textx.Session` guarda una `Cache` y los `PageText` ya extraídos para todo
el documento (`src/textx.zig:57-133`).

### Un intérprete propio y ligero, no el de dibujo

La extracción **no reutiliza** el intérprete de `src/render/interp.zig`. Tiene el suyo
(`Interp`, `src/textx/extract.zig:218-562`) que solo sigue lo que afecta a la posición del texto:

- Pila de estado `q`/`Q` (con tope de 4096 niveles, `extract.zig:335`) y `cm` sobre la CTM.
- Estado de texto: `BT`, `Tc`, `Tw`, `Tz`, `TL`, `Ts`, `Tf`, `Td`, `TD`, `Tm`, `T*`
  (`extract.zig:345-373`).
- Operadores que muestran texto: `Tj`, `'`, `"`, `TJ` (`extract.zig:374-412`).
- `Do` solo para Form XObjects (`extract.zig:413-417`, `doForm` en `extract.zig:427-463`).
- `BI … ID … EI`: se salta la imagen en línea buscando `EI` rodeado de blancos
  (`skipInlineImage`, `extract.zig:565-583`).

Todo lo demás (trazados, colores, imágenes, sombreados, recortes, contenido opcional) se ignora.
Las palabras clave de más de 3 caracteres ni siquiera se despachan (`extract.zig:316`). El analizador
léxico es el común (`syn.Lexer`); los arrays y diccionarios se analizan con `syn.Parser` sobre una
arena de trabajo que se reinicia cuando pasa de 1 MB (`extract.zig:301-322`). La pila de argumentos
tiene 32 huecos y, si se llena, descarta los más antiguos (`extract.zig:244-252`), de modo que un
contenido con basura no hace crecer la memoria.

Los operandos inválidos valen 0 (`num`, `extract.zig:255-261`): un número no finito o un argumento
que falta no aborta el contenido.

Por qué un intérprete aparte se discute en «Decisiones de diseño».

### Formularios (Form XObjects)

`doForm` (`extract.zig:427-463`):

1. Rechaza si la profundidad llega a 16 (`active: [16]u32`, `extract.zig:234`) o si se agotó el
   presupuesto `forms_left` (2^20 formularios por página, `extract.zig:233`; añadido en `09258f7`
   porque un formulario que llama dos veces al siguiente crece como 2^n).
2. Evita ciclos: si el número de objeto ya está en la pila de activos, no entra
   (`extract.zig:431-433`).
3. Aplica `/Matrix` a la CTM, usa `/Resources` del formulario o, si no tiene, los del padre
   (`extract.zig:438-446`).
4. Obtiene el contenido decodificado de la `Cache` (`formContent`, `extract.zig:165-176`): se guardan
   formularios de menos de 4 MB mientras el total no pase de 64 MB; los demás se decodifican y se
   liberan en cada uso.
5. Guarda y restaura `gs`, `Tm`, `Tlm` y la altura de la pila `q/Q`, de modo que un formulario
   desequilibrado no contamina al llamante (`extract.zig:449-462`).

### Posición de cada glifo

`show` (`extract.zig:465-490`) recorre la cadena código a código con `Font.nextCode` (un byte en
fuentes simples; en Type0, según el CMap, ver más abajo). Para cada código:

- `cid = f.cidOf(code)` y `w = f.width(code, cid)` en milésimas de em (`fonts.zig:171-206`). En
  Type 3 sin `/Widths` para ese código, el ancho sale del `d0`/`d1` del procedimiento del glifo
  (`type3Width`, `fonts.zig:490-523`), que solo lee los primeros 16 tokens.
- Matriz de representación del texto, como en la norma:
  `Trm = [fs·Th 0 0 fs 0 rise] × Tm × CTM` (`extract.zig:476`). `Matrix.mul(m, n)` aplica primero
  `m` y luego `n` (vector fila, `src/render/geom.zig:19`).
- Avance horizontal: `tx = (w/1000·fs + Tc + Tw?)·Th`, donde `Tw` solo se suma si el código es de
  **un byte y vale 32** (`single_space`, `extract.zig:477,484`), como pide la norma.
- Avance vertical (fuentes con `WMode 1`): `ty = w1/1000·fs + Tc + Tw?` con `w1` de `/W2` o `/DW2`
  (`extract.zig:478-482`). Esto se corrigió en `9539f99` («Escritura vertical: /DW2, /W2 y vector de
  posición»): antes avanzaba el ancho horizontal y colocaba la caja en el origen horizontal. Las
  métricas verticales son las mismas que usa el dibujo (`src/render/vmetrics.zig`, compartido).
- Los números de un `TJ` desplazan `Tm` en `−v/1000·fs·Th` (horizontal) o `−v/1000·fs` (vertical)
  sin emitir nada (`extract.zig:395-407`). Por eso un *kerning* negativo grande en un `TJ` se ve
  como hueco geométrico y puede producir un espacio inferido (ver más abajo).

`emit` (`extract.zig:494-561`) convierte el glifo en un registro `Raw`:

- **Unicode**: `f.unicode(code, cid, &buf)` (hasta 8 code points). Si no hay Unicode y no es el
  byte 32, el glifo **se descarta** («sin Unicode: no aporta texto», `extract.zig:499`). Si es un
  espacio (`' '`, NBSP, tabulador, U+3000, CR/LF, U+2000–U+200B) se marca `space` y no aporta code
  points (`extract.zig:498-504`).
- **Caja**: en horizontal, el rectángulo `[0, w/1000] × [descent, ascent]` en espacio de glifo
  pasado por `Trm` (`extract.zig:513-517`); en vertical, `[−vx, −vx+w] × [−vy, −vy+1000]`/1000
  (`extract.zig:523-531`). El resultado se reduce a su rectángulo alineado con los ejes. **No es la
  caja real de tinta del glifo**, sino la caja de la línea de la fuente (ascendente/descendente del
  `FontDescriptor`, acotadas en `descriptorMetrics`, `fonts.zig:270-277`, o `FontBBox` en Type 3).
- **Línea base**: dirección unitaria `(dx, dy)` del eje x del glifo (o del −y en vertical),
  proyecciones `u0` (origen), `u1` (origen + avance real con `Tc`/`Tw`) a lo largo de la línea y `v`
  perpendicular (`extract.zig:518-522, 555-557`). Esto permite agrupar texto girado igual que el
  horizontal.
- **Tamaño efectivo**: longitud del eje perpendicular de `Trm` (`extract.zig:522, 536`). Glifos con
  tamaño ≤ 0,05 pt o coordenadas no finitas se descartan (`extract.zig:538`).
- **Recorte de página**: si el centro de la caja cae fuera del CropBox (con 2 pt de margen), no
  cuenta (`extract.zig:541-544`). No se tienen en cuenta los trazados de recorte (`W n`).
- **Umbral de palabra**: `gap = clamp(space_w/1000 · 0,5, 0,08, 0,15) · size`
  (`extract.zig:547, 559`). Es decir, un hueco de entre 0,08 y 0,15 em (según el ancho del espacio
  de la fuente) separa palabras.

El ancho del espacio de la fuente (`space_w`) se estima así:

- Simples y Type 3: ancho del código 32 si existe y pasa de 50; si no, 0,45 × ancho medio
  (`fonts.zig:423, 486`).
- Type0: 0,3 × `/DW` (`fonts.zig:568`).

### De glifos a líneas y palabras: `buildLines`

`buildLines` (`extract.zig:596-660`) recorre los `Raw` **en el orden del contenido** y decide para
cada uno si continúa la línea actual:

- **Misma línea** si la dirección es casi igual (coseno > 0,995, `sameDir`, `extract.zig:591-593`) y
  la distancia perpendicular `|v − l_v|` es menor que 0,5 × el mayor tamaño
  (`extract.zig:608`). Así un subíndice o superíndice se queda en su línea. Si llega un glifo más de
  un 20 % mayor, la línea adopta su línea base y tamaño (`extract.zig:640-643`).
- **Espacios explícitos**: un glifo espacio no se guarda; si tiene anchura real (> 0,08 em) deja
  pendiente un corte de palabra (`extract.zig:609-616`). Un espacio de anchura nula (marca de corte
  en URLs, según el comentario) no separa.
- **Negrita falsa**: si el mismo texto se dibuja dos veces casi en el mismo sitio (< 0,2 em en `u` y
  `v`), el segundo se ignora (`extract.zig:617-625`).
- **Hueco enorme** en la misma línea base (`u0 > l_end + 2,5 × tamaño`): se abre un **trozo** nuevo
  marcado `cont = true` (posible columna o celda) (`extract.zig:626-633`).
- **Avance normal** (`u0 > l_end − 0,6 × tamaño`): mismo trozo; hay corte de palabra si había un
  espacio pendiente o el hueco supera `gap` (**espacio inferido**, `extract.zig:634-643`).
- En cualquier otro caso (otra dirección, otra línea base, o un salto hacia atrás mayor de 0,6 em)
  empieza **línea nueva** (`extract.zig:644-656`).

Consecuencia importante: el orden del contenido manda dentro de una línea. El algoritmo **no ordena
los glifos por `x`**; si el productor dibuja una línea en dos pasadas (por ejemplo, primero las
letras y luego los acentos, o de derecha a izquierda), se parte en varias líneas.

### Composición: `compose`

`compose` (`extract.zig:724-826`):

1. Calcula para cada trozo un `LineInfo` (rectángulo, si es horizontal `dx > 0,98`, tamaño, `cont`)
   y pide el orden de lectura a `order.readingOrder` (`extract.zig:743-756`).
2. Descarta **líneas duplicadas**: una línea con el mismo texto que alguna de las 4 anteriores y
   posiciones a menos de 0,25 em (sombras o negrita falsa por líneas enteras;
   `duplicateLine`, `extract.zig:663-674, 765-775`).
3. Si **no** hubo reordenación, los trozos `cont` vuelven a unirse a su línea (`extract.zig:776-777`)
   separados por un espacio. Si hubo reordenación, cada trozo es una línea.
4. Emite `Char`, `Word`, `Line` y el texto UTF‑8: palabras separadas por `' '`, líneas por `'\n'`
   (`extract.zig:59-60, 781, 795`). Cada `Char` guarda `text_off`, el byte de `text` donde empieza,
   lo que permite pasar de caracteres a texto sin recalcular. El ángulo de la línea (0, 90, 270…)
   se calcula con `atan2` (`extract.zig:785-787`).
5. Los code points de control (< 0x20) y los sustitutos sueltos se escriben como espacio
   (`appendUtf8`, `extract.zig:676-681`).

Estructura resultante (`PageText`, `extract.zig:53-125`), toda en una arena propia:

```
chars[]  ─ cp_off/cp_len → cps[]       (varios code points en ligaduras)
         ─ line          → lines[]
         ─ rect, size, angle, text_off → text (UTF-8)
words[]  ─ first, count, rect
lines[]  ─ first_word, word_count, first_char, char_count, rect, angle
fold / fold_char / fold_ci             (índice de búsqueda, perezoso)
```

Ayudas pensadas para un visor:

- `charAt(x, y, tol)`: carácter bajo el punto o el más cercano a menos de `tol` (búsqueda lineal,
  `extract.zig:77-92`).
- `rangeRects(first, last)`: un rectángulo por línea tocada (`extract.zig:96-114`).
- `textRange(first, last)`: el texto con los separadores intermedios, sin los finales
  (`extract.zig:117-124`).

### Mapeo a Unicode (`fonts.zig` y `names.zig`)

`fonts.zig` carga de cada fuente **solo métricas y mapas**, nunca contornos
(`src/textx/fonts.zig:1-2`). La carga se cachea por número de objeto (o por puntero si el
diccionario es directo) en `Cache.getFont` (`extract.zig:150-162`); un fallo de carga también se
cachea (como `null`) para no reintentarlo en cada `Tf`. Cada carga usa una arena temporal para lo
que no hace falta conservar (programas de fuente decodificados).

#### Fuentes simples (Type1, TrueType, MMType1) — `loadSimple` (`fonts.zig:330-424`)

Se precalcula una tabla de 256 entradas `simple_uni` (code points por código) con este orden de
preferencia por código:

1. **`/ToUnicode`** (`fonts.zig:363-375`).
2. **Codificación por nombres** (`encodingNames`, `fonts.zig:279-314`): `/Encoding` con nombre
   (`WinAnsiEncoding`, `MacRomanEncoding`, `StandardEncoding`; `MacExpertEncoding` se trata como
   `Standard`, `src/render/encodings.zig:374-380`) o diccionario con `/BaseEncoding` y
   `/Differences`. Si no hay base explícita, se usa la **codificación incorporada** del programa
   Type 1 incrustado (`names.type1Encoding`, que lee los `dup N /nombre put` de la parte en claro,
   `names.zig:216-264`) o, si la fuente no es simbólica, `StandardEncoding`. Para códigos sin
   nombre, sin base explícita y no simbólicos se prueba además `WinAnsiEncoding`
   (`fonts.zig:379`).
3. Nombre → Unicode con `names.glyphUnicode` (`names.zig:70-133`), que prueba en orden: `uniXXXXYYYY…`
   (varios code points), la tabla generada de `encodings.zig` (~260 nombres), sufijos (`.sc`,
   `.alt`…), una tabla extra de ~200 nombres (griego, matemáticas, TeX, tipografía, ligaduras
   `ff`/`fi`/`fl`/`ffi`/`ffl`/`st`; `names.zig:8-61`), ligaduras con guion bajo (`f_f_i` → `f f i`),
   nombres de una sola letra ASCII, `uniXXXX` con sufijo y `uXXXX[XX]`.
   **No es la lista AGL completa** (unos 4 500 nombres); es una selección.
4. **Reserva final**: el propio código como Unicode si es ≥ 32 y ≠ 127, la fuente es simbólica o
   el código no tiene nombre, y (si es simbólica) el código es < 128 (`fonts.zig:387-393`). «Lo que
   hacen otros lectores», según el comentario.

Hay un bloque para TrueType simbólico (`fonts.zig:382-386`) que hoy no hace nada (`cps = &.{}`): la
idea de pasar código → gid por los cmaps (3,0)/(1,0) y gid → Unicode no está implementada. Tampoco
tiene efecto la resta de `0xF000` en `fonts.zig:390`, porque los códigos simples son < 256.

Anchos: `/Widths` desde `/FirstChar`; para los que faltan, las tablas aproximadas de las 14
fuentes estándar (`names.std14Width`, solo ASCII; fuera de ASCII se toma la letra base del nombre,
`names.zig:190-211`) o el `advance` del TrueType incrustado buscado por Unicode
(`fonts.zig:394-412`). Sin ningún ancho, 500 (`fonts.zig:417-422`).

#### Type 3 — `loadType3` (`fonts.zig:438-487`)

`/FontMatrix` convierte `/Widths` a milésimas de em (`loadWidths(..., m[0]*1000)`); la altura sale
de `/FontBBox` pasado por la matriz si es razonable. Unicode: `/ToUnicode`, luego nombres de
`/Encoding` (sin base por defecto), y como reserva el código si es ASCII imprimible y tiene nombre.
Los procedimientos de glifo **no se ejecutan** (solo se miran para el ancho, ver arriba).

#### Compuestas (Type0) — `loadType0` (`fonts.zig:525-569`)

Decodificación de códigos (`nextCode`, `fonts.zig:116-169`):

- CMap con nombre (`predefinedCMap`, `fonts.zig:613-646`): `Identity-H/V` → 2 bytes;
  `*UCS2*` → 2 bytes y el código **ya es Unicode**; `*UTF16*` → UTF‑16 con sustitutos;
  `*UTF32*` → 4 bytes; `RKSJ` (Shift‑JIS), `EUC`, `GBK/GB-/UHC`, `B5/ETen/HKscs` → esquemas de 1–2
  bytes por su primer byte, con **ASCII** para los códigos de un byte < 0x80 (`ascii_low`). El
  modo vertical sale del nombre (`vmetrics.verticalName`).
- CMap incrustado (`parseEncodingCMap`, `fonts.zig:805-885`): lee `codespacerange` (longitud real
  de cada código, esquema `.ranges`), `cidrange` y `cidchar` (código → CID), `/UseCMap` (stream o
  nombre, hasta 4 niveles) y `/WMode`.

Unicode de un código Type0 (`Font.unicode`, `fonts.zig:209-248`), en este orden:

1. `/ToUnicode` (con rangos y búsqueda binaria; `UniMap.get`, `fonts.zig:38-65`).
2. `code_is_unicode`: CMaps Uni* o un `/ToUnicode /Identity-H` **con nombre** (incorrecto según la
   norma, pero visto en ficheros reales; `fonts.zig:548-551`). Se desempaquetan pares de
   sustitutos UTF‑16 de 4 bytes.
3. `ascii_low`: los CMaps CJK sin tabla dan ASCII para códigos de un byte.
4. **cmap inverso del TrueType incrustado** (`reverseCmap`, `fonts.zig:571-581`): solo si no hay
   ToUnicode, hay `FontFile2` y la fuente tiene cmap (3,1) (o (0,x)). Recorre U+0020..U+FFFF y
   guarda gid → primer code point; se aplica `/CIDToGIDMap` si es un stream.
5. Si nada funciona, el glifo no aporta texto (y `emit` lo descarta).

No hay tablas CID → Unicode de las colecciones de Adobe (Japan1, GB1, CNS1, Korea1): un PDF CJK con
CMap predefinido no Unicode y sin `/ToUnicode` solo produce su ASCII.

#### El analizador de `/ToUnicode` — `parseToUnicode` (`fonts.zig:687-803`)

- `beginbfchar` / `beginbfrange`, con destinos en hexadecimal UTF‑16BE (con sustitutos,
  `utf16ToCps`, `fonts.zig:661-685`), **nombres de glifo** como destino, rangos con **array de
  destinos** `<lo> <hi> [<d0> <d1> …]` y, en ficheros rotos, destino entero.
- En un `bfrange` con destino de varios code points se incrementa **el último** (`fonts.zig:58-59`),
  como pide la norma para ligaduras en rango.
- `/UseCMap` como stream: primero el padre, hasta 4 niveles (`fonts.zig:688-691`).
- Los rangos pueden solaparse: la búsqueda binaria mira hasta 4 rangos hacia atrás
  (`fonts.zig:47-63`).
- Topes contra ficheros malintencionados: cadenas hexadecimales truncadas a 128/1024 caracteres,
  stream de 16 MB como mucho, números enormes saturados (`7cd9e57`).

`parseToUnicode` es `pub` desde `ca440a0`: el render lo usa para sustituir una Type0 sin programa
utilizable por una fuente del sistema guiándose por `/ToUnicode` (`src/render/text.zig:417-433`,
ver [05-fuentes.md](05-fuentes.md)).

#### Ligaduras, texto vertical y escritura de derecha a izquierda

- **Ligaduras**: un glifo puede dar varios code points (ToUnicode `<0066 0069>`, nombre `f_f_i`,
  `uni00660069`). Se guardan como **un solo `Char`** con `cp_len > 1` (`extract.zig:35-37`), así que
  la caja de la ligadura se comparte. Si el nombre es `fi` se obtiene el carácter de presentación
  U+FB01 (tabla extra de `names.zig:57-58`) y así sale en `text`; la búsqueda lo descompone al
  plegar (ver «Búsqueda»).
- **Vertical**: soportado en la geometría (avance `w1`, vector de posición `vx, vy`, cajas
  correctas) y en la agrupación (cada columna es una «línea» con ángulo 270). En el orden de
  lectura, las líneas no horizontales van al final en orden del contenido
  (`order.zig:18-29`); no hay orden específico de columnas verticales (derecha a izquierda).
- **RTL (árabe, hebreo)**: **no hay tratamiento bidi**. Se deduce del código que el texto sale en
  el orden en que el productor dibuja los glifos: si los dibuja en orden visual de izquierda a
  derecha (lo habitual), el texto queda en orden visual (invertido respecto al lógico); si los
  colocara uno a uno avanzando hacia la izquierda, `buildLines` abriría una línea nueva por glifo
  (la condición `u0 > l_end − 0,6·tamaño` de `extract.zig:634` falla). No hay pruebas en el
  repositorio que lo confirmen.

### Orden de lectura (`order.zig`)

Principio (`src/textx/order.zig:1-4`): **se respeta el orden del contenido** («casi siempre es el
bueno y es el que usan otros lectores») y solo se reordena geométricamente si ese orden parece
claramente roto.

Detección (`disordered`, `order.zig:35-52`), sobre pares consecutivos de líneas horizontales:

- Cuenta como «mala» cada subida de más de 0,3 em (`b.y0 > a.y1 + 0,3·tamaño`).
- Cuenta también el patrón de columnas dibujadas línea a línea alternando: un trozo `cont` ancho
  (> 12 em) a la derecha seguido de otro ancho no `cont` a su izquierda (en una tabla los trozos
  suelen ser estrechos, de ahí el umbral).
- Reordena solo si hay **al menos 8 pares, al menos 4 malos y más del 25 %** malos. Con menos de 4
  líneas nunca reordena (`order.zig:15`).

Reordenación (`xyCut`, `order.zig:62-118`), recursiva hasta profundidad 40:

1. **Columnas**: ordena por `x0`, barre manteniendo el borde derecho alcanzado y busca el mayor
   hueco vertical que ninguna línea cruce. Si supera **6 pt** (valor absoluto), parte en izquierda y
   derecha.
2. **Bandas**: si no hay columna, ordena por borde superior y busca el mayor hueco horizontal; si
   supera 0,5 × el tamaño de la primera línea, parte en arriba y abajo.
3. Si no hay corte, ordena de arriba abajo y, a igual altura (tolerancia 0,4 em), de izquierda a
   derecha (`lessTop`, `order.zig:54-60`).

Limitaciones (deducidas del algoritmo):

- **Columnas**: con el orden del contenido correcto (lo normal) no se toca nada, y el texto sale
  bien. Si el productor intercala columnas, la reordenación funciona cuando hay un pasillo
  vertical limpio de más de 6 pt; un título que cruza las columnas impide el corte de columnas en
  ese nivel, pero el corte por bandas lo aísla primero si hay un hueco horizontal.
- **Tablas**: sin reordenar, las celdas de una fila quedan como trozos de la misma línea base que
  se reúnen en **una sola línea separadas por un espacio** (no hay tabulador ni marca de celda). Si
  se reordena, el corte de columnas puede leer la tabla **por columnas** en lugar de por filas.
- **Texto girado** mezclado con horizontal: siempre al final, en orden del contenido.
- El umbral de 6 pt es absoluto: con letra muy grande o muy pequeña puede cortar de más o de menos.
- Notas al pie, cabeceras y numeración de página no se distinguen: salen donde caigan.

### Búsqueda (`search.zig`)

```mermaid
flowchart LR
    Q["consulta UTF-8"] --> FQ[foldQuery<br/>search.zig:120]
    P[PageText] --> EF[ensureFold<br/>una vez por página<br/>search.zig:86]
    EF --> FOLD["fold[] u21 + fold_char[] índice de Char"]
    FQ --> M[indexOfPos<br/>search.zig:143]
    FOLD --> M
    M --> R[first/last Char → rangeRects]
    R --> H["Hit{page, first_char, last_char, rects[]}"]
```

**Plegado** (`foldCp`, `search.zig:49-83`), igual para la página y para la consulta:

- Ligaduras U+FB00–U+FB06 → `ff`, `fi`, `fl`, `ffi`, `ffl`, `st`.
- Comillas tipográficas y primas → `'` y `"`; guiones U+2010–U+2013 y el signo menos U+2212 → `-`.
- NBSP, espacios U+2000–U+200A, U+3000, tabulador, CR, LF → espacio.
- Guion blando U+00AD y U+200B–U+200D (espacios y uniones de anchura cero) → nada.
- Si `case_insensitive`, minúsculas simples (`lower`, `search.zig:32-46`): ASCII, Latin‑1,
  Latín extendido A (con el desfase de U+0139–U+0148 y U+0179–U+017E, `İ` → `i`, `Ÿ` → `ÿ`),
  griego y cirílico básico.

No hay más normalización: **los acentos cuentan** (`á` ≠ `a`), no hay NFC/NFD (una `e` seguida de
un acento combinante no coincide con `é` precompuesta), no hay plegado completo de Unicode
(`ß`, `ﬀ` fuera de U+FB00‑06, letras de otros alfabetos).

**Índice por página** (`ensureFold`, `search.zig:86-117`): recorre líneas y palabras en orden de
lectura, inserta **un espacio entre palabras y entre líneas** (con `fold_char = NONE`), colapsa
espacios repetidos y, para cada code point plegado, guarda el índice del `Char` del que viene. Se
construye la primera vez y se guarda en el `PageText`; si cambia la opción de mayúsculas se
reconstruye (la versión anterior queda en la arena de la página hasta que se libere).

**Consulta** (`foldQuery`, `search.zig:120-133`): UTF‑8 válido o `error.BadQuery`; espacios
colapsados y recortados.

**Coincidencias** (`searchFolded`, `search.zig:136-157`): búsqueda directa con
`std.mem.indexOfPos` (sin preprocesado tipo KMP/Boyer‑Moore), coincidencias **sin solape** (se
continúa tras el final de cada una). El primer y el último índice de `Char` no‑`NONE` de la
coincidencia dan `first_char`/`last_char`, y `rangeRects` da **un rectángulo por línea** tocada.

Consecuencias:

- Una frase **que cruza líneas** coincide, porque el salto de línea se pliega a un espacio («hola
  mundo» con «hola» al final de una línea y «mundo» al principio de la siguiente). El resultado
  trae dos rectángulos.
- Una palabra **partida con guion** al final de línea no coincide (`infor-` + `mación`): no hay
  deshifenación. Solo el guion blando U+00AD desaparece.
- Una consulta no puede cruzar páginas.
- Mayúsculas: por omisión **no** se distinguen (`Options.case_insensitive = true`,
  `search.zig:129-131`); la CLI las distingue con `-c`.

`textx.search` (sin sesión) extrae la página, busca y libera (`textx.zig:40-52`).
`Session.searchPage`/`searchRange`/`searchAll` (`textx.zig:96-132`) reutilizan el texto y el índice
de cada página; `searchRange` se salta las páginas que fallan y admite un tope de resultados.

### Navegación (`nav.zig`)

Todo se resuelve a `{índice de página, y en espacio de usuario}` (`src/textx/nav.zig:1-4`). Cada
llamada (`outline` o `links`) crea un `Ctx` (`nav.zig:33-164`) con:

- Un mapa *número de objeto de página → índice*, a partir del índice de páginas del `Doc`
  (`loadPages`, `nav.zig:51-59`; lo construye si no existe).
- Los destinos con nombre aplanados **una sola vez y solo si se necesitan** (`loadNames`,
  `nav.zig:62-76`): primero `/Dests` del catálogo (estilo PDF 1.1) y luego el árbol `/Names /Dests`
  recorrido con protección de ciclos y profundidad 40 (`walkNameTree`, `nav.zig:78-99`). En el árbol (y frente a `/Dests` del catálogo, que se carga antes),
  **la primera aparición de un nombre gana**; las claves pueden ser cadenas o nombres.

**Destinos** (`dest`, `nav.zig:117-134`): array, nombre o cadena (se busca en los nombres) o
diccionario con `/D`; hasta 8 indirecciones. En el array (`destArray`, `nav.zig:136-154`) el primer
elemento es una referencia a página o, como hacen algunos generadores, un **entero** (índice de
página desde 0). La `y` se toma de `XYZ` (posición 3, `top`), `FitH`/`FitBH` (posición 2) y `FitR`
(posición 5, el borde superior). `Fit`, `FitB`, `FitV` dan `y = null` (arriba de la página). La `x`
y el zoom se **ignoran**.

**Acciones**: en el outline solo `GoTo` local (`action`, `nav.zig:157-163`). En los enlaces, `GoTo`
y `URI` (`nav.zig:338-349`). No se tratan `GoToR`, `GoToE`, `Launch`, `Named` (`NextPage`…),
`JavaScript`, `SubmitForm`, ni las cadenas `/Next` de acciones.

**Outline** (`outline`, `nav.zig:253-298`): recorrido en profundidad con **pila explícita** (no
recursión) desde `/Outlines /First`; al visitar un nodo se apila primero su `/Next` y luego su
`/First`, de modo que los hijos salen antes que el hermano. Protección: conjunto de objetos vistos
(ciclos), `MAX_ITEMS = 200 000` elementos, `MAX_LEVEL = 64` niveles (los hijos más profundos no se
visitan) (`nav.zig:26-28`). El título se convierte con `textString` y el destino sale de `/Dest` o,
si no, de `/A`. `/Count` (abierto/cerrado), `/C` y `/F` (color y estilo) se ignoran. Resultado: una
lista plana con `level` (0 = raíz).

**Enlaces** (`links`, `nav.zig:308-359`): anotaciones de `/Annots` con `/Subtype /Link` y `/Rect`
de 4 números finitos (normalizado a `x0 < x1`, `y0 < y1`). Destino de `/Dest` o de `/A` (`URI` o
`GoTo`). Los enlaces sin destino resuelto ni URI **se descartan**. Se usa solo `/Rect`: se ignoran
`/QuadPoints`, los indicadores de ocultación y `/URI /Base` del catálogo.

**Cadenas de texto PDF** (`textString`, `nav.zig:202-248`): UTF‑16BE con BOM (también tolera
UTF‑16LE con BOM `FF FE`), UTF‑8 con BOM (si no es UTF‑8 válido, cae a PDFDocEncoding) o
PDFDocEncoding (tabla propia para 0x18–0x1F y 0x80–0xA0, `nav.zig:173-187`). Los controles pasan a
espacio, los espacios repetidos se compactan y se recortan los extremos. Las URI también pasan por
aquí «por si acaso» (la norma dice ASCII de 7 bits, `nav.zig:343`).

### La CLI

Uso (`src/main.zig:4-17`):

```
zpdf text FICHERO.pdf [PAGINA|all]      (texto UTF-8; páginas separadas por FF)
zpdf search FICHERO.pdf "consulta" [-c] (-c: distinguir mayúsculas)
zpdf outline FICHERO.pdf
zpdf links FICHERO.pdf PAGINA
```

Las páginas se numeran **desde 1** en la CLI y desde 0 en la API. Una página fuera de rango sale con
código 2 (`parsePage`, `main.zig:88-98`); un fichero que no abre, con código 1.

**`text`** (`cmdText`, `main.zig:100-131`): sin página o con `all`, todo el documento. Usa una
`Session` (para compartir fuentes y formularios entre páginas) pero **libera el texto de cada
página nada más escribirlo** (`main.zig:124-127`), así que la memoria no crece con el documento.
Formato: el `text` de cada página seguido de `\n`, con un `\x0c` (FF) **antes** de cada página salvo
la primera. Una página que falla se informa por stderr y se sigue (el FF se escribe igualmente).
Con `ZPDF_TPROF` imprime en stderr páginas, caracteres, segundos y páginas por segundo.

**`search`** (`cmdSearch`, `main.zig:133-160`): busca en todo el documento con una `Session`. Una
línea por resultado:

```
página 3: [72.00 700.12 140.50 712.40] [72.00 686.12 98.10 698.40]  texto de la coincidencia
```

Rectángulos `[x0 y0 x1 y1]` en espacio de usuario con 2 decimales (uno por línea tocada) y el texto
con `textRange`. Después repite la búsqueda (ya todo en caché) solo para medir y escribe en stderr
`N resultados en P páginas: T s (repetida con caché: T2 s)`. La consulta no válida en UTF‑8 termina
con «error al buscar: BadQuery».

**`outline`** (`cmdOutline`, `main.zig:162-175`): dos espacios de sangría por nivel, el título y,
si se resolvió, `  -> página N` y ` y=Y` con un decimal.

**`links`** (`cmdLinks`, `main.zig:177-191`): `[x0 y0 x1 y1]`, ` uri …` y/o ` -> página N y=Y`.

### El visor (`zpdf-view`)

Solo se compila para Windows (`build.zig:89-104`), con `user32`, `gdi32` y `comdlg32`;
`shell32` se carga en tiempo de ejecución con `LoadLibraryW` «para no tocar build.zig»
(`src/viewer/win32.zig:376-392`). Es Win32 puro + GDI, sin bibliotecas de interfaz.

#### Arquitectura e hilos

```mermaid
sequenceDiagram
    participant UI as Hilo de interfaz (wndProc)
    participant E as Engine (hilo de trabajo)
    participant R as Renderer + pool de hilos del motor
    UI->>E: requestOpen(ruta) [mutex + cv]
    E->>E: Doc.openFile, geometría de todas las páginas
    E-->>UI: PostMessage WM_OPENED (*Opened)
    UI->>E: setWants([Job...]) en cada cambio de vista
    E->>R: renderRect(page, wpx, hpx, rect) con cancel_flag
    R-->>E: Pixmap RGBA
    E-->>UI: PostMessage WM_TILE (*Tile BGRA)
    E-->>UI: WM_LINKS (enlaces de la página, una vez)
    E-->>UI: WM_OUTLINE (índice, tras abrir)
    UI->>E: startSearch(id, consulta, página inicial)
    loop una página por vuelta, si no hay mosaicos pendientes
        E-->>UI: WM_HITS (*HitBatch)
    end
```

- **Hilo de interfaz**: bucle de mensajes de Windows, disposición, caché de mosaicos y pintado
  (`src/viewer_win32.zig`). Nunca toca el `Doc`.
- **Hilo de trabajo** (`Engine`, `src/viewer/engine.zig:127-453`): creado con 16 MB de pila
  (`engine.zig:153`), **único dueño del `Doc` y del `Renderer`** porque `Doc` no es seguro entre
  hilos (`engine.zig:1-4`). El `Renderer` reparte a su vez cada mosaico entre los núcleos con el
  pool del motor (ver [01-arquitectura.md](01-arquitectura.md) y [04-rasterizacion.md](04-rasterizacion.md)).
- **Peticiones** (interfaz → trabajo): estado compartido bajo `mu` + `cv` (`engine.zig:132-142`):
  `open_req`, la lista `want` de mosaicos, `search`, `outline_pending` y `quit`.
- **Respuestas** (trabajo → interfaz): `PostMessageW` con mensajes `WM_APP+1..5`
  (`engine.zig:14-18`) y un **puntero en `lParam`**; la propiedad pasa a la interfaz, que lo libera.
  Si `PostMessage` falla, el hilo de trabajo libera lo que iba a mandar (`engine.zig:306-309, 390-393`).
- **Generaciones**: cada documento abierto incrementa `gen` (`engine.zig:348`); todo resultado
  lleva su `gen` y la interfaz descarta lo de documentos anteriores (`addTile`,
  `viewer_win32.zig:721`; `onHits`, `onOutline`, `onLinks`). Las búsquedas llevan además un
  `search_id`.

Bucle del hilo de trabajo (`Engine.run`, `engine.zig:226-285`), en orden de prioridad:

1. Abrir documento (`doOpen`).
2. Siguiente mosaico de `want` (se descarta si su `gen` ya no vale).
3. Índice pendiente (`doOutline`).
4. **Una página** de la búsqueda en curso (`doSearchPage`). Al hacer solo una página por vuelta,
   cualquier petición de dibujo nueva se atiende antes de seguir buscando.
5. Si no hay nada, espera en la variable de condición.

**Cancelación**: `setWants` sustituye la lista entera; si lo que se está dibujando ya no se pide,
activa `cancel_flag` (`engine.zig:183-198`). El intérprete de dibujo consulta ese indicador cada
1024 operadores (`checkCancel`, `src/render/interp.zig:4127-4132`) y devuelve `error.Cancelled`,
que el motor descarta sin publicar nada (`engine.zig:376`). La búsqueda no se cancela a mitad de
página, pero sí entre páginas (`cancelSearch` o una búsqueda nueva sustituye a la anterior).

**Abrir** (`doOpen`, `engine.zig:297-362`): abre el fichero nuevo y calcula la geometría de **todas
las páginas** (`PageGeom`: tamaño visible en puntos ya girado y con `/UserUnit`, CropBox, rotación;
tamaños absurdos pasan a carta, `engine.zig:327-341`). **Solo si abrió bien** cierra el anterior
(`engine.zig:342-343`), así que un fichero roto no deja la ventana vacía. Un documento sin páginas
se rechaza con `error.SinPaginas`.

**Dibujar** (`doRender`, `engine.zig:364-418`): `Renderer.renderRect` para el rectángulo pedido; si
falla (y no es cancelación) reintenta por `renderRegion` (`engine.zig:464-495`), un camino tolerante
que conserva lo dibujado aunque el contenido dé error y añade las anotaciones con apariencia
(`b0b41ee`) y el tope de formularios (`09258f7`); si también falla, un mosaico **blanco** marcado
`failed`. El resultado RGBA se pasa a BGRA para GDI con un `@shuffle` de 16 bytes (`toBgra`,
`engine.zig:498-507`). Cada 400 mosaicos o cuando la arena del `Renderer` pasa de 256 MB, se
**recrea el `Renderer`** para que sus cachés no crezcan sin límite al leer un libro entero
(`engine.zig:394-401`).

#### Disposición, zoom y desplazamiento

- **Vista continua vertical**: todas las páginas una debajo de otra, centradas en horizontal, con
  un hueco de 10 px a 96 ppp (`relayout`, `viewer_win32.zig:346-375`). `tops[]`, `wpx[]`, `hpx[]`
  guardan la posición y el tamaño en píxeles de cada página; `pageAtY` es una búsqueda binaria
  (`viewer_win32.zig:398-407`). La «página actual» es la que está al 30 % de la altura de la vista
  (`currentPage`, `viewer_win32.zig:409-416`).
- **Escala**: `px/pt = zoom% / 100 × ppp / 72` en modo libre; en `fit_width` y `fit_page` se ajusta
  a la página actual (`computeScale`, `viewer_win32.zig:329-344`). Límites 5 %–3200 %.
- **Zoom anclado**: `captureAnchor` guarda la página y la fracción del punto bajo el cursor (o el
  centro) y `restoreAnchor` recoloca el desplazamiento para que ese punto no se mueva
  (`viewer_win32.zig:437-471`). Ctrl+rueda multiplica por 1,15 por muesca anclado al cursor
  (`onWheel`, `viewer_win32.zig:1622-1641`); Ctrl+/Ctrl− recorren `ZOOM_STEPS`
  (`viewer_win32.zig:27, 477-495`).
- **Desplazamiento suave**: el objetivo (`target_x/y`) se alcanza con una aproximación exponencial
  `k = 1 − e^(−16·dt)` en un temporizador de 8 ms (`animTick`, `viewer_win32.zig:535-553`).
  Rueda: 110 px; flechas: 60 px; AvPág: la vista menos 40 px (todo escalado por ppp).
  Arrastrar con el botón izquierdo **desplaza** la vista (mano), no selecciona.
- **DPI**: modo por monitor v2 si existe (`enableDpiAwareness`, `win32.zig:395-407`) y
  `WM_DPICHANGED` recrea fuentes y recoloca (`viewer_win32.zig:2001-2008`).
- **Configuración persistente** en `%LOCALAPPDATA%\zpdf\viewer.cfg`: una línea `zoom modo pct` y
  hasta 200 líneas `page N<TAB>ruta` con la última página de cada fichero (comparación de rutas sin
  distinguir mayúsculas) (`viewer_win32.zig:233-311`). Las pruebas automáticas no la tocan.

#### Mosaicos y caché de páginas

Qué se pide (`updateWants`, `viewer_win32.zig:671-718`), cada vez que cambia la vista:

- Página de hasta **12 Mpx** a la escala actual (`TILED_PX`, `viewer_win32.zig:23`): un único
  trabajo de página entera.
- Página mayor: **mosaicos de 1024×1024** px que tocan la vista (`visibleTiles`,
  `viewer_win32.zig:630-645`) y, si aún no hay nada de esa página, una **miniatura** de ~1,5 Mpx
  (`THUMB_PX`) con prioridad máxima para tener algo que estirar enseguida.
- Prioridad por distancia al centro de la vista; luego **precarga** de vecinas (+1, +2, −1, +3)
  salvo que pesen más de 24 MB o la caché pase del 75 % del presupuesto (`viewer_win32.zig:696-709`).
- Como mucho 256 trabajos por petición.

La caché (`viewer_win32.zig:598-762`) es una lista de `*Tile` (BGRA opaco, `engine.zig:81-87`)
que solo toca el hilo de interfaz:

- Clave: el `Job` completo (generación, página, tamaño de página en px y rectángulo); búsqueda
  lineal (`findTile`).
- Presupuesto por bytes: 512 MB por omisión, `ZPDF_VIEW_CACHE_MB` (mínimo 32) para cambiarlo.
- Expulsión **LRU** por `tick` de pintado, sin expulsar nunca lo usado en el último cuadro
  (`evict`, `viewer_win32.zig:744-756`).

#### Pintado

`paint` (`viewer_win32.zig:907-1045`) compone en un búfer trasero (DIB de arriba abajo) y lo copia
con un `BitBlt`:

1. Fondo gris, sombra y papel blanco de cada página visible.
2. Mosaicos de **otra escala** de esa página (de menos a más resolución), estirados con
   `StretchDIBits` (`HALFTONE` al reducir, `COLORONCOLOR` al ampliar) solo en la parte visible
   (`stretchTile`, `viewer_win32.zig:856-892`). Es la vista previa mientras se hace zoom.
3. Mosaicos **a la escala exacta**, copiados fila a fila con `memcpy` (`blitTile`).
4. **Coincidencias de búsqueda**: cada rectángulo se lleva de espacio de usuario a la vista con
   `PageGeom.rectToView` (`engine.zig:31-52`, que aplica CropBox, `/Rotate` y `/UserUnit`) y se
   mezcla **multiplicando** (amarillo; naranja la actual) para que el texto negro siga negro
   (`blendRect`, `viewer_win32.zig:812-834, 973-986`).
5. Barra de la caja de búsqueda / ir a.
6. Barra de estado: página, zoom, «dibujando…» si alguna página visible no está nítida, la URI bajo
   el ratón o el mensaje de estado.

#### Búsqueda en la interfaz

- Ctrl+F abre una caja `EDIT` subclasificada (`editProc`, `viewer_win32.zig:1833-1853`). Intro
  lanza la búsqueda (`startSearch`, `viewer_win32.zig:1314-1327`) **desde la página actual,
  dando la vuelta** al final (`(start + done) % count`, `engine.zig:264`).
- La interfaz pasa siempre `match_case = false` (`viewer_win32.zig:1325`): **no hay opción para
  distinguir mayúsculas** en el visor.
- El hilo de trabajo busca página a página con `features.searchPage`, que usa una `textx.Session`
  global del módulo, creada para el documento y destruida al cerrarlo (`features.zig:48-68`). Manda
  un lote si hubo resultados, cada 16 páginas sin resultados (para el progreso) y al terminar
  (`engine.zig:431-452`).
- Al llegar la primera coincidencia salta a ella (`jump_on_first_hit`), colocándola a un tercio de
  la altura de la vista (`showHit`, `viewer_win32.zig:1329-1337`). Intro con la misma consulta, F3
  o Mayús+F3 recorren las coincidencias. El mensaje es «Coincidencia k de n+» (el `+` indica que
  la búsqueda sigue).
- Escape en la ventana borra el resaltado; en la caja, la cierra.
- `features.searchPage` convierte cada `Hit` de `textx` en **un `features.Hit` por rectángulo**,
  con el índice de la coincidencia en la página como `group` (`features.zig:76-83`). La interfaz no
  usa `group`, así que una coincidencia que cruza dos líneas **cuenta como dos** en el contador y
  en F3.

#### Índice y enlaces en la interfaz

- Tras abrir, el hilo de trabajo calcula el índice (`doOutline`, `engine.zig:420-428`); la interfaz
  lo pone en un `LISTBOX` con 3 espacios de sangría por nivel (`fillOutlineList`,
  `viewer_win32.zig:1388-1409`). F9 muestra/oculta el panel (280 px a 96 ppp). Al seleccionar una
  entrada se va a su página y a la fracción vertical de su `y` (`onOutlineSelect`,
  `viewer_win32.zig:1411-1425`); la `x` del destino se ignora.
- Los enlaces de una página se piden **la primera vez que se dibuja** algún mosaico de ella
  (`links_done`, `engine.zig:402-417`) y se guardan por página en la interfaz.
- Al mover el ratón, `linkAt` (`viewer_win32.zig:1467-1482`) prueba los enlaces de las páginas
  visibles; con enlace, cursor de mano y la URI en la barra de estado. Un clic sin arrastre sigue el
  enlace (`followLink`, `viewer_win32.zig:1484-1499`): destino interno → `goToPage`; URI → solo
  `http://`, `https://` y `mailto:` se abren con `ShellExecuteW` («nada de ejecutar ficheros desde
  un documento»).

#### Selección y copia

**El visor no implementa selección de texto ni copia al portapapeles.** No hay ningún uso de
`charAt`, `rangeRects` ni del portapapeles en `src/viewer*` (el arrastre con el ratón desplaza la
vista). La API de `PageText` está preparada para ello (`charAt`: «útil para empezar o acabar una
selección con el ratón», `extract.zig:75-76`; `rangeRects` y `textRange`), y `features.zig` sería
el sitio natural para añadir el enganche (ver «Puntos de extensión»).

## Decisiones de diseño y tradeoffs

### 1. Intérprete de texto propio en lugar de reutilizar el de dibujo

- **Qué se hizo**: un intérprete mínimo (~380 líneas, `extract.zig:179-562`) que solo sigue CTM,
  estado de texto y formularios.
- **Alternativas**: instrumentar el intérprete de dibujo con un «dispositivo de texto» (como hacen
  MuPDF o pdf.js), o compartir un núcleo de interpretación con dos *backends*.
- **Por qué**: el intérprete de dibujo es enorme (`src/render/interp.zig` tiene unas 9 000 líneas) y
  hace trabajo caro e irrelevante para el texto: cargar contornos, decodificar imágenes, sombreados,
  transparencias, recortes, paralelismo. El de texto no decodifica imágenes (salta `BI…EI` y no
  entra en XObjects de imagen) ni carga programas de fuente más que para métricas o la codificación
  incorporada. Eso lo hace rápido y con poca memoria, y permite que la extracción no dependa del
  estado del `Renderer` (útil en el visor, donde el `Renderer` se recicla cada 400 mosaicos).
- **Qué cuesta**: duplicación de lógica (estado de texto, `TJ`, `Tz`, `Ts`, formularios) y riesgo de
  divergencia. Ya pasó con la escritura vertical, que hubo que corregir en ambos lados (`9539f99`),
  y con el tope de formularios (`09258f7`). Lo que el dibujo sabe y el texto no:
  - Recortes (`W n`): texto recortado fuera de la vista se extrae (solo se filtra el CropBox).
  - Modo de render `Tr`: el texto invisible (`Tr 3`, típico de las capas OCR) **sí** se extrae, lo
    cual es deseable; pero también el texto tapado por otros objetos o blanco sobre blanco.
  - Contenido opcional (OCG, `BDC/EMC`): el texto de capas ocultas se extrae.
  - `/ActualText` de contenido marcado: ignorado.
  - Anotaciones: el render dibuja su apariencia (`b0b41ee`), pero su texto (campos de formulario,
    sellos) **no se extrae**.
  - Glifos Type 3: sus procedimientos no se ejecutan; el texto depende solo de ToUnicode/nombres.
  - Una fuente que no se encuentra en `/Resources` deja `font = null` y su texto se pierde
    (`extract.zig:357-360, 467`).

### 2. Un carácter por glifo con geometría de línea base, no por *bounding box* de tinta

- **Qué se hizo**: cada glifo se describe por su línea base (`u0`, `u1`, `v`, dirección) y una caja
  de ascendente/descendente.
- **Alternativas**: cajas reales del glifo (exigirían cargar contornos), o solo posiciones.
- **Por qué**: las proyecciones sobre la línea base hacen que la agrupación funcione igual para texto
  girado o vertical, y separan correctamente el **espaciado entre letras** (`Tc`) de los espacios
  entre palabras: `u1` incluye el avance real, de modo que el hueco se mide desde donde el
  productor quería poner el siguiente glifo (`extract.zig:492-493`).
- **Qué cuesta**: las cajas de selección/resaltado son tan altas como la línea de la fuente (no se
  ajustan a la letra); con `Ascent`/`Descent` erróneos se acotan heurísticamente
  (`fonts.zig:270-277`), pero pueden quedar desplazadas. Una ligadura comparte una sola caja para
  varios caracteres, de modo que no se puede resaltar media ligadura.

### 3. Espacios inferidos con umbral relativo a la fuente

- **Qué se hizo**: hueco > `clamp(space_w/2, 0,08 em, 0,15 em)` → corte de palabra; espacios
  explícitos con anchura también cortan; hueco > 2,5 em → trozo aparte.
- **Alternativas**: umbral fijo (p. ej. 0,1 em como pdfminer), estadística por línea (moda de huecos),
  o solo espacios explícitos.
- **Por qué**: muchos productores no emiten espacios y posicionan cada palabra con `Td` o `TJ`; un
  umbral ligado al espacio de la fuente funciona en la mayoría de casos con una sola pasada y sin
  estado por línea.
- **Qué cuesta**: texto muy espaciado (versalitas con *tracking*, justificado extremo) puede
  partirse en letras; texto muy apretado puede pegar palabras. El valor por omisión de `space_w`
  para Type0 (0,3 × `/DW`) es una aproximación. No hay segunda pasada que corrija por línea.

### 4. Orden del contenido primero; reordenar solo si está claramente roto

- **Qué se hizo**: `order.zig` mantiene el orden del contenido salvo que más del 25 % de las
  transiciones (y al menos 4) suban en la página; entonces cortes X‑Y.
- **Alternativas**: ordenar siempre por geometría (arriba‑abajo, izquierda‑derecha), algoritmos de
  análisis de maquetación más completos (Docstrum, detección de columnas por histograma, árbol de
  estructura `/StructTreeRoot` de los PDF etiquetados).
- **Por qué**: el orden del contenido es el que eligió el autor y suele respetar columnas,
  recuadros y notas; ordenar siempre por geometría estropea las columnas y los textos flotantes. El
  comentario dice que es lo que usan otros lectores (`order.zig:1-4`). Los cortes X‑Y son simples,
  deterministas y baratos para los casos de PDF desordenados (generados por algunos motores de
  informes).
- **Qué cuesta**: un PDF con orden caótico pero «poco» caótico (menos del 25 %) no se reordena; un
  PDF bien ordenado con muchas subidas legítimas (varios recuadros, columnas cortas) puede
  reordenarse y empeorar. Los umbrales (6 pt absolutos, 12 em, 0,3 em) son empíricos y no hay
  pruebas automáticas en el repositorio que los fijen. Las tablas pierden la estructura. No se usa
  la estructura lógica de los PDF etiquetados.

### 5. Heurísticas anti‑duplicado (negrita falsa y sombras)

- **Qué se hizo**: se ignora un glifo igual al anterior a menos de 0,2 em y una línea igual a una de
  las 4 anteriores a menos de 0,25 em (`extract.zig:617-625, 663-674`).
- **Por qué**: muchos productores simulan la negrita o la sombra dibujando el texto dos veces; sin
  esto, la búsqueda daría dobles resultados y el texto saldría duplicado («HHoollaa»).
- **Qué cuesta**: texto repetido legítimamente en el mismo sitio (raro) se pierde; una sombra
  desplazada más de 0,25 em, o dibujada después de más de 4 líneas, no se detecta.

### 6. Unicode por capas, sin tablas CJK ni AGL completa

- **Qué se hizo**: ToUnicode → codificación + nombres → CMaps Uni* → ASCII en CMaps CJK → cmap
  inverso TrueType → código como Unicode (solo simples). Tablas de nombres reducidas (~460 nombres
  entre `encodings.zig` y `names.zig`).
- **Alternativas**: incluir la AGL completa (~4 500 nombres) y las tablas CID → Unicode de Adobe
  (varios cientos de KB), o hacer OCR de los glifos.
- **Por qué**: el proyecto no tiene dependencias y busca un binario contenido; ToUnicode está en la
  inmensa mayoría de PDF modernos, y la cadena de reservas cubre los casos habituales de PDF
  antiguos en alfabetos latinos, griego y matemáticas TeX.
- **Qué cuesta**: PDF CJK sin ToUnicode con CMaps como `90ms-RKSJ-H` o `UniGB` no‑Unicode solo
  dan su ASCII; nombres de glifo poco comunes no se resuelven; TrueType simbólicos sin ToUnicode
  devuelven el código tal cual (el camino por cmap (3,0) está esbozado pero vacío,
  `fonts.zig:382-386`); fuentes CFF CID (`FontFile3`) sin ToUnicode no dan nada. El cmap inverso
  solo usa (3,1)/(0,x), no (3,10), y recorre 65 000 code points por fuente al cargarla.

### 7. Caché de texto por documento (`Session`) sin límite de memoria

- **Qué se hizo**: `Session` guarda el `PageText` de cada página extraída y su índice plegado, y una
  `Cache` de fuentes y formularios (estos últimos con tope de 4 MB por formulario y 64 MB en total).
- **Por qué**: buscar otra vez en el mismo libro es casi instantáneo (la CLI lo mide con la segunda
  búsqueda) y pintar resultados no repite trabajo.
- **Qué cuesta**: en el visor, la sesión vive mientras el documento está abierto y **no expulsa
  páginas**: buscar en un libro enorme deja todo su texto en memoria (a diferencia del `Renderer`,
  que se recicla). La CLI `text` lo evita liberando cada página a mano. Las fuentes de la `Cache`
  tampoco se liberan hasta destruir la sesión.

### 8. Plegado simple para buscar, sin normalización Unicode

- **Qué se hizo**: una tabla pequeña (ligaduras, comillas, guiones, espacios, minúsculas de latín,
  griego y cirílico) y búsqueda lineal sobre code points plegados, con mapa al `Char` de origen.
- **Alternativas**: NFKC + *case folding* completo + eliminación de diacríticos; expresiones
  regulares; índice invertido de todo el documento.
- **Por qué**: cubre lo que más falla en PDF reales (ligaduras tipográficas, comillas curvas, guiones
  de distintos tipos, espacios raros, saltos de línea) con poco código y sin tablas Unicode. El mapa
  `fold_char` permite volver de la coincidencia a rectángulos aunque el plegado cambie el número de
  code points (una ligadura de 1 code point se convierte en 3).
- **Qué cuesta**: búsqueda sensible a acentos y a formas descompuestas; sin deshifenación; sin
  coincidencias solapadas; algoritmo `O(n·m)` en el peor caso (irrelevante con consultas cortas).

### 9. Un solo hilo de trabajo dueño del `Doc` en el visor

- **Qué se hizo**: el `Engine` serializa abrir, dibujar, índice, enlaces y búsqueda en un hilo; la
  interfaz solo pinta lo que tiene en caché.
- **Alternativas**: varios hilos de trabajo con un `Doc` por hilo (abrir el fichero N veces), o un
  `Doc` protegido por cerrojo.
- **Por qué**: `Doc` no es seguro entre hilos, y el paralelismo ya está **dentro** del render (cada
  mosaico usa todos los núcleos). Un único dueño elimina cerrojos en `features.zig` (contrato en
  `features.zig:7-13`) y simplifica la cancelación.
- **Qué cuesta**: la búsqueda y el dibujo compiten por el mismo hilo (se mitiga dando prioridad al
  dibujo y buscando de página en página); una página muy lenta de extraer retrasa el siguiente
  mosaico hasta terminarla, porque la extracción de texto no consulta `cancel_flag`.

### 10. Mosaicos con vista previa estirada y caché LRU por bytes

- **Qué se hizo**: páginas pequeñas enteras; grandes en mosaicos de 1024 px más miniatura; mientras
  se hace zoom se estira lo que haya y luego se pide la versión nítida; LRU con presupuesto de
  512 MB.
- **Alternativas**: renderizar siempre la página entera a la escala actual; caché por número de
  páginas; escalado en GPU.
- **Por qué**: la interfaz nunca espera al motor (siempre hay algo que pintar), y a 3200 % una
  página entera sería gigantesca (por eso el umbral de 12 Mpx). GDI basta para estirar y copiar.
- **Qué cuesta**: la vista previa estirada se ve borrosa unos instantes; la caché se recorre
  linealmente en cada pintado (barato con decenas de mosaicos, peor con miles); la miniatura de
  1,5 Mpx se dibuja aunque luego lleguen los mosaicos.

### 11. Enlaces solo web y correo

- **Qué se hizo**: `followLink` solo abre `http(s)://` y `mailto:` (`viewer_win32.zig:1492-1494`).
- **Por qué**: seguridad; un PDF no debe poder lanzar ejecutables ni rutas locales con
  `ShellExecuteW`.
- **Qué cuesta**: enlaces `file:` o a otros esquemas legítimos no funcionan. Las acciones
  `Launch`/`GoToR` ni siquiera se leen en `nav.zig`.

## Límites conocidos / robustez

Topes contra ficheros dañados o maliciosos:

| Dónde | Tope | Referencia |
|---|---|---|
| Pila `q/Q` del intérprete de texto | 4096 niveles | `extract.zig:335` |
| Argumentos por operador | 32 (se descartan los antiguos) | `extract.zig:207, 244-252` |
| Formularios anidados | profundidad 16, sin ciclos | `extract.zig:234, 428-433` |
| Formularios por página | 2^20 | `extract.zig:233` (`09258f7`) |
| Contenido de página / formulario decodificado | 4 GiB / 256 MB | `extract.zig:701, 169` |
| Caché de formularios | < 4 MB cada uno, 64 MB en total | `extract.zig:170` |
| `/ToUnicode`, CMap de codificación | 16 MB, `UseCMap` 4 niveles | `fonts.zig:688-692, 806-811` |
| Programa Type 1 / TrueType leído para métricas | 8 MB / 32 MB | `fonts.zig:348, 355` |
| `type1Encoding` | 20 000 tokens | `names.zig:230` |
| Números enormes en `FirstChar`, `/W`, `/Differences` | aritmética saturada | `7cd9e57` |
| Outline | 200 000 entradas, 64 niveles, ciclos | `nav.zig:26-28, 272-275` |
| Árbol de nombres | profundidad 40, ciclos | `nav.zig:78-83` |
| Indirecciones de destino | 8 | `nav.zig:118` |
| Reordenación X‑Y | profundidad 40 | `order.zig:63` |

Comportamiento ante errores:

- Casi todo error de un objeto se traga y se sigue: fuente que no carga (sin texto de esa fuente),
  stream que no decodifica (se salta), operandos inválidos (valen 0).
- `Session.searchRange` y la CLI `text` siguen con la página siguiente si una falla.
- En el visor, un error de búsqueda en una página que no sea `NotImplemented` se traduce en «sin
  resultados en esa página» sin aviso (`engine.zig:435-437`).

Límites funcionales (resumen de lo explicado arriba):

- Sin bidi/RTL, sin orden de columnas verticales, sin estructura de tablas.
- Sin deshifenación ni búsqueda insensible a acentos.
- Sin texto de anotaciones ni de campos de formulario; con texto oculto (OCG, recortado, tapado).
- Sin CID → Unicode para CMaps CJK no Unicode.
- Visor: sin selección ni copia, sin búsqueda con distinción de mayúsculas, una coincidencia
  multilínea cuenta varias veces, destinos sin `x` ni zoom.

Restos de una etapa anterior: `features.zig` y `engine.zig` tratan `error.NotImplemented` para
desactivar enlaces o mostrar «La búsqueda de texto aún no está disponible en este motor»
(`engine.zig:405, 436`; `viewer_win32.zig:1356-1361`). Con `textx` conectado, ese error ya no lo
produce ninguna función de `textx`; el visor se diseñó con estos enganches antes de que existiera la
extracción.

No hay pruebas unitarias específicas en `src/textx*` (el bloque `test` de `textx.zig:135-139` solo
referencia los módulos para que compilen). La parte del visor se prueba con el recorrido automático
(`ZPDF_VIEW_AUTO`), que incluye una búsqueda de «the».

## Rendimiento

No hay cifras medidas en el repositorio para la extracción; la CLI permite medirlas
(`ZPDF_TPROF` en `text`, tiempos en stderr en `search`). Lo que determina el coste, según el código:

- **Extracción**: lineal en el tamaño del contenido; el coste dominante suele ser decodificar los
  streams y cargar fuentes la primera vez. La `Cache` evita recargar fuentes y redecodificar
  formularios repetidos entre páginas (logos, cabeceras). La carga de una TrueType sin ToUnicode
  recorre 65 000 code points para el cmap inverso.
- **Composición**: `buildLines` es una pasada lineal; `duplicateLine` compara con 4 líneas atrás;
  `readingOrder` solo se ejecuta si hay desorden (ordenaciones `O(n log n)` por nivel del corte).
- **Búsqueda**: el índice plegado se construye una vez por página; buscar de nuevo es una
  `indexOfPos` por página. `charAt` es lineal en el número de caracteres.
- **Navegación**: cada llamada a `links` construye el mapa de páginas (`O(páginas)`); el visor la
  llama una vez por página dibujada.
- **Visor**: la interfaz no hace trabajo pesado (copias `memcpy`, `StretchDIBits` de la parte
  visible); registra en `ZPDF_VIEW_LOG` los cuadros de más de 12 ms y los tiempos de cada mosaico.
  Al abrir se llama a `getPage` para **todas** las páginas (geometría), lo que en documentos de
  decenas de miles de páginas retrasa la primera vista.

## Opciones y variables de entorno

| Variable / opción | Dónde | Efecto |
|---|---|---|
| `-c` | `zpdf search` | Distingue mayúsculas (`main.zig:138`). |
| `all` o sin página | `zpdf text` | Todo el documento. |
| `ZPDF_TPROF` | `zpdf text` | Estadísticas de velocidad en stderr (`main.zig:130`). |
| `ZPDF_VIEW_LOG=fichero` | visor | Registro con tiempos (apertura, mosaicos, cuadros lentos, primera vista nítida) (`viewer_win32.zig:2053-2057`). |
| `ZPDF_VIEW_SHOT=x.png` | visor | Captura PNG del búfer cuando termina de dibujar la primera vista. |
| `ZPDF_VIEW_AUTO=carpeta` | visor | Recorrido de prueba automático (rueda, AvPág, zoom con rueda, ajustar, 400 %, 1600 %, buscar «the», índice, ir a) con capturas en la carpeta, y sale (`autoTick`, `viewer_win32.zig:1700-1826`). |
| `ZPDF_VIEW_CACHE_MB=N` | visor | Presupuesto de la caché de mosaicos (mínimo 32, por omisión 512). |
| `SearchOptions.case_insensitive` | API | `true` por omisión. |

Atajos del visor (`command` y `onKey`, `viewer_win32.zig:1544-1620`): Ctrl+O abrir (o arrastrar el
fichero), Ctrl+G ir a página, Ctrl+F buscar, F3/Mayús+F3 siguiente/anterior, F9 índice, W/P ajustar
al ancho/página, Ctrl+0 tamaño real, Ctrl+/Ctrl− o Ctrl+rueda zoom, Inicio/Fin, flechas (izquierda y
derecha cambian de página si la página cabe a lo ancho), Espacio/Mayús+Espacio, Esc.

## Cómo depurar / puntos de extensión

Depurar la extracción:

- `zpdf text f.pdf N` muestra el texto en orden de lectura con un `\n` por línea y un espacio por
  corte de palabra: palabras pegadas o partidas apuntan al umbral `gap` (`extract.zig:547`) o a
  `space_w` (`fonts.zig:423, 486, 568`); líneas partidas, al orden del contenido o a la tolerancia de
  línea base (`extract.zig:608`).
- `zpdf search f.pdf "x"` da los rectángulos: si no coinciden con la página dibujada, revisar
  `Ascent`/`Descent` (`descriptorMetrics`) o la conversión de coordenadas del llamante.
- Caracteres que faltan: casi siempre el glifo no tiene Unicode y `emit` lo descarta
  (`extract.zig:499`). Comprobar si la fuente tiene `/ToUnicode` y qué rama de `Font.unicode`
  (`fonts.zig:209-248`) o de `loadSimple` (`fonts.zig:369-416`) se aplica.
- Orden extraño: comprobar si `disordered` se activó (`order.zig:35-52`); poner temporalmente
  `readingOrder` a `null` permite ver el orden del contenido puro.
- `ZPDF_DEBUG=1` (general del motor, ver [01-arquitectura.md](01-arquitectura.md)) muestra errores que se tragan en
  otras partes; `textx` no informa de sus errores internos.

Depurar el visor: `ZPDF_VIEW_LOG` para tiempos, `ZPDF_VIEW_AUTO` para reproducir un recorrido con
capturas, `ZPDF_VIEW_CACHE_MB` pequeño para forzar expulsiones.

Puntos de extensión naturales:

- **Selección y copia en el visor**: en el hilo de trabajo, un enganche nuevo en `features.zig` que
  use `Session.page(i)` y `charAt`/`rangeRects`/`textRange`; un mensaje `WM_APP+6` con los
  rectángulos y el texto; en la interfaz, convertir el punto del ratón a espacio de usuario
  (inverso de `PageGeom.toView`, `engine.zig:31-45`) y pintar con `blendRect`. Habría que decidir
  qué gesto usa (hoy el arrastre desplaza).
- **Distinguir mayúsculas en el visor**: `Engine.startSearch` ya acepta `match_case`
  (`engine.zig:206`); solo falta la opción en la interfaz (`viewer_win32.zig:1325`).
- **Agrupar coincidencias multilínea**: usar `features.Hit.group` en `nextHit`/`showHit`.
- **Deshifenación**: en `ensureFold`, omitir un `-` final de línea seguido de minúscula.
- **Insensible a acentos**: ampliar `foldCp` con una tabla de descomposición de Latin‑1/Latin‑A.
- **TrueType simbólico**: completar el bloque vacío de `fonts.zig:382-386` (código → gid por (3,0),
  gid → Unicode con el cmap Unicode de la fuente).
- **CJK sin ToUnicode**: añadir tablas CID → Unicode por `/CIDSystemInfo` en `loadType0`.
- **Más acciones**: `Named` (`NextPage`, `PrevPage`, `FirstPage`, `LastPage`) y `GoToR` en
  `nav.Ctx.action` y en `links`.
- **Límite de memoria de la sesión**: expulsar `PageText` antiguos en `Session.page`.
- **API en C**: `include/zpdf.h` no expone hoy texto, búsqueda ni navegación (solo apertura,
  información de página y dibujo); `textx` sería la base para hacerlo.

## Glosario breve

- **Trm**: matriz de representación del texto, de espacio de glifo a espacio de usuario
  (`[fs·Th 0 0 fs 0 rise] × Tm × CTM`).
- **`Tc`, `Tw`, `Tz`, `TL`, `Ts`**: espaciado entre caracteres, entre palabras (solo byte 32),
  escala horizontal, interlineado y elevación.
- **ToUnicode**: CMap que el PDF incluye para traducir códigos de una fuente a Unicode.
- **CMap / codespace**: tabla que define cuántos bytes tiene cada código de una fuente compuesta y
  a qué CID corresponde.
- **CID / gid**: identificador de carácter en una colección (Adobe‑Japan1…) / índice de glifo en el
  programa de fuente.
- **AGL**: Adobe Glyph List, convención de nombres de glifo → Unicode.
- **Trozo (`cont`)**: parte de una línea separada de la anterior por un hueco de más de 2,5 em en
  la misma línea base.
- **Plegado**: transformación de texto y consulta a una forma canónica para comparar.
- **Cortes X‑Y**: segmentación recursiva de la página por huecos verticales (columnas) y
  horizontales (bandas).
- **Mosaico (tile)**: rectángulo de 1024×1024 px de una página dibujada a una escala; unidad de
  trabajo y de caché del visor.
- **Generación (`gen`)**: contador que identifica el documento abierto en el visor y permite
  descartar resultados atrasados.
