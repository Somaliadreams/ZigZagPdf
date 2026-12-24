# 05 · Fuentes y dibujo de texto

## Propósito y alcance

Este capítulo explica cómo zpdf convierte los operadores de texto de un contenido PDF (`Tf`, `Tj`,
`TJ`, `'`, `"`, `Tr`…) en contornos que luego se rasterizan: carga de los diccionarios de fuente,
lectura de los programas incrustados (TrueType, CFF/Type 2, Type 1), correspondencia
código → glifo, anchos, sustitución por fuentes del sistema cuando la PDF no incrusta la suya,
cachés, modos de render de texto, fuentes Type 3 y robustez frente a fuentes dañadas.

Queda fuera:

- La rasterización de los contornos (relleno nonzero, antialiasing, trazado del contorno con
  grosor): véase el [capítulo 04 · Rasterización](04-rasterizacion.md). Aquí los glifos *acaban*
  como `geom.Path` que se aplanan con `raster.flattenPath` y se pintan con `Ctx.fillEdges`.
- El bucle del intérprete, la pila de estados gráficos, los grupos de transparencia y el reparto
  en hilos de contenidos enormes: [capítulo 03 · Intérprete y composición](03-interprete.md). Aquí
  solo se describen los trozos de `src/render/interp.zig` que tocan texto.
- La extracción de texto, `/ToUnicode` y la búsqueda (`src/textx/*`):
  [capítulo 08](08-texto.md). El dibujo reutiliza de allí el lector de `/ToUnicode`
  (`textx/fonts.zig`) solo para sustituir fuentes compuestas sin incrustar, y `textx` reutiliza de
  aquí `ttf.zig`, `encodings.zig` y `vmetrics.zig`.

## Mapa de ficheros

| Fichero | Líneas | Responsabilidad |
|---|---:|---|
| `src/render/text.zig` | 1237 | Objeto `Font` (simple, Type0, Type3): carga del diccionario, elección del programa, codificación, anchos, CMaps incrustados, caché de glifos, sustitución por fuentes del sistema, `show` (dibujo de una cadena), modos de render, recorte con texto, texto diminuto (*splats*), Type 3 |
| `src/render/ttf.zig` | 562 | Lector TrueType/sfnt: directorio de tablas, colecciones `.ttc`, `cmap` (formatos 0/4/6/12), `hmtx`, `loca`/`glyf` con compuestos, `post` (nombres de glifo) |
| `src/render/cff.zig` | 1903 | Lector CFF (nota técnica 5176) e intérprete de charstrings Type 2 (nota 5177), con charstrings Type 1 sin cifrar dentro de CFF; fuentes CID con FDArray/FDSelect; OpenType con tabla `CFF ` |
| `src/render/type1.zig` | 1225 | Fuentes Type 1 (`/FontFile`): PFA/PFB, descifrado `eexec` y de charstrings, `Subrs`, `CharStrings`, intérprete Type 1 con flex, sustitución de pistas, `seac` y mezcla Multiple Master |
| `src/render/encodings.zig` | 416 | Tablas `StandardEncoding`, `WinAnsiEncoding`, `MacRomanEncoding`; nombre de glifo → Unicode (tabla de 261 nombres + `uniXXXX`/`uXXXX`); código Mac Roman de un nombre |
| `src/render/dingbats.zig` | 486 | ZapfDingbats sin incrustar: unos 160 dibujos propios hechos a mano en un mini-lenguaje, avances y nombres `aN`, correspondencia con Unicode |
| `src/render/vmetrics.zig` | 109 | Escritura vertical: `/DW2`, `/W2`, vector de posición, `WMode` |
| `src/dbg_cff.zig` | 207 | Herramienta de depuración del lector CFF (info, PGM por glifo, estrés, *fuzz*) |
| `src/dbg_type1.zig` | 238 | Herramienta de depuración Type 1 (volcado de cobertura para comparar con FreeType, *fuzz*) |
| `src/render/interp.zig` (partes) | — | Operadores de texto (`interp.zig:4823-4892`), camino rápido de `Tj`/`TJ` (`interp.zig:4569`), caché de fuentes del `Renderer` (`interp.zig:1413`, `interp.zig:3496`), recorte con texto (`interp.zig:3933-3956`) |
| `src/render/ppar.zig` (partes) | — | Tinta de texto diminuto calculada en paralelo con las mismas funciones (`text.tinyText`, `splatGeom`, `splatAlphas`) |
| `src/render/knockout.zig` (partes) | — | Relleno y trazo de un glifo (modos 2 y 6) con transparencia como un solo objeto (`knockout.zig:135`) |

## Cómo funciona

### Visión general

```mermaid
flowchart TD
    Tf["Tf /F1 12<br/>(interp.zig:4831)"] -->|nombre → recurso| getFont["Renderer.getFont<br/>caché por nº de objeto<br/>(interp.zig:3496)"]
    getFont -->|primera vez| load["text.Font.load<br/>(text.zig:98)"]
    load --> simple["loadSimple<br/>Type1 / MMType1 / TrueType"]
    load --> t0["loadType0<br/>CIDFontType0 / CIDFontType2"]
    load --> t3["loadType3"]
    simple --> prog{"¿programa<br/>incrustado utilizable?"}
    t0 --> prog
    prog -->|FontFile2| ttf["ttf.Font<br/>(o CFF dentro de sfnt)"]
    prog -->|FontFile3| cff["cff.Font<br/>(o TrueType si trae glyf)"]
    prog -->|FontFile| t1["type1.Font<br/>(o CFF mal etiquetado)"]
    prog -->|nada / roto| sys["systemFont / mapDingbats /<br/>substituteType0"]
    Tj["Tj / TJ / ' / &quot;"] --> show["text.show<br/>(text.zig:851)"]
    show --> tiny{"¿cadena entera<br/>< 0,5 px?"}
    tiny -->|sí| splat1["un splat en el<br/>centroide de la tinta"]
    tiny -->|no| loop["por código: nextCode → cidOf →<br/>width → gidOf"]
    loop --> mode{"Tr"}
    mode -->|0,1,2,4,5,6| draw["drawGlyph<br/>(text.zig:1040)"]
    mode -->|4..7| clip["clipGlyph → text_clip<br/>(se aplica en ET)"]
    mode -->|Type 3| d3["drawType3: ejecuta<br/>el CharProc"]
    draw --> glyph["Font.glyph(gid)<br/>caché de contornos"]
    glyph --> raster["raster.flattenPath +<br/>Ctx.fillEdges (cap. 04)"]
```

Puntos clave:

1. **Una fuente se carga una vez por documento.** El `Renderer` (que vive lo que el documento
   abierto, no una página) guarda `fonts: AutoHashMap(u32, ?*text.Font)` indexado por número de
   objeto (`interp.zig:1413`). Una carga fallida también se recuerda (valor `null`), para no
   repetirla en cada `Tf` (`interp.zig:3496-3507`).
2. **Los contornos se guardan en espacio de glifo, sin transformar.** `Font.glyph(gid)` produce
   el `Path` en milésimas de em con matriz identidad (`text.zig:604-632`); el tamaño, la matriz
   de texto, la CTM, `Tz` y `Ts` se aplican al dibujar. Por eso la caché no depende del tamaño
   ni de la matriz.
3. **No hay *hinting* ni caché de mapas de bits.** Cada aparición de un glifo se transforma, se
   aplana y se rasteriza con antialiasing; los glifos de menos de 3 px se sustituyen por una
   mancha de tinta (*splat*) de área exacta.

### El objeto `Font`

`text.Font` (`text.zig:48-84`) agrupa todo lo que el dibujo necesita, sea cual sea el tipo:

