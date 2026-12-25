# 04 · Rasterización, geometría y recortes

## Propósito y alcance

Este capítulo explica cómo zpdf convierte trazados vectoriales (los `m l c v y h re` de un flujo de
contenido) en **cobertura por píxel**: el valor en `[0, 1]` que dice qué parte de cada píxel tapa
una figura. También cubre cómo se convierten los trazos (`S`) en polígonos, cómo se representan
y se cortan entre sí los recortes (`W n`), y los caminos especiales que existen para contenidos
patológicos: trazados de millones de puntos (`bigpath.zig`), nubes de miles de triángulos más
finos que un píxel (`nube.zig`, `solape.zig`) y recortes encadenados miles de veces sin `q/Q`
(`recorte.zig`).

Lo que **no** cubre (y dónde está):

- Cómo se llega al rasterizador desde los operadores, el estado gráfico, la composición
  (`FillSink`, modos de mezcla, máscaras suaves, grupos, aplazamiento de rellenos) y la cola de
  tinta: [03-interprete.md](03-interprete.md). Aquí solo se describe la parte geométrica de esos puntos de entrada.
- Arquitectura general, `parallel.zig` y el pool de hilos: [01-arquitectura.md](01-arquitectura.md).
- Glifos (que usan el mismo rasterizador para los contornos grandes): [05-fuentes.md](05-fuentes.md) y [08-texto.md](08-texto.md).
- Imágenes: [06-imagenes-color.md](06-imagenes-color.md). Sombreados y mosaicos (que consumen el modo de muestreo por centro
  y el sobremuestreo): [07-funciones-sombreados.md](07-funciones-sombreados.md).

El rasterizador entrega coberturas en coma flotante (`f32`) a un *sumidero* (`sink`) con el método
`span(y, x0, cov)`. Quién compone ese valor en el lienzo de 8 bits (y cómo) es asunto del sumidero.

## Mapa de ficheros

| Fichero | Líneas | Responsabilidad |
|---|---:|---|
| `src/render/raster.zig` | ~1980 | Aristas (`Edges`, `EdgeBuilder`), aplanado de Bézier, acumulador de área exacta (`accLine`, `fillBand`, `fillRows`), muestreo por centro (`fillCenter`), reglas de relleno, trazos (`strokePath`, `Stroker`), trazos subpíxel (`thinStroke`), recorte por semiplanos (`clipHalfPlanes`), descomposición en trapecios (`toTrapezoids`). |
| `src/render/geom.zig` | ~300 | `Matrix` (afín, `f64`), `Rect`, `IRect` (píxeles enteros), `Path` (verbos + puntos en espacio de usuario), detección de rectángulos y de cúbicas rectas. |
| `src/render/trig.zig` | ~60 | `sin`/`cos` en grados para las funciones PostScript (tipo 4) y sus núcleos JIT. **No lo usa el rasterizador** (ver nota más abajo). |
| `src/render/bigpath.zig` | ~1750 | Trazados gigantes en flujo: a partir de 32 768 puntos el trazado sale por bloques hacia acumuladores del tamaño de la región (o a un almacén), procesados en un hilo propio por rondas. |
| `src/render/nube.zig` | ~600 | Nubes de agujas: cobertura de la **unión** de miles de piezas convexas finísimas por muestreo de bits (32 líneas por fila, hasta 64 muestras por línea y píxel). |
| `src/render/solape.zig` | ~310 | Modo `solape` de `raster.fill`: área exacta menos lo que unas líneas de muestras ven repetido; para rellenos con muchísimos bordes por píxel. |
| `src/render/recorte.zig` | ~1200 | `Onion`: recortes que solo encogen con rellenos opacos entre ellos, con máscara exacta de 4×4 subpíxeles por píxel y aplicación por lotes en paralelo. |
| `src/render/interp.zig` (parte) | — | Despacho de `paint`, `fillWith`, `clipPath`/`clipEdges`, recorte convexo pendiente (`Cvx`, `rectPlanes`, `pushCvxRect`), atajos subpíxel (`tinyPoly`, `dotSplat`, `strokeTiny`, `fillTiny`). |
| `src/render/canvas.zig` (parte) | — | `Mask` (máscara de recorte de 8 bits), `FillSink`, `MaskSink`. |

> Nota sobre `trig.zig`: aunque está en el alcance de este capítulo, no participa en la
> rasterización. Lo usan `ps.zig`, `psc.zig` y los JIT (`jit.zig`, `jit_a64.zig`) para los
> operadores `sin`/`cos` de las funciones PostScript. Su interés es que da resultados **idénticos
> bit a bit** entre el intérprete, la versión vectorial y los JIT (AVX/NEON): reduce en grados a
> `[-90, 90]` de forma exacta para `|a| < 2^45` y aplica un único polinomio minimax impar de grado
> 15 (`src/render/trig.zig:1-43`). Fuera de ese rango cae a `@sin`/`@cos` (`src/render/trig.zig:37-41`).

## Cómo funciona

### 1. Visión general del flujo

```mermaid
flowchart TD
    P["Path (usuario, f64)<br/>geom.Path"] --> D{¿qué se pinta?}
    D -->|relleno f / f*| F1{atajos}
    F1 -->|"< 1 px, solo rectas"| TP["fillTiny → tinyPoly<br/>splat en el centroide"]
    F1 -->|"≤128 verbos, ≤64 px"| QS["queueSmallFill<br/>(cola de tinta, ver 03)"]
    F1 -->|"rectángulo que cubre/no toca"| RC["rectCoverage → relleno exacto de la zona"]
    F1 -->|"≥4000 verbos, nonzero"| NB["nube.fill<br/>(unión por bits)"]
    F1 -->|resto| FL["flattenPath → Edges (dispositivo, f32)"]
    D -->|trazo S| S1{atajos}
    S1 -->|"punto de longitud 0"| DS[dotSplat]
    S1 -->|"cabe en 1 px"| ST["strokeTiny → splat 16 bits"]
    S1 -->|"ancho < 0,25 px"| TH["thinStroke<br/>(tinta = ancho × longitud)"]
    S1 -->|resto| SP["strokePath → polígonos orientados → Edges"]
    FL --> FW[fillWith]
    SP --> FW
    FW -->|"recorte convexo pendiente"| CH[clipHalfPlanes]
    CH --> MD
    FW --> MD{modo}
    MD -->|"normal"| AC["acumulador de área<br/>fillBand / fillRows"]
    MD -->|"solape (isThinCloud)"| SO[solape.fill]
    MD -->|"center (ss>1, guiones subpíxel)"| CE[fillCenter]
    AC --> SK["sink.span(y, x0, cov)"]
    SO --> SK
    CE --> SK
    TH --> SK
    NB --> SK
```

El despacho real está en `Ctx.paint` (`src/render/interp.zig:5031-5188`); `fillEdges`
(`src/render/interp.zig:5520`) resuelve patrones y llama a `fillWith`
(`src/render/interp.zig:6641-6785`), que elige el modo de cobertura y si se reparte por bandas.

### 2. Geometría: matrices, trazados y rectángulos (`geom.zig`)

- **`Matrix`** es la afín PDF `[a b c d e f]` en `f64` (`src/render/geom.zig:4-93`). `mul(m, n)`
  aplica primero `m` y luego `n`, la convención `CTM' = cm × CTM` (`src/render/geom.zig:18-28`).
  `invert` devuelve `null` si el determinante es 0 o no finito (`src/render/geom.zig:41-50`).
  Tres medidas de escala: `scale()` = √|det| (escala media, para áreas y anchos de trazo
  isótropos), `maxScale()`/`minScale()` = valores singulares (`src/render/geom.zig:52-72`).
  `maxScale` se usa para tolerancias (el peor caso de estiramiento).
- **`Path`** guarda verbos (`move`, `line`, `curve`, `close`) y puntos en **espacio de usuario**,
  `f64` (`src/render/geom.zig:170-178`). Dos normalizaciones al construir:
  - Un `moveto` seguido de otro se sustituye, no se acumula (`src/render/geom.zig:193-204`).
  - `cubicOrLine` convierte en `lineto` las cúbicas rectas: controles en los extremos, o colineales
    (tolerancia relativa `1e-18·len⁴` sobre el producto vectorial al cuadrado) y dentro del
    segmento (`src/render/geom.zig:217-246`). Lo usan los operadores `c`, `v`, `y`
    (`src/render/interp.zig:215-220`). Una recta no necesita aplanarse y, sobre todo, habilita
    caminos que rechazan curvas (bloques con acumuladores propios, nubes de agujas).
- **`asRect`** reconoce un único rectángulo alineado con los ejes (4 o 5 puntos, con o sin
  cierre) (`src/render/geom.zig:274-296`). Muchos atajos dependen de esto (relleno de zona entera,
  recorte por caja).
- **`IRect`** es un rectángulo semiabierto de píxeles `[x0, x1) × [y0, y1)`. `fromRect` redondea
  hacia fuera y **satura a ±2²⁴** (`src/render/geom.zig:130-139`): ninguna coordenada enorme
  desborda los enteros.

