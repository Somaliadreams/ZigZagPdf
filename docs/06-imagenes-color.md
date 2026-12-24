# 06 · Imágenes y color

> Capítulo de referencia técnica de zpdf. Cubre el camino de una imagen desde el XObject (o la
> imagen en línea) hasta el lienzo, los cuatro decodificadores de imagen propios (JPEG, JPEG 2000,
> JBIG2 y CCITT) y la conversión de espacios de color a RGB. Todas las referencias `fichero:línea`
> remiten al estado del repositorio en el momento de escribir este capítulo.

## Propósito y alcance

zpdf no enlaza ninguna biblioteca externa: ni libjpeg, ni OpenJPEG, ni jbig2dec, ni libtiff,
ni LittleCMS. Todo lo que hace falta para pintar una imagen de un PDF está escrito en Zig dentro
de `src/render/`:

- **Carga y dibujo** (`image.zig`): lectura del diccionario de imagen, obtención de las filas de
  muestras (con Flate en streaming cuando se puede), conversión a RGBA8 premultiplicado,
  **reducción previa por cajas** al tamaño que ocupará en el dispositivo, máscaras (stencil,
  `/Mask`, `/SMask`, color key), muestreo con media exacta del área o bilineal, y composición
  mediante el rasterizador.
- **Decodificadores**: `jpeg.zig` (DCTDecode), `jpx.zig` + `jpx/*.zig` (JPXDecode),
  `jbig2.zig` (JBIG2Decode) y `ccitt.zig` (CCITTFaxDecode).
- **Color** (`color.zig`): todos los espacios de color de PDF reducidos a una conversión
  `toRGB` hacia sRGB, **sin gestión ICC real**.

Fuera de este capítulo (se enlazan donde toca):

| Tema | Capítulo |
|---|---|
| Arquitectura general, hilos (`parallel.zig`), memoria | [01-arquitectura.md](01-arquitectura.md) |
| Lectura del PDF, cadena de filtros genéricos, Flate/LZW/predictores, `pinflate` | [02-documento.md](02-documento.md) |
| Intérprete de contenido, estado gráfico, composición, grupos, knockout, máscaras suaves del estado gráfico | [03-interprete.md](03-interprete.md) |
| Rasterización de paths (el cuadrado unidad de cada imagen pasa por ahí) | [04-rasterizacion.md](04-rasterizacion.md) |
| Funciones (tint transforms de Separation/DeviceN), sombreados, patrones | [07-funciones-sombreados.md](07-funciones-sombreados.md) |
| CI y arena de pruebas | [09-pruebas-ci.md](09-pruebas-ci.md) |

## Mapa de ficheros

| Fichero | Líneas | Responsabilidad |
|---|---:|---|
| `src/render/image.zig` | 1461 | Entrada `draw`, `readInfo`, `RowSource` (Flate en streaming + predictores), despacho a decodificadores, `Converter` (muestras → RGBA8), reducción por cajas (secuencial, paralela en memoria y paralela sobre inflate desordenado), caché por página, `ImgShader` (muestreo), máscaras |
| `src/render/color.zig` | 446 | `CS` (unión de espacios), `load`, `toRGB`, `defaultDecode`, polinomio CMYK→RGB, CalRGB/CalGray/Lab con adaptación de Bradford |
| `src/render/jpeg.zig` | 694 | JPEG secuencial (base y extendido de 8 bits) y progresivo, Huffman, IDCT vectorial, submuestreo, YCbCr/YCCK |
| `src/render/jpx.zig` | 406 | Cajas JP2 (`colr`, `pclr`, `cmap`, `cdef`), composición final a 8 bits, paleta, sYCC, alfa; pruebas con vectores |
| `src/render/jpx/cs.zig` | 1317 | Flujo de código J2K: marcadores, teselas, resoluciones, bandas, precintos, bloques de código, nivel 2 (paquetes, 5 progresiones + POC, PPM/PPT), orquestación paralela, RCT/ICT |
| `src/render/jpx/t1.zig` | 580 | Nivel 1: decodificador aritmético MQ y las tres pasadas EBCOT con todos los estilos de bloque |
| `src/render/jpx/dwt.zig` | 298 | Ondícula inversa 5/3 (enteros) y 9/7 (flotante) por *lifting*, vectorizada en columnas |
| `src/render/jpx/testdata.zig` | 263 | Vectores de prueba embebidos (reversible, irreversible, con teselas) |
| `src/render/jbig2.zig` | 2159 | JBIG2 completo para PDF: segmentos, genérica, refinamiento, símbolos, texto, patrones, semitono, tablas Huffman, caché de `/JBIG2Globals` |
| `src/render/ccitt.zig` | 624 | Fax G3 1-D (MH), G3 2-D (MR), G4 (MMR); `G4` público para JBIG2 |
| `src/render/interp.zig` (parte) | — | `inlineImage` (BI/ID/EI) `:8410`, `doXObject` `:7223`, campo `img_cache` `:1425`, muestreadores de texturas (`sampleBilinear` `:8769`, `sampleCubic` `:8724`, `lumByte` `:8529`) |
| `src/dbg_jpeg.zig` | 21 | Herramienta `dbg-jpeg`: decodifica un .jpg a crudo |
| `src/dbg_jpx.zig` | 56 | Herramienta de JPEG 2000 a PGM/PPM/PAM con `--reduce` y `--bench` |
| `src/dbg_bilevel.zig` | 85 | Herramienta de CCITT y JBIG2 a PBM con medida de tiempo |

## Cómo funciona

### Visión general del recorrido de una imagen

```mermaid
flowchart TD
    A["Do /ImN (doXObject, interp.zig:7223)<br/>o BI … ID … EI (inlineImage, interp.zig:8410)"] --> B["image.draw (image.zig:111)"]
    B --> C{"CTM finita y caja de<br/>dispositivo ∩ clip_box ∩ lienzo no vacía"}
    C -- no --> Z[nada]
    C -- sí --> D["readInfo: Width/Height, BPC,<br/>ColorSpace, Decode, /Mask en array"]
    D --> E["factors: cajas fx×fy<br/>(≥ 4 cajas por píxel de dispositivo y eje)"]
    E --> F["cachedReduced (caché por página)"]
    F --> G{"¿Flate único ≥ 16 MiB,<br/>sin predictor ni cifrado?"}
    G -- sí --> H["decodeReducedParallel:<br/>inflate paralelo desordenado + sumas por hilo"]
    G -- no --> I["openSource: RowSource<br/>(Flate en streaming, o decodeStream +<br/>DCT / JPX / JBIG2 / CCITT)"]
    I --> J["Converter: filas → RGBA8 premultiplicado"]
    J --> K["Reducción por cajas enteras<br/>(paralela si está en memoria)"]
    H --> L["Reduced {w, h, fw, fh, px}"]
    K --> L
    L --> M["/SMask o /Mask: mismo proceso (kind alpha/stencil)"]
    M --> N["ImgShader: CTM inversa por píxel;<br/>boxColor (media exacta del área) o<br/>sampleImg (vecino / bilineal); × alfa"]
    N --> O["Cuadrado unidad × CTM → raster.flattenPath<br/>→ Ctx.fillWith (recorte, ca, modo de fusión)"]
```

Las tres ideas que vertebran el diseño:

1. **Nunca se guarda la imagen entera a resolución completa si no hace falta.** Se decodifica fila a
   fila (o se toma el búfer que devuelve el códec) y se reduce enseguida por cajas enteras a un
   tamaño de trabajo de unas 4 muestras por píxel de dispositivo y eje.
2. **El muestreo final hace la media exacta del área** que cubre cada píxel de dispositivo, con
   las fracciones de los bordes, en lugar de tomar una muestra o promediar cuatro.
3. **Todo se convierte a RGBA8 premultiplicado lo antes posible**; promediar en premultiplicado
   evita halos oscuros en los bordes transparentes.

### Puntos de entrada

**XObject de imagen.** `doXObject` (`src/render/interp.zig:7223`) respeta el contenido opcional
(`ocHidden`, `/OC`) y, si `/Subtype` es `/Image`, llama a `image.draw(c, dict, stream, null)`.

**Imagen en línea.** `Ctx.inlineImage` (`src/render/interp.zig:8410`):

- Lee pares clave/valor hasta `ID`, expandiendo las abreviaturas con `expandKey`
  (`:8489`: `BPC`, `CS`, `D`, `DP`, `F`, `H`, `IM`, `I`, `W`, `L`) y los nombres abreviados de
  espacio con `expandVal` (`:8502`: `G`, `RGB`, `CMYK`). `/I` como familia Indexed lo resuelve
  `color.load` (`src/render/color.zig:393`); los filtros abreviados (`Fl`, `DCT`, `CCF`, `AHx`,
  `A85`, `RL`, `LZW`) los entienden `doc.decodeStream` y `openSource`.
- Tras `ID` se salta **un** blanco; si hay `CR LF` y la imagen tiene filtro se saltan los dos
  (ningún dato filtrado empieza así; sin filtro el `CR` podría ser la primera muestra). Esto
  llegó en el commit `3338ac4` ("CR LF tras ID").
- **Longitud de los datos**: sin filtro se calcula (`(w·nc·bpc+7)/8·h`); con filtro, o si el
  cálculo no cabe, se busca un `EI` precedido de blanco y seguido de blanco, delimitador o fin.
- Construye un `Stream` sin referencia (`ref.num == 0`) y llama a `image.draw`. Que no tenga
  número de objeto implica que **las imágenes en línea nunca entran en la caché por página**
  (`src/render/image.zig:78`).