| Campo | Uso |
|---|---|
| `kind` | `.simple`, `.type0` o `.type3` |
| `widths[256]`, `has_width[256]`, `missing_width` | Anchos de fuentes simples y Type 3 (milésimas de em; en Type 3 ya convertidos) |
| `dw`, `wmap` | `/DW` y `/W` de las compuestas (CID → ancho) |
| `code_ranges`, `cid_ranges`, `identity` | CMap incrustado: espacios de códigos y `cidrange`/`cidchar` |
| `cid_to_gid` | Bytes del flujo `/CIDToGIDMap` (2 bytes por CID) |
| `vertical`, `vm` | Escritura vertical y métricas `/DW2` `/W2` |
| `tt`, `t1`, `cf` | Programa de contornos: TrueType, Type 1 o CFF (uno solo en uso) |
| `cf_gid` | La CFF llegó en un `FontFile2`: el CID pasa por `CIDToGIDMap`, no por el charset |
| `substitute`, `ding`, `uni` | Fuente del sistema, ZapfDingbats propia, mapa `/ToUnicode` de una compuesta sustituida |
| `code_gid[256]` | Código → glifo ya resuelto (fuentes simples) |
| `glyphs` | Caché `gid → *GlyphInfo` (contorno, caja, área de tinta, centroide) |
| `t3_*` | Type 3: `CharProcs`, `FontMatrix`, `Resources`, nombres por código, contenido ya filtrado |
| `tiny` | Tabla de 256 × {avance, tinta, cx, cy} para texto diminuto (solo simples) |

### Tipos de fuente y programas admitidos

`Font.load` (`text.zig:98-114`) mira `/Subtype`: `Type0` → `loadType0`, `Type3` → `loadType3`, y
todo lo demás (`Type1`, `MMType1`, `TrueType`, o un `/Subtype` ausente, que se toma como `Type1`)
→ `loadSimple`.

Programas incrustados: se prueba **`FontFile2`, luego `FontFile3`, luego `FontFile`**, en una
cadena `else if` (`text.zig:180-203` para simples, `text.zig:391-411` para compuestas). Cada uno
se descomprime con un tope de 64 MiB (`decodeStreamRaw(..., 64 << 20)`) en la arena del
`Renderer`.

| Clave | Contenido esperado | Lo que hace zpdf |
|---|---|---|
| `FontFile2` | TrueType | `loadFontFile2` (`text.zig:308-315`): `ttf.Font.parse`; si no tiene tabla `glyf` pero sí `CFF ` (OpenType mal etiquetado, visto en la práctica) usa `cff.Font` y marca `cf_gid` |
| `FontFile3` `/Type1C` | CFF desnudo | `cff.Font.parse` |
| `FontFile3` `/CIDFontType0C` | CFF con claves CID | `cff.Font.parse` (detecta el operador `ROS`, `cff.zig:303`) |
| `FontFile3` `/OpenType` | sfnt con `glyf` o con `CFF ` | Si `ttf` encuentra `glyf`, TrueType; si no, CFF (`cff.Font.parse` busca la tabla `CFF ` con `findCffTable`, `cff.zig:691`). En las compuestas se prueba TrueType sea cual sea el `/Subtype` |
| `FontFile` | Type 1 (PFA/PFB) | `loadNamed` (`text.zig:273-279`): si empieza por el byte 1 o por `OTTO` es un CFF mal etiquetado; si no, `type1.Font.parse` |

`MMType1` usa el mismo lector Type 1, que interpreta las *OtherSubrs* 14-18 de mezcla con el
`/WeightVector` de la fuente (`type1.zig:937-957`); no se lee el `/MM` del diccionario PDF.

Si el programa falta **o no se puede leer** (cualquier error del lector se traga con
`catch null`), la fuente simple pasa a sustitución por una del sistema (véase más abajo). Hay una
excepción: un `FontFile2` que `ttf` acepta pero que no trae ni `glyf` ni `CFF ` se queda como
TrueType sin contornos (`text.zig:310-311`), y el texto no se ve.

### Correspondencia código → glifo

#### Separar la cadena en códigos

`Font.nextCode` (`text.zig:554-568`):

- Simples y Type 3: un byte por código.
- Type0 con CMap incrustado: se prueban longitudes de 1 a 4 bytes contra los
  `begincodespacerange` y se toma la primera que encaja.
- Type0 con CMap por nombre (`Identity-H`, `Identity-V`… o cualquier otro): **siempre 2 bytes**.

#### Del código al CID (solo Type0)

`Font.cidOf` (`text.zig:570-580`):

- `identity` (CMap por nombre o CMap incrustado sin `cidrange`/`cidchar`): CID = código.
- CMap incrustado: búsqueda lineal en `cid_ranges` exigiendo que la longitud en bytes coincida
  (`<20>` y `<0020>` son códigos distintos), y una segunda pasada sin exigirla.

`parseCMap` (`text.zig:455-503`) es un analizador léxico mínimo: reconoce
`begincodespacerange`, `begincidrange`, `begincidchar`; cualquier palabra que empiece por `end`
cierra la sección. `beginnotdefrange` y `usecmap` se ignoran (salvo que `UseCMap` cuenta para
decidir el modo de escritura, `vmetrics.zig:99-109`).

> **Límite importante:** zpdf no incluye los CMaps predefinidos de Adobe (`90ms-RKSJ-H`,
> `UniGB-UCS2-H`, `UniJIS-UTF16-H`…). Cualquier CMap por nombre se trata como `Identity` de
> 2 bytes (`text.zig:352-354`); solo se mira si el nombre acaba en `-V` (o es `V`) para el modo
> vertical (`vmetrics.zig:93-95`). Las PDF CJK que usan CMaps predefinidos con fuentes no
> Identity se dibujan con glifos equivocados.

#### Del CID al glifo (Type0)

`Font.gidOf` (`text.zig:589-602`), en este orden:

1. Compuesta sustituida → `substituteGid` (véase *Fuentes compuestas sin incrustar*).
2. CFF incrustada que no vino en `FontFile2` y que es CID (o no hay `CIDToGIDMap`): el
   **charset** de la CFF lleva de CID a glifo (`cff.Font.cidToGid`, búsqueda binaria en el
   charset invertido, `cff.zig:481-485`). En una CFF no CID es la identidad.
3. Hay flujo `/CIDToGIDMap`: GID = los 2 bytes en `2·CID` (fuera del flujo → glifo 0). El
   flujo se lee con un tope de 1 MiB (`text.zig:388-390`).
4. Si no (`/CIDToGIDMap /Identity` o ausente): GID = CID.

#### Fuentes simples con nombres de glifo (Type 1 y CFF incrustadas)

`mapByNames` (`text.zig:331-347`) aplica, por código:

1. El nombre que dé la PDF (`/Encoding` base o `/Differences`) buscado en la fuente
   (`glyphByName`).
2. Si no, la **codificación propia de la fuente** (`encodingGid`: el `/Encoding` del programa
   Type 1, o el Encoding de la CFF, con sus suplementos).
3. Si no, el nombre de `StandardEncoding` para ese código.

`encodingNames` (`text.zig:140-169`) combina la codificación base (`/Encoding /WinAnsiEncoding`
o el `/BaseEncoding` de un diccionario) con `/Differences`. Para Type 1/CFF la base por defecto es
«ninguna», de modo que los códigos sin nombre explícito caen en la codificación propia, como
manda la norma. `MacExpertEncoding` se aproxima con `StandardEncoding`
(`encodings.zig:374-380`), y no hay tablas para las codificaciones propias de Symbol o
ZapfDingbats.

#### Fuentes simples TrueType

`loadSimple` (`text.zig:216-260`) resuelve los 256 códigos al cargar. `ttf.pickCmaps`
(`ttf.zig:96-115`) recuerda las subtablas `(3,1)` (o `(0,x)`), `(3,10)`, `(3,0)` y `(1,0)` de
formato 0, 4, 6 o 12. Para una TrueType incrustada:

```
si (simbólica o sin cmap Unicode) y no (tiene /Encoding y no es simbólica):
    (3,0) código → (3,0) 0xF000+código → 0xF100+ → 0xF200+ → (1,0) código
    sin ninguna cmap: GID = código
si sigue en 0 y hay nombre (de /Encoding o, por defecto, StandardEncoding):
    nombre → Unicode → (3,10) / (3,1)
    → nombre en la tabla post (formato 2)
    → código Mac Roman del nombre → (1,0)
    → nombres «gNNN», «gidNNN», «glyphNNN»: NNN es el GID (indexName, text.zig:319)
si sigue en 0:
    (3,0) 0xF000+código → (1,0) código
    simbólica: (3,1) código → (3,1) 0xF000+código   (simbólicas que solo traen (3,1))
```

Varias ramas vienen de casos reales recogidos en el commit f733206 («simbólicas con solo (3,1),
nombres gNNN y cabeceras rotas»). La base por defecto es siempre `StandardEncoding`: la expresión
de `text.zig:208` elige `&enc.standard` en las tres ramas (es redundante, no un error de lógica).