Las coordenadas de usuario y las matrices se mantienen en `f64` hasta el último momento; las
aristas de dispositivo se guardan en `f32` (sección 4).

### 3. Aplanado de Bézier y tolerancias

Todas las curvas se aplanan en **tramos de igual paso en t** (sin subdivisión adaptativa). El
número de tramos sale de la cota clásica del error de una cúbica aproximada por `n` cuerdas:

```
dd = |máx. segunda diferencia de los puntos de control|      (P0−2P1+P2, P1−2P2+P3)
n  = ceil( sqrt( 0,75 · dd / tol ) ),   1 ≤ n ≤ 500
```

(`cubicSegments`, `src/render/raster.zig:359-366`; la misma fórmula en `flattenCubicUser`,
`src/render/raster.zig:1353-1381`). Si `dd` no es finito, `n = 1`.

Tolerancias que se usan en el código:

| Uso | Tolerancia | Dónde |
|---|---|---|
| Rellenos (dispositivo) | `FLAT_TOL = 0,2` px | `src/render/raster.zig:356` |
| Trazos (usuario) | `FLAT_TOL / maxScale` → 0,2 px en el peor eje | `src/render/raster.zig:1018` |
| Círculos de uniones/remates redondos | `n = ceil(π / acos(1 − 0,2/r))`, entre 4 y 128; 4 si r < 0,5 px | `src/render/raster.zig:1308-1320` |
| Recortes 4×4 de `Onion` | `ONION_FLAT_TOL = 0,05` px (< 1/5 de subpíxel) | `src/render/recorte.zig:41` |
| Curvas dentro de una nube de agujas | `0,02 / maxScale` (usuario) | `src/render/nube.zig:85` |
| Curvas en trazos subpíxel | `ceil(longitud del polígono de control / 2)` tramos, 1..256 | `src/render/raster.zig:1646-1649` |

El tope de 500 tramos limita el coste de una curva con controles absurdos (p. ej. a 1e30), a
cambio de un aplanado grosero en ese caso extremo.

### 4. Aristas de dispositivo (`Edges`, `EdgeBuilder`)

`flattenPathTol` transforma cada punto con la CTM y alimenta un `EdgeBuilder`
(`src/render/raster.zig:369-397`). El resultado es `Edges`
(`src/render/raster.zig:89-127`): una lista de `Line{x0,y0,x1,y1}` en `f32`, más estadísticas
que luego deciden el modo de cobertura:

- caja (`minx..maxy`), número de subtrayectos, suma de |área| de cada subtrayecto y perímetro total.

Detalles importantes de `EdgeBuilder` (`src/render/raster.zig:229-354`):

- Las cuentas internas son `f64`; la conversión a `f32` ocurre en `push`
  (`src/render/raster.zig:312-323`).
- **Las aristas horizontales no se guardan** (no aportan área con signo), pero sí amplían la caja
  en x (`src/render/raster.zig:317-319`).
- `closeSub` cierra siempre el subtrayecto (la regla de relleno de PDF cierra implícitamente)
  (`src/render/raster.zig:324-332`).
- **Coordenadas no finitas**: el tramo se descarta (`src/render/raster.zig:257`). El área y el
  perímetro se suman antes de esa comprobación, así que las estadísticas pueden quedar en NaN;
  todas las decisiones posteriores sobre ellas (`isThinCloud`, etc.) usan comparaciones que
  dan `false` con NaN, y el resultado es el modo normal.
- **Coordenadas enormes**: todo se recorta a la caja `[-1e7, 1e7]²` sin cambiar el índice de giro
  dentro de ella. En y se corta; en x lo que queda fuera se proyecta sobre el borde como un tramo
  vertical (`src/render/raster.zig:258-311`). Así un polígono de 1e30 px que cubre la página se
  sigue rellenando bien y no hay overflow en `f32`.

### 5. Rasterización por área exacta (modo `normal`)

#### 5.1 Idea

Es el algoritmo de "acumulación de área con signo" de los rasterizadores de fuentes modernos
(FreeType, font-rs, stb_truetype v2): **cobertura analítica exacta, sin supermuestreo**. La
cabecera del fichero lo resume (`src/render/raster.zig:1-8`).

Cada arista orientada aporta, en cada píxel que atraviesa, su altura con signo repartida entre
la celda donde está y la siguiente según la fracción horizontal media de su paso por la celda.
La **suma prefija** de cada fila da en cada píxel el "índice de giro medio" `a` (fracción de
píxel con signo). Después se aplica la regla de relleno a `a`.

```
fila y:     celda c          celda c+1
         ┌───────────┬───────────┐
         │     /     │           │   tramo de la arista dentro de la fila:
         │    /      │           │   altura h (con signo: + baja, − sube)
         │   /  xm   │           │   xm = posición media dentro de la celda (0..1)
         └───────────┴───────────┘
         acc[c]   += h · (1 − xm)
         acc[c+1] += h · xm
cobertura(x) = Σ_{k ≤ x} acc[k]
```

#### 5.2 Implementación

- `accLine` / `accLineT` (`src/render/raster.zig:408-463`) ordena la arista de arriba abajo
  (guarda el signo en `dir`), la recorta a las filas `[0, h)` y la recorre fila a fila.
- `accPiece` / `accPiece2` (`src/render/raster.zig:465-539`) reparten el tramo de una fila entre
  columnas. Casos especiales:
  - todo a la izquierda de la región: la altura entera va a la columna 0 (sigue contando para el
    giro de la fila);
  - todo a la derecha: no aporta nada, pero `rmax` de la fila pasa al borde derecho (la fila
    sigue "dentro" hasta el final);
  - tramo dentro de una sola columna: reparto directo; si no, columna a columna con la pendiente.
- El acumulador es una matriz `f32` de filas con `stride = w + 2` (dos celdas de margen para
  `c + 1`). `rmin`/`rmax` por fila delimitan dónde hay aristas; fuera de `[rmin, rmax)` no se
  emite nada (en un trazado cerrado la suma vuelve a 0 tras la última arista)
  (`src/render/raster.zig:715-734`).
- `fillBand` (`src/render/raster.zig:678-735`) reserva la memoria de trabajo **por hilo y
  reutilizada** (`threadlocal tl_scratch`, hasta 4 M valores; `src/render/raster.zig:674-676`).
  El comentario recoge la motivación: pedir un búfer nuevo por banda costaba los fallos de
  página (~45 MB en 125 bandas en un fondo de página a 4000 px).
- `emitRow` (`src/render/raster.zig:740-764`) detecta tramos de **cobertura total de 16 píxeles
  o más** y, si el sumidero lo admite (`canFull`: color liso, alfa 1, sin recorte ni máscara,
  modo Normal), los escribe con `spanFull`, que es un `memset` de palabras RGBA
  (`src/render/canvas.zig:610-645`). El interior de los rellenos opacos grandes no pasa por la
  composición píxel a píxel.

#### 5.3 Reglas de relleno

`applyRule` (`src/render/raster.zig:545-554`):

- **No cero**: `min(1, |a|)`.
- **Par-impar**: onda triangular de periodo 2 sobre `|a|` (`0→1→0` cuando `|a|` va de 0 a 2).

En el interior (`|a|` entero) y en bordes que no se solapan dentro de un píxel ambas son exactas.
Dentro de un píxel donde se cruzan bordes la regla se aplica sobre la **media** del giro, no
muestra a muestra: ver "Límites conocidos".

#### 5.4 Precisión numérica

- Coordenadas fijas: **no**. Todo es coma flotante. Las aristas son `f32` en dispositivo; antes
  de acumular se restan al origen de la región (`l.x0 - ox`, `src/render/raster.zig:713`), en
  `f32`. Con coordenadas de página típicas (< 10⁵ px) el ulp de `f32` está por debajo de 0,01 px;
  cerca de 10⁶ px es ~0,06–0,12 px; en el tope de 10⁷ px, ~1 px. Las cuentas que necesitan más
  (decidir si un rectángulo cubre una zona, semiplanos de recorte) se hacen en `f64` y en
  espacio de usuario (`rectCoverage`, `src/render/interp.zig:7039-7070`; `rectPlanes`,
  `src/render/interp.zig:163-179`).
- La cobertura acumulada puede no volver exactamente a 0 tras la última arista por redondeo; por
  eso no se emite más allá de `rmax` (`src/render/raster.zig:725-733`).
- `rectCoverage` usa una millonésima de píxel de margen: un fondo de 0 a 1000 en una página de
  992 px acaba en el borde justo y la vuelta a usuario da 1000,0000000001
  (`src/render/interp.zig:7049-7052`, prueba en `src/render/interp.zig:9051-9064`).

#### 5.5 Relleno por bandas sin cambiar el resultado

Hay dos variantes paralelas del modo normal:

1. `raster.fill` con más de 20 000 aristas, altura ≥ 64 y más de un hilo: bandas de 32 filas
   dibujadas con `fillRows` (`src/render/raster.zig:565-591`), así que salen los mismos píxeles que
   con un hilo (prueba en `src/render/raster.zig:1898`).
2. `fillRows` (`src/render/raster.zig:594-672`): cada arista se recorre **entera** con las mismas
   cuentas y en el mismo orden que en el relleno completo (`accLineT` con un "tracker" que solo
   guarda las filas `[start, end)`), así que "varias llamadas que se repartan las filas dejan
   exactamente los mismos píxeles que una sola" (commit `a530792`). Lo usa `fillWith` para
   rellenos de muchas aristas sobre zonas grandes (sección 11).

### 6. Muestreo por centro (modo `center`)

`fillCenter` / `fillCenterSmall` (`src/render/raster.zig:771-991`) es un escáner clásico de lista
de aristas activas: en cada fila se calculan los cruces en `y + 0,5`, se ordenan (inserción si son
≤ 24) y cada tramo entre cruces con giro "dentro" pinta los píxeles cuyo **centro** cae dentro
(cobertura 0 o 1, sin suavizado). `fillCenterSmall` (≤ 64 aristas) trabaja todo en la pila.

Se usa cuando el suavizado de bordes estropearía el resultado:

- dibujo sobremuestreado (`r.ss > 1`, texturas de mosaico 4×4 que luego se promedian por área;
  ver [07-funciones-sombreados.md](07-funciones-sombreados.md));
- guiones más pequeños que un píxel cuyo tono ya es la media (`center_mode`, sección 7.4);
- recortes de copias de mosaico contiguas (`clip_center`), para que no haya costuras
  (`src/render/interp.zig:3873-3874`).

### 7. Trazos

#### 7.1 Despacho

En `paint` (`src/render/interp.zig:5119-5182`), en este orden:

1. **`dotSplat`**: subtrayecto único de longitud cero (`m x y l x y S` o `m h S`) con trazo
   menor que un píxel. Según ISO 32000-1 §8.4.3.3 solo el remate redondo pinta un punto; el
   disco se reparte con pesos bilineales en 4 píxeles (`src/render/interp.zig:8944-8996`).
2. **`strokeTiny`**: trazo de 2–8 puntos cuya caja (más el ancho) cabe en un píxel. Su área
   (rectángulo + remates, multiplicada por |det|) se manda a la **cola de tinta con acumulador de
   16 bits** (`src/render/interp.zig:5443-5498`). Esto es lo que el commit `ae08f2b` llama
   "trazos menores que un píxel en 16 bits": "de uno en uno, miles de trazos de milésimas de
   píxel se redondearían todos a nada en un lienzo de 8 bits". El acumulador está en
   `compositeSplatHi` (`src/render/interp.zig:3335`) y se activa con `queueSplatDirect`
   (`src/render/interp.zig:3113-3125`).
3. **`thinStroke`**: ancho de dispositivo menor que `thinLimit()` = 0,25 px
   (hasta un texel en texturas sobremuestreadas, `src/render/interp.zig:5196-5200`), color liso,
   sin guiones (sección 7.5).
4. **`strokePath`** + relleno no cero de los polígonos resultantes.

El ancho no tiene mínimo: `strokeWidth()` devuelve `lw` tal cual
(`src/render/interp.zig:5190-5194`), porque "engordarlo (aunque sea a 1/25 de píxel) oscurece el
contenido muy reducido, donde se suman muchos". El ancho 0 de PDF ("la línea más fina posible")
se traduce a 1 píxel de dispositivo (`src/render/raster.zig:1016-1017`).

#### 7.2 Construcción de polígonos (`Stroker`)

`strokePath` (`src/render/raster.zig:1012-1055`) trabaja **en espacio de usuario** y transforma
al emitir. Así el ancho del trazo es correcto con CTM anisótropas o con cizalla (la pluma de PDF
es un círculo en espacio de usuario, que en dispositivo es una elipse).

Por cada subtrayecto (`src/render/raster.zig:1109-1127`): quita puntos repetidos, decide si es
cerrado, y genera piezas **independientes y solapadas**, todas cerradas:

- un cuadrilátero por segmento (una línea cerrada de dos puntos vuelve por donde fue: uno solo;
  `segQuad`, `src/render/raster.zig:1261-1268`);
- en cada vértice interior, la cuña del **lado exterior** de la unión
  (`join`, `src/render/raster.zig:1270-1299`); el lado interior ya lo tapan los cuadriláteros;
- en los extremos de un subtrayecto abierto, los remates. Uno cerrado no los lleva nunca, tampoco si
  solo tiene dos puntos: en las puntas van uniones (prueba en `src/test_contenido.zig:545`).

`emitPoly` (`src/render/raster.zig:1322-1338`) orienta cada pieza en sentido positivo en
**dispositivo** (tiene en cuenta el signo del determinante), de modo que la unión se obtiene
rellenando todo con la regla no cero.

#### 7.3 Uniones, remates e inglete

- **Inglete** (`miter`): se acepta si `1 / sin(θ/2) ≤ miter_limit`, con θ el ángulo entre
  segmentos; el vértice del inglete está a `hw / sin(θ/2)` a lo largo de la bisectriz exterior.
  Si se supera el límite, se emite el bisel (`src/render/raster.zig:1283-1298`).
- **Redondeada**: un círculo completo en el vértice (`src/render/raster.zig:1276`).
- **Bisel**: el triángulo `p, a, b` (`src/render/raster.zig:1298`).
- Segmentos colineales en el mismo sentido: sin unión (`src/render/raster.zig:1275`).
- **Remates**: `butt` nada; `square` alarga el primer y el último segmento medio ancho
  (`src/render/raster.zig:1237-1241`); `round` añade un círculo en cada extremo
  (`src/render/raster.zig:1255-1258`).
- Subtrayecto de un solo punto: solo con remate redondo se dibuja un disco
  (`dotCap`, `src/render/raster.zig:1301-1306`); con `butt` o `square` nada, porque la orientación
  del remate es indeterminada (ISO 32000-1 §8.4.3.3; prueba en `src/render/raster.zig:1831-1863`).
- Trazo "fino" (`hw · escala < 0,1` px): sin uniones ni remates redondos; su área es ~ancho² y no
  se ve (`src/render/raster.zig:1052`, `1064-1065`, `1206`).

#### 7.4 Guiones

`dashed` (`src/render/raster.zig:1129-1200`) recorre la polilínea consumiendo el patrón. Detalles:

- Patrón impar: se repite dos veces (periodo doble). Valores negativos, periodo ≤ 0 o no finito:
  trazo continuo (`src/render/raster.zig:1022-1035`).
- **Guiones que no se ven** (`StrokeStyle.view`, `hidden`, `src/render/raster.zig:1203`): `paint` pasa
  la zona visible y, estando en un hueco, se saltan de una vez los periodos enteros que faltan para
  entrar en ella (con margen para remates e ingletes). Una línea que se va a mil millones de puntos
  cuesta lo que su parte visible. No se usa al grabar (`r.rec`), porque lo grabado se repite en otros
  sitios.
- Más de 2 000 000 de cortes: se abandona como patrón degenerado (`src/render/raster.zig:1194`).
- **Guiones de longitud 0** (commit `3172faf`): un guion de longitud 0 justo al empezar también
  se pinta (`src/render/raster.zig:1140-1141`). Con remate redondo da un punto (vía `polyline` de
  un punto → `dotCap`); con remate **cuadrado**, a diferencia del punto aislado, la dirección sí
  está definida (la de la línea) y se emite un cuadrado girado con ella
  (`src/render/raster.zig:1177-1182`).