- Dentro de un grupo de knockout la entrada es `knockout.inlineImage`
  (`src/render/knockout.zig:190`), que acaba en la misma función (ver [03-interprete.md](03-interprete.md)).

### `readInfo`: validación del diccionario

`readInfo` (`src/render/image.zig:263`) construye un `Info` (`:99`):

- `Width` y `Height` deben estar en `1..2^24` (`:268`); si no, `error.Bad` y la imagen no se pinta.
- Tres tipos (`Kind`, `:97`): `.color` (imagen normal), `.stencil` (máscara de 1 bit, o `/Mask` de
  más bits sin espacio de color) y `.alpha` (una `/SMask` o una `/Mask` de grises usadas como
  opacidad; siempre con `gray_cs`).
- `BitsPerComponent` se recorta a `1..16`. El espacio de color se carga con `color.load`; si falla,
  `DeviceGray`. Un espacio sin componentes (p. ej. `/Pattern` sin espacio subyacente) es error.
- `/Decode`: se parte de `defaultDecode` del espacio (`src/render/color.zig:105`; Indexed usa
  `[0 2^bpc−1]`, Lab `[0 100 amin amax bmin bmax]`) y se sobrescribe si el array trae al menos
  `2·nc` números.
- `/Mask` como **array** (color key) se guarda en `info.key` como enteros de muestra
  (`:302-309`).

### Fuentes de filas (`RowSource` y `openSource`)

`openSource` (`src/render/image.zig:436`) decide de dónde salen las filas:

1. **Flate en streaming** (`:459-480`). Si el único filtro es `FlateDecode` y el documento no está
   cifrado, no se descomprime todo: `RowSource` mantiene un búfer de `WIN + CHUNK` = 32 KiB de
   ventana + 4 MiB (`:338-339`) e infla bajo demanda (`readBytes`, `:350`). Los predictores PNG
   (`/Predictor ≥ 10`) se deshacen fila a fila (`next`, `:388`; Paeth en `:426`), y el TIFF 2 en
   8 bits también (`:415-421`; desde `3172faf`, `/Colors` mayor que la fila ya no se sale).
   La memoria usada no depende del tamaño de la imagen.
2. **Descompresión completa** (`:482-483`) en el resto de casos, con un tope de salida
   `min(max(2·row_bytes·h, 64 MiB), 8 GiB)`: la cadena de filtros genéricos de `doc.decodeStream`
   (ver [02-documento.md](02-documento.md)) se aplica hasta el primer **filtro de imagen**, que queda pendiente
   en `dec.image_filter` (`src/doc.zig:889-894`). Así `[/ASCII85Decode /DCTDecode]` funciona sin
   casos especiales.
3. **Despacho al códec** según `image_filter`:
   - `DCTDecode` → `jpeg.decode` (`:486`). **La imagen JPEG manda** en tamaño y número de
     componentes: si no cuadran con el diccionario, el espacio se sustituye por Gray/RGB/CMYK
     según `nc` (`:492-500`). El CMYK con marcador Adobe **no se invierte** (`:501-502`): se
     sigue a PDFium y pdf.js; quien escribe CMYK invertido debe decirlo con
     `/Decode [1 0 1 0 1 0 1 0]`.
   - `JPXDecode` → `jpx.decode` con `reduce` (descartar niveles de resolución) salvo que el espacio
     sea Indexed (`:511-555`, ver más abajo). El alfa propio del JPX se descarta (`:520-521`).
   - `JBIG2Decode` (`:560-570`), con `/JBIG2Globals` decodificado aparte (`decodeStreamRaw`,
     tope 64 MiB).
   - `CCITTFaxDecode` (`:571-586`), con todos los parámetros de `/DecodeParms` recortados a
     rangos razonables; `Rows` por defecto = `Height`.
   - Los bitonales devuelven filas de 1 bit con **0 = negro** (la convención del filtro PDF) y,
     si la imagen es `.color`, se fuerza `DeviceGray` de 1 bit.
   - Cualquier otro filtro de imagen desconocido → la imagen no se pinta (`:587`).

### Conversión a RGBA8 (`Converter`)

`Converter` (`src/render/image.zig:1086`) convierte una fila (o un tramo de columnas,
`convertRange`, `:1156`) a RGBA8 premultiplicado. Elige una ruta al crearse (`init`, `:1093`):

| Ruta | Condición | Coste por píxel |
|---|---|---|
| `rgb8`, `gray8` | 8 bits, `/Decode` por defecto, sin color key | copia |
| `cmyk8` | ídem, DeviceCMYK | polinomio de `color.cmykPoly`, **reutilizado mientras el píxel se repite** (zonas lisas, `:1169-1186`) |
| `cal8` | ídem, CalRGB | tres consultas a tabla + suma vectorial + tabla de codificación sRGB de 4096 entradas (`CalTab`, `:1062`) |
| LUT | 1 componente de ≤ 8 bits (Gray con Decode, Indexed, Separation, CalGray…) | una consulta; la tabla `2^bpc × 3` se precalcula con `toRGB` (`:1113-1122`) |
| general | el resto (Lab, DeviceN, 16 bits, RGB con Decode…) | `toRGB` en `f64` por píxel (`:1216-1239`) |

Detalles:

- `sample` (`:1131`) lee muestras de 1, 2, 4, 8 y 16 bits con atajos y cualquier otra anchura bit
  a bit.
- **Color key**: se compara cada componente **antes** de aplicar `/Decode` (como dice la norma) y
  el píxel enmascarado sale `{0,0,0,0}` (`:1224-1237`).
- **Stencil**: con 1 bit, pinta la muestra que coincide con `paint_on` (0 si `/Decode [0 1]`,
  1 si `[1 0]`); con más bits (una `/Mask` sin `/ImageMask`), pinta las muestras 0 (`:1195-1201`).
- **Alpha**: la muestra (con su `/Decode`) es la opacidad, replicada en los cuatro canales.
- Los resultados son premultiplicados por construcción: el alfa es 255 salvo en el color key
  (todo a 0), y en las máscaras los cuatro canales valen lo mismo.

### Reducción previa por cajas

`draw` mide cuántos píxeles de dispositivo ocupa la imagen en cada eje: `lx = |CTM·(1,0)|`,
`ly = |CTM·(0,1)|` (`src/render/image.zig:122-123`). `factors` (`:248`) elige factores enteros
`fx`, `fy` tales que queden **al menos 4 cajas por píxel de dispositivo** en cada eje (`k = 4`);
si así la imagen reducida superase `MAX_REDUCED = 2^25` píxeles (`:244`), baja `k` hasta 1.
`factor` (`:256`) devuelve `floor(n / (dev_len·k))`, como poco 1; si la imagen ocupa menos de un
píxel de dispositivo, la reduce a una sola caja.

`decodeReduced` (`:622`) suma bloques de `fx × fy` muestras ya convertidas a RGBA y divide con
redondeo (`flushRow`, `:1051`). Hay tres implementaciones del mismo cálculo:

1. **`decodeReducedParallel`** (`:748`): Flate único de más de 16 MiB comprimidos, sin predictor,
   sin cifrado, no stencil, ≤ 8 bits y más de un hilo. Usa `pinflate.runUnorderedHint`, que entrega
   trozos **desordenados desde varios hilos** (ver [02-documento.md](02-documento.md)). Cada hilo acumula en su
   propio `Worker` y vuelca con un cerrojo al cambiar de fila reducida. En RGB8 suma byte a byte en
   columnas `u16` (`addRow` vectorizado a 32 bytes, `:1000`; caben 257 tramos antes de volcar) y
   así le sirven trozos que parten una fila; en el resto, las filas partidas se recomponen en
   `partials` antes de convertirlas. Como las sumas son enteras, **el orden de llegada no cambia
   el resultado** (comentario en `:778-783`).
2. **Paralela en memoria** (`:645-696`): cuando el códec ya dejó la imagen entera en memoria
   (JPEG, JPX, bitonales o Flate cifrado), es grande (≥ 2^18 píxeles) y `fx ≤ SPAN = 4096`, se
   reparte por filas de salida con `parallel.forEach`; cada tarea convierte por tramos de columnas
   que caben en la pila.
3. **Secuencial en streaming** (`:697-744`): una fila de acumuladores `u32` de anchura `w2`; se
   convierte y suma fila a fila.