Por último, los anchos: si la PDF no da ancho para un código y hay glifo, se toma el
avance de `hmtx` (`text.zig:251-253`).

#### Type 3

Los nombres salen de `encodingNames` con base vacía (`text.zig:549-550`); el nombre se busca en
`/CharProcs`. Códigos ≥ 256 o sin nombre no dibujan nada.

### Anchos

`Font.width(code, cid)` (`text.zig:583-587`) devuelve milésimas de em:

| Tipo | Fuente del ancho |
|---|---|
| Simple | `/Widths` desde `/FirstChar` (`loadWidths`, `text.zig:116-137`). Con `/Widths` y `MissingWidth > 0`, los códigos fuera del arreglo miden `MissingWidth`, no lo que diga la fuente. Si un código sigue sin ancho y tiene glifo, el avance del programa (`hmtx`, anchura del charstring CFF o `hsbw`/`sbw` de Type 1). Si nada, `MissingWidth` (0 por defecto) |
| Type0 | `/W` (las dos formas: `c [w1 w2 …]` y `c1 c2 w`) y, si no, `/DW` (1000 por defecto) (`text.zig:361-387`) |
| Type 3 | `/Widths × FontMatrix[0] × 1000` (`text.zig:546`). Solo se usa el elemento `a` de la matriz: una `FontMatrix` girada o sesgada da avances aproximados. El `wx` de `d0`/`d1` se ignora |
| ZapfDingbats propia | `/Widths` o el avance de la tabla de dibujos (`dingbats.advance`) |
| Sustituida, `.notdef` | El ancho del espacio de la sustituta («en las 14 estándar `.notdef` avanza lo que el espacio», `text.zig:254-258`) |

El avance tras cada glifo (`text.zig:885-894`) sigue la norma: horizontal
`tx = (w/1000·Tfs + Tc + Tw)·Th`, con `Tw` solo cuando el código es el byte único 32; vertical
`ty = w1/1000·Tfs + Tc + Tw`. En `TJ`, los números desplazan `-v/1000·Tfs·Th` en horizontal o
`-v/1000·Tfs` en vertical (`interp.zig:4619-4635`).

**Anchos de las 14 fuentes estándar.** zpdf no lleva las métricas AFM de las 14 fuentes base.
Si una PDF antigua omite `/Widths` para Helvetica, los anchos salen de la `hmtx` de la fuente del
sistema que la sustituya (Arial, Liberation Sans o la Helvetica de macOS, todas compatibles en
métricas). Si no se encuentra ninguna fuente del sistema, el ancho es 0 y no se dibuja nada.

### Escritura vertical

`vmetrics.zig` lee `/DW2` (por defecto `[880 -1000]`) y `/W2` (las dos formas, ordenadas para
búsqueda binaria, `vmetrics.zig:62-90`). El modo vertical se activa por el nombre del CMap
(`…-V` o `V`), el `/WMode` del diccionario del CMap incrustado, `/WMode n def` dentro de su
programa, o el `UseCMap` (`vmetrics.zig:99-109`).

En `show`, para cada glifo vertical se aparta el origen del contorno el vector de posición
`(vx, vy)` (por defecto `vx = w0/2`, `vy = 880`) y se avanza `w1` hacia abajo
(`text.zig:866-870`, `887-890`). Commit 9539f99: antes avanzaba el ancho horizontal y dibujaba
el glifo en su origen horizontal. La extracción de texto usa las mismas métricas.

### Fuentes no incrustadas: sustitución por fuentes del sistema

#### Fuentes simples

Si tras mirar los programas no hay contornos, `loadSimple` llama a `systemFont(BaseFont, Flags)`
(`text.zig:211-214`). La elección (`text.zig:717-734`):

1. **Estilo**: negrita si el nombre contiene `Bold`, `Black` o `Heavy`, o el bit *ForceBold*
   (bit 19) de `/Flags`; cursiva si contiene `Italic`/`Oblique` o el bit *Italic* (bit 7).
2. **Familias conocidas** (`familyFile`, `text.zig:749-770`), sin el prefijo de subconjunto
   `ABCDEF+`: Impact, Verdana, Tahoma, Georgia, Trebuchet, Calibri, Consolas, ComicSans,
   Arial Black, Wingdings, Arial Narrow. Si el sistema la tiene, se usa *esa misma*.
3. **Las estándar por su nombre** (`standardFile`, `text.zig:737-745`): `Times…`, `Helvetica…`,
   `Courier…` (seguidos de nada, `-` o `,`) buscan `Times.ttc`, `Helvetica.ttc`, `Courier.ttc`,
   que trae macOS; la cara se elige por los bits de negrita/cursiva de la tabla `head` de cada
   fuente de la colección (`ttf.parseStyle`, `ttf.zig:29-44`, `faceStyle`). No se aplica a
   `TimesNewRoman` ni a `Arial`.
4. **Equivalente genérico** por clase: `Symbol` → `symbol.ttf`; monoespaciada (`Courier` o bit
   *FixedPitch*) → Courier New; con serifa (`Times`, o bit *Serif* si el nombre no dice Arial ni
   Helvetica) → Times New Roman; el resto → Arial. Cada una en sus cuatro estilos.
5. **Último recurso**: `arial.ttf`.

`loadSys` (`text.zig:817-847`) busca cada nombre de fichero de Windows, su nombre en macOS y su
equivalente métrico libre (`sysAltNames`, `text.zig:773-815`) en estos directorios:

| Sistema | Directorios (`text.zig:827-831`) |
|---|---|
| Windows | `C:\Windows\Fonts\` |
| macOS | `/System/Library/Fonts/Supplemental/`, `/Library/Fonts/`, `/System/Library/Fonts/` |
| Linux y otros | `/usr/share/fonts/truetype/msttcorefonts/`, `…/truetype/liberation/`, `…/truetype/liberation2/`, `/usr/share/fonts/liberation-sans/`, `…/liberation-serif/`, `…/liberation-mono/`, `/usr/share/fonts/TTF/` |

Las equivalencias libres solo existen para Arial, Times New Roman, Courier New y Arial Narrow
(Liberation Sans/Serif/Mono/Sans Narrow). El resto de familias (Verdana, Georgia…) solo se
encuentran con su nombre de Windows o de macOS.

El fichero se proyecta en memoria (`platform.MappedFile`) y no se libera nunca: la `ttf.Font`
resultante apunta a esos bytes. Los resultados (también los fallidos) se guardan en una caché
global de 64 entradas `(nombre, estilo)` protegida por un `Mutex` (`text.zig:712-715`), porque
varios documentos pueden dibujarse a la vez desde hilos distintos.

**Correspondencia en la sustituta** (`text.zig:228-259`): se pasa todo por Unicode. El nombre
del glifo (de `/Encoding`/`/Differences` o de `StandardEncoding`) → Unicode → `cmap` de la
sustituta; un código sin nombre se toma como Unicode. Si la sustituta es una fuente de símbolos
(con `(3,0)` y sin `(3,1)`, como Symbol o Wingdings) se usa su codificación propia
`0xF000 + código`. Una sustituta sin el carácter no dibuja nada en lugar de su cuadro `.notdef`
(`text.zig:607-608`).

**Estrechamiento a los anchos de la PDF** (`narrowed`, `text.zig:265-270`; commit ca440a0): si
la PDF da para un código un ancho menor que el 99 % del avance del glifo sustituto, el glifo se
comprime en horizontal en esa proporción para que las letras no se monten. El factor viaja
codificado en el propio identificador de glifo (bits 16-31, en 1/65536), de forma que la caché de
glifos guarda la versión estrechada como un glifo distinto (`text.zig:620-623`). Nunca se
ensancha. En vertical no se estrecha (`text.zig:451`).

#### ZapfDingbats

ZapfDingbats es la única de las 14 estándar que no tiene equivalente en todos los sistemas
(`dingbats.zig:1-3`). Si la fuente no está incrustada y su `BaseFont` contiene `Dingbats`,
`mapDingbats` (`text.zig:283-305`):

1. Toma el código tal cual en la codificación propia de ZapfDingbats; si `/Differences` da un
   nombre `aN`, lo convierte a su código (`dingbats.codeOf`). Una codificación base de texto
   (frecuente en formularios) no le afecta.
2. Si el sistema tiene `ZapfDingbats.ttf` (macOS), dibuja el glifo de esa fuente buscando el
   Unicode del código (`dingbats.unicodeOf`, el bloque U+2700 con sus excepciones); esos glifos
   se numeran a partir de `DING_SYS = 256` para no chocar con los códigos propios
   (`text.zig:710`). Commit 8ebde12.
3. Si no, usa los **dibujos propios** de `dingbats.zig`: contornos geométricos hechos a mano para
   este motor (no copiados de ninguna fuente), descritos en un mini-lenguaje de órdenes (disco,
   anillo, cruz, estrella, polígono, curvas, línea con grosor, cifras, repetición alrededor de un
   centro…) en milésimas de em con origen en `(ancho/2, 346)` (`dingbats.zig:6-15`). Los números
   en círculo (a120-a159) se generan componiendo disco/anillo y cifras (`dingbats.zig:260-274`).
   Los avances son los de la norma (ISO 32000, anexo D).

#### Fuentes compuestas sin incrustar

`substituteType0` (`text.zig:417-435`; commit ca440a0): los CID de una fuente Identity no dicen
nada fuera de la fuente original, así que se usa `/ToUnicode` (con el lector de
`textx/fonts.zig`) para pasar de código a carácter y de ahí al `cmap` de una fuente del sistema
elegida igual que para las simples. Sin `/ToUnicode` solo se sustituye una `CIDFontType2`
Identity, suponiendo que los CID siguen el orden de glifos estándar de Macintosh (tabla `post`
1.0: CID 3 es el espacio; `substituteGid`, `text.zig:441-443`), heurística válida para muchos
subconjuntos TrueType generados en orden. Sin `/ToUnicode` en otros casos no se dibuja nada,
aunque el texto avanza según `/W`. Solo se sustituyen correspondencias de un carácter; ligaduras
de varios caracteres en `/ToUnicode` no se dibujan.

### Lectores de programas de fuente

#### TrueType (`ttf.zig`)

- **Directorio**: recorre las tablas y se queda con `head`, `maxp`, `loca`, `glyf`, `hmtx`,
  `hhea`, `cmap`, `post` (`ttf.zig:45-78`). Todas las lecturas pasan por `rd16`/`rd32`, que
  devuelven 0 fuera de rango (`ttf.zig:494-501`).
- **Unidades por em**: si `head.unitsPerEm` es 0 la tabla está rota y la fuente se rechaza para
  que quien llama busque otra (`ttf.zig:57-60`); el mínimo admitido es 16.
- **`loca`**: corrige fuentes que dicen tener `loca` larga y la llevan corta
  (`ttf.zig:79-81`); tolera entradas que retroceden (glifos guardados en otro orden) y la falta de
  la entrada final, delimitando el glifo por su propio contenido (`glyphRange`,
  `ttf.zig:201-221`).
- **Contornos simples**: lee banderas con repetición, coordenadas delta de 8 o 16 bits y emite
  segmentos rectos y cuadráticas convertidas a cúbicas (`emitContour`, `quad`,
  `ttf.zig:402-477`). **Las instrucciones de hinting se saltan** (`pos = 12 + ncont·2 + ilen`,
  `ttf.zig:247-248`).
- **Compuestos**: desplazamientos de 8/16 bits, escala simple, x/y o 2×2 en F2Dot14; profundidad
  máxima 8 y presupuesto de 256 componentes por glifo (`ttf.zig:226-237`, `317-370`). Los
  argumentos como índices de puntos (*point matching*, bandera 2 a cero) no se admiten: se ignora
  el desplazamiento (`ttf.zig:358-362`).
- **`cmap`**: formatos 0, 4 (búsqueda binaria por segmentos), 6 y 12 (`ttf.zig:118-183`).
- **Nombres**: `post` formato 2 con los 258 nombres Mac estándar y hasta 1024 nombres propios
  (`ttf.zig:374-399`).
- **Avances**: `hmtx`, convertidos a milésimas de em (`ttf.zig:194-199`).

#### CFF / Type 2 (`cff.zig`)

- **Estructuras**: cabecera, Name/Top DICT/String/Global Subr INDEX; Top DICT con `charset`,
  `Encoding`, `CharStrings`, `Private`, `CharstringType`, `FontMatrix`, `ROS` (marca CID),
  `FDArray`, `FDSelect` (`cff.zig:261-401`).
- **Fuentes CID**: un `FD` por diccionario del FDArray (hasta 256) con sus `Subrs`,
  `defaultWidthX`, `nominalWidthX` y su matriz; FDSelect formatos 0 y 3 (`cff.zig:318-366`,
  `618-644`). La matriz efectiva combina la del FD y la del Top DICT; si el producto es absurdo se
  usa la del FD (`cff.zig:347-357`). Toda matriz pasa por `saneFm` (determinante entre
  1/16384² y 4, valores finitos, `cff.zig:217-222`).
- **Charset** (formatos 0, 1, 2 y los predefinidos ISOAdobe/Expert/ExpertSubset) e índice
  invertido ordenado para buscar glifos por SID o CID (`cff.zig:369-380`, `646-688`).
- **Encoding** propio (formatos 0 y 1, con suplementos; Standard y Expert predefinidos)
  (`cff.zig:487-543`).
- **Intérprete Type 2** (`Ctx.run`, `cff.zig:868-1028`): todos los operadores de trazado,
  `callsubr`/`callgsubr` con *bias*, `endchar` con la forma `seac` de 4 argumentos, aritmética,
  `put`/`get`, `ifelse`, `random` (xorshift con semilla fija: reproducible), `roll`, `index`,
  `flex`/`hflex`/`hflex1`/`flex1` (`cff.zig:1036-1196`). Los operadores de pistas solo cuentan
  *stems* para saber cuántos bytes ocupa la máscara de `hintmask`/`cntrmask`
  (`cff.zig:890-900`); no se aplica *hinting*.
- **Anchura**: el primer operador que vacía la pila puede llevar delante la anchura
  (`takeWidth`, `cff.zig:803-813`). Con el commit 9487c6a, `rmoveto`/`hmoveto`/`vmoveto` toman
  sus operandos de la cima de la pila, porque hay generadores que repiten la anchura delante de
  *cada* moveto, no solo del primero, y antes eso desplazaba los contornos (`cff.zig:901-917`).
- **Charstrings Type 1 dentro de CFF** (`CharstringType 1`, rarísimos): `runT1`/`escapeT1`
  (`cff.zig:1200-1381`) en su forma sencilla, con flex por *OtherSubrs*.
- **Avances**: se calculan bajo demanda ejecutando el charstring hasta conocer la anchura, y se
  guardan con `@atomicLoad`/`@atomicStore` como bits de `f32` (`cff.zig:546-557`).

#### Type 1 (`type1.zig`)

- **Envoltorios**: PFB (segmentos `0x80` tipo/longitud) y PFA, con la parte cifrada en binario
  o hexadecimal (`type1.zig:53-91`). Para decidir dónde empieza el cifrado y si es hexadecimal se
  prueban varios candidatos y gana el que descifra a algo más parecido a texto PostScript
  (`decryptAfterEexec` y `plainScore`, `type1.zig:413-479`).
- **Cifrado**: `eexec` con r = 55665 y charstrings con r = 4330, descartando `lenIV` bytes
  (acotado a −1…64; −1 = sin cifrar) (`type1.zig:20-21`, `239-263`).
- **Parte en claro**: `FontMatrix` (si falta, se busca tras `eexec` antes de `/CharStrings`),
  `/Encoding` (`StandardEncoding` o `dup código /nombre put`) y `/WeightVector`
  (`type1.zig:345-410`, `99-106`).
- **Parte privada**: `Subrs` (máximo 65 536) y `CharStrings`; los glifos se numeran por su orden
  y `.notdef` se fuerza al GID 0, creándolo vacío si falta (`type1.zig:108-121`).
- **Intérprete** (`Interp.exec`, `type1.zig:732-881`): trazado, `hsbw`/`sbw`, `closepath`,
  `callsubr`, `seac` (base y acento de `StandardEncoding`, con el desplazamiento correcto del
  acento, `type1.zig:190-205`), `div`, `setcurrentpoint`. Las pistas se ignoran
  (`type1.zig:777-778`). *OtherSubrs*: 0-2 (flex), 3 (sustitución de pistas, se devuelve el
  número de subrutina con `pop`), 14-18 (Multiple Master) (`type1.zig:884-960`).

### Caché de glifos y medida de la tinta

`Font.glyph(gid)` (`text.zig:604-632`):

1. Busca en `glyphs` (un `AutoHashMapUnmanaged(u32, *GlyphInfo)`).
2. Si no está, genera el contorno con el lector que corresponda (CFF, Type 1, TrueType del
   sistema para ZapfDingbats, dibujo propio, TrueType con estrechamiento) en milésimas de em.
3. `measure` (`text.zig:636-705`) calcula una sola vez la caja, el **área de tinta con signo**
   (los huecos restan) y el **centroide**, aproximando cada curva con 12 segmentos.
4. Lo guarda (y lo libera al destruir la fuente, `text.zig:86-96`).

La clave es solo el GID (con los bits de estrechamiento o el desplazamiento `DING_SYS` cuando
aplican): **no depende del tamaño ni de la matriz**. No hay caché de mapas de bits.

**Concurrencia.** `glyphs` no es seguro entre hilos. Se respeta porque: (a) un documento se
dibuja con una llamada a la vez (contrato de la API en C, README); (b) dentro de una página solo
el hilo principal del `Renderer` llama a `glyph`; (c) el intérprete por trozos (`ppar.zig`) solo
**lee** la tabla `tiny`, que el hilo principal prepara antes con `prepTiny` (`text.zig:995-1010`,
`ppar.zig:900`, `ppar.zig:1203-1206`). Esta separación corrige una carrera del commit 01af06f
(«tabla de tinta de la fuente creada mientras otro hilo la leía»); por eso `tinyText` tiene el
parámetro `may_init` y devuelve `.main` cuando haría falta preparar algo
(`text.zig:920-923`, `965`).

### Dibujo de una cadena: `text.show`

`show` (`text.zig:851-896`):

1. Intenta `showTiny` (véase *Texto diminuto*). Si aplica, termina.
2. Para cada código: `nextCode` → `cidOf` → `width` → (vertical) vector de posición.
3. Matriz de render `Trm = [Tfs·Th 0 0 Tfs 0 Ts] × Tm × CTM` (`text.zig:872`). El contorno, en
   milésimas de em, se lleva al dispositivo con `[0.001 0 0 0.001 0 0] × Trm`.
4. Según `Tr`: dibujar (`drawGlyph`), añadir al recorte (`clipGlyph`), o ambas. `Tr 3` no dibuja.
5. Avanza `Tm`.

`drawGlyph` (`text.zig:1040-1076`):

- Descarta matrices degeneradas o no finitas.
- Glifo diminuto (em < 3 px) en modo de relleno y sin patrón → *splat*.
- Modos 2 y 6 con transparencia → `knockout.glyph`: relleno y trazo como **un solo objeto**
  (grupo de knockout no aislado, ISO 32000 11.7.4.4; commit 3338ac4).
- Relleno (modos 0, 2, 4, 6): `flattenPath` con la matriz del dispositivo y `fillEdges` nonzero
  con el color de relleno y `ca`.
- Trazo (modos 1, 2, 5, 6): el contorno se lleva a **espacio de usuario** (el grosor de línea
  está en espacio de usuario) y se traza con `raster.strokePath` aplicando la CTM, con el estilo
  de línea del estado gráfico y `CA`.

### Modos de render de texto

`Tr` se acota a 0…7 (`interp.zig:4830`).

| Tr | Efecto | Implementación |
|---:|---|---|
| 0 | Relleno | `drawGlyph` relleno; candidato a *splat* |
| 1 | Trazo | `drawGlyph` trazo en espacio de usuario |
| 2 | Relleno y trazo | ambos; con transparencia, `knockout.glyph` |
| 3 | Invisible | no se dibuja, pero avanza (`text.zig:871`) |
| 4-6 | Como 0-2 y además recorte | `clipGlyph` + `drawGlyph` |
| 7 | Solo recorte | `clipGlyph` |

**Recorte con texto** (commit f2b1e91): `clipGlyph` (`text.zig:1015-1038`) aplana cada glifo en
`Ctx.text_clip` y, si el área del glifo sale negativa, invierte sus aristas: así cada glifo entra
con área positiva y la regla nonzero da la unión aunque se solapen glifos de sentido contrario
(fuentes distintas, matrices con reflejo). En `ET`, `applyTextClip` corta el recorte vigente con
esa unión (`interp.zig:3940-3956`). Si ningún glifo tenía contorno (solo espacios) no hay
`text_clip` y, como dice la norma (ISO 32000, 9.3.6), no se recorta. Un glifo fuera del lienzo no
añade aristas pero sí cuenta como glifo con contorno (`text.zig:1023-1024`), así que un texto de
recorte totalmente fuera del lienzo recorta todo. `BT` descarta un recorte de texto pendiente
(`interp.zig:3933-3938`). Los glifos Type 3 no aportan al recorte (`text.zig:874`).

**Contenido opcional oculto**: `showText` (`interp.zig:8395-8406`) cambia temporalmente el modo
a 3 (o a 7 si era de recorte): lo oculto no se pinta, pero su avance y su recorte siguen valiendo.

### Texto diminuto (*splats*)

Los glifos que miden pocos píxeles no se rasterizan: su **tinta exacta** (área del contorno ×
determinante de la matriz) se reparte con pesos bilineales en los 4 píxeles vecinos de su
centroide (`splat`, `splatGeom`, `text.zig:1106-1149`). Dos niveles:

- **Glifo a glifo** (`drawGlyph`, `text.zig:1046-1054`): em < 3 px, modo de relleno, sin patrón.
- **Cadena entera** (`showTiny`/`tinyText`, `text.zig:900-992`): em < 0,5 px y el avance total
  de la cadena ≤ 1 px en el dispositivo; se suma la tinta de todos los glifos y se pone en su
  centroide común. Solo para fuentes horizontales no Type 3, `Tr 0`, sin patrón. En fuentes
  simples usa la tabla `tiny` de 256 entradas, sin tocar la caché de glifos.

Los *splats* pueden ir a una cola del `Renderer` (`queueSplat`) que se vuelca antes de cualquier
escritura que no pase por ella (`Ctx.flushSplats`, `interp.zig:4655`). `ppar.zig` reproduce
exactamente las mismas cuentas en paralelo para contenidos enormes (mapas, planos con millones de
textos diminutos), con resultado idéntico bit a bit al de la ejecución en serie
(`ppar.zig:1-18`, `ppar.zig:430-445`). El detalle de la cola y del reparto está en el
[capítulo 03](03-interprete.md).

### Fuentes Type 3

`drawType3` (`text.zig:1220-1237`):

1. Ignora códigos ≥ 256 y anidamientos de más de 4 niveles (`t3_depth`).
2. Busca el `CharProc` por nombre y obtiene su contenido descomprimido (`r.getContent`).
3. Filtra los colores si el glifo empieza por `d1` (véase abajo); el resultado se guarda por
   código en `t3_cache`.
4. Crea un `Ctx` hijo con matriz `FontMatrix × Trm`, recursos `/Resources` de la fuente o, si no
   tiene, los del contenido que la usa, y una copia del estado gráfico (`childState`): el glifo
   hereda el color de relleno, `ca`, el recorte, etc.
5. Lo ejecuta con `runCached` (tokenizado en caché a partir de la segunda vez, clave: puntero
   del contenido, `interp.zig:4136-4146`).

Los operadores `d0` y `d1` no hacen nada en el intérprete (`interp.zig:4892`): ni la caja de
`d1` se usa para recortar ni el `wx` sustituye a `/Widths`.

**Colores tras `d1`** (commit ca440a0; `type3Content`/`dropColors`, `text.zig:1169-1208`):
según ISO 32000 9.6.5, un glifo `d1` es solo una forma que toma el color del texto, y sus
operadores de color no cuentan. `dropColors` recorre el contenido con el analizador léxico y,
solo si antes de `d1` no hay más que `q`, borra los operadores `g G rg RG k K cs CS sc SC scn SCN`
con sus operandos; al llegar a `BI` (imagen en línea, datos binarios) deja el resto tal cual. Un
glifo `d0` (con color propio) no se toca. La prueba de `text.zig:1210-1218` documenta el
comportamiento.

En `show`, los Type 3 vacían antes la cola de *splats* y no pasan por la ruta de texto
diminuto. `Tr 3` y `Tr 7` no los dibujan; los modos 1, 2, 4-6 ejecutan el contenido igual que el
0 (el contenido decide si rellena o traza).

### Operadores de texto en el intérprete

| Operador | Dónde | Notas |
|---|---|---|
| `BT` / `ET` | `interp.zig:4823-4824` | `BT` reinicia `Tm`/`Tlm`; `ET` aplica el recorte de texto |
| `Tc Tw Tz TL Ts Tr` | `interp.zig:4825-4830` | `Tz` se guarda dividido por 100 (`gs.th`) |
| `Tf` | `interp.zig:4831-4855` | Caché del último nombre de fuente por diccionario de recursos (`tf_name`, `tf_res`, `tf_font`) |
| `Td TD Tm T*` | `interp.zig:4856-4866` | |
| `Tj ' "` | `interp.zig:4867-4885` | Sin fuente (`gs.font == null`) no se dibuja ni se avanza (`interp.zig:8396`) |
| `TJ` | `interp.zig:4886-4891`, `tjItem` `4619` | |
| `d0 d1` | `interp.zig:4892` | Sin efecto (véase Type 3) |