- **Guiones diminutos** (periodo × escala < 1 px): no se generan polígonos. Se dibuja el trazo
  continuo y `strokePath` devuelve un **factor de tinta** < 1 (`src/render/raster.zig:1036-1050`):
  - remate `butt`: `on / periodo`;
  - con remate redondo o cuadrado, cada guion invade medio ancho cada hueco vecino, así que solo
    queda sin tinta `Σ max(0, hueco − 2·hw)`: `ink = 1 − Σ … / periodo`. Puede dar 1 (macizo).
  El llamante multiplica el alfa por `ink`, activa `center_mode` (muestreo por centro, "sin
  suavizar bordes, que mezclaría tiras contiguas") y, en la página, aplaza la composición a coma
  flotante para que las capas semitransparentes no se redondeen una a una
  (`src/render/interp.zig:5169-5181`). Pruebas: `src/render/raster.zig:1865-1896`.

#### 7.5 Trazos más finos que un píxel (`thinStroke`)

`thinStroke` (`src/render/raster.zig:1408-1491`) no construye polígonos. Cada tramo deposita en
los píxeles que cruza **tinta = ancho × longitud**, repartida en muestras cada medio píxel
(`ThinAcc.seg`, `src/render/raster.zig:1565-1597`). Los puntos de longitud cero con remate
redondo depositan el área del disco repartida por solape de su caja (`dotIn`,
`src/render/raster.zig:1527-1564`). Al terminar, `thinFinish` convierte la tinta en cobertura
(`src/render/raster.zig:1686-1707`) de dos maneras:

- trazados corrientes: **la tinta tal cual**, hasta 1. Es el área exacta mientras el trazado no se pise;
- trazados enormes (≥ 16 384 verbos, y siempre en `bigpath`; parámetro `crowded`):
  **`1 − exp(−tinta)`**, una estimación que supone muchos tramos cruzados al azar.

Para trazados de ≥ 16 384 verbos se reparte en bandas de 16 filas: el trazado se corta en trozos
de 512 verbos con su estado inicial y su extensión vertical, y cada banda recorre los trozos que
la tocan **en el mismo orden**, sumando solo en sus filas: cada píxel acumula exactamente lo
mismo (`src/render/raster.zig:1439-1490`, constantes en `1454-1457`).

### 8. Recortes

#### 8.1 Representación

Un recorte en el estado gráfico (`GState`, `src/render/interp.zig:124-155`) tiene tres capas:

| Capa | Tipo | Qué es |
|---|---|---|
| `clip_box` | `IRect` | Caja entera que contiene todo lo visible. Siempre presente; todo relleno se intersecta con ella. |
| `clip` | `?*Clip` → `Mask` de 8 bits | Máscara de cobertura de la región `clip_box`, con contador de referencias (`src/render/interp.zig:41-44`); `q/Q` comparten la máscara (`retainState`/`releaseClip`, `src/render/interp.zig:3962-4031`). |
| `cvx` | `?*const Cvx` | Recorte convexo **pendiente**: hasta 32 semiplanos `a·x + b·y + c ≥ 0` en dispositivo (`src/render/interp.zig:157-161`), que se aplican a las aristas al rellenar. |

La máscara (`canvas.Mask`, `src/render/canvas.zig:48-96`) tiene un valor `outside` para lo que
cae fuera de su rectángulo. El sumidero multiplica la cobertura por la máscara
(`Mask.apply`, vectorizable cuando el tramo cae entero dentro).

#### 8.2 Aplicación (`W n`)

`W`/`W*` solo anotan `pending_clip` (`src/render/interp.zig:4795-4796`); el recorte se aplica
**después** de pintar el trazado (`src/render/interp.zig:5184-5187`), como manda PDF.
`clipPath` (`src/render/interp.zig:6892-7019`) prueba, en orden:

1. Rectángulo que cubre entera la zona, o que contiene toda la página que se ve en ella: nada que
   hacer; que no la toca: `clip_box` vacío. Lo segundo (`coversPage`, `src/render/interp.zig:7025`)
   importa porque la página no se estira al redondear: su lado menor puede acabar a mitad del último
   píxel (2827,87 de 2828), y por esa fracción el `/BBox` de un formulario a página completa costaba
   una máscara de todo el lienzo (commit 31822cf).
2. Rectángulo con CTM sin giro y bordes en **píxeles enteros**: basta intersectar `clip_box`
   (sin máscara).
3. Trazado pequeño (≤ 128 verbos) dentro de un recorte nuestro ya existente: al `Onion`
   (sección 8.4) sin aplanar (`clipRaw`).
4. En otro caso, aplanar y `clipEdges` (`src/render/interp.zig:7072-7115`):
   - `regionCoverage` (`src/render/raster.zig:23-55`): con ≤ 64 aristas, si ninguna entra en la
     zona (recorte de Liang-Barsky, `segHitsRect`), el recorte la cubre entera o nada según el
     giro en su centro;
   - si no, se rasteriza a una `Mask` nueva (`MaskSink`, `src/render/canvas.zig:795-808`) con el
     mismo modo que un relleno (normal, solape o centro);
   - **intersección con el recorte anterior** por multiplicación de máscaras de 8 bits:
     `(v·o + 127) / 255` (`src/render/interp.zig:7097-7109`).

#### 8.3 Recorte convexo pendiente (semiplanos)

Las cajas de formularios y de celdas de mosaico se recortan como semiplanos en lugar de máscara
(`pushCvxRect`, `src/render/interp.zig:7119-7165`). Los semiplanos se calculan con la **inversa**
de la matriz (`rectPlanes`), "precisos aunque la escala sea enorme". Se descartan los redundantes
para la caja actual; si se pasan de 32, se materializa todo como máscara (`flushCvx`,
`src/render/interp.zig:7168-7187`, que usa muestreo por centro).

Al rellenar, `fillWith` mira la caja de las aristas contra cada semiplano: entera fuera de uno →
nada; entera dentro de todos → no recorta; si no, `clipHalfPlanes`
(`src/render/interp.zig:6658-6686`). `clipHalfPlanes` (`src/render/raster.zig:1709-1792`) recorta
las aristas **sin cambiar el giro dentro**: lo que queda fuera de un semiplano no horizontal se
lleva en horizontal hasta la recta del borde (cada fila conserva sus cruces a un lado); con una
recta horizontal, simplemente se corta. Prueba: `src/render/raster.zig:1794-1829`.

#### 8.4 Recortes anidados que solo encogen (`recorte.zig`, `Onion`)

Motivación (`src/render/recorte.zig:1-17`): contenidos con `W n … re f` miles de veces sin
`q/Q` (en la arena de pruebas, el PDF "cebolla"). Con máscaras de 8 bits, cada recorte
multiplica la anterior y **colapsa exponencialmente** los bordes con cobertura parcial, y cada
relleno compone sobre la máscara entera.

`Onion` guarda por píxel:

- `sub: u16`, máscara exacta de **4×4 subpíxeles** vivos (bit `sr·4 + sc` = subpíxel
  `(x + (sc+0,5)/4, y + (sr+0,5)/4)` dentro de la intersección de todos los recortes);
- `acc: [4]u16`, suma del color premultiplicado y el alfa de los subpíxeles ya **muertos** (máx.
  16·255 = 4080); con el alfa vale también sobre el lienzo transparente de una página aislada;
- por fila, el rango vivo `[nl, nr)`.

Operaciones:

- Un relleno opaco que cubre el recorte entero solo cambia el "color vigente"
  (`fill`, `src/render/recorte.zig:713-722`); no recorre píxeles.
- Un recorte nuevo solo recorre los tramos de subfila que quedan **fuera** del recorte nuevo dentro
  del rango vivo; cada subpíxel muere como mucho una vez, sumando el color vigente a `acc`
  (`clipRows`, `src/render/recorte.zig:900-1023`; `killSpan`/`killPixel`, `147-205`). Aristas
  estrictamente a la izquierda de todo lo vivo de la banda solo aportan giro inicial en O(1)
  (`w_diff`, `src/render/recorte.zig:331-336`).
- Las operaciones se agrupan en lotes (≤ 1024 ops, ≤ 65 536 aristas o verbos) con doble búfer:
  mientras el intérprete llena uno, el otro se aplana (fase A, en paralelo) y se aplica por
  bandas de filas (fase B, `forEachWorker`) en un `parallel.Async`
  (`kick`/`run`/`band`, `src/render/recorte.zig:724-875`).
- Al terminar (`destroy`, `src/render/recorte.zig:626-663`) se vuelca la media de los 16
  subpíxeles al lienzo y la cobertura nueva a la máscara.

Para empezar con una máscara exacta, el primer recorte (≤ 128 verbos) se recuerda (`first_clip`,
`src/render/interp.zig:7004-7018`) junto con el primer relleno opaco que lo cubrió; `create`
rehace sus subpíxeles y **deshace la composición** de ese relleno en los píxeles de borde para
recuperar el fondo: `bg = (d − α·fill) / (1 − α)` (`src/render/recorte.zig:460-562`). Sin esa
información, aproxima los subpíxeles a partir del valor de 8 bits con una tabla ordenada por la
matriz de Bayer 4×4 (`MASK16`, `src/render/recorte.zig:57-73`, `560-583`).

Condiciones de uso (`onionOk`/`onionPaintOk`, `src/render/interp.zig:6789-6802`): máscara no
compartida (`rc == 1`) salvo para pintar, `outside == 0`, ≤ 16 M píxeles, lienzo de la página,
sin sobremuestreo, sin muestreo por centro, sin recorte convexo pendiente, sin grabación ni
aplazamiento, sin `fdata` ni dither; recortes en modo normal con ≤ 20 000 aristas
(`MAX_CLIP_EDGES`). Cualquier otra cosa termina el `Onion` (`onionEnd`) y se sigue con la máscara.

#### 8.5 Recorte rectangular frente a máscara

| Caso | Representación | Coste |
|---|---|---|
| Rectángulo alineado a píxeles enteros | solo `clip_box` | O(1), exacto |
| Rectángulo girado o fraccionario de formulario/mosaico | `cvx` (semiplanos) | recorte de aristas al rellenar; la imagen/sombreado que no se pinta con aristas obliga a `flushCvx` |
| Rectángulo que cubre/no toca la zona | nada / `clip_box` vacío | O(1) |
| Forma cualquiera | `Mask` u8 | rasterizado + multiplicación con la anterior |
| Encadenamiento de recortes que encogen + rellenos opacos | `Onion` (4×4 subpíxeles) | proporcional a lo que muere, no al área |

### 9. Solapes y costuras (*conflation artifacts*)

#### 9.1 El problema

La cobertura por área es exacta para **una** figura sin bordes coincidentes dentro de un píxel.
Falla en dos situaciones:

1. **Dentro de un mismo relleno**: dos piezas que se pisan dentro de un píxel (un trazo, o miles de
   agujas) suman sus áreas; recortar a 1 cuenta dos veces lo repetido. Ejemplo: el mismo
   rectángulo de medio píxel dos veces da cobertura 1 en vez de 0,5.
2. **Entre rellenos sucesivos** (costuras): dos piezas adyacentes que comparten un borde a mitad
   de píxel reciben cada una cobertura 0,5; compuestas una tras otra dan `1 − 0,5·0,5 = 0,75`,
   y el fondo asoma como una línea fina.

#### 9.2 Respuestas dentro de un relleno

- **Modo `solape`** (`solape.zig`, commit `f575125`, umbral revisado en `ae08f2b`). Sustituyó a la
  estimación `1 − exp(−área)` que suponía piezas repartidas al azar. Se elige con
  `Edges.isThinCloud` (`src/render/raster.zig:116-126`): al menos 1000 subtrayectos o 4000 aristas
  y, o bien grosor medio `2·Σ|área| / perímetro < 0,5` px, o bien un perímetro mayor que 0,7 × el
  área de su caja (bordes de sobra para que haya uno en casi cada píxel). El comentario resume el
  criterio del commit `ae08f2b`: "sumar áreas solo se equivoca donde dos bordes que se pisan caen
  en el mismo píxel, así que lo que cuenta es cuántos hay … no importa qué figuras sean ni en
  cuántos subpaths estén escritas" (**solapes por bordes en cada píxel, no por la forma de las
  piezas**).

  Algoritmo (`src/render/solape.zig:1-9`, `113-247`): por cada fila de píxeles, `SUB = 16` líneas
  de muestras; en cada una se calcula el índice de giro real de todos sus puntos (cruces
  ordenados; con muchos cruces, 16 casillas por píxel). De cada píxel salen `U` (fracción cubierta
  según la regla) y `P` (media de |giro|). `P − U` es lo que el área cuenta de más, y la cobertura
  es:

  ```
  cov = |área| − (P − U)    si todos los giros tienen el mismo signo y P ≤ 1
  cov = U                   en otro caso (solape como norma, o giros de los dos signos)
  ```

  Sin solapes `P = U` y la cobertura es el área exacta, **aunque las piezas sean tan finas que
  casi ninguna línea de muestras las toque** (prueba en `src/render/solape.zig:292-310`). El área
  con signo sale de `raster.fillRows` sin aplicar la regla (`AreaSink.raw`,
  `src/render/solape.zig:29-40`). Las bandas son de 16 filas fijas: "el resultado no depende del
  número de hilos" (`src/render/solape.zig:23-24`).