`boxRows` (`:617`) limita `fy` para que la suma de una caja (`fx·fy·255`) quepa en 32 bits; esto,
y `SPAN`, vienen del commit de robustez `7cd9e57` ("cajas de reducción de más de 4096 columnas o de
más de 2^24 muestras").

**"No se estiran al redondear"** (commit `39c5f66`). Con `w` no múltiplo de `fx`, la última columna
reducida es una caja a medias. Antes se trataba como entera y la imagen se estiraba un poco hacia
la derecha y abajo. Ahora `Reduced` guarda además el tamaño real en cajas, `fw = w/fx` y
`fh = h/fy` (`:29-41`), y `size()` lo devuelve. Todos los muestreadores (`boxColor`, `sampleImg`)
trabajan en ese espacio fraccional, de modo que la última caja ocupa solo su fracción.

**Reducción del propio códec (JPEG 2000).** En `decodeReduced` (`:626-627`) se calcula
`reduce = floor(log2(min(fx, fy)))` (máx. 8) y se pasa a `openSource`; si el códec devuelve otra
resolución, `fx`/`fy` se reescalan en proporción (`:635-636`). Para JPX esto ahorra la mayor parte
del trabajo (ver más abajo). JPEG no tiene un mecanismo equivalente: se decodifica entero.

### Caché de imágenes reducidas por página

Commit `f12b135`: *"las imágenes grandes repetidas se reducen una sola vez por página"*. El
comentario de `Cache` (`src/render/image.zig:48-49`) da el motivo: *descomprimir y reducir cada vez
una de 150 megapíxeles son segundos*.

- Clave: número de objeto, `kind`, **puntero** al espacio de color, `fx`, `fy` (`:51`).
- Solo imágenes de ≥ 2^20 píxeles (`MIN_PX`) con número de objeto; tope total de 256 MiB
  (`MAX_BYTES`). Si no cabe, se devuelve sin guardar.
- Las entradas se marcan `shared` para que `Reduced.deinit` no las libere (`:38`, `:43-45`).
- Se vacía al empezar cada página (`renderRect`, `src/render/interp.zig:3622`). No hay caché
  entre páginas.
- `cachedReduced` (`:75`) también se usa para `/SMask` y `/Mask`.

Ver en *Límites conocidos* la consecuencia de usar el puntero del espacio de color en la clave.

### Muestreo y dibujo (`ImgShader`)

Tras obtener la imagen (y la máscara) reducidas, `draw`:

1. Invierte la CTM (`:155`). Si no es invertible, no se pinta nada.
2. Decide `interpolate` (`:156`): `/Interpolate true` **o** la imagen se ha reducido. Si se
   amplía sin `/Interpolate`, se muestrea por vecino más próximo (píxeles nítidos).
3. Calcula `coverBox` (`:236`): el tamaño, en píxeles de la imagen reducida, de lo que cubre un
   píxel de dispositivo (`|inv·eje| · tamaño`). Si en algún eje pasa de 1,01, se activa la
   **media del área**.
4. Construye un `canvas.Shader` (`ImgShader`, `:1246`) y rellena el **cuadrado unidad
   transformado por la CTM** (`p.rect(0,0,1,1)` + `raster.flattenPath`) con
   `Ctx.fillWith(..., .nonzero, shader, gs.ca)` (`:171-189`). El borde de la imagen queda
   antialiasado por cobertura como cualquier path; el recorte, el alfa `ca`, el modo de fusión y
   la máscara suave del estado gráfico los aplica la composición (ver [03-interprete.md](03-interprete.md)).

Por cada píxel de dispositivo, `rowThunk` (`:1299`) toma el centro `(x+0,5, y+0,5)`, lo lleva al
espacio de la imagen con la inversa (`u`, `1−v`: el origen de la imagen está abajo y las filas se
guardan de arriba abajo) y:

- **`boxColor`** (`:1385`) si hay `area`: media premultiplicada de la caja de `area[0] × area[1]`
  píxeles centrada en `(u, v)`, ponderando cada píxel por la fracción que entra, también en los
  bordes, y contando solo la parte que cae dentro de la imagen (`boxSpan`, `:1375`). Las pruebas
  de `:1414` fijan los casos: caja a medias fuera, última caja fraccional (`fw = 3,5`) y caja
  totalmente fuera (toma el píxel del borde).
- **`areaRow`** (`:1261`): atajo para máscaras stencil sin `/SMask`, sin giro y con caja entre 1 y
  4 píxeles; las filas de imagen y sus pesos verticales se calculan una vez por fila de
  dispositivo. La prueba de `:1323` comprueba que da lo mismo que píxel a píxel (con `boxAlpha`,
  `:1341`).
- **`sampleImg`** (`:1437`) si no: vecino más próximo, o bilineal (4 texeles) con `smooth`.
  Las coordenadas se recortan a `[0, 1]`: fuera de la imagen se replica el borde (pero el
  cuadrado rasterizado ya limita el área pintada).
- Si hay máscara propia, su alfa (media de área con su propio `coverBox`, o bilineal) multiplica
  el color premultiplicado.
- Para stencil devuelve el color de relleno con el alfa muestreado; para imágenes de color,
  **despremultiplica** (`p/α`) porque el sombreador entrega color directo más alfa.

Esta media de área es la mitad del algoritmo de reducción: la reducción previa por cajas
enteras **se queda corta a propósito** (`factors` deja ≥ 4 cajas por píxel) y `boxColor` hace el
resto con fracciones exactas (comentario en `:158-160`). Antes de `39c5f66` la media del área solo
se usaba en máscaras algo mayores que su sitio y la reducción previa llegaba hasta ~1 caja por
píxel seguida de bilineal.

### Máscaras

| Mecanismo | Cómo se detecta | Tratamiento |
|---|---|---|
| **Máscara de imagen (stencil)** | `/ImageMask true` | `kind = .stencil`, 1 bit; el color es el de relleno actual (`gs.fill.cs.toRGB`, `:169`); `/Decode [1 0]` invierte |
| **Stencil pintado con patrón** | stencil y espacio de relleno `/Pattern` | `fillStencil` (`:194`): el alfa del sombreador, multiplicado por el recorte que ya hubiera, se convierte en un `canvas.Mask` de recorte y el cuadrado se rellena con el patrón como un path normal (commit `6925da2`) |
| **`/Mask` stream con `/ImageMask`** (o sin espacio de color) | `d.get("Mask")` es stream | `kind = .stencil` reducida por su cuenta; 1 = no pintar |
| **`/Mask` stream de grises** | sin `/ImageMask` y con `/ColorSpace` | `kind = .alpha`: se usa como opacidad, como una `/SMask` (`:143-146`, commit `6925da2`) |
| **Color key** | `/Mask` array | en `Converter`: píxel transparente si todas las muestras caen en sus rangos |
| **Máscara suave** | `/SMask` stream | `kind = .alpha`; su `/Decode` se respeta; resolución independiente de la imagen; si se dibuja solo la forma (`r.shape_only`) se ignora salvo con `gs.ais` (`:132-133`) |

Reglas de prioridad:

- `/SMask` tiene precedencia sobre `/Mask` (`:130-153`) y no se aplica a stencils.
- **La máscara propia sustituye a la máscara suave del estado gráfico** mientras se dibuja la imagen
  (ISO 32000-1, 11.6.4.3; `:178-188`). El color key, en cambio, no la sustituye, "como hacen los
  demás lectores".
- **`/Matte` no está implementado** (no aparece en el código). Una `/SMask` con `/Matte`
  supone que la imagen viene premultiplicada contra ese color; sin deshacerlo, los bordes
  semitransparentes pueden mostrar un halo del color mate. Tampoco se implementa
  `/SMaskInData` de JPX: el canal alfa propio del JPX se descarta (`:520`).

### Muestreadores de `interp.zig` (texturas, no imágenes)

`interp.zig` tiene sus propios muestreadores, que **no usa `image.zig`**: sirven para componer
texturas (grupos de transparencia rasterizados aparte, celdas de mosaico, el papel) con
`compositeTexture` (`src/render/interp.zig:7943`). Se documentan aquí porque el encargo los
incluye y porque conviene no confundirlos con el muestreo de imágenes:

- `sampleBilinear` (`:8769`), bilineal escalar con transparencia fuera del pixmap, y
  `sampleBilinearV` (`:8615`), la misma con los cuatro canales en un vector y sin comprobaciones
  dentro del pixmap (mismos pesos y mismo orden de suma: mismo resultado).
- `bilinRow8` (`:8537`): ocho muestras bilineales seguidas de una fila con pesos de 8 bits y
  aritmética entera (error menor que medio nivel); dos texeles por lectura de 8 bytes para no
  extraer bytes sueltos de vectores anchos, que en NEON va por registros generales.
- `sampleCubic` (`:8724`) y `cubicRow8` (`:8658`): Catmull-Rom (`crWeights`, `:8650`) con el
  resultado recortado a un premultiplicado válido (los lóbulos negativos pueden salirse).
  `compositeTexture` lo elige cuando la textura se compone casi a su escala
  (`sqrt|det| < 1,5`, `:8111`): con grupos anidados cada nivel remuestrea el anterior y el
  emborronado de la bilineal se acumula.
- `lumByte` (`:8529`): luminancia `0,3R + 0,59G + 0,11B` sobre valores sRGB codificados (no
  lineales); se usa para el valor de fuera (`/BC`) de una máscara suave de luminosidad
  (`:8164`). Ver [03-interprete.md](03-interprete.md).

### JPEG (`jpeg.zig`)

**Subconjunto cubierto** (`src/render/jpeg.zig:1-3`, `:541-543`):

- SOF0/SOF1 (secuencial Huffman, base y extendido) y SOF2 (progresivo Huffman), **solo 8 bits**
  (`:203`), 1, 3 o 4 componentes (`:208`), factores de muestreo 1..4.
- No soportados (`error.Unsupported`): 12 bits, sin pérdida (SOF3), jerárquicos (SOF5-7),
  codificación aritmética (SOF9-15) y altura definida por `DNL` (altura 0, `:207`).
- Marcadores: DHT, DQT (8 y 16 bits), DRI, APP14 "Adobe" (transformación de color), SOS. El resto
  se salta.

**Estructura:**

1. `decode` (`:514`) recorre marcadores. Si un segmento está cortado o un barrido falla **después
   de haber leído alguno**, se para y se usa lo que haya (`:534-537`, `:556-559`).
2. `Huff.build` (`:37`) crea la tabla canónica y una **tabla rápida de 9 bits** (`FAST`, `:26`)
   que resuelve casi todos los símbolos con una consulta; los códigos largos van por
   `maxcode`/`valptr`.
3. `Bits` (`:66`) es un acumulador de 64 bits que quita el relleno `FF 00`, se para dando ceros al
   llegar a un marcador, y `restart` (`:140`) resincroniza en los `RSTn`.
4. `scan` (`:277`) decodifica a **coeficientes** (`i16`, toda la imagen en memoria): secuencial con
   `blockSeq` (`:364`) y progresivo con DC primero/refinamiento, `acFirst` (`:388`, con EOBRUN) y
   `acRefine` (`:416`). Un error en un bloque termina el barrido (`break :outer`) conservando lo
   ya decodificado.
5. `output` (`:569`):
   - IDCT en paralelo por filas de bloques de todos los componentes (`IJob`, `:579`). `idct`
     (`:482`) es separable, en `f32` con vectores de 8 (`IDCT_COLS` precalculada en tiempo de
     compilación) y salta los coeficientes nulos; un bloque solo con DC se rellena de golpe.
   - Color en paralelo por bandas de 16 filas (`CJob`, `:607`). `sampleRow` (`:669`) amplía los
     componentes submuestreados con **bilineal de centros alineados** ("fancy upsampling",
     bordes replicados).
   - YCbCr→RGB si Adobe `transform = 1`, o si no hay marcador Adobe y los ids de componente no son
     `R`,`G`,`B` (`:605`). Con 4 componentes y `transform = 2`, YCCK→CMYK (YCbCr→RGB y se
     invierte). `adobe_inverted` se informa (`:660`) pero `image.zig` no lo usa (ver arriba).

**Límites de memoria:** `w·h ≤ 2^28` (`:210`). Se guardan los coeficientes (2 bytes/muestra), los
planos con relleno de MCU (1 byte/muestra) y la salida entrelazada.

### JPEG 2000 (`jpx.zig`, `jpx/cs.zig`, `jpx/t1.zig`, `jpx/dwt.zig`)

**Formato de entrada** (`src/render/jpx.zig:1-13`): fichero JP2/JPX con cajas, o flujo J2K suelto
(empieza por `FF 4F`). `parseBoxes` (`:66`) entra en `jp2h`/`jpch`/`jplh` (hasta 4 niveles) y lee
`colr` (solo método 1, espacio enumerado), `pclr` (paleta, ≤ 1024 entradas), `cmap` y `cdef`. Si
no hay caja `jp2c` busca la secuencia SOC+SIZ en bruto (`:207`), porque hay productores que meten
el flujo sin caja reconocible. Los perfiles ICC de `colr` (método 2) se ignoran.

**Flujo de código** (`jpx/cs.zig`, Parte 1 del estándar):

- `parse` (`:286`): cabecera principal (SIZ, COD, COC, QCD, QCC, RGN, POC, PPM) y partes de
  tesela (SOT … SOD, con PPT y cabeceras de tesela). Si un SOT está mal, **resincroniza** buscando
  el siguiente `FF 90 00 0A` (`:322-326`).
- `parseSiz` (`:143`): hasta 16384 componentes, precisión hasta 38 bits (se guarda como mucho 16,
  `:1202`), con signo, submuestreo `dx`/`dy`, ≤ 65535 teselas.
- `parseCp`/`parseQc` (`:176`, `:195`): hasta 32 niveles de descomposición, bloques de código
  ≤ 64×64 (`cbw+cbh ≤ 12`), precintos personalizados, cuantificación sin cuantificar (style 0),
  escalar derivada (1) y escalar expandida (2).
- `buildTile` (`:607`): geometría de tesela → componentes → resoluciones → bandas (con su paso de
  cuantificación `delta` y `Mb`, más el desplazamiento de ROI) → precintos → bloques de código,
  con árboles de etiquetas de inclusión y planos de bits a cero.
- `tier2` (`:882`) y `T2.packet` (`:780`): cabeceras de paquete (marcadores SOP/EPH opcionales,
  cabeceras aparte en PPM/PPT), los **cinco órdenes de progresión** (LRCP, RLCP, RPCL, PCRL, CPRL,
  `:915-…`) y **POC**. Se cortan los bloques con más de 2000 pasadas (datos dañados).
- **Nivel 1** (`jpx/t1.zig`): decodificador MQ (`Mq`, `:50`; fuera de los datos lee `0xFF`, que
  actúa de marcador) y las tres pasadas EBCOT (significación `passSpp` `:343`, refinamiento
  `passMrp` `:391`, limpieza con modo carrera `passCup` `:439`). Soporta todos los estilos de
  bloque de la Parte 1: *bypass*, reinicio de contextos, terminación en cada pasada, contexto
  vertical causal y símbolos de segmentación (`:252-256`). Los contextos de significación y de
  signo están en tablas de 256 entradas calculadas en compilación (`ZC`, `SC`, `:187`, `:213`), y
  el estado por coeficiente es un `u16` con los vecinos significativos y sus signos. Las
  magnitudes se guardan en "dominio S" (2·valor): al hacerse significativo en el plano `p` vale
  `3·2^p`, el centro del intervalo, de modo que **el valor reconstruido es el centro del intervalo
  de incertidumbre se corte donde se corte la secuencia de pasadas** (`:7-10`).
- **Descuantificación** en `T1Ctx.run` (`cs.zig:997`): ROI por *max-shift* (`:1025-1033`); en
  reversible se divide entre 2 (dominio S → entero); en irreversible se multiplica por
  `0,5·delta`.
- **Ondícula inversa** (`jpx/dwt.zig`): 5/3 reversible en `i32` y 9/7 irreversible en `f32`
  (coeficientes de la tabla F.4, `:14-19`), por *lifting* con extensión simétrica. Cada nivel se
  reconstruye en su sitio (disposición de Mallat), primero filas y después columnas en bloques de
  **16 columnas con vectores** (`V = 16`, `:21`: una línea de caché). `inverse` (`:207`) reparte
  filas y columnas entre núcleos si el nivel tiene ≥ 32768 muestras y no se está paralelizando ya
  por componentes.
- **Transformación de componentes** (`StoreCtx.run`, `cs.zig:1096`): RCT inversa (reversible,
  `:1135`) o ICT inversa (YCbCr, `:1146`) cuando COD pide MCT, hay ≥ 3 componentes con la misma
  transformada y la misma geometría (`:1290-1295`); desplazamiento de nivel, recorte a la
  precisión y redondeo al par más cercano (`rint`, `:1084`). Los componentes con signo quedan
  centrados en la mitad del rango.

**Orquestación** (`cs.zig:1166`): las teselas se procesan **por lotes** de hasta 2^25 coeficientes
(`BATCH_COEFS`) con un arena por lote, para acotar la memoria. En cada lote: nivel 2 secuencial
por tesela; nivel 1 en paralelo por bloques de código (`forEachWorker`, con memoria de trabajo
`Scratch` por hilo), **ordenados de mayor a menor tamaño de datos** para repartir mejor
(`:1259`); ondícula en paralelo por componente-tesela si hay al menos tantos como hilos, o dentro
de cada una si no; y paso a planos por bandas de 32 filas.

**Resoluciones reducidas.** `reduce` descarta los `reduce` niveles más finos, limitado al menor
número de niveles de cualquier componente de cualquier tesela (`:1175-1180`). Los paquetes de esas
resoluciones se **leen** (hay que atravesarlos para llegar a los siguientes), pero sus bloques no se
guardan ni se decodifican (`keep`, `:783`, `:851`), y la ondícula se detiene en `nkeep` niveles.
La imagen sale `2^reduce` veces más pequeña (redondeando hacia arriba). La prueba de
`jpx.zig:351` lo fija, incluido pedir más reducción de la que hay.

**Composición final** (`jpx.zig:195-323`):

- Canales: los componentes, o las columnas de la paleta `pclr` según `cmap`.
- `cdef` ordena los colores por asociación y pone el alfa al final; sin `cdef`, 2 canales son
  gris+alfa y 4 canales con espacio enumerado sRGB (16), gris (17) o sYCC (18) son color+alfa
  (`:258-262`). Un J2K suelto con más de 4 componentes se queda con los 3 primeros.
- Cada canal pasa a 8 bits con una tabla (`scaleLut`, `:185`), que incluye la paleta.
- Los componentes submuestreados se amplían por **vecino más próximo** con mapas de columnas y
  filas (`:295-316`).
- sYCC (`colr` = 18) → RGB (`:164-175`).
- En paralelo por bandas de 16 filas (`Compose`, `:141`).

**JPX con `/Indexed`** (commit `67757d6`): si el PDF declara un espacio Indexed, las muestras son
índices de **la paleta del PDF**: se pide `raw_index` (sin escalar a 8 bits y sin aplicar la
`pclr` del fichero, `:217-218`, `:290-292`) y **no se reduce resolución** (los índices no se pueden
promediar, `image.zig:512-515`).

**Correspondencia con el espacio del PDF** (`image.zig:522-539`): si el diccionario no trae
`/ColorSpace`, o su número de componentes no coincide con los canales de color del JPX, se usa
Gray (1-2 canales), RGB (3 o más de 4) o CMYK (4). Como máscara (`/SMask` en JPX, commit `7cd9e57`)
se toma el primer canal.

### JBIG2 (`jbig2.zig`)

**Subconjunto cubierto** (`src/render/jbig2.zig:1-14`): la organización incrustada de PDF
(segmentos seguidos, sin cabecera de fichero; aun así se tolera la cabecera, secuencial o de
acceso aleatorio, `:1146-1172`) y el flujo opcional `/JBIG2Globals`. Están todos los tipos de
segmento que aparecen en PDF (`process`, `:1201-1217`):

| Tipo | Segmento | Notas |
|---|---|---|
| 0 | Diccionario de símbolos (`symbolDict`, `:1331`) | Huffman y aritmético, refinamiento y agregados, contextos usados/retenidos, mapa colectivo por clase de altura (MMR o sin comprimir) |
| 4, 6, 7 | Región de texto (`textSeg`, `:1606`) | Huffman o aritmética, traspuesta, esquinas de referencia, refinamiento de instancias; presupuesto de trabajo contra instancias absurdas (`:863-866`) |
| 16 | Diccionario de patrones (`patternDict`, `:1738`) | |
| 20, 22, 23 | Región de semitono (`halftoneSeg`, `:1771`) | imagen de grises por planos de bits en código Gray, rejilla girada, `HSKIP` |
| 36, 38, 39 | Región genérica (`genericSeg`, `:1872`) | aritmética con plantillas 0-3, píxeles AT, TPGDON; MMR con el `G4` de `ccitt.zig` |
| 40, 42, 43 | Refinamiento genérico (`refineSeg`, `:1902`) | plantillas 0-1, TPGRON; referencia = región intermedia o la página |
| 48, 49, 50, 51 | Página, fin de página, fin de franja, fin de fichero | altura desconocida (`0xFFFFFFFF`) con crecimiento por franjas |
| 53 | Tablas Huffman de usuario | más las estándar B.1-B.15 |

Las regiones "intermedias" (tipo con el bit 1 a 0) se guardan para refinarlas después; las
"inmediatas" se componen en la página con el operador (OR, AND, XOR, XNOR, REPLACE; `compose`,
`:100`). Solo se decodifica la **primera** página (`pageInfo`, `:1230`), que es lo que lleva un
flujo de PDF. La salida se invierte al final porque JBIG2 usa 1 = negro (`:2058`).

**Optimizaciones:**

- `genericFast` (`:558`): con los píxeles AT nominales, el contexto se mantiene con **ventanas
  deslizantes** por fila (y−2, y−1, y) en lugar de recalcular 16 bits por píxel, y se procesan 8
  píxeles por byte con lecturas de 16 bits de las filas de arriba. La copia local del
  decodificador MQ evita recargar sus registros tras cada escritura en la tabla de contextos.
- `Mq.renorm` (`:230`) desplaza de una vez todo lo que permiten los bits disponibles.
- **Caché de globales** (`:1940-2025`): los libros escaneados comparten el mismo `/JBIG2Globals`
  entre cientos de páginas. Se decodifica una vez y se guarda en una caché de **proceso** de
  4 entradas (hash Wyhash + longitud, contador de usuarios, desalojo LRU de las no usadas, con
  mutex). Si los globales traen información de página no se cachean.
- No hay paralelismo dentro de un flujo JBIG2.

**Robustez:** topes de píxeles por mapa (`max_pixels = 2^29`, `:30`), de instancias/símbolos
(`2^22`), regiones mucho mayores que la página o inmediatas fuera de ella se descartan
(`checkRegion`, `:1284`), y el MQ da los datos por agotados tras **64 bytes ficticios**
(`max_overrun`, `:33-37`: con datos corruptos un estado con Qe diminuto puede sacar ~10^5
decisiones por byte inventado). Un segmento con error se ignora y se sigue con el siguiente
(`:1218-1221`); si al final hay página, se devuelve lo que haya.

### CCITT (`ccitt.zig`)

- **Modos** (`src/render/ccitt.zig:1-9`): G3 1-D (MH, `K = 0`), G3 2-D mixto (MR, `K > 0`) y G4
  (MMR, `K < 0`), con `EncodedByteAlign`, `EndOfLine`, `EndOfBlock` (EOFB y RTC), `BlackIs1`,
  `Rows` desconocido. Internamente 1 = negro; se invierte al final salvo `BlackIs1`.
- **Tablas**: los códigos de tramo blanco y negro (más los extendidos y el EOL) se vuelcan en tablas
  de 8192 entradas (13 bits) **generadas en compilación**, con un `@compileError` si dos códigos
  se solapan (`buildRunTable`, `:153`); los modos 2-D en una tabla de 128 (`:177`). `peek` lee 8
  bytes big-endian de una vez.
- Las líneas se representan como **elementos de cambio** (posiciones donde cambia el color),
  `line1D` (`:246`) y `line2D` (`:263`), y se pintan con `setRun` (`:213`) por bytes enteros.
- **`G4` público** (`:324`) para las regiones MMR de JBIG2. Su tope de columnas es
  `max_g4_columns = 2^26` (`:33`), mucho mayor que el del filtro (`2^20`), porque el **mapa
  colectivo** de un diccionario de símbolos pone en una fila todos los símbolos de una altura y
  pueden ser cientos de miles (commit `aea75f1`). Para no reservar decenas de MB por fila con pocos
  datos, la capacidad de elementos de cambio se limita a `min(cols, bits de datos) + 8`.
- **Daños**: en G3, una línea dañada repite la última fila buena y se resincroniza en el siguiente
  EOL (`:495-511`). `DamagedRowsBeforeError` se lee pero se interpreta "con tolerancia":
  se resincroniza siempre que se pueda. En G4 no hay punto de resincronización y se para.
  Con `Rows` conocido, las filas que falten salen en blanco.

### Gestión de color (`color.zig`)

**No hay gestión de color ICC.** Todo espacio se convierte directamente a sRGB codificado con
`CS.toRGB` (`src/render/color.zig:54`). Los espacios se representan con la unión `CS` (`:11`):

| Espacio PDF | Representación | Conversión a RGB |
|---|---|---|
| DeviceGray / RGB | `.gray`, `.rgb` (estáticos) | identidad recortada a `[0,1]` |
| DeviceCMYK, CalCMYK | `.cmyk` | **polinomio de grado 4** ajustado a PDFium (ver abajo) |
| CalGray | `.calgray` (solo la gamma) | `sRGB(v^γ)`: el blanco del espacio pasa a ser el de la pantalla (`:17`); no hay BlackPoint |
| CalRGB | `.calrgb` (gammas + matriz compuesta) | `v^γ` por componente → `/Matrix` (por columnas) → adaptación de Bradford del `/WhitePoint` a D65 → sRGB lineal → codificación sRGB (`:228-238`, `:261-274`) |
| Lab | `.lab` (blanco, `/Range`, matriz) | Lab → XYZ con el blanco del espacio → Bradford a D65 → sRGB (`:292-303`); `initial` recorta a y b al rango |
| ICCBased | **se resuelve al cargar** | `/Alternate` si se puede cargar; si no, por `/N`: 1 → Gray, 4 → CMYK, otro → RGB (`:381-392`). El perfil no se lee |
| Indexed (`/I`) | `.indexed` (base, hival ≤ 255, tabla) | índice redondeado y recortado; tabla desde cadena o stream (≤ 1 MiB); con base Lab los bytes se escalan al rango (`:68-84`) |
| Separation, DeviceN | `.sep` (n, alternativo, función) | `func.eval` → `alt.toRGB` (ver [07-funciones-sombreados.md](07-funciones-sombreados.md)); sin función, gris por tinta media; `None` → blanco (`:85-99`) |
| Pattern | `.pattern` (espacio subyacente opcional) | el color de los patrones sin color lo da el subyacente |

Detalles de `load` (`:318`):

- Profundidad máxima 8 (evita ciclos entre recursos con nombre).
- Un nombre que no es de dispositivo se busca primero en `/ColorSpace` de los recursos, **también
  el de una familia** como `/Indexed` o `/CalRGB` (commit `3338ac4`: "espacios con nombre de
  familia"); si no está, `G`/`CalGray` → Gray, `RGB`/`CalRGB` → RGB, `CMYK` → CMYK.
- `WhitePoint` inválido o ausente → D65 (`0,9505, 1, 1,089`); gammas fuera de `(0, 100)` → 1;
  elementos de `/Matrix` de magnitud ≥ 100 → se cae a DeviceRGB.
- Los espacios compuestos se reservan en el **arena del renderizador** (`r.arena()`), que vive tanto
  como el renderizador.

**CMYK → RGB.** El comentario de `:129-132` lo explica: es un polinomio propio de grado 4
(66 monomios, cada variable hasta el cubo; tablas `CMYK_EXP`/`CMYK_COEF`) ajustado por mínimos
cuadrados sobre una rejilla 9×9×9×9 **medida en PDFium**, con el blanco exacto, que imita la
conversión que hacen los visores con un perfil de imprenta por defecto. La fórmula ingenua
`1 − min(1, c + k)` deja negros puros donde va un gris oscuro. `cmykPoly` (`:206`) evalúa los tres
canales a la vez en un `@Vector(4, f32)` con los monomios desenrollados en compilación.

**Lab, CalRGB, CalGray** (commit `3338ac4`, "según la norma"): antes CalRGB y CalGray se trataban
como sus equivalentes de dispositivo y Lab usaba una matriz XYZ→sRGB sin adaptación; ahora hay
adaptación cromática de Bradford al blanco D65 de sRGB y gamma real. La codificación sRGB es la
exacta por tramos (`gamma`, `:306`). La precisión es `f64` en `toRGB` y `f32`/8 bits en las rutas
rápidas de imagen (`CalTab` cuantiza el valor lineal en 4096 niveles).

**Lo que no se hace**: perfiles ICC, intentos de reproducción (`ri` se acepta y se ignora),
`BlackPoint`, `OutputIntents`, espacios por defecto (`DefaultRGB`, `DefaultCMYK`, `DefaultGray`)
y sobreimpresión. Ninguno aparece en el código.

## Decisiones de diseño y tradeoffs

### 1. Reducción en dos etapas: cajas enteras + media exacta del área

- **Qué se hizo.** Primero una reducción barata por cajas enteras de `fx × fy` hasta dejar ≥ 4
  muestras por píxel de dispositivo (`factors`), luego, al dibujar, una media de área con pesos
  fraccionales por píxel de dispositivo (`boxColor`).
- **Alternativas.** (a) Muestreo puntual o bilineal sobre la imagen completa; (b) una única
  reducción por cajas hasta ~1 caja por píxel y bilineal (lo que había antes de `39c5f66`);
  (c) filtros de mayor orden (Lanczos, Mitchell) sobre la imagen completa; (d) mipmaps.
- **Por qué.** (a) "se come líneas enteras y las tramas" (`image.zig:158`): en un escaneo
  reducido 5:1 la mayoría de las líneas finas desaparecen y las tramas de impresión generan moiré.
  (b) La caja entera nunca coincide con el píxel de dispositivo (factores fraccionales, giros) y
  los bordes de píxel caen entre cajas; con ≥ 4 cajas por píxel el error de alinear es pequeño y
  la media de área lo absorbe. (c) y (d) cuestan memoria o tiempo y no evitan tener la imagen
  completa.
- **Coste.** `boxColor` es un bucle escalar por píxel de dispositivo sobre ~4×4 (o más, si el
  usuario hace zoom fuera con k reducido) píxeles reducidos: más caro que un bilineal. El filtro de
  caja es "blando" y no realza (no hay *sharpening*), así que el resultado es algo más suave que el
  de visores que usan Lanczos. La imagen reducida retiene ~16 veces más píxeles que el destino,
  hasta `MAX_REDUCED = 2^25` (128 MiB en RGBA).

### 2. Tamaño fraccional de la imagen reducida (`fw`, `fh`)

- **Qué.** `Reduced` guarda el tamaño real en cajas (`w/fx`), no el número de cajas (`ceil`).
- **Alternativas.** Elegir `fx` divisor exacto de `w` (no siempre existe uno útil); rellenar la
  última caja replicando; o ignorar el error (antes).
- **Por qué.** Con `fx = 4` sobre 4097 columnas, la última caja tiene 1 muestra: contarla como 4
  estiraba la imagen 3 muestras. En imágenes que encajan exactamente con otras (mosaicos de
  teselas, escaneos a sangre) se notaba como desalineación.
- **Coste.** Los muestreadores manejan un ancho fraccional (`@ceil(wf) − 1` como último índice);
  la última caja promedia menos muestras y tiene algo más de ruido.

### 3. Conversión a RGBA8 premultiplicado antes de reducir

- **Qué.** El color se convierte por muestra (o por LUT) y se reduce ya en RGB.
- **Alternativas.** Reducir en el espacio original (menos datos para CMYK o grises) y convertir
  después.
- **Por qué.** La conversión no es lineal (CMYK polinómico, Lab, Indexed): promediar índices o
  tintas antes de convertir da colores incorrectos. Además, todo lo de abajo (caché, muestreo,
  máscaras) trabaja con un único formato. Premultiplicar evita halos en el color key.
- **Coste.** 4 bytes por muestra reducida aunque la imagen sea de grises o de 1 bit; promediar en
  sRGB codificado (no lineal) oscurece ligeramente los detalles finos claros frente a una media en
  luz lineal. Es lo habitual en visores, pero no es físicamente exacto.

### 4. Flate en streaming fila a fila

- **Qué.** Para un `FlateDecode` único sin cifrado se infla bajo demanda con un búfer fijo.
- **Alternativas.** Descomprimir siempre todo (lo que hace `decodeStream`).
- **Por qué.** Un escaneo de 150 megapíxeles RGB son ~450 MB descomprimidos; en streaming se usan
  ~4 MiB más la fila de acumuladores.
- **Coste.** No se aplica con cifrado, con cadenas de filtros, ni con predictor PNG cuyo
  `/Columns·/Colors·/BPC` no coincida con la fila de la imagen (en ese caso el código desactiva el
  predictor en esta vía, `:469-472`; ver *Límites*). Y es secuencial: por eso existe además el
  camino paralelo para Flate grandes.

### 5. Inflate paralelo desordenado con sumas enteras

- **Qué.** Para Flate de más de 16 MiB, `pinflate` entrega trozos en cualquier orden desde varios
  hilos y cada hilo acumula sumas enteras por fila reducida.
- **Alternativas.** Inflate paralelo ordenado (más sincronización), o inflar en paralelo a un
  búfer completo y reducir después (más memoria).
- **Por qué.** La suma entera es conmutativa: el resultado es bit a bit el mismo sin importar el
  orden, y no hace falta el búfer completo. En RGB8 la suma por byte en `u16` acepta trozos que
  parten una fila sin recomponerla.
- **Coste.** Complejidad notable (`Worker`, `Sink`, `partials` con cerrojo, cálculo aparte del alfa
  en RGB8); solo vale para Flate sin predictor (el predictor encadena filas) y ≤ 8 bits.

### 6. Caché de imágenes reducidas solo dentro de la página

- **Qué.** Mapa por página con imágenes de ≥ 1 MP, tope de 256 MiB, vaciado en cada página.
- **Alternativas.** Caché entre páginas (con LRU), caché de la imagen decodificada a resolución
  completa, o ninguna.
- **Por qué.** El caso que lo motivó es una página que pone la misma imagen grande muchas veces al
  mismo tamaño (`f12b135`). Guardar solo la versión reducida y solo para ese `(fx, fy)` mantiene la
  memoria acotada y no requiere política de desalojo.
- **Coste.** Si la misma imagen aparece a dos escalas distintas se decodifica dos veces; entre
  páginas (fondos de página repetidos) no se reutiliza; las imágenes < 1 MP se decodifican en cada
  uso; las imágenes en línea nunca se cachean.

### 7. Reducción en el dominio de la ondícula para JPEG 2000

- **Qué.** Se descartan niveles de resolución que no se verían (`reduce`).
- **Alternativas.** Decodificar siempre a resolución completa y reducir por cajas.
- **Por qué.** En JPX el nivel 1 (EBCOT) domina el coste y la mayoría de los bloques pertenecen a
  las resoluciones finas: con `reduce = 2` se decodifica aproximadamente 1/16 de los coeficientes.
- **Coste.** Hay que leer igualmente los paquetes descartados; la resolución baja de JPX es un
  filtro paso bajo de la ondícula (no una media de caja), así que el resultado puede diferir
  ligeramente del de la reducción por cajas. Como `factors` deja ≥ 4 cajas por píxel, `reduce`
  rara vez llega a la resolución del destino y el margen protege la calidad. No se aplica a
  Indexed.

### 8. JPEG sin reducción en el dominio DCT

- **Qué.** El JPEG se decodifica siempre entero (coeficientes de toda la imagen en memoria) y se
  reduce después.
- **Alternativas.** IDCT escalada (1/2, 1/4, 1/8, como `scale_denom` de libjpeg), o decodificar por
  filas de MCU en streaming (posible solo en secuencial).
- **Por qué** (inferido del código, no documentado): una sola ruta para secuencial y progresivo
  (el progresivo necesita todos los coeficientes hasta el último barrido) y paralelismo sencillo
  por filas de bloques. Que un error deje los coeficientes ya leídos también se apoya en tener
  todo el plano de coeficientes.
- **Coste.** Memoria ~`(2 + 1 + nc)` bytes por píxel y tiempo de IDCT completo aunque la imagen se
  vaya a ver a 1/8. Es la principal oportunidad de mejora de rendimiento en este módulo.

### 9. Muestreo cromático: bilineal en JPEG, vecino en JPEG 2000

- **Qué.** JPEG amplía Cb/Cr con bilineal de centros alineados; JPX amplía componentes
  submuestreados por vecino más próximo (mapas de índices).
- **Alternativas.** La misma estrategia en ambos.
- **Por qué** (inferido; el código no lo explica). En JPEG el 4:2:0 es universal y el vecino produce escalones visibles en bordes de
  color; en PDF los JPX submuestreados son raros (la mayoría usan ICT sin submuestreo, que exige
  componentes de igual tamaño).
- **Coste.** Un JPX submuestreado puede mostrar bordes de color en escalera.

### 10. CMYK Adobe sin invertir y `/ColorTransform` ignorado

- **Qué.** Los JPEG CMYK con APP14 Adobe no se invierten; la transformación YCbCr se decide solo por
  el marcador Adobe o por los ids de componente.
- **Alternativas.** Invertir siempre los Adobe (lo que hace un decodificador JPEG genérico);
  respetar `/ColorTransform` de `/DecodeParms`.
- **Por qué.** Comportamiento compatible con PDFium y pdf.js (`image.zig:501-502`): en PDF quien
  escribe CMYK invertido lo indica con `/Decode`.
- **Coste.** Un PDF que dependa de `/ColorTransform 0` para un JPEG de 3 componentes con ids no RGB
  y sin marcador Adobe se verá con colores erróneos (el código no lee esa clave; no está claro si
  hay casos reales en la arena).

### 11. Sin gestión ICC: alternativo o `/N`, y CMYK polinómico

- **Qué.** `ICCBased` no lee el perfil; CMYK usa un polinomio ajustado a PDFium.
- **Alternativas.** Un motor CMM (LittleCMS) o un intérprete propio de perfiles ICC v2/v4 (curvas,
  matrices, LUT `mAB`/`mBA`), con un perfil de salida sRGB y un perfil CMYK por defecto (p. ej.
  FOGRA/SWOP).
- **Por qué.** El proyecto no tiene dependencias. Se asume (no está medido en el código) que la mayoría de perfiles RGB de los PDF
  son sRGB o parecidos, y para CMYK lo que el usuario espera es "lo que muestra el visor de
  referencia", que es lo que el polinomio imita, con un coste de 66 multiplicaciones vectoriales y
  sin tablas.
- **Coste.** Imágenes con perfiles RGB amplios (Adobe RGB, ProPhoto) salen desaturadas o con
  matices desplazados; los perfiles de grises con gamma distinta salen con otro contraste; un CMYK
  con perfil propio (prensa de periódico, por ejemplo) se ve igual que con el perfil genérico. No
  hay control de intento de reproducción ni de compensación de punto negro. El polinomio es una
  aproximación: el error frente a PDFium no está documentado en el código.

### 12. Espacios CIE con adaptación de Bradford en lugar de tratarlos como de dispositivo

- **Qué.** Desde `3338ac4`, CalRGB, CalGray y Lab se convierten con su gamma, su matriz y su blanco.
- **Alternativa.** Tratarlos como DeviceRGB/DeviceGray (lo que hacían antes, y lo que hacen algunos
  visores).
- **Por qué.** "según la norma": hay PDF que usan CalRGB con gamma 1,8/2,2 y matrices de otros
  primarios; tratarlos como sRGB cambia visiblemente el color.
- **Coste.** CalGray con gamma 1 (lineal) se ve más claro que con DeviceGray, como manda la norma
  pero distinto de visores que lo ignoran. Las imágenes CalRGB necesitan una tabla (`CalTab`) por
  imagen; las Lab de imagen van por la ruta general en `f64` (lenta).

### 13. `/Interpolate` solo cuando se amplía; vecino más próximo si no

- **Qué.** Al ampliar sin `/Interpolate`, píxeles nítidos; al reducir siempre hay filtrado.
- **Alternativa.** Interpolar siempre (más "bonito" en fotos ampliadas).
- **Por qué.** Respeta la intención del productor: códigos de barras, QR e iconos de píxel se
  amplían sin emborronar (la norma deja la interpolación a criterio del lector cuando la clave falta).
- **Coste.** Fotos de baja resolución ampliadas sin `/Interpolate` se ven pixeladas.

### 14. Dibujar la imagen como un path

- **Qué.** El cuadrado unidad × CTM se rasteriza con cobertura antialiasada y se rellena con un
  sombreador.
- **Alternativas.** Un *blit* específico de imágenes para el caso sin giro.
- **Por qué.** Una sola vía para recorte, máscaras suaves, modos de fusión, knockout y grupos: la
  imagen es un relleno más (ver [03-interprete.md](03-interprete.md)). Los giros y cizallas salen gratis.
- **Coste.** Por cada píxel de dispositivo se aplica la inversa de la CTM en `f64` y se llama al
  sombreador por tramos; no se aprovecha el caso de escala exacta 1:1. Dos imágenes adyacentes
  pueden dejar una costura tenue por el antialiasado de sus bordes (efecto típico de componer por
  cobertura).

### 15. Decodificadores propios, robustos antes que estrictos

- **Qué.** Todos los decodificadores intentan devolver "lo que haya llegado": JPEG conserva los
  coeficientes leídos, JPX resincroniza teselas y descarta bloques dañados, JBIG2 ignora segmentos
  malos, CCITT repite la última fila buena.
- **Alternativa.** Rechazar el flujo al primer error.
- **Por qué.** Los PDF reales traen imágenes truncadas y dañadas con frecuencia; mostrar media
  imagen es mejor que un hueco.
- **Coste.** Imágenes corruptas pueden verse con bloques grises o franjas en lugar de fallar de
  forma visible. Los topes (píxeles, bloques, pasadas, instancias) protegen frente a ficheros
  malintencionados (`7cd9e57`) a cambio de no aceptar imágenes legítimas mayores que esos límites.

### 16. `Separation /None` → blanco, sin función → gris

- **Qué.** `toRGB` devuelve blanco para `None`; sin función de tinta, gris por la tinta media.
- **Alternativa.** No marcar nada con `None` (lo que pide la norma) o dar error.
- **Por qué** (inferido): `toRGB` solo devuelve un color, no "no pintar", y el caso es raro.
- **Coste.** Un objeto pintado con `/None` tapa con blanco lo que hay debajo en lugar de ser
  invisible.

## Límites conocidos / robustez

### Topes

| Dónde | Tope | Referencia |
|---|---|---|
| Diccionario de imagen | `Width`, `Height` ≤ 2^24; BPC 1..16 | `image.zig:268`, `:286` |
| Imagen reducida | ≤ 2^25 píxeles (salvo que con una caja por píxel ya sean más) | `image.zig:244` |
| Caja de reducción | `fx·fy` ≤ 2^24 (suma en 32 bits); tramos de 4096 columnas | `image.zig:614-619` |
| Salida de filtros genéricos de imagen | `min(max(2·fila·h, 64 MiB), 8 GiB)` | `image.zig:482` |
| Caché por página | imágenes ≥ 2^20 px; ≤ 256 MiB | `image.zig:54-55` |
| JPEG | `w·h` ≤ 2^28; solo 8 bits | `jpeg.zig:203`, `:210` |
| JPEG 2000 | ≤ 2^28 muestras de salida; ≤ 2^22 bloques por tesela; ≤ 2^24 precintos por resolución; ≤ 65535 teselas; ≤ 2000 pasadas por bloque; lotes de 2^25 coeficientes | `cs.zig:38-42`, `:170`, `:689`, `:817` |
| JBIG2 | 2^29 píxeles por mapa; 2^22 símbolos/instancias; página ≤ 2^20 de ancho; 64 bytes de sobrelectura del MQ; 4 globales en caché | `jbig2.zig:30-37`, `:1244` |
| CCITT | ≤ 2^20 columnas (2^26 en `G4` para JBIG2); salida ≤ 256 MiB | `ccitt.zig:29-33` |
| Indexed | `hival` ≤ 255; tabla en stream ≤ 1 MiB | `color.zig:396-401` |
| Espacios de color | profundidad de anidamiento ≤ 8; ≤ 32 componentes | `color.zig:9`, `:319` |

### Funcionalidad no soportada o aproximada

- **JPEG**: 12 bits, sin pérdida, jerárquico, aritmético, `DNL`. `/ColorTransform` no se lee.
- **JPEG 2000**: solo Parte 1. Lo que no es Parte 1 no se reconoce: el marcador `CAP` y el estilo
  de bloque HT de **HTJ2K (Parte 15)** se ignoran, así que un flujo HTJ2K se decodificaría como
  EBCOT y daría basura (inferido: `headerMarker` ignora marcadores desconocidos y `t1.zig` no
  define el bit 0x40). Perfiles ICC de `colr` ignorados. Precisión de salida siempre 8 bits.
  `/SMaskInData` no implementado.
- **JBIG2**: solo la primera página de cada flujo (suficiente en PDF). Sin paralelismo.
- **CCITT**: `DamagedRowsBeforeError` no se respeta literalmente.
- **Imágenes**: `/Matte` no implementado; `/Alternates` (imágenes alternativas) y `/OPI` no se
  miran; no hay *sharpening* ni filtros de orden alto al reducir.
- **Color**: sin ICC, sin `DefaultRGB/CMYK/Gray`, sin `OutputIntents`, sin intento de
  reproducción, sin `BlackPoint`, sin sobreimpresión; `Separation /None` pinta blanco.

### Observaciones del código que conviene revisar

Estas no son fallos confirmados con un PDF, sino consecuencias que se siguen de leer el código:

1. **La clave de la caché usa el puntero del espacio de color** (`image.zig:79`). `color.load`
   devuelve punteros estáticos para los espacios de dispositivo (y para ICCBased resuelto a uno de
   ellos), pero **reserva un `CS` nuevo en cada carga** para Indexed, CalRGB, CalGray, Lab,
   Separation y DeviceN (`color.zig:344`, `:363`, `:377`, `:403`, `:425`), y `readInfo` lo carga en
   cada dibujo. Por tanto una imagen grande Indexed repetida en la página **no acierta nunca** en
   la caché. Una clave por referencia del objeto del espacio de color lo resolvería.
2. **Los espacios de color y sus funciones no se memorizan.** Cada `readInfo` (y cada operador
   `cs`/`CS` con espacio de recursos, `interp.zig:4971-4980`) vuelve a construir el espacio en el
   arena del renderizador, que no se reinicia por página. Separation/DeviceN además recargan su
   función con `function.load` (no con la caché `r.getFunction`), y una función PostScript se
   vuelve a compilar (ver [07-funciones-sombreados.md](07-funciones-sombreados.md)). En documentos largos con muchos cambios de
   espacio el arena crece durante toda la vida del renderizador.
3. **Predictor PNG con `/Columns` distinto de `Width`** en la vía de streaming: se pone
   `pred = 1` ("sin streaming fino", `image.zig:471`), con lo que los bytes de tipo de filtro PNG
   se leerían como muestras. No está claro si la intención era caer a la vía completa
   (`decodeStream` + `applyPredictor`); en la práctica el caso parece raro.
4. **CMYK con `adobe_inverted`**: el decodificador lo informa y nadie lo usa; es deliberado
   (decisión 10), pero el campo puede confundir.

## Rendimiento

Paralelismo (todo con `parallel.forEach`/`forEachWorker`; número de hilos en [01-arquitectura.md](01-arquitectura.md)):

| Etapa | Granularidad | Referencia |
|---|---|---|
| Inflate de imágenes Flate > 16 MiB + reducción | trozos desordenados de `pinflate`, sumas por hilo | `image.zig:748-997` |
| Conversión y reducción de imágenes en memoria ≥ 2^18 px | filas de salida | `image.zig:645-696` |
| JPEG: IDCT | filas de bloques de todos los componentes | `jpeg.zig:579-601` |
| JPEG: color y submuestreo | bandas de 16 filas | `jpeg.zig:607-659` |
| JPX: nivel 1 | bloques de código, de mayor a menor | `cs.zig:1243-1265` |
| JPX: ondícula | componente-tesela, o filas/columnas dentro de un nivel ≥ 32768 muestras | `cs.zig:1266-1285`, `dwt.zig:229-232` |
| JPX: RCT/ICT y paso a planos | bandas de 32 filas | `cs.zig:1288-1314` |
| JPX: composición final | bandas de 16 filas | `jpx.zig:141`, `:321` |
| JBIG2, CCITT | ninguno | — |

SIMD explícito (`@Vector`): IDCT JPEG en vectores de 8 `f32` (`jpeg.zig:464-512`); ondícula en
bloques de 16 columnas (`dwt.zig:21`); `addRow` de 32 bytes en el inflate paralelo
(`image.zig:1000`); `boxColor` con un `@Vector(4, f32)` por píxel (`image.zig:1385`); `CalTab` y
`cmykPoly` con vectores de 4. El nivel 1 de JPX, el MQ de JBIG2 y CCITT son escalares por
naturaleza (dependencias en serie), y se optimizan con tablas precalculadas en compilación
(`ZC`, `SC`, tablas de tramos de 13 bits, tabla Huffman de 9 bits) y con ventanas deslizantes de
contexto (`genericFast`).

Puntos calientes conocidos o previsibles:

- `ImgShader.rowThunk` es escalar por píxel de dispositivo (inversa en `f64`, `boxColor` con bucles
  anidados). Con imágenes que cubren toda la página a alta resolución de salida es una parte
  apreciable del tiempo. Los muestreadores vectoriales de `interp.zig` (`bilinRow8`,
  `cubicRow8`) no se usan para imágenes.
- La ruta general de `Converter` (Lab, DeviceN multicomponente, 16 bits) llama a `toRGB` en `f64`
  por píxel, y en DeviceN eso incluye evaluar la función de tinta. No hay caché de colores
  repetidos salvo en `cmyk8`.
- JPEG siempre a resolución completa (decisión 8).
- Imágenes < 1 MP repetidas muchas veces (iconos, viñetas) se decodifican en cada uso.

## Opciones y variables de entorno

No hay opciones específicas de imágenes ni de color. Influyen indirectamente:

| Variable | Efecto | Referencia |
|---|---|---|
| `ZPDF_THREADS` | número de hilos; con 1, desaparecen todos los caminos paralelos (incluido `decodeReducedParallel`, que exige ≥ 2) | `src/platform.zig:219` |
| `ZPDF_JB2PROF` | solo en `dbg-bilevel`: imprime el tiempo y los píxeles de cada segmento JBIG2 (`jbig2.prof`) | `src/dbg_bilevel.zig:66`, `jbig2.zig:24`, `:1194-1199` |
| `ZPDF_NOCACHE` | desactiva la caché de grupos del renderizador (no la de imágenes) | `interp.zig:1496` |

Las demás variables `ZPDF_*` del renderizador se documentan en [03-interprete.md](03-interprete.md) y
[04-rasterizacion.md](04-rasterizacion.md).

## Cómo depurar / puntos de extensión

### Herramientas

- **`dbg-jpeg`** (se compila con `zig build`, `build.zig:81-87`):
  `dbg-jpeg ENTRADA.jpg SALIDA.raw` escribe una cabecera de 12 bytes (`w`, `h`, `nc` en `u32`
  little-endian) seguida de las muestras entrelazadas, e imprime tamaño, `adobe` y milisegundos.
  Sirve para aislar el decodificador: extraer el stream DCT del PDF (sin filtros previos) y
  pasárselo.
- **`dbg_jpx.zig`**: `dbg-jpx ENTRADA.jp2|.j2k|.jpx SALIDA [--reduce N] [--bench K]` escribe
  PGM (1 canal), PPM (3) o PAM (2 y 4) y el mejor tiempo de K repeticiones.
- **`dbg_bilevel.zig`**: `dbg-bilevel ccitt ENTRADA SALIDA.pbm K COLUMNAS FILAS [aebn]` (opciones:
  `a` EncodedByteAlign, `e` EndOfLine, `b` BlackIs1, `n` sin EndOfBlock) y
  `dbg-bilevel jbig2 ENTRADA GLOBALES|- SALIDA.pbm [repeticiones]`. Escribe PBM (1 = negro) e
  imprime tiempo y, en Windows, megaciclos del hilo.

`dbg_jpx.zig` y `dbg_bilevel.zig` **no tienen paso en `build.zig`**. Como importan módulos que
dependen de `build_options` (a través de `heap.zig`), no basta con `zig run`: hay que añadir un
ejecutable análogo al de `dbg-jpeg` (`build.zig:81-87`, con `addOptions("build_options", opts)`).

### Pruebas existentes

- `image.zig`: `boxAlpha`, `boxColor` (media exacta, bordes, fracciones) y equivalencia de
  `areaRow` con píxel a píxel (`:1323-1434`).
- `jpx.zig`: vectores reversible/irreversible/teselas con tolerancia 0 o 2 niveles, reducción de
  resolución, índices de paleta, y **todos los cortes posibles** más 300 mutaciones aleatorias y
  datos basura sin fallar (`:345-406`). `dwt.zig` y `t1.zig` tienen pruebas propias.
- `jbig2.zig`: tablas Huffman (Kraft = 1), códigos canónicos, `compose`, genérica con TPGDON y AT,
  globales + texto traspuesto, basura (`:2065-2159`).
- `ccitt.zig`: tablas, `setRun`, G4/G3 de libtiff, basura y la fila de 2,2 millones de columnas
  (`:528-624`).
- `src/test_contenido.zig`: máscaras con patrón (`:158`), `/Mask` de grises como opacidad y
  sustitución de la máscara del estado gráfico (`:172`), espacios con nombre de familia y CalRGB
  (`:241`), predictor 2 con `/Colors` excesivo (`:325`).

### Recetas

- **Una imagen sale estirada, desplazada o con la última fila/columna rara**: revisar `fw/fh` y que
  el muestreador use `img.size()`; comprobar con `ZPDF_THREADS=1` si el resultado cambia (no
  debería: las sumas son enteras).
- **Colores raros en un JPEG CMYK**: comprobar `/Decode` y si el productor esperaba inversión Adobe
  (decisión 10); `dbg-jpeg` imprime `adobe true/false`.
- **Una imagen JPX sale gris o vacía**: ejecutar `dbg-jpx` con y sin `--reduce`; si es Indexed,
  revisar `raw_index`; buscar marcadores no Parte 1.
- **Escaneos JBIG2 lentos**: `ZPDF_JB2PROF` con `dbg-bilevel` da el coste por segmento; los
  diccionarios de símbolos grandes suelen dominar y deberían acertar en la caché de globales.

### Puntos de extensión

- **Nuevo filtro de imagen**: añadir una rama en `openSource` (`image.zig:484-587`) que deje en
  `rs.full` las filas decodificadas y ajuste `info.w/h/bpc/nc/cs`; el resto (reducción, caché,
  máscaras) funciona sin cambios. Si el códec puede reducir por sí mismo, usar `reduce_hint`
  como hace JPX.
- **Gestión ICC**: el punto natural es `color.load` (`color.zig:381`): un nuevo caso de `CS` con
  el perfil analizado y `toRGB` que lo aplique, más una ruta rápida en `Converter` (tabla 3D o
  similar) para no ir píxel a píxel en `f64`.
- **Ruta rápida para Lab o DeviceN en imágenes**: añadir un modo a `Converter.fast` con tabla
  precalculada, como `CalTab`.
- **IDCT escalada en JPEG**: `output` (`jpeg.zig:569`) podría calcular solo los coeficientes de baja
  frecuencia de cada bloque y devolver una imagen 1/2, 1/4 u 1/8, con el mismo protocolo que JPX
  (`reduce_hint` y reescalado de `fx/fy` en `decodeReduced`).
- **Caché entre páginas o por espacio de color estable**: cambiar la clave de `Cache.Key` y la
  política de `clear`.

## Glosario breve

- **Caja (box)**: bloque de `fx × fy` muestras que se promedia en la reducción previa.
- **Media del área**: valor de un píxel de dispositivo como la media de la parte de la imagen que
  cubre, ponderada por la fracción de cada píxel de imagen.
- **Premultiplicado**: color ya multiplicado por su alfa; permite promediar sin halos.
- **Stencil / máscara de imagen**: imagen de 1 bit que dice dónde pintar el color de relleno actual.
- **Color key**: `/Mask` en array; rangos de muestras que se vuelven transparentes.
- **MCU**: unidad mínima de codificación de JPEG (bloques 8×8 de todos los componentes).
- **EBCOT, nivel 1 / nivel 2**: codificación de planos de bits por bloque (T1) y organización en
  paquetes, capas y progresiones (T2) de JPEG 2000.
- **RCT / ICT**: transformaciones de componentes reversible (enteros) e irreversible (YCbCr) de
  JPEG 2000.
- **MQ**: codificador aritmético binario adaptativo de JPEG 2000 y JBIG2.
- **TPGDON / TPGRON**: predicción típica de filas en regiones genéricas / de refinamiento JBIG2.
- **MMR**: codificación G4 de fax, usada también dentro de JBIG2.
- **Elementos de cambio**: posiciones de una fila de fax donde cambia el color.
- **Bradford**: transformación de adaptación cromática entre blancos (aquí, al D65 de sRGB).