Camino rápido (`textFast`, `interp.zig:4569-4616`): cuando `Tj`/`TJ` llevan su único operando
literal en el flujo, la cadena se decodifica en un búfer de pila de 1024 bytes y el arreglo de
`TJ` (hasta 32 elementos, solo cadenas y números) se recorre sin construir objetos; si no encaja,
se usa el camino general.

Las fuentes también influyen en la caché de grupos de formularios: un formulario que usa texto
sin fijar su propia fuente hereda la del llamante, y desde el commit b233f66 se guarda un dibujo
por cada estado heredado (véase el capítulo 03).

## Decisiones de diseño y tradeoffs

### 1. Contornos sin *hinting*, rasterizados con antialiasing

**Qué se hizo.** Ningún lector aplica pistas: TrueType salta las instrucciones
(`ttf.zig:247-248`), CFF solo cuenta *stems* para avanzar la máscara (`cff.zig:890-900`), Type 1
ignora `hstem`/`vstem`/`dotsection` (`type1.zig:777-778`). El contorno exacto se rellena con el
rasterizador general.

**Alternativas.** Un intérprete de bytecode TrueType (como FreeType), *autohinting* a la manera
de FreeType *light*, o al menos alineación vertical a la rejilla (*grid fitting* de alturas).

**Por qué.** El intérprete TrueType es una máquina virtual grande y llena de casos raros; con la
política de cero dependencias habría que escribirlo entero. Sin *hinting*, la geometría es
independiente de la resolución: un mismo contorno cacheado vale para cualquier tamaño y matriz
(rotaciones, sesgos, `Tz`), la posición de cada glifo es subpíxel y el resultado coincide entre
plataformas. También encaja con un visor que hace zoom continuo.