- **Nubes de agujas** (`nube.zig`, sección 10.2): cuando además las piezas son convexas, la
  cobertura es la de la unión por muestreo de bits, sin suponer nada.

- **`toTrapezoids`** (`src/render/raster.zig:129-226`): para ≤ 128 aristas descompone el relleno
  (con su regla) en trapecios disjuntos de la misma orientación, cortando en todos los extremos y
  cruces. Con ellos el acumulador es exacto también donde piezas de sentido contrario se tocan o
  piezas del mismo sentido se solapan. Hoy solo se usa al calcular el color medio de una celda de
  mosaico (`avg_all`, `src/render/interp.zig:6688-6698`).

#### 9.3 Respuestas entre rellenos

No hay un mecanismo general de "coverage-to-alpha" sin costuras para rellenos sucesivos; se
evitan en los casos donde eran visibles:

- muestreo por centro en recortes de copias de mosaico contiguas (`clip_center`) y en dibujo
  sobremuestreado (`ss > 1`) que luego se reduce por media de área (ver [07-funciones-sombreados.md](07-funciones-sombreados.md));
- tandas de rellenos lisos opacos aplazados partidos en trapecios (`Trap`/`TrapOut`,
  `src/render/interp.zig:1099-1181`; `Renderer.trapezoids`): cada muestra queda del color del
  relleno de más arriba que la cubre, "el color que dejaría pintar los rellenos uno a uno",
  sin componer coberturas parciales unas sobre otras (detalle en [03-interprete.md](03-interprete.md));
- composición en coma flotante de capas semitransparentes aplazadas y acumulador de 16 bits para
  tinta subpíxel ([03-interprete.md](03-interprete.md)).

### 10. Contenidos patológicos

#### 10.1 Trazados gigantes (`bigpath.zig`)

**Problema**: un solo trazado con millones de puntos (en la arena, "abismo"). Guardarlo entero
cuesta memoria y copias al crecer, y no se puede empezar a rasterizar hasta el operador de
pintado.

**Idea** (`src/render/bigpath.zig:1-17`): cuando el trazado llega a `SPILL_PTS = 32 768` puntos
(`src/render/bigpath.zig:31`), lo construido hasta su último subtrayecto sale como **bloque**
(`spill`, `src/render/bigpath.zig:316-386`). El operador de pintado aún no se conoce, pero el
estado gráfico no cambia mientras se construye el trazado, así que el primer bloque decide
(`decide`, `src/render/bigpath.zig:552-587`):