**Qué cuesta.** El texto pequeño a resoluciones de pantalla (8-12 px de em) sale más borroso y
con trazos de grosor desigual que en un visor con *hinting*; las astas verticales pueden caer
entre dos píxeles. Los *splats* para tamaños por debajo de 3 px compensan el coste, no la
nitidez.

### 2. Caché de contornos por GID, no de mapas de bits

**Qué se hizo.** `Font.glyphs` guarda el `Path` en espacio de glifo y su tinta/centroide;
cada aparición se transforma, se aplana y se rasteriza de nuevo.

**Alternativas.** Caché de mapas de bits por (glifo, tamaño, fracción subpíxel, matriz), como
FreeType + cachés de visores.

**Por qué.** Con matrices arbitrarias, colores y modos de mezcla, recorte y patrones, la caché de
mapas de bits necesita muchas claves y aun así no sirve para texto girado o escalado de forma no
uniforme. La de contornos es pequeña, siempre acierta tras la primera vez y no tiene problemas de
invalidación. El rasterizador del capítulo 04 ya es rápido para trazados pequeños.

**Qué cuesta.** Páginas con decenas de miles de glifos legibles pagan aplanado + rasterizado por
glifo (medible con `ZPDF_PROF`, categoría «texto»). La memoria de la caché crece con los glifos
distintos usados y no se recorta hasta cerrar el documento.

### 3. Fuentes por documento, cacheadas por número de objeto

**Qué se hizo.** `Renderer.fonts` vive lo que el `Renderer` (el documento abierto en la API en C
y en el visor) y guarda también los fallos. Las fuentes en diccionario directo (sin referencia)
no se pueden indexar: se cargan cada vez que `Tf` falla en la caché de nombre y se acumulan en
`fonts_direct` hasta el final (`interp.zig:3504-3506`).

**Alternativas.** Caché por página (memoria acotada), o una caché LRU con límite.

**Por qué.** Las fuentes se repiten en casi todas las páginas; cargarlas y resolver sus 256
códigos o su CMap una vez por documento ahorra mucho al pasar páginas en el visor.

**Qué cuesta.** La memoria (programas descomprimidos en la arena, hasta 64 MiB por fuente;
contornos) solo baja al cerrar el documento. Un documento con fuentes en diccionarios directos
dentro de muchos recursos distintos vuelve a cargarlas.

### 4. Sustitución por fuentes del sistema, sin `fontconfig` ni fuentes empaquetadas

**Qué se hizo.** Una tabla fija de nombres de fichero y directorios por sistema operativo
(`text.zig:717-847`), con equivalentes métricos libres (Liberation) en Linux y, desde el commit
8ebde12, la fuente que pide la PDF si el sistema la tiene (Times/Helvetica/Courier de macOS,
Arial Narrow, familias comunes).

**Alternativas.** (a) Empaquetar en el binario las 14 fuentes estándar (p. ej. las URW
Base 35, con licencia AGPL/GPL compatible) y sus métricas AFM; (b) usar `fontconfig`/DirectWrite/
CoreText; (c) recorrer todo el árbol de fuentes del sistema leyendo los nombres internos.

**Por qué.** Cero dependencias y binario pequeño; búsqueda trivial y determinista; las fuentes
métricamente compatibles (Arial ≈ Helvetica, Times New Roman ≈ Times, Courier New ≈ Courier,
Liberation ≈ todas ellas) conservan el ajuste de línea y la justificación de la PDF.

**Qué cuesta.**
- En un sistema sin esas fuentes (contenedores Linux mínimos) el texto no incrustado **no se
  ve** y, sin `/Widths`, ni siquiera avanza.
- La apariencia depende de la máquina: la misma PDF se ve con Helvetica en macOS y con Arial o
  Liberation en Windows/Linux. Las pruebas de imagen que dependan de texto no incrustado no son
  reproducibles entre sistemas.
- Rutas no estándar (`~/.fonts`, `/usr/local/share/fonts`, otras distribuciones) no se buscan.
- La clasificación por `/Flags` y subcadenas del nombre es heurística: una sans-serif con el bit
  *Serif* mal puesto saldrá con Times.
- Los ficheros proyectados en memoria no se liberan nunca (caché global de 64 entradas; con la
  tabla actual caben todas las combinaciones posibles).

### 5. Estrechar la sustituta a los anchos de la PDF, sin ensanchar

**Qué se hizo.** Si el ancho de la PDF es menor que el 99 % del avance de la sustituta, el
glifo se comprime en horizontal (`narrowed`, `text.zig:265-270`).

**Alternativas.** No tocar el glifo (letras montadas cuando la original era estrecha, típico de
Arial Narrow o de condensadas sustituidas por Arial), escalar también cuando la sustituta es más
estrecha (huecos rellenados), o elegir otra sustituta por ancho medio.

**Por qué.** El solapamiento es mucho más dañino para la lectura que un hueco; el factor se
codifica en el GID y reutiliza la caché sin estructuras nuevas.

**Qué cuesta.** Letras deformadas (más estrechas que su diseño) cuando la sustituta no se parece
a la original; los 16 bits altos del GID quedan reservados en fuentes sustituidas (solo admiten
GID ≤ 0xFFFF, que es el máximo de TrueType).

### 6. Dibujos propios para ZapfDingbats

**Qué se hizo.** Unos 160 dibujos geométricos escritos a mano en un mini-lenguaje
(`dingbats.zig`), usados cuando el sistema no tiene `ZapfDingbats.ttf`.

**Alternativas.** Incrustar una fuente de dingbats libre; sustituir por Wingdings/Segoe Symbol;
no dibujar.

**Por qué.** ZapfDingbats es muy común en formularios (casillas ✓, ✗, ●) y casi nunca está
incrustada; los sistemas Windows y Linux no la traen. Dibujos propios evitan problemas de
licencia y de tamaño del binario, y basta con que sean reconocibles.

**Qué cuesta.** La forma no es la de la fuente original (son aproximaciones), y mantener el
mini-lenguaje es código propio sin más usuarios. En macOS se prefiere la del sistema para que
el resultado sea fiel.

### 7. Tolerancia antes que rechazo

**Qué se hizo.** Todo lector devuelve «lo que se haya podido dibujar»: lecturas fuera de rango
valen 0, las pilas se truncan, hay presupuestos de operaciones, de profundidad y de piezas, y
cualquier error de carga de un programa se traga para caer en la sustitución.

**Alternativas.** Validar estrictamente y rechazar la fuente ante la primera inconsistencia (y
sustituirla siempre).

**Por qué.** Las fuentes reales están llenas de defectos (loca desordenada, anchura repetida
delante de cada moveto, CFF en `FontFile2`, cabeceras rotas) que los visores de referencia
toleran; rechazar daría peor resultado que dibujar lo legible. Los topes evitan cuelgues y
explosiones de memoria con ficheros malintencionados.

**Qué cuesta.** Un glifo dañado puede salir incompleto sin aviso: no hay mensajes en
`ZPDF_DEBUG` para fuentes. Los presupuestos son números fijos (2¹⁸ operaciones en CFF, 200 000 en
Type 1, 256 componentes y 65 536 puntos en TrueType) que una fuente legítima extrema podría
superar.

### 8. Resolución completa de fuentes simples al cargar

**Qué se hizo.** `loadSimple`/`mapByNames` calculan `code_gid[256]` y los anchos de los 256
códigos en la carga; `show` solo indexa una tabla.

**Alternativas.** Resolver bajo demanda por código.

**Por qué.** El bucle de dibujo y la tabla `tiny` (usada desde otros hilos) necesitan datos
inmutables y baratos de consultar.

**Qué cuesta.** Cargar una fuente simple ejecuta hasta 256 búsquedas de nombre (en TrueType,
`glyphByName` relee la tabla `post` en cada llamada; en CFF los nombres no estándar se buscan
linealmente) y, en Type 1, hasta 256 interpretaciones parciales de charstrings para los anchos.

### 9. CMaps mínimos: incrustados sí, predefinidos no

**Qué se hizo.** Analizador propio de `codespacerange`/`cidrange`/`cidchar`; los CMaps por
nombre se tratan como Identity de 2 bytes.

**Alternativas.** Empaquetar los CMaps de Adobe (varios MB) o generarlos de forma compacta.

**Por qué.** La gran mayoría de PDF modernas usan `Identity-H` con TrueType/CFF incrustada;
empaquetar los CMaps aumenta mucho el binario.

**Qué cuesta.** PDF CJK antiguas o generadas con fuentes no incrustadas y CMaps como
`90ms-RKSJ-H` o `UniGB-UCS2-H` se dibujan mal (y con códigos de longitud variable, se parten mal
las cadenas). La búsqueda en `cid_ranges` es lineal por código.

### 10. Type 3 sin caché de imagen y con colores filtrados por texto

**Qué se hizo.** Cada glifo Type 3 se ejecuta como un contenido completo; para `d1` se reescribe
el contenido quitando los operadores de color una vez por código.

**Alternativas.** Rasterizar cada glifo `d1` una vez como máscara por tamaño; implementar `d1`
con un indicador en el estado gráfico que haga ignorar los cambios de color.

**Por qué.** Ejecutar el contenido respeta cualquier cosa que haya dentro (imágenes, patrones,
transparencia, recorte) sin casos especiales; el filtrado léxico es local a `text.zig` y no toca
el intérprete.

**Qué cuesta.** Documentos con muchas letras Type 3 (fuentes de mapa de bits de TeX, algunas
facturas) pagan un intérprete completo por glifo. El filtrado solo se aplica si antes de `d1`
no hay más que `q`, y deja de filtrar tras una imagen en línea.

### 11. Tinta exacta para texto diminuto

**Qué se hizo.** Por debajo de 3 px de em, cada glifo es un *splat* bilineal de su área exacta;
por debajo de 0,5 px y 1 px de avance, la cadena entera es un único *splat*.

**Alternativas.** Rasterizar igualmente (coste alto con millones de glifos en mapas y planos);
omitir el texto diminuto (cambia el tono medio de la página).

**Por qué.** El valor medio de gris de la zona se conserva (lo que el ojo percibe a ese tamaño),
el coste es constante por glifo y las cuentas son reproducibles en paralelo.

**Qué cuesta.** La forma desaparece: a 2-3 px de em un glifo rasterizado aún se intuye y aquí es
una mancha; los patrones como color de relleno y los modos distintos de relleno quedan fuera de
esta vía.

## Límites conocidos / robustez

### Funcionalidad no implementada o aproximada

- Sin *hinting* (decisión 1).
- CMaps predefinidos no Identity (decisión 9); `usecmap` y `notdefrange` ignorados en los
  incrustados.
- TrueType: argumentos de compuestos como índices de puntos (`ttf.zig:358`); solo los formatos
  de `cmap` 0, 4, 6 y 12 (no el 2 de juegos CJK de varios bytes, ni el 13/14).
- Codificaciones: `MacExpertEncoding` ≈ `StandardEncoding`; sin tablas de las codificaciones
  propias de Symbol/ZapfDingbats (se usa la del programa o la del sistema).
- Sin métricas AFM de las 14 estándar (los anchos vienen de la sustituta).
- Type 3: `FontMatrix` solo con su elemento `a` para los anchos; `d0`/`d1` sin efecto en el
  intérprete; no aportan al recorte de texto.
- Compuestas sustituidas: solo `/ToUnicode` de un carácter por código; sin `/ToUnicode`, solo la
  heurística de orden Mac en CIDFontType2 Identity.
- `/MM` del diccionario de una `MMType1` no se lee: solo el `/WeightVector` del programa.
- Un `FontFile2` sin `glyf` ni `CFF ` no se sustituye (texto invisible).

### Robustez frente a fuentes dañadas o malintencionadas

| Área | Protección | Referencia |
|---|---|---|
| Diccionario PDF | `/FirstChar` y `/Differences` con aritmética saturada; códigos fuera de 0-255 ignorados | `text.zig:121`, `158-162` (commit 7cd9e57) |
| `/W` | CID acotados a 0-65 536 y presupuesto total de 2²² entradas | `text.zig:365-385` |
| CMap incrustado | Números con `cidArg` (acotados a `u32`), longitudes de código ≤ 4; flujo ≤ 16 MiB | `text.zig:457`, `486`, `vmetrics.zig:53-55` |
| Flujos | `FontFile*` ≤ 64 MiB, `CIDToGIDMap` ≤ 1 MiB | `text.zig:183`, `389` |
| Matrices | `drawGlyph`/`clipGlyph` descartan determinantes nulos o no finitos | `text.zig:1019`, `1044-1045` |
| Type 3 | Anidamiento ≤ 4 | `text.zig:1221` |
| TrueType | `unitsPerEm` 0 → rechazo; `loca` incoherente; coordenadas que se salen de 16 bits → glifo abandonado; aritmética de `cmap` con desbordamiento envolvente; compuestos con profundidad 8, 256 piezas y 65 536 puntos | `ttf.zig:59`, `81`, `201-221`, `286`, `302`, `148-153`, `226-236` (commit 14114d3) |
| CFF | Lecturas acotadas; pila 96; profundidad 10; 2¹⁸ operadores por glifo; índices de subrutina fuera de rango ignorados; división por cero = 0; `roll` acotado; matrices validadas | `cff.zig:14-19`, `855-864`, `1060-1064`, `1117-1128`, `217-222` |
| Type 1 | Pila 48, pila PostScript 32, profundidad 16, 200 000 operaciones, 65 536 `Subrs`, `lenIV` acotado, 100 000 tokens en `/Encoding`, `.notdef` garantizado | `type1.zig:13-18`, `224`, `396`, `108-121` |