- **modo `eager` (acumuladores)** si el trazo iría por `thinStroke`, el relleno es liso y sin
  recorte convexo, los segmentos medios miden ≤ 8 px (`CHEAP_PX`) y las figuras **no están unas
  encima de otras** (`piledUp`, añadido en `ae08f2b`: ≥ 100 subtrayectos cuyas áreas suman más de
  la mitad de su caja; el acumulador de área "cuenta dos veces lo que se pisa dentro de un píxel,
  y luego no se puede deshacer", `src/render/bigpath.zig:1592-1631`). Se reservan, del tamaño de
  la región, el acumulador de tinta del trazo fino **y** el acumulador de área del relleno, y se
  suman los dos a la vez: como no se sabe si vendrá `S`, `f` o `B`, se prepara todo.
- **modo `store`** en otro caso: los bloques se guardan tal cual y al pintar se rehace el trazado
  entero (`materialize`, `src/render/bigpath.zig:1294-1319`).
- En ambos, si parece una **nube de agujas** (casi sin curvas, región ≤ 4 M px), se encienden
  además sus muestras (`nube.Builder.feed`).

**Concurrencia**: los bloques se procesan en un hilo propio mientras el intérprete sigue leyendo
(`workerMain`, `src/render/bigpath.zig:398-423`), por **rondas** de hasta 8 bloques (`KMAX`) con
una cola de 24 (`QCAP`). En cada ronda, en un único `parallel.forEach`, se suman las bandas de
los bloques ya preparados y se preparan los siguientes (`runRound`,
`src/render/bigpath.zig:852-1141`):

- trazo fino: bandas de 8 filas (`TBH`); cada banda recorre los trozos de 512 verbos que la tocan
  con el margen justo (`chunkMargin`: radio del punto redondo + 1/64 px,
  `src/render/bigpath.zig:1472-1483`);
- área: bandas de 32 filas (`BH`, las mismas de `raster.fill`); cada bloque se parte en hasta 4
  partes cortadas en un `moveto` y sus aristas se indexan por banda, salvo si una parte toca menos
  de 3 bandas (`DIRECT_BANDS`), en cuyo caso cada banda las recorre todas;
- agujas: tareas por banda, y las bandas con mucha más carga que la media se parten por filas
  (`needleTasks`, `src/render/bigpath.zig:1143-1181`), porque en un bloque las agujas suelen ser
  casi paralelas y caer en pocas bandas.

**Bloques con acumuladores propios** (commit `68d47e7`): un bloque que empieza en `moveto`, solo
tiene rectas, coordenadas finitas dentro de ±1e7 y no es demasiado alto para sus puntos se suma
en una sola tarea a unos acumuladores del tamaño de **sus** filas (`tileBlock` + `TileKernel`,
`src/render/bigpath.zig:589-664`, `1335-1470`), que luego se añaden a los del trazado en orden de
bloques (`addTile`). La comprobación de NaN usa `chk += v − v` en un `@Vector(2, f64)`
(`src/render/bigpath.zig:602-616`). Si un bloque de la ronda no puede ir así, ese y los
siguientes se rehacen por bandas (`src/render/bigpath.zig:1129-1140`).

**Al pintar** (`paintBig`, `src/render/interp.zig:5246-5308`): relleno desde el acumulador de área
(`emitArea`), trazo desde la tinta (`emitThin`), agujas desde sus bits (`emitNeedles`), recorte a
máscara desde el acumulador de área (`clipBig`). Si el estado cambió a mitad del trazado
(contenido anómalo), se pinta con el del principio y se avisa con `ZPDF_DEBUG`.

**Transparencia** (commit `3172faf`): `B/b` con transparencia de un solo objeto (knockout)
necesita el trazado entero. Si se eligió `store`, `wholePath` lo rehace; por eso el modo
acumuladores no se elige cuando `knockout.oneObject` ya es cierto al empezar el trazado
(`src/render/interp.zig:5219-5244`).

#### 10.2 Nubes de agujas (`nube.zig`)

**Problema**: trazados con miles de triángulos (o tiras) finísimos y largos que se cruzan (en la
arena, "ovillo"). Sumar áreas y recortar a 1 cuenta dos veces cada cruce; la estimación antigua
`1 − exp(−tinta)` suponía piezas al azar, y bastaba una pieza que no fuera triángulo para volver a
la suma recortada (commit `d7b9076`).

**Idea** (`src/render/nube.zig:1-12`): descomponer el trazado en piezas convexas del mismo giro y
encender, en una rejilla de bits, las muestras que cubre cada una. Con la regla no cero y todas
las piezas del mismo sentido, una muestra está dentro si lo está de alguna pieza: el resultado es
el índice de giro **de verdad** en cada muestra.

- **Descomposición** (`Builder.feed`, `src/render/nube.zig:73-117`): una pila de puntos; cuando un
  `lineto` vuelve a uno de los últimos 16 puntos, el ciclo que se cierra es una pieza y los puentes
  de ida y vuelta entre piezas se anulan. Las curvas se aplanan antes.
- **Clasificación** (`piece`, `src/render/nube.zig:132-166`): anchura = 2·área / lado más largo
  (÷2 si no es triángulo). Es aguja si `anchura < 0,5` px y alargada (`lado² > 16·anchura²`), o un
  triángulo de menos de 1 px. Es **nube** si al menos el 90 % de las piezas son agujas
  (`isCloud`, `src/render/nube.zig:68-71`).
- **"Figuras cualesquiera entre las agujas"** (commit `ae08f2b`): lo que no son agujas (polígonos,
  curvas, contornos con agujeros) va a `rest` como aristas (`other`, hasta 2¹⁸,
  `src/render/nube.zig:168-188`) y su índice de giro conjunto se calcula en cada línea de muestras
  con sus cruces (`lightRest`, `src/render/nube.zig:190-251`). Mientras ese giro no sea negativo,
  basta con OR de bits. Si más de 64 muestras (`MAX_BACK_BITS`) tienen giro contrario, se rechaza.
- **"Ovillo sin mancha"** (commit `3172faf`): al redondear, un triángulo casi degenerado puede
  darse la vuelta. Antes cualquier pieza de giro contrario hacía rechazar la nube (y el ovillo caía
  a la suma de áreas, con manchas). Ahora se tolera hasta `MAX_BACK = 1/1024` px² de área total
  girada al revés: "por debajo de esto ni juntándose todas en un píxel cambiarían su color"
  (`src/render/nube.zig:30-33`, `162-163`; prueba en `src/render/nube.zig:498-516`).
- **Tramos** (`spans`, `src/render/nube.zig:277-320`): cada pieza se corta en franjas entre
  vértices consecutivos en y; cada franja es un `Span` (líneas de muestras `[t0, t1)`, borde
  izquierdo `x + g·k` y anchura `w + gw·k`). El extremo superior de cada lado se usa siempre como
  origen: un lado común a dos piezas da exactamente los mismos cruces.
- **Muestreo** (`add`, `src/render/nube.zig:341-387`): `SUB = 32` líneas por fila de píxeles
  (commit `39c5f66`: "con 8 líneas … una aguja mucho más fina que la separación entre muestras solo
  enciende algunas, al azar … se veía como ruido") y por línea y píxel una palabra de 64, 32 o 16
  bits según el tamaño de la región (`wordBits`, `src/render/nube.zig:35-38`, memoria ~300 MB como
  mucho). La primera muestra de cada línea se desplaza según la secuencia de **van der Corput**
  (inversión de bits del índice, `JIT`, `src/render/nube.zig:327-333`) para que las líneas de una
  fila no miren todas en las mismas columnas. Las 32 líneas de una fila se calculan a la vez con
  `@Vector(32, f32)`.
- **Cobertura** (`coverage`, `src/render/nube.zig:389-403`): `popcount` de las 32 palabras del píxel
  dividido entre `32 × bits` (hasta 2048 muestras por píxel).
- **El tramo u11** (commit `61a5d42`): en `emitRows`, `@min(cov.len, w − x)` con `cov.len = 1024`
  conocido en compilación hacía que Zig estrechara el tipo del resultado a `u11`, y `n · SUB` ya no
  cabía (fallo en ReleaseSafe en la CI de Mac). Se fija el tipo `usize` explícitamente
  (`src/render/nube.zig:411`).

`nube.fill` (`src/render/nube.zig:418-452`) solo se intenta con ≥ 4000 verbos, regla no cero, sin
sobremuestreo, sin recorte convexo, color liso y región ≤ 4 M px (`MAX_AREA`)
(`src/render/interp.zig:5097`). Reparte en bandas de 16 filas con un búfer `u64` por banda.

## Decisiones de diseño y tradeoffs

### D1. Cobertura por área exacta en lugar de supermuestreo

- **Qué**: acumulador de área con signo en `f32` (sección 5), una pasada por arista, sin muestras.
- **Alternativas**: supermuestreo (N×N muestras por píxel, como `fillCenter` con `ss > 1`);
  rasterizadores de muestras dispersas (16 muestras con patrón tipo MSAA); escáner con lista de
  aristas activas y cálculo de área por trapecio.
- **Por qué**: calidad analítica en bordes (256 niveles reales), coste O(longitud de las aristas
  en filas + área), independiente de la resolución de muestreo, y muy vectorizable en la suma
  prefija. Es el estándar de los rasterizadores de fuentes.
- **Coste**: la regla se aplica a la media del giro, no a cada punto: es inexacta donde varios
  bordes caen en el mismo píxel (solapes dentro de un relleno, autointersecciones, par-impar con
  bordes cruzados en el píxel). Eso obligó a añadir `solape.zig`, `nube.zig` y `toTrapezoids`, cada
  uno con su heurística de activación. Memoria O(ancho × alto de la región) por relleno (mitigada
  con memoria por hilo reutilizada).

### D2. Coma flotante (`f32` en aristas, `f64` en geometría) y no coma fija

- **Qué**: geometría y matrices en `f64`; aristas de dispositivo y acumulador en `f32`;
  recorte previo a ±1e7.
- **Alternativas**: coma fija 24.8 o 26.6 (FreeType clásico), que da resultados reproducibles y
  sumas exactas.
- **Por qué**: rango dinámico (PDFs con escalas de 1e-6 a 1e30), sin overflow, código más simple, y
  las CPU actuales vectorizan `f32` igual de bien.
- **Coste**: la precisión depende de la distancia al origen (ulp ~1 px cerca de 1e7); las sumas no
  son asociativas, así que **el orden de las operaciones forma parte del resultado**. Eso explica
  todo el cuidado posterior en "mismas cuentas, mismo orden" para que el reparto en hilos no cambie
  píxeles (D7).

### D3. Trazo como unión de piezas solapadas rellenas con no cero

- **Qué**: un cuadrilátero por segmento, una cuña por unión, remates; todos orientados igual y
  rellenados con la regla no cero.
- **Alternativas**: generar el contorno exterior exacto del trazo (offset de curvas y resolución de
  autointersecciones, como Skia o Cairo); aplanar el trazo en el espacio de dispositivo.
- **Por qué**: muy robusto (no hay que resolver intersecciones ni casos degenerados del offset),
  simple, correcto con CTM anisótropas porque se construye en espacio de usuario.
- **Coste**: las piezas se pisan dentro de los píxeles de las esquinas y la suma de áreas
  sobreestima ligeramente la cobertura en esos bordes (el acumulador "confunde" piezas del mismo
  sentido que se solapan, `src/render/raster.zig:129-132`). Más aristas que un contorno limpio. El
  propio `strokeTiny` reconoce el problema al acotar el área por la caja
  (`src/render/interp.zig:5482-5483`).

### D4. Guiones diminutos como tono medio y no como geometría

- **Qué**: si el periodo del patrón es menor que un píxel, trazo continuo con alfa × fracción de
  tinta, muestreado por centro.
- **Alternativas**: generar todos los guiones (millones de polígonos diminutos que el acumulador
  sumaría con errores de solape y que en 8 bits se redondean).
- **Por qué**: el ojo solo ve la media; es O(longitud) en lugar de O(guiones).
- **Coste**: se pierde el patrón espacial (moiré real o "batidos" que un rasterizador de referencia
  sí mostraría). La fórmula con remates supone remates que invaden medio ancho cada hueco y no
  considera la forma exacta del remate redondo (lo trata como el cuadrado).

### D5. Trazos subpíxel por tinta en vez de por polígonos

- **Qué**: `thinStroke` deposita ancho × longitud por muestras cada medio píxel; esa tinta es la
  cobertura, salvo en los trazados enormes, donde se estima con `1 − exp(−tinta)`; `strokeTiny` manda
  el área a una cola de 16 bits.
- **Alternativas**: engordar el trazo a un mínimo (p. ej. 1 px, lo que hacen muchos visores);
  rasterizar el polígono del trazo con área exacta.
- **Por qué**: lo primero oscurece los dibujos muy reducidos (miles de líneas finas sumadas); lo
  segundo es caro y, en 8 bits, cada trazo de milésimas de píxel se redondea a 0.
- **Coste**: donde el trazado se pisa, la tinta se cuenta dos veces: un trazo fino que se repite a sí
  mismo sale más oscuro. En los enormes, `1 − exp(−v)` supone solapes al azar y aclara un poco lo que no
  se pisa. Las muestras cada medio píxel introducen un pequeño error de reparto entre píxeles vecinos.

### D6. Recortes: caja + semiplanos + máscara u8, y `Onion` como caso especial

- **Qué**: `clip_box` siempre; semiplanos para rectángulos de formularios y mosaicos; máscara u8
  para formas; `Onion` con 4×4 subpíxeles para cadenas de recortes que encogen.
- **Alternativas**: máscara de recorte de alta precisión siempre (u16 o `f32`); recorte geométrico
  exacto de polígonos (Sutherland-Hodgman/Vatti) intersectando trazados; pila de máscaras con
  composición diferida.
- **Por qué**: el caso común (rectángulos) no paga ninguna máscara; los semiplanos son exactos y
  se calculan en usuario. La máscara u8 es barata y suficiente para uno o pocos recortes.
- **Coste**: cada intersección de máscaras u8 redondea y multiplica coberturas parciales (los bordes
  se oscurecen y se encogen exponencialmente con muchos recortes anidados). `Onion` lo resuelve
  pero solo en condiciones estrechas (rellenos lisos opacos que cubren todo el recorte, sin
  transparencia, sin sobremuestreo…), y su resolución de borde es 4×4 = 16 niveles, frente a 256
  del acumulador. `flushCvx` y los recortes de mosaico usan muestreo por centro: sin costuras, pero
  con bordes dentados.

### D7. Determinismo frente al número de hilos

- **Qué**: bandas de altura fija (16 o 32) independientes de los hilos; `fillRows` recorre cada
  arista entera con las mismas cuentas; `thinStroke`, `bigpath` y `nube` suman "lo mismo y en el
  mismo orden" en cada píxel.
- **Alternativas**: repartir por hilo con trozos de tamaño variable y aceptar diferencias de
  redondeo; acumular en enteros.
- **Por qué**: imágenes idénticas bit a bit entre ejecuciones y máquinas (lo exigen las pruebas de
  la CI y la comparación en la arena; commits `3d15d7b`, `a530792`, `d7b9076`: "el resultado ya no
  depende del número de hilos").
- **Coste**: trabajo repetido (cada banda recorre todas las aristas, o se construyen índices por
  banda), y reglas sutiles que cualquier cambio debe respetar. Dos ejemplos corregidos en la 0.1.7
  (commit 0b0064d): las bandas de `raster.fill` recortaban cada arista a sus filas en `f32`, y el alto
  de las del `Onion` dependía de los hilos (ahora, solo del de la máscara, `src/render/recorte.zig:439`).
  Los bloques con acumuladores propios de `bigpath` y la suma por bandas no son idénticos entre sí (la
  prueba los compara con tolerancia 1e-4, `src/render/bigpath.zig:1700`), aunque cada modo, por
  separado, es determinista.

### D8. Trazados gigantes en flujo con decisión temprana

- **Qué**: sacar bloques a partir de 32 768 puntos y acumular trazo y relleno a la vez antes de
  saber qué operador vendrá.
- **Alternativas**: guardar el trazado entero (lo que hace el modo `store`); rasterizar solo al
  pintar.
- **Por qué**: solapa la rasterización con la lectura del flujo y evita las copias por crecimiento
  de un array de decenas de MB. Commit `3d15d7b`: abismo a 1000 px de 378 a 342 ms.
- **Coste**: doble trabajo (tinta + área) cuando solo se usa uno; memoria de dos acumuladores del
  tamaño de la región (y hasta ~300 MB de bits si es nube); muchísima complejidad (estado que
  cruza bloques: subtrayecto abierto, punto actual, `has_seg/saw_zero` de los puntos de longitud
  cero); la decisión del primer bloque no se puede deshacer salvo con `wholePath`, que no sirve si
  ya se eligieron acumuladores. Fue fuente de fallos (commits `d5709f7`, `01af06f`: agujas perdidas
  al rehacer un bloque, bloque transformado dos veces).

### D9. Nubes por bits frente a modelos estadísticos

- **Qué**: unión exacta por muestreo (hasta 2048 muestras por píxel) para nubes de agujas; modo
  `solape` (16 líneas por fila) para el resto de rellenos con muchos bordes.
- **Alternativas**: `1 − exp(−área)` (lo que había); supermuestreo uniforme de todo el relleno;
  área exacta con resolución de solapes geométrica.
- **Por qué**: el modelo estadístico falla justamente en los casos reales (agujas casi paralelas,
  piezas repetidas). El muestreo de la geometría es exacto donde importa y, en `solape`, no pierde
  la exactitud del área donde no hay solapes.
- **Coste**: memoria y tiempo altos (por eso los límites de 4 M px y 4000 verbos), heurísticas de
  activación (90 % de agujas, `isThinCloud`, `piledUp`, `MAX_BACK`) que pueden equivocarse en
  contenidos intermedios, y solo regla no cero para `nube`. En regiones grandes (página a 4000 px)
  `nube.fill` no se usa y queda `solape`.

### D10. Muchos atajos especializados

- **Qué**: `fillTiny`, `queueSmallFill`, `rectCoverage`, `dotSplat`, `strokeTiny`, `regionCoverage`,
  `spanFull`, recorte por caja…
- **Por qué**: los PDFs patológicos de la arena (millones de objetos diminutos) hacen que el coste
  fijo por relleno domine; y la cuantización a 8 bits de objetos subpíxel exige acumular antes.
- **Coste**: cada atajo duplica parte de la semántica (remates, recorte, máscara) y puede divergir
  sutilmente del camino general. Por ejemplo `fillTiny` pinta la tinta del polígono en su centroide
  con pesos bilineales: el área es exacta, la posición se difumina en 2×2 píxeles.

## Límites conocidos / robustez

- **Solapes dentro de un píxel** en rellenos ordinarios (pocas piezas): ni `solape` ni `nube` se
  activan (umbral de 1000 subtrayectos / 4000 aristas); la cobertura se sobreestima en los píxeles
  donde dos bordes de piezas que se pisan coinciden. Afecta a esquinas de trazos gruesos.
- **Par-impar con bordes cruzados en el mismo píxel**: la onda triangular sobre la media del giro
  no es la media de la regla aplicada a cada punto.
- **Costuras entre rellenos adyacentes** con suavizado: no hay solución general fuera de los casos
  de la sección 9.3.
- **Coordenadas**: no finitas → tramo descartado (`src/render/raster.zig:257`), y si falta un tramo
  de un polígono la fila se rellena hasta la última arista tocada; enormes → recorte a ±1e7 con
  giro conservado; `IRect` saturado a ±2²⁴; `thinStroke` limita a 10⁶ muestras por tramo
  (`src/render/raster.zig:1580`); `nube` rechaza piezas fuera de ±1e7
  (`src/render/nube.zig:140`, `180`); `bigpath` solo usa acumuladores propios dentro de ±1e7.
- **Matriz singular o no finita**: `strokePath` no dibuja nada (`src/render/raster.zig:1013-1014`);
  `rectPlanes` devuelve `null` y se recurre a máscara; `rectCoverage` devuelve `partial`.
- **Curvas extremas**: tope de 500 tramos por cúbica; los trazos subpíxel, 256.
- **Patrones de guiones degenerados**: > 2 000 000 cortes se abandonan (el resto del trazo no se
  dibuja). Los periodos que caen fuera de la vista se saltan y no cuentan.
- **Memoria**: `nube` en `bigpath` puede reservar ~300 MB; `Onion` 10 bytes por píxel de la máscara
  (≤ 16 M px); el acumulador de área, 4·(w+2)·h bytes por relleno (por bandas si es grande).
- **OOM**: los caminos paralelos marcan un `failed` atómico y devuelven `error.OutOfMemory`;
  `Onion` tiene pruebas específicas de propagación sin fugas (`src/render/recorte.zig:1145-1199`).

## Rendimiento

Resumen de dónde se reparte trabajo y con qué granularidad:

| Camino | Condición | Reparto |
|---|---|---|
| `raster.fill` normal | > 20 000 aristas, h ≥ 64, > 1 hilo | bandas de 32 filas con `fillRows` (exacto) |
| `fillWith` `par_big` | zona ≥ 2¹⁷ px, ≤ 256 aristas, área real grande | bandas de 32 filas (`raster.fill` por banda) |
| `fillWith` `par_many` | > 256 aristas, zona ≥ 2¹⁶ px y ≥ 64 px por arista | bandas de 16 filas con `fillRows` (exacto) |
| `solape.fill` | `isThinCloud` | bandas de 16 filas, aristas indexadas por banda |
| `nube.fill` | nube, ≤ 4 M px | bandas de 16 filas, búfer `u64` por banda |
| `thinStroke` | ≥ 16 384 verbos, h ≥ 32 | trozos de 512 verbos × bandas de 16 filas |
| `bigpath` | ≥ 32 768 puntos | hilo propio + rondas: bandas de 8 (trazo), 32 (área/agujas) |
| `Onion` | recortes encadenados | lotes en `Async`, aplanado en paralelo, bandas `forEachWorker` |

(`src/render/raster.zig:565`, `src/render/interp.zig:6744-6778`, `src/render/solape.zig:43-85`,
`src/render/nube.zig:428-451`, `src/render/raster.zig:1432`, `src/render/recorte.zig:751-767`.)

Otras claves de rendimiento:

- **Memoria de trabajo por hilo reutilizada** (`tl_scratch`) en vez de búferes por banda: evita
  fallos de página (commit `a530792`, ~4 ms en un fondo de página a 4000 px).
- **`spanFull`**: los interiores opacos son `memset` de palabras de 32 bits.
- **Pila antes que montón** en rellenos pequeños (`StackFallbackAllocator` de 16 KB en
  `fillCenter`, 8 KB en `fillWith`; arrays fijos en `fillCenterSmall`).
- **SIMD explícito** solo donde compensa: `nube.add` (`@Vector(32, f32)` para las 32 líneas de una
  fila), `nube.coverage` (`@popCount` y `@reduce` sobre 32 palabras), la caja y la prueba de NaN de
  `tileBlock` (`@Vector(2, f64)`). El resto (suma prefija, `Mask.apply`, composición) confía en la
  autovectorización del compilador sobre bucles simples. `trig.vtrig` es vectorial pero pertenece a
  las funciones PostScript.
- Inversos precalculados de 1..16 para el número de muestras de segmentos cortos en `TileKernel`
  (`src/render/bigpath.zig:1326-1333`); camino especial para aristas verticales
  (`src/render/bigpath.zig:1445-1467`).

Cifras publicadas en los commits: abismo a 1000 px, 378 → 342 ms con todos los núcleos (`3d15d7b`).
No hay en el repositorio una medición aislada del rasterizador.

## Opciones y variables de entorno

No hay opciones específicas del rasterizador; influyen estas variables generales:

| Variable | Efecto en este ámbito |
|---|---|
| `ZPDF_THREADS=n` | Número de hilos del pool (`src/platform.zig:218-226`). Con 1 se desactivan todos los repartos por bandas (y, ver D7, `raster.fill` grande cambia de camino). |
| `ZPDF_PROF` | Activa `raster.stat_on` (contadores de `fillCenter`), los tiempos por categoría (`profAdd`: 4 relleno, 5 máscara, 6 trazo, 8 cvx) y la línea "bigpath …: espera / preparar / bandas" al pintar un trazado gigante (`src/render/interp.zig:832-848`, `5261`). |
| `ZPDF_DEBUG` | Mensajes `dbg`: "fill lento N ms: aristas, región, modo" (> 2 ms, `src/render/interp.zig:6784`), "path gigante: el estado gráfico cambió al construirlo". |
| `ZPDF_NODEFER` | Desactiva el aplazamiento de rellenos y, con él, el reparto `par_big`/`par_many` de `fillWith` (`src/render/interp.zig:6750`). |
| `ZPDF_NOSS` | Sin sobremuestreo de mosaicos (menos uso del modo `center`). |
| `ZPDF_NOREC`, `ZPDF_AVGK` | Grabación de copias de mosaico y umbral de color medio de celda (afectan a si se llega a `toTrapezoids`). Ver [07-funciones-sombreados.md](07-funciones-sombreados.md). |

Constantes ajustables en el código (no expuestas): `FLAT_TOL`, `SPILL_PTS`, `CHEAP_PX`, `nube.SUB`,
`nube.MAX_AREA`, `solape.SUB`, umbrales de `isThinCloud`, `thinLimit`, `MAX_CLIP_EDGES`.

## Cómo depurar / puntos de extensión

**Depurar un relleno mal pintado**

1. Con `ZPDF_DEBUG` se ve el modo elegido para los rellenos lentos. Para los demás, el modo lo
   decide `fillWith` en una línea (`src/render/interp.zig:6687`): `center` si hay sobremuestreo o
   guiones subpíxel, `solape` si `isThinCloud`, `normal` en otro caso.
2. Comparar con un hilo (`ZPDF_THREADS=1`): si cambia, el problema está en un reparto por bandas
   (estado que cruza bandas o bloques, orden de sumas).
3. Para trazados gigantes, el modo (`eager`/`store`) sale en la línea de `ZPDF_PROF`. Las pruebas
   de `bigpath` comparan acumuladores propios contra bandas (`no_tiles`,
   `src/render/bigpath.zig:1653-1756`): es la plantilla para reproducir un fallo.
4. Las pruebas unitarias son la mejor documentación ejecutable de los casos límite:
   `zig build test` cubre longitud cero (ISO 8.4.3.3), guiones de longitud 0, diminutos y fuera de la
   vista, un relleno de 30 000 aristas igual por bandas que de una vez, la tinta de un trazo fino suelto,
   `clipHalfPlanes`, solape exacto sin solapes, nubes con figuras, agujeros y puentes, y OOM en
   `Onion`.

**Sumideros**: cualquier tipo con `span(y: i32, x0: i32, cov: []const f32)` sirve. Opcionalmente
`canFull()` + `spanFull(y, x0, n)` para tramos de cobertura 1 (solo se usa si además el sumidero
tiene campo `dst`, por el dither), y la declaración `raw` para pedir el área con signo sin regla
(`fillRows`, usado por `solape.AreaSink`). Deben ser seguros entre hilos si el relleno se reparte
(cada fila la escribe un solo hilo).

**Añadir un modo de cobertura**: ampliar `CovMode` (`src/render/raster.zig:541-543`), despachar en
`raster.fill` y decidir en `fillWith` y `clipEdges` (los dos sitios que eligen modo). Respetar las
bandas de altura fija si se reparte.

**Cambiar la construcción de trazos**: `Stroker` es autocontenido; mantener la orientación positiva
en dispositivo de cada pieza (`emitPoly`) y el factor de tinta de `strokePath`, que el llamante usa
para el alfa y para `center_mode`. Hay copias de semántica de remates en `strokeTiny`, `dotSplat`,
`ThinAcc.dotIn` y `TileKernel.endSub` que habría que mantener coherentes.

**Invariantes a no romper**

- Las aristas horizontales no se guardan; las estadísticas de `Edges` (área, perímetro,
  subtrayectos) alimentan heurísticas.
- En `bigpath`, cada píxel debe recibir las mismas sumas en el mismo orden que con el trazado
  entero; los bloques con acumuladores propios se suman antes que los de bandas de la misma ronda.
- En `nube`, el lado común de dos piezas debe calcularse desde su extremo superior para que dé
  los mismos cruces en las dos.

## Glosario breve

- **Acumulador de área**: matriz `f32` donde cada arista suma su altura con signo repartida entre
  dos celdas; su suma prefija por filas es la cobertura con signo.
- **Índice de giro (winding)**: número de vueltas del contorno alrededor de un punto, con signo.
- **Regla no cero / par-impar**: dentro si el giro ≠ 0 / si es impar.
- **Cobertura**: fracción del píxel tapada, en `[0, 1]`.
- **Banda**: grupo fijo de filas (8, 16, 32 o 64) que procesa una tarea.
- **Aguja**: pieza convexa de menos de medio píxel de ancho y alargada (o triángulo < 1 px).
- **Nube**: trazado en el que ≥ 90 % de las piezas son agujas.
- **Splat / cola de tinta**: depósito de un área de tinta en 2×2 píxeles con pesos bilineales,
  compuesto por lotes (acumulador de 16 bits para trazos y puntos subpíxel).
- **Conflation artifact / costura**: borde visible entre dos rellenos adyacentes porque sus
  coberturas parciales se componen como transparencias.
- **Onion ("cebolla")**: recortes que solo encogen, llevados con 4×4 subpíxeles por píxel.
- **`clip_box`**: caja entera de recorte, siempre presente en el estado gráfico.
- **`Cvx`**: recorte convexo pendiente como lista de semiplanos.