El commit 14114d3 merece una nota: «sumas fuera de rango» se refiere a que en Zig un
desbordamiento de entero en modo seguro es un *panic*. Varios `rd16` se sumaban en `u16` y una
fuente dañada podía hacer caer el proceso; se ensancharon a `usize` y las sumas del `cmap` pasaron
a envolventes (`+%`). El presupuesto de componentes bajó de 4096 a 256 y se añadió el tope de
puntos, porque un compuesto que se incluye a sí mismo muchas veces crecía exponencialmente aun con
la profundidad limitada.

Las pruebas unitarias cubren estos casos: `ttf.zig:533` (loca que retrocede, sin entrada final,
compuesto recursivo, cabecera sin unidades), `cff.zig:1814` (anchura repetida delante de cada
moveto), `cff.zig:1829` y `1872` (datos corruptos, subrutinas recursivas), `type1.zig:1166`
(datos corruptos), `dingbats.zig:462` (todos los dibujos dentro de su caja).

## Rendimiento

- **Cachés**:
  - fuentes por número de objeto en el `Renderer` (`interp.zig:3496`) y último nombre de `Tf` por
    diccionario de recursos (`interp.zig:4833-4853`);
  - contornos y tinta por GID en cada `Font` (`text.zig:604`);
  - tabla `tiny` de 256 entradas por fuente simple (`text.zig:937-951`);
  - contenido filtrado de cada glifo Type 3 (`t3_cache`) y tokenizado (`runCached`);
  - fuentes del sistema, globales y compartidas entre documentos (`text.zig:712-715`);
  - avances de CFF calculados una vez, con atómicos (`cff.zig:546-557`).
- **Camino rápido de `Tj`/`TJ`** sin construir objetos (`interp.zig:4569`).
- **Texto diminuto**: un *splat* por glifo o por cadena en lugar de rasterizar; en contenidos
  enormes, reparto entre hilos con `ppar.zig` (desactivable con `ZPDF_NOPPAR`).
- **Costes conocidos**: rasterizado por cada aparición de glifo (decisión 2); Type 3 interpretado
  por glifo; búsqueda lineal en `cid_ranges` y `code_ranges` por código; carga de fuentes simples
  con hasta 256 búsquedas por nombre; `measure` aproxima cada curva con 12 segmentos una vez por
  glifo.
- **Perfiles**: con `ZPDF_PROF`, `text.show` suma su tiempo a la categoría 3, «texto»
  (`text.zig:852-856`, `interp.zig:855`), que `zpdf-arena` muestra.

## Opciones y variables de entorno

No hay opciones específicas de fuentes. Las que influyen:

| Variable | Efecto en este subsistema |
|---|---|
| `ZPDF_PROF` | Mide el tiempo de `text.show` (categoría «texto») |
| `ZPDF_NOPPAR` | Desactiva el reparto en hilos de contenidos enormes, incluida la tinta de texto diminuto (`interp.zig:826-837`) |
| `ZPDF_THREADS` | Número de hilos del pool (afecta a `ppar`) |
| `ZPDF_DEBUG` | Activa los mensajes de `interp.dbg`, pero el código de fuentes no emite ninguno |
| `ZPDF_NOCACHE` | Desactiva la caché de grupos (relevante para formularios que heredan la fuente) |

El resultado del texto no incrustado depende de las fuentes instaladas (véase la decisión 4). En
Linux conviene instalar `ttf-mscorefonts-installer` (`msttcorefonts`) o `fonts-liberation`/
`fonts-liberation2`.

## Cómo depurar / puntos de extensión

### Herramientas

`src/dbg_cff.zig` y `src/dbg_type1.zig` **no están en `build.zig`** (a diferencia de `dbg-psc`,
`dbg-inflate` y `dbg-jpeg`); hay que compilarlas a mano desde `src/`, por ejemplo
`zig build-exe -O ReleaseSafe src/dbg_cff.zig` (no comprobado en este capítulo).

- `dbg-cff info fuente.cff|.otf`: número de glifos, si es CID, matriz, y por glifo nombre y
  avance.
- `dbg-cff render fuente tam dir nombre…`: un PGM de 2·tam × 2·tam por glifo (nombre o `#gid`),
  con el origen en (0,5·tam, 1,4·tam), igual que el guion de comparación con FreeType (*anchor*
  `ls` de PIL) (`dbg_cff.zig:1-9`).
- `dbg-cff stress` (todos los contornos, con tiempo) y `dbg-cff fuzz` (mutaciones aleatorias:
  no debe reventar).
- `dbg-t1 <fuente> <px_por_em> <salida.bin>`: carga un PFA/PFB o el `/FontFile` de una PDF,
  dibuja los glifos de su codificación con un rasterizador sencillo y vuelca cobertura y avances
  en un formato binario propio (`T1DB…`) para compararlos con FreeType; `dbg-t1 <fuente> fuzz`.

Para TrueType no hay herramienta dedicada; las pruebas de `ttf.zig` construyen glifos a mano.

### Diagnóstico de un texto que no se ve o se ve mal

1. ¿La fuente carga? `Renderer.getFont` devuelve `null` si el objeto no es un diccionario.
   Sin fuente, `Tj` no hace nada.
2. ¿Hay programa incrustado y se lee? Extraer el `FontFile*` y pasarlo por `dbg-cff`/`dbg-t1`.
3. ¿Se sustituye? Comprobar `BaseFont`, `/Flags` y qué ficheros existen en los directorios de
   `loadSys`. Sin fuente del sistema, nada se dibuja.
4. ¿Glifos equivocados? Revisar `/Encoding`, `/Differences`, el `cmap` de la TrueType (subtablas
   presentes) o, en Type0, el CMap (¿predefinido no Identity?) y `CIDToGIDMap`.
5. ¿Texto desplazado o montado? Anchos: `/Widths` vs avances del programa; en sustitutas, el
   estrechamiento.

### Puntos de extensión

- **Nuevo formato de programa**: añadir un campo opcional a `Font`, cargarlo en
  `loadSimple`/`loadType0`, resolver los códigos (por nombres → `mapByNames` acepta cualquier tipo
  con `glyphByName`, `encodingGid` y `advance`) y añadir la rama en `Font.glyph`. El contrato de
  salida de todos los lectores es el mismo: contorno en milésimas de em transformado por una matriz
  `[6]f64` (`ttf.zig:223-225`, `cff.zig:559-562`, `type1.zig:184-185`).
- **Más fuentes del sistema**: ampliar `familyFile`, `sysAltNames` y la lista de directorios de
  `loadSys`. Vigilar el límite de 64 entradas de la caché.
- **CMaps predefinidos**: rellenar `code_ranges`/`cid_ranges` desde datos empaquetados en
  `loadType0` cuando `/Encoding` es un nombre.
- **Hinting**: el lugar natural es entre la generación del contorno y `flattenPath`; requeriría una
  caché dependiente del tamaño.
- **Type 3 con `d1`**: si se quisiera usar la caja de `d1`, el sitio es `drawType3` (y quitar la
  ignorancia de `d0`/`d1` en `interp.zig:4892`).

## Glosario breve

- **em**: unidad de diseño de la fuente; en espacio de glifo PDF, 1000 unidades.
- **GID**: índice de un glifo dentro del programa de fuente.
- **CID**: identificador de carácter de una fuente compuesta; se convierte en GID con el charset
  (CFF) o con `CIDToGIDMap` (TrueType).
- **CMap**: correspondencia de códigos de la cadena a CID (y espacio de códigos, 1-4 bytes).
- **charset / Encoding (CFF)**: GID → nombre (o CID), y código → GID, propios del programa.
- **FD / FDArray / FDSelect**: diccionarios privados por grupos de glifos en una CFF CID.
- **seac**: glifo acentuado compuesto por una base y un acento de `StandardEncoding`.
- **flex**: par de curvas que se dibuja como recta a tamaños pequeños; aquí siempre como curvas.
- **eexec / lenIV**: cifrado de la parte privada de Type 1 y bytes aleatorios al principio de
  cada charstring.
- **hinting**: instrucciones para ajustar el contorno a la rejilla de píxeles; zpdf no las usa.
- **Trm**: matriz de render de texto, `[Tfs·Th 0 0 Tfs 0 Ts] × Tm × CTM`.
- **splat**: tinta de un glifo o cadena diminuta repartida en 4 píxeles con pesos bilineales.
- **sustituta**: fuente del sistema usada cuando la PDF no incrusta la suya.
