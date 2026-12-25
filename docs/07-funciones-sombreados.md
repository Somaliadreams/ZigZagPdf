# 07 · Funciones, JIT, sombreados y patrones

## Propósito y alcance

Este capítulo describe cómo zpdf evalúa las **funciones PDF** (tipos 0, 2, 3 y 4), cómo
**compila** las funciones PostScript de tipo 4 a un núcleo vectorial y, cuando la plataforma lo
permite, a **código máquina** (JIT x86-64 AVX y AArch64 NEON), cómo se pintan los **sombreados**
(tipos 1 a 7) y cómo se implementan los **patrones de mosaico** (PatternType 1). También cubre las
herramientas específicas del JIT: `src/dbg_psc.zig`, `ci/jitprobe.zig` y el arnés
`tools/a64test/*`.

Queda fuera (y se enlaza por nombre):

- Cómo se resuelven objetos y flujos del PDF: [02-documento.md](02-documento.md).
- Cómo el intérprete de contenidos llega a `sh`, a un relleno con patrón o a un trazo con patrón, y
  cómo se compone el resultado: [03-interprete.md](03-interprete.md). Aquí se explica la implementación del mosaico
  que el intérprete invoca.
- Rasterización de paths, aristas, cobertura y rellenos aplazados: [04-rasterizacion.md](04-rasterizacion.md).
- Espacios de color (Separation/DeviceN usan funciones para su transformación de tinta):
  [06-imagenes-color.md](06-imagenes-color.md).
- La integración continua en general: [09-pruebas-ci.md](09-pruebas-ci.md) (aquí solo el arnés del JIT AArch64).

Una idea guía recorre todo el capítulo: **el intérprete de PostScript (`ps.zig`) es la referencia
y todas las rutas rápidas (compilador vectorial, JIT, motores por lotes) deben dar el mismo
resultado bit a bit**. Casi todas las decisiones de diseño de `psc.zig`, `jit.zig` y
`jit_a64.zig` se explican por ese contrato.

## Mapa de ficheros

| Fichero | Líneas | Responsabilidad |
|---|---:|---|
| `src/render/function.zig` | 290 | Carga y evaluación de funciones tipo 0, 2, 3 y 4; evaluación en lote |
| `src/render/ps.zig` | 612 | Análisis de la calculadora PostScript a código lineal con saltos; intérprete de referencia; semántica escalar de cada operador (`op1`, `op2`) |
| `src/render/psc.zig` | 5205 | Compilador de tipo 4: ejecución simbólica a grafo, forma canónica, detección de bucles y ciclos, núcleos de registros, motores vectoriales (8/16/256/1024 carriles), cadenas modulares i16/i32, autocomprobaciones del JIT |
| `src/render/psc_nan.zig` | 315 | Demostración por intervalos de que ciertas comparaciones nunca ven un NaN (permite reescrituras como `not (a >= b)` → `a < b`) |
| `src/render/trig.zig` | 62 | `sin`/`cos` en grados con un polinomio común al escalar, al vectorial y a los dos JIT |
| `src/render/jit.zig` | 1460 | Ensamblador y generador x86-64 AVX/AVX2 (solo Windows); fachada común que despacha a AArch64 |
| `src/render/jit_a64.zig` | 1626 | Generador AArch64 NEON (macOS y Linux), memoria ejecutable (W^X, `MAP_JIT`, caché de instrucciones) |
| `src/render/shading.zig` | 1975 | Sombreados tipo 1–7: carga, LUT, evaluación por píxel, mallas, retículas grandes leídas al vuelo |
| `src/render/pattern.zig` | 190 | Patrón de mosaico: carga, alcance de copias vecinas, textura de un periodo y su caché |
| `src/render/interp.zig` (parte) | ~1000 de 9000 | Estrategias de dibujo del mosaico (`fillTiling`, `fillTilingSS`, `tileAverage`…) y `paintShading` |
| `src/platform.zig` (parte) | 15 | Memoria ejecutable en Windows (`VirtualAlloc`/`VirtualProtect`) |
| `src/dbg_psc.zig` | 36 | Herramienta `dbg-psc`: compila un `.ps` y mide un lote de 1M de puntos |
| `ci/jitprobe.zig` | 25 | Diagnóstico de `MAP_JIT` y W^X por hilo en macOS ARM64 (CI) |
| `tools/a64test/*` | ~2000 | Arnés del JIT AArch64: emulador propio, desensamblador, contraste con el ensamblador de LLVM y ELF sin sistema operativo para QEMU |

## Cómo funciona

### 1. Funciones PDF (`function.zig`)

#### 1.1 Representación y carga

`Function` (`src/render/function.zig:11`) guarda `m` entradas, `n` salidas (como mucho
`MAX_IO = 32`), el dominio, el rango opcional y una unión con los cuatro tipos. La carga
(`load`, `:159` → `loadN`, `:168`):

- Ordena cada par `[mín, máx]` de `/Domain` y `/Range` y sustituye NaN (`sortPairs`, `:147`),
  porque `std.math.clamp` exige intervalos bien formados.
- Limita el anidamiento de tipo 3 a profundidad 8 y el **total de funciones cargadas por una
  raíz** a `MAX_FNS = 65536` (`:166`). `loadN` no memoriza subfunciones repetidas, así que un
  DAG de tipo 3 que reutiliza la misma función en cada nivel se expandiría exponencialmente; el
  tope lo corta (commit 7cd9e57, "Robustez: topes y comprobaciones con ficheros malintencionados").
- La caché está fuera, en el `Renderer`: `getFunction` (`src/render/interp.zig:1570`) indexa por
  número de objeto, marca con `null` antes de cargar (corta ciclos) y reserva en la arena del
  `Renderer`, que vive lo que el documento. Los espacios Separation/DeviceN cargan su función con
  su propio asignador (`src/render/color.zig:424`).

#### 1.2 Evaluación común

`eval` (`:31`) admite un `out` más corto que `n` (escribe solo lo que cabe: la `/TR` de una
máscara espera una salida aunque el fichero declare más). `evalFull` (`:38`):

1. Recorta cada entrada al dominio; un NaN pasa a ser el mínimo del dominio.
2. Evalúa según el tipo.
3. Recorta cada salida a `/Range` si existe (por puntero: el opcional ocupa 520 bytes y copiarlo
   en cada punto se notaba).

#### 1.3 Tipo 0 (muestreada)

- Carga (`:219`): exige `/Range` y `/Size`; cada dimensión se acota a `[1, 2^20]` y el total de
  muestras a `2^26`; `BitsPerSample` en `[1, 32]`. El flujo se descomprime (máximo 256 MB) y
  **todas las muestras se normalizan una vez a `f32` en `[0, 1]`**, leyendo bit a bit en orden
  big-endian. `/Encode` por defecto `[0, Size-1]`, `/Decode` por defecto el rango.
- Evaluación (`evalSampled`, `:103`): interpolación **multilineal** sobre los `2^m` vértices
  vecinos (el bucle de esquinas se limita a `m ≤ 12`), saltándose las esquinas con peso nulo. La
  coordenada codificada se recorta a `[0, Size-1]` y un NaN pasa a 0.
- `/Order 3` (spline cúbica, opcional en la norma) **no se implementa**: siempre interpolación
  lineal.

#### 1.4 Tipo 2 (exponencial)

`C0 + t^N · (C1 − C0)` con `pow` solo si `N ≠ 1` (`:46`). `n` sale de la longitud de `C0`/`C1`
(por defecto 1). No hay protección especial para `t < 0` con `N` no entero (daría NaN, y después
pasa por el recorte de `/Range` si lo hay).

#### 1.5 Tipo 3 (por tramos, *stitching*)

Búsqueda lineal del tramo en `/Bounds`, reescalado con `/Encode` y llamada recursiva (`:51`).
Si la subfunción tiene menos salidas que la función, el resto se rellena con ceros. Valores por
defecto robustos: `Bounds` que faltan valen el extremo del dominio y `Encode` que falta vale
`[0 1]`.

#### 1.6 Tipo 4 (PostScript)

La carga (`:263`) analiza el programa con `ps.parse` y, a continuación, intenta compilarlo con
`psc.compileSegs(…, dom)`. Si la compilación falla por cualquier motivo, `compiled = null` y cada
evaluación usa el intérprete `ps.run` con una pila de 256 `f64` (`:65`). Con `ZPDF_DEBUG=1` se
imprimen los milisegundos de análisis y compilación.

#### 1.7 Evaluación en lote

`evalMany` (`:86`) solo aprovecha el lote en el tipo 4 compilado: entrega todos los puntos de
una vez a `Compiled.evalBatchDom`, que recorta al dominio al cargar las entradas. Los demás tipos
hacen un bucle de `eval`. Los sombreados tipo 1 son el principal cliente (§6.2).

#### 1.8 Cachés y tabulación

No hay una tabulación genérica de funciones. Lo que existe:

| Nivel | Dónde | Qué guarda |
|---|---|---|
| Objeto función | `Renderer.fns` (`interp.zig:1366`) | La función cargada (y compilada) por número de objeto, para todo el documento |
| Muestras tipo 0 | `function.zig:248` | `f32` normalizadas, no los bytes originales |
| LUT de sombreado | `shading.zig:184` | 1024 colores RGB por sombreado axial, radial o malla con función (§6.1) |
| Sufijo de tipo 4 | `psc.zig:2211` | Tabla por hilo de 4096 casillas: resultado del sufijo según el valor (bit a bit) de la única variable de la que depende |

### 2. Calculadora PostScript: análisis e intérprete (`ps.zig`)

#### 2.1 Del texto a código lineal

`parse` (`src/render/ps.zig:85`) convierte el programa a un vector de `Ins { op, val, end }`
(`:60`) con saltos absolutos:

```
{ a } { b } ifelse   →   jz L1 ; a ; jmp L2 ; L1: b ; L2:
{ a } if             →   jz L1 ; a ; L1:
```

Detalles:

- Los bloques se emiten en su sitio con una casilla reservada delante; cuando llega `if`/`ifelse`
  esa casilla se convierte en `jz`/`jmp`. Un bloque que no acaba en `if`/`ifelse` se descarta
  (`dropPending`, `:299`) y, si hay bloques de más, solo se conservan los últimos (`keepLast`,
  `:307`).
- `true`/`false` se convierten en `push 1`/`push 0`: **todos los valores son `f64`** (no hay tipos
  entero, real y booleano separados).
- Los nombres de operador se reconocen con una tabla de **hash perfecto calculada en tiempo de
  compilación** (`op_tab`, `:340`) sobre el nombre empaquetado en un `u64`; con 8 bytes legibles se
  lee de una vez con máscara. Los números enteros cortos tienen una vía rápida; `16#FF` (radix) no
  se admite y es error de sintaxis (`parseNum`, `:369`).
- Hasta 256 bloques anidados (`MAX_DEPTH`, `:159`); `psc` recorre el código con la misma
  recursión, así que también es su tope (commit 7cd9e57).
- **Memo de tramos** (`Memo`, `:109`): los programas grandes de la "arena" repiten el mismo texto
  miles de veces (un paso de iteración por condicional). En el nivel superior, cada tramo que acaba
  en un `if`/`ifelse` se recuerda por un hash de sus primeros 32 bytes; si un tramo posterior tiene
  el mismo texto, se copia su código moviendo los destinos de salto, sin volver a analizarlo. El
  resultado son los `Program.segs` (`:80`): fin de cada tramo y una **clase** (mismo id = mismo
  texto), que `psc` reutiliza para no recalcular hashes.

#### 2.2 Intérprete de referencia

`run` (`:401`) ejecuta sobre una pila de `f64` y devuelve la altura final; la función toma las
`n` cimas (o ceros si no hay suficientes). La semántica de cada operador está en `op1`/`op2`
(`:499`, `:518`), compartida por intérprete, plegado de constantes y compilador "para que todas las
rutas den exactamente el mismo resultado".

Semántica de errores (no hay excepciones PostScript):

| Situación | Resultado |
|---|---|
| Pila vacía o llena en un operador | Se detiene la ejecución y se devuelve la altura actual |
| Más de 100 millones de instrucciones | Se detiene (`:410`) |
| `div` por 0, `idiv`/`mod` con divisor truncado 0 | 0 |
| `ln`/`log` de x ≤ 0 | −∞ |
| `sqrt` de negativo | `sqrt(max(0, x))` = 0 |
| `exp` | `pow(a, b)` (puede dar NaN) |
| `and`/`or`/`xor`/`bitshift`/`not` sobre no enteros | Se truncan con `toInt` (`:490`): NaN → 0, satura a i64 |
| `sin`/`cos` | En grados con el polinomio de `trig.zig` (no `libm`, salvo \|a\| ≥ 2^45) |
| `atan` | En grados, en `[0, 360)` |

### 3. Compilador de tipo 4 (`psc.zig`)

#### 3.1 Visión general

```mermaid
flowchart TD
  P["ps.Program: código + segs"] --> NAN["psc_nan.analyze<br/>qué tramos no ven NaN"]
  P --> CLS["Clases de tramo<br/>ejecución simbólica por tramo<br/>firma = grafo de salidas"]
  NAN --> CLS
  CLS --> SP["Rachas repetidas<br/>p ≤ 8 tramos, ≥ 4 repeticiones"]
  SP -->|ninguna| ONE["Grafo del programa entero"]
  ONE --> MOD{¿cadena modular?}
  MOD -->|sí| MC["ModChain i16/i32<br/>+ JIT opcional"]
  MOD -->|no| PRE1["prefijo = programa<br/>sufijo = identidad"]
  SP -->|hay bucles| PH["prefijo · fases (bucles + código intermedio) · sufijo"]
  PH --> AN["núcleo / contadores<br/>analyzeStep"]
  AN --> LOOP{¿bucle nativo?}
  LOOP -->|sí| NL["runLoop W=8 + JIT de bucle"]
  LOOP -->|no| BT{¿motor por lotes?}
  BT -->|sí| BA["Batch NB=256 + JIT de paso opcional"]
  BT -->|no| WL["runLoop WIDE=16 portátil"]
```

El comentario de cabecera (`src/render/psc.zig:1-20`) resume las cuatro etapas. El resultado es
**bit a bit el del intérprete**, con una única excepción documentada: el signo de una salida que
vale cero cuando el programa escribe `-(a - b)` y no puede distinguir `+0` de `−0` (§3.3).

#### 3.2 Ejecución simbólica a un grafo

`Builder` (`:70`) ejecuta el código con una pila de **identificadores de nodo** en vez de números.
Cada nodo es `input`, `konst`, `un`, `bin` o `sel` (`:38`). Propiedades:

- **Hash-consing** (`intern`, `:83`): dos nodos con los mismos operandos y la misma constante (bit
  a bit) son el mismo id. Tope `MAX_NODES = 4 M` (`:33`).
- **Plegado de constantes** con la misma `ps.op1/op2` que el intérprete.
- **Desaparecen las operaciones de pila**: `dup`, `exch`, `pop`, `copy`, `index` y `roll` solo
  mueven ids. `copy`, `index` y `roll` exigen que su operando sea una constante tras el plegado
  (`stackOperand`, `:251`); si depende de las entradas, la compilación falla.
- **Condicionales** (`exec`, `:258`): si la condición es constante se ejecuta solo una rama; si
  no, se ejecutan las dos sobre copias de la pila y cada casilla se funde con `sel(cond, a, b)`.
  Las dos ramas deben dejar la misma altura de pila; si no, `error.Unsupported`.
- **Forma canónica** (`un`, `:107`; `bin`, `:174`; `sel`, `:237`), para que dos maneras de
  escribir la misma cuenta den el mismo nodo (commit 4185022):

| Reescritura | Condición |
|---|---|
| `gt`/`ge` → `lt`/`le` con operandos cambiados | Siempre (exacta) |
| `x − c` → `x + (−c)`; `x − (−q)` → `x + q` | Siempre |
| `x / 2^k` → `x · 2^−k` | Divisor normal potencia de dos con inverso normal |
| `x · 1` → `x`; `x · −1` → `−x`; signos fuera de productos | Siempre |
| `x + x` → `2x`; `\|x\|·\|x\|` → `x·x`; `\|−x\|` → `\|x\|` | Siempre |
| Operandos de `add`, `mul`, `eq`, `ne`, `and`, `or`, `xor` ordenados por id | Siempre |
| `−(x − y)` → `y − x`; `x + 0` → `x` | Solo si el signo del cero no puede verse (`Zeros`) |
| `not (a < b)` → `b <= a`; `sel(a <= b, t, e)` → `sel(b < a, e, t)` | Solo si `psc_nan` demuestra que no hay NaN |
| `sel(not c, t, e)` → `sel(c, e, t)`; `sel(ne …)` → `sel(eq …)` cambiando ramas | Siempre (con `c` booleano) |

#### 3.3 Ceros con signo y NaN

- `Zeros` (`:56`): todas las operaciones de `op1`/`op2` dan lo mismo (como mucho un cero de otro
  signo) con `+0` y `−0`, **salvo `atan` y `exp`**. Si el programa no contiene ninguna de las dos,
  las identidades que solo cambian el signo de un cero se permiten.
- `psc_nan.zig` decide, por clase de tramo, si **todas** sus comparaciones se hacen con operandos
  finitos (`analyze`, `src/render/psc_nan.zig:30`). Recorre los tramos propagando intervalos
  (`psc.rangeOf`, que usa las mismas operaciones `f64`: el redondeo es monótono, así que los
  extremos acotan de verdad). Dos técnicas lo hacen viable:
  - **Ensanchamiento**: si un extremo crece más de 12 veces seguidas, salta a una cota fija
    (1e6, 1e15, 1e100 o ∞) (`:116-128`); un tramo ya comprobado con el mismo intervalo de entrada
    no se repite, así que miles de pasos con pocas formas cuestan lo que esas formas.
  - **Ramas con su condición**: en cada rama de una selección se usa lo que dice la condición
    (con `x·x + y·y < 4`, `|x| ≤ 2`), con holgura relativa de 1e-12 al deshacer un redondeo. Sin
    eso, el cuadrado de un paso alimentaría al siguiente y la cota iría a infinito.
  Topes: 512 nodos por tramo, 4 selecciones anidadas, 4096 evaluaciones. Ante la duda, `false`
  (siempre es correcto no reescribir).

#### 3.4 Tramos, clases y bucles

`compileSegs` (`:3508`):

1. **Límites**: tras cada condicional del nivel superior (los de `ps.parse` si cuadran; si no, se
   recorre el código; un `jmp` suelto es `Unsupported`).
2. **Clases**: cada tramo se ejecuta simbólicamente con entradas simbólicas de la altura actual;
   la firma es `[altura, ids de salida…]`. Dos tramos con la misma firma son **la misma función**.
   Se memoriza por (clase de `ps.parse`, altura) y, si no, por un hash del código con saltos
   relativos (`segHash`), para no reejecutar tramos de texto idéntico.
3. **Rachas** (`:3632`): de izquierda a derecha, para cada tramo se busca el bloque de `p ≤ 8`
   tramos consecutivos (con la misma altura de pila a la entrada y a la salida) que más tramos
   cubre repitiéndose; con `≥ 4` repeticiones es un bucle. Así "400 pasos A y luego 9600 pasos
   A + trampa" da dos bucles. Como mucho 16 fases (`MAX_PHASES`); sobran las que menos cubren.
4. Se construyen **prefijo** (hasta el primer bucle), cada **fase** (`Phase`, `:1431`: paso,
   repeticiones, código intermedio `glue` hasta la siguiente) y **sufijo** (del último bucle al
   final).

#### 3.5 Núcleo, contadores y saltos de ciclo

`analyzeStep` (`:3817`) divide las variables del paso:

- **Contadores**: `v' = v + t(núcleo)` (un `add` de sí misma con algo que no depende de ella,
  posiblemente dentro de selecciones) — `isTranslation` (`:3858`).
- **Núcleo**: el resto y todo aquello de lo que dependen (cierre por dependencias, máximo 32
  variables para detectar ciclos, `MAX_CORE`).

En ejecución, si el estado del núcleo **se repite exactamente (bit a bit)**, el futuro del
núcleo es periódico y el resto de pasos se calcula de golpe: los contadores avanzan
`q · (incremento de un periodo)`, **solo si todos los valores son enteros y menores que 2^52**
(exactos en `f64`) — `finishLane` (`:1819`), `Batch.jump` (`:3169`). La detección combina:

- **Brent** (potencias de dos) para periodos largos.
- Una **segunda tortuga de ventana fija** (`WIN2 = 64`, `WINB = 64` en lotes): las órbitas que
  convergen acaban en ciclos de redondeo de periodo 2..50 tras cientos de pasos, y Brent tardaría
  hasta el doble de los pasos ya dados en verlos.
- **Punto fijo**: si un paso no cambia ningún bit (lo normal tras "escapar" en un fractal), ya no
  cambiará nada.
- **Máscaras de "sin cambios"** generadas por el propio JIT de bucle (§4.2).

Este diseño apunta claramente a funciones de "tiempo de escape" (Mandelbrot y similares: las
pruebas usan exactamente esos pasos, `psc.zig:4790-4870`).

#### 3.6 Código de registros

`buildKernelOpt` (`:784`) recorre los nodos alcanzables desde las salidas en orden topológico (el
orden de creación ya lo es), asigna a cada valor un **registro virtual** y lo libera en su último
uso. Entradas y constantes tienen registros fijos. El resultado es un `Kernel` (`:503`):
instrucciones `KIns {kind, op, d, a, b, c}`, constantes, registros de salida y, opcionalmente,
código nativo.

`Kernel.run` (`:538`) ejecuta el código sobre vectores `@Vector(L, f64)`; con `L == 8` y código
nativo, llama al JIT. Las operaciones enteras (`mod`, `and`, `or`, `xor`) tienen versiones
vectoriales exactas con comprobación de rango (`vmod` `:423`, `vbits` `:452`): si algún carril se
sale del tramo exacto (2^53, o 2^51 para los trucos de bits) **todo el vector** cae a la vía escalar
de `ps.op2`. `sin`/`cos` usan `trig.vtrig`.

#### 3.7 Motores de ejecución

| Motor | Carriles | Cuándo | Código |
|---|---:|---|---|
| `Kernel.run` (prefijo, sufijo, glue, paso) | 8 (`W`) | Siempre disponible | `:538` |
| Kernel nativo (`jit.compile`) | 8 | JIT activo, núcleo sin `sin`/`cos`, < `max_native` instrucciones | `:888` |
| Motor en línea (`runLine`) | 1024 (`LNB`) | Núcleo sin bucle de ≥ 256 instrucciones sin nativo y ≤ 256 registros vivos; calcula en **carriles i32** lo que demuestra entero | `:1377`, `:1121` |
| `runLoop` con bucle nativo | 8 | El paso se tradujo con `compileRegLoop`/`compileLoop` | `:1880` |
| `runLoop` portátil | 16 (`WIDE`) | Sin bucle nativo ni lotes (con más carriles, cada instrucción interpretada hace más trabajo) | `:2290` |
| Motor por lotes (`Batch`) | 256 (`NB`) | Sin bucle nativo, con reparto núcleo/contadores completo (`batchOk`, `:2343`); JIT de paso opcional | `:2887` |
| `ModChain` | 64 píxeles por llamada nativa (i16) | Cadena modular reconocida (§3.9) | `:3896` |

Detalles relevantes:

- **Motor en línea**: con miles de instrucciones, el coste de despachar y leer el código (que
  puede ocupar megas) domina. Aplicar cada instrucción a 1024 puntos antes de pasar a la siguiente
  lee el código una vez cada 1024 puntos en vez de cada 8. Con el dominio de las entradas,
  `rangeOf` (`:972`) demuestra qué valores son enteros que caben en i32 (finitos, sin `−0`) y
  `wantInt` (`:1091`) decide calcularlos en carriles i32 (mitad de bytes, `mod` por constante sin
  división, usando un inverso en `f32` exacto para valores < 2^24, `:2681`). Las constantes no
  ocupan registro (van como operando de la instrucción). Por encima de `LINE_NATIVE_MAX = 16384`
  instrucciones ni se intenta el JIT: "el código no cabría en las cachés".
- **Motor por lotes**: cada instrucción del paso se aplica a todos los carriles activos en un
  bucle sin despacho. Instrucciones fusionadas en pares, tríos y cuartetos (`PIns`, `:2394`;
  `buildPairs`, `:2538`) para que el temporal no pase por memoria; variantes según qué operando es
  constante (`NK = 6`). El paso se alterna con su versión de registros intercambiados
  (`swapKernel`, `:2307`) para no copiar salidas a entradas. El paso entre registros es
  `NC + 1` trozos para que dos registros no disten un múltiplo de 4 KB (aliasing de 4K en x86,
  comentario en `:2362`). Los carriles que terminan se rellenan con puntos nuevos.
- **`evalStream`** (`:1653`): el último bucle es un motor por lotes **persistente** que va pidiendo
  puntos a una fuente; los puntos caros de una tanda conviven con los de la siguiente en vez de
  dejar el motor con pocos carriles ocupados durante miles de pasos. Lo usan los sombreados tipo 1
  (§6.2). Antes del motor, cada punto da `PRE = 8` pasos sin buscar ciclos.
- **Memoria del sufijo** (`suffixMemo`, `:1747`; `singleDep`, `:2264`): si el sufijo tiene al menos
  8 instrucciones y sus salidas dependen de una sola variable del estado (típicamente el contador
  de iteraciones de un fractal), su resultado se recuerda por hilo en una tabla de 4096 casillas.
- Toda la memoria de trabajo es por hilo (`threadlocal`: `tl_scratch`, `tl_stream`, `tl_line`,
  `tl_memo`), reservada en páginas y reutilizada; el `Compiled` es inmutable y se comparte entre
  hilos.

`evalImpl` (`:1504`) procesa trozos de 4096 puntos: prefijo (en línea o en vectores de 8, con el
recorte al dominio con la misma expresión que `std.math.clamp`), cada fase con su glue y el
sufijo.

#### 3.8 Ramas, pila, f32 frente a f64

Respuestas directas a preguntas frecuentes:

- **Ramas**: no hay saltos en el núcleo. `if`/`ifelse` con condición variable se convierte en
  `sel` (predicación: se calculan ambas ramas y se elige por carril). Las condiciones constantes
  se pliegan. Los *bucles* no existen en PostScript tipo 4; los "bucles" de `psc` son rachas de
  tramos textualmente repetidos que se reconocen al compilar.
- **Pila**: desaparece en la compilación. Su altura en cada punto del programa debe ser estática
  (igual en ambas ramas, operandos de `copy`/`index`/`roll` constantes, ≤ 256).
- **Precisión**: todo el cálculo de coma flotante es **f64**, igual que el intérprete. Solo se usan
  enteros (i32 en el motor en línea, i16/i32/i64 en las cadenas modulares) cuando se ha demostrado
  que el valor es entero y está en rango, y `f32` únicamente como truco interno exacto para
  `mod` por constante con valores < 2^24. Nunca se usa FMA.

#### 3.9 Cadenas modulares

Si no hay bucles, el grafo tiene ≥ 256 nodos y se conoce el dominio, `tryCompileModChain`
(`:4505`) busca la cadena más larga (≥ 64 rondas) de la forma
`(x, y) → (y, (x + a_i·y² + c_i·y + k_i) mod d)` con `d` constante en `[2, 2^24)`, **sin depender
de la forma sintáctica**: el valor que entra en cada `mod` se desarrolla como polinomio en `x` e
`y` con coeficientes módulo `d` (`Poly`, `Expand`). Tres niveles, cada uno **certificado
exhaustivamente al compilar** para el `d` concreto:

- `i16_qr` (`certifyQR`, `:4260`): reducción centrada por cociente redondeado en i16; recorre todos
  los valores que pueden llegar a la reducción y comprueba que el resultado se mantiene acotado.
  JIT: AVX2 4×16 carriles o NEON 8×8.
- `i16_mont` (`certifyMont`, `:4315`): Montgomery en i16 para `d` impar ≤ 16383, con `a_i ∈ {0, 1}`.
- `i32_barrett`: entero exacto en i64 para cualquier `d < 2^24`, solo con `x + y² + k_i`.

El código nativo se verifica contra aritmética i64 exacta con semillas y números de rondas
variados (`verifyModNative`, `:4730`); si falla, se descarta. Sin JIT y en x86 sin SSSE3, la
cadena se rechaza (`fast_portable`, `:4716`) y el programa sigue por la vía general. Se desactiva
con `ZPDF_NOMOD=1`.

#### 3.10 Cuándo se cae al intérprete

`compileSegs` devuelve error y la función usa `ps.run` punto a punto si:

- La altura de pila difiere entre las ramas de un condicional, o hay subdesbordamiento.
- `copy`/`index`/`roll` reciben un operando que no es constante tras el plegado.
- La pila supera 256 o el grafo supera 4 M nodos.
- Aparece un `jmp` fuera de la estructura esperada.
- Falta memoria (este error sí se propaga, pero `function.zig` lo convierte en `compiled = null`).

Además, dentro de un programa compilado, las partes que el JIT no puede traducir siguen en los
motores portátiles; la caída es gradual, no todo o nada.

### 4. El JIT

#### 4.1 Qué se traduce

`jit.zig` expone cinco generadores con firma C (`callconv(.c)`), todos sobre registros de **8
carriles f64 en memoria** (64 bytes cada uno):

| Generador | Firma | Uso |
|---|---|---|
| `compile` (`jit.zig:204`) | `Fn(regs, KTAB)` | Un núcleo, de memoria a memoria |
| `compileLoop` (`:217`) | `LoopFn(regs, KTAB, n)` | `n` vueltas del paso con el estado en memoria |
| `compileRegLoop` (`:236`) | `LoopFn` | `n` vueltas con el estado en registros SIMD; opcionalmente deja el estado previo y máscaras "estado/núcleo sin cambios" (necesita AVX2 en x86) |
| `compileBatchStep` (`:256`) | `LoopFn(R, KTAB, nch)` | Un paso del motor por lotes sobre `nch` trozos |
| `compileModQR` / `compileModMont` (`:266`, `:291`) | `ModFn(xy, keys, rondas, consts)` | Recurrencias modulares i16, 64 píxeles por llamada |

Operaciones soportadas (`supported`, `:154`; idéntica en `jit_a64.zig:38`): copia, selección,
`abs`, `neg`, `floor`, `ceiling`, `cvi`/`truncate`, `round`, `sqrt`, `sin`, `cos`, `add`, `sub`,
`mul`, `div`, `lt`, `le`, `eq`, `ne`. Cualquier otra (`idiv`, `mod`, bits, `exp`, `ln`, `atan`…)
deja ese núcleo en la vía portátil.

Ojo: aunque el JIT sabe traducir `sin`/`cos`, `psc` **no** pide núcleos nativos ni bucles nativos
cuando hay trigonometría (`hasTrig` en `psc.zig:888` y en `addLoop`). La razón probable (el código
no lo dice explícitamente) es que el `sin`/`cos` del JIT solo es idéntico a `trig.vtrig` para
|a| < 2^45, mientras que `vtrig` recurre a `libm` por encima. El paso por lotes
(`compileBatchOne`, `psc.zig:694`) no hace esa exclusión; véase "Límites conocidos".

#### 4.2 x86-64 con AVX (`jit.zig`)

- **Solo Windows** y solo si el binario se compila para una CPU con AVX:
  `is_x86 = arch == .x86_64 and os == .windows and features has .avx` (`:17`). No hay detección en
  tiempo de ejecución (CPUID); la elección es de compilación (`-Dcpu`, o compilación nativa en una
  máquina con AVX). Los generadores de módulo y las máscaras del bucle de registros exigen además
  AVX2 (`has_avx2`, `:247`).
- Convención de llamada **Windows x64**: `rcx` = registros, `rdx` = `KTAB`, `r8` = vueltas
  (`dec r8; jnz` al final de `emitLoop`, `:540`); se guardan `xmm6..` si se usan (son no volátiles en Win64).
- Cada registro del núcleo son dos mitades de 4 carriles (`ymm`). Ensamblador propio con prefijo
  VEX de 3 bytes (`Asm.vex`, `:92`); operandos `[rcx + disp32]`.
- Registros fijos: `ymm3` = máscara de signo `−0.0`, `ymm4` = cero, `ymm5` = 1.0. `KTAB` (`:28`)
  contiene 1, −0, 0.5, 1/180, 180, 1/90, 90, 2 y los 8 coeficientes del polinomio de `sin`.
- Traducciones elegidas para coincidir con la semántica de Zig/LLVM (`emitBody`, `:1344`):
  selección con `vcmppd NEQ_UQ` + `vblendvpd`; división protegida `b ≠ 0 ? a/b : 0` con
  `vdivpd` + máscara `vandpd`; comparaciones `LT_OS`/`LE_OS`/`EQ_OQ`/`NEQ_UQ` + `and 1.0`;
  `round` = `+0.5` y `vroundpd` hacia −∞; `sqrt` = `vmaxpd(a, 0)` (con NaN da el segundo operando,
  0, como `@max(0, a)`) + `vsqrtpd`; `sin`/`cos` con la misma reducción en grados y el mismo
  polinomio de grado 15 que `trig.zig` (`emitTrig`, `:177`).
- **Bucle de registros** (`emitRegLoop`, `:683`): primero intenta las dos mitades entrelazadas
  (dos cadenas de dependencias independientes en el mismo bucle); si no caben en los ymm libres,
  cada mitad en su bucle. Las entradas invariantes y las constantes se usan como operando de
  memoria. Las comparaciones que solo sirven de condición se "funden": la máscara de `vcmppd` va
  directa a `vblendvpd` (`LoopInfo`, `:600`).

#### 4.3 AArch64 con NEON (`jit_a64.zig`)

- Convención AAPCS64: `x0` = registros, `x1` = `KTAB` (no se usa: las constantes fijas salen de
  inmediatos `FMOV #1.0`, `#0.5`, `MOVI`), `x2` = vueltas. Solo `x9`/`x10` y `v0..v31`; `d8..d15`
  se guardan si se tocan (cabecera, `:1-16`).
- Cada registro de 8 carriles son **4 cuartos de 2 carriles** (`.2D`). El bucle de registros
  (`genRegLoop`, `:1016`; `configure`, `:729`) busca la configuración con **4, 2 o 1 cuartos
  entrelazados** (cuatro cadenas de dependencias independientes primero) y decide qué constantes e
  invariantes residen en registros según su número de usos.
- Instrucciones elegidas para ser **las mismas que LLVM genera para `Kernel.run`** en AArch64, en
  el mismo orden y **sin fusionar** (nada de `FMLA`): `FADD/FSUB/FMUL/FDIV`, `FMAXNM` + `FSQRT`,
  `FRINTM/FRINTP/FRINTZ`, `FCMxx` + `AND 1.0`, `FCMEQ #0` + `BIC` (división protegida),
  `FCMEQ #0` + `BSL` (selección).
- Desplazamientos de más de 64 KB sobre `x0` se resuelven con `MOVZ/MOVK` en `x9`, cacheando el
  valor alto (`Asm.addr`, `:167`); saltos condicionales fuera de ±2^18 instrucciones →
  `Unsupported`.
- **El generador no depende de la arquitectura anfitriona**: se puede ejecutar y probar en x86
  (§5). Solo `finish` y `codeFree` tocan memoria ejecutable.
- `build.zig:4-12` quita SVE y SME del objetivo AArch64: con ellas, Zig 0.15.2 genera código con
  resultados malos (commit 708eaea). Ese mismo commit corrigió una escritura fuera de `Plan.pin`
  en `genBatchStep`.

#### 4.4 Memoria ejecutable y cachés de instrucciones

| Plataforma | Código | Secuencia |
|---|---|---|
| Windows x86-64 | `platform.zig:137-150` | `VirtualAlloc(PAGE_READWRITE)` → copiar → `VirtualProtect(PAGE_EXECUTE_READ)`. En x86 no hace falta invalidar la caché de instrucciones |
| Linux AArch64 | `jit_a64.zig:1566-1573` | `mmap(RW)` → copiar → `mprotect(RX)` (W^X estricto) → `flushIcache` |
| macOS AArch64 | `jit_a64.zig:1549-1564` | `mmap(RWX, MAP_JIT)`; si `pthread_jit_write_protect_supported_np()`, alternar W^X **por hilo** con `pthread_jit_write_protect_np(0/1)` alrededor de la copia; `sys_icache_invalidate` |
| Sin sistema operativo (arnés) | `jit_a64.zig:1496-1546` | Si la raíz del programa declara `zpdf_jit_mem`, se usa su memoria; `flushIcache` |

`flushIcache` (`:1506`) lee `CTR_EL0` para el tamaño de línea y ejecuta `dc cvau` por línea,
`dsb ish`, `ic ivau` por línea, `dsb ish` e `isb`.

Notas de macOS (comentario en `:1550`): sin *hardened runtime* no hace falta ningún
*entitlement*; con él, sin `allow-jit` el `mmap` falla, y con `allow-jit` solo se permite **una**
región `MAP_JIT` (las siguientes fallarían y esos núcleos se quedarían en el intérprete:
correcto, pero sin JIT). En las máquinas virtuales de GitHub no hay W^X por hilo y la región es
RWX sin más; `ci/jitprobe.zig` imprime exactamente estos tres datos en la CI de macOS.

Si cualquier paso falla, el generador devuelve `null` y el núcleo sigue en la vía portátil.

#### 4.5 Plataformas: ¿sigue sin haber JIT en Linux x86-64?

Sí. Lo que dice el README (`README.md:72-74`) **sigue siendo cierto** según el código:

- `jit.is_x86` exige `os.tag == .windows` (`jit.zig:17`).
- `platform.codeAlloc` devuelve `null` fuera de Windows (`platform.zig:138`).
- El generador x86 está escrito para la convención Windows x64 (argumentos en `rcx`, `rdx`, `r8`;
  `xmm6` no volátil). Portarlo a System V exigiría otros registros de argumentos (`rdi`, `rsi`,
  `rdx`), otra política de registros guardados y la ruta `mmap`/`mprotect`.

Tampoco hay JIT en macOS x86-64 ni en Windows ARM64 (`a64.exec_ok` exige macOS o Linux,
`jit_a64.zig:1500`). En todas esas plataformas el resultado es el mismo, solo más lento con
funciones tipo 4.

Dos textos del repositorio están desactualizados respecto al AArch64:

- `jit_a64.zig:1499` dice "Fuera del arnés, solo con `-Da64jit=true`: no se ha ejecutado aún en ARM
  real", pero `build.zig:22` lo activa por defecto (`orelse true`).
- El README dice "probado en emulador", pero `.github/workflows/m1.yml` ejecuta las pruebas con
  `-Da64jit=true` en `macos-15` (Apple Silicon) y `ci/m1.sh` compara en la arena un lector con JIT
  y otro sin él. También la cabecera de `jit.zig:6` dice que `sin` deja el núcleo en el
  intérprete, lo que ya no es cierto para el generador.

#### 4.6 Activación y desactivación

- **En compilación**: `-Da64jit=false` deja `a64.exec_ok = false` (AArch64). En x86 no hay opción:
  depende de compilar para Windows con AVX.
- **En ejecución**: `ZPDF_NOJIT=1` se consulta **al compilar cada función** (no al evaluar) en
  `buildKernelOpt`, `addLoop`, `compilePhaseBatch` y las cadenas modulares. Como las funciones se
  cachean por documento, cambiar la variable a mitad de proceso solo afecta a las que se compilen
  después.
- `ZPDF_NOREGJIT=1`: no usa el bucle con estado en registros (sí el de memoria). La CI de
  verificación activa las dos para la pasada "nojit" (`ci/verificar.sh:37`).

#### 4.7 Seguridad

El JIT genera código a partir de datos de un PDF no confiable. Lo que lo acota:

- W^X donde el sistema lo permite (Windows y Linux: nunca escribible y ejecutable a la vez; macOS:
  por hilo con `MAP_JIT`; en VM sin soporte la región es RWX).
- El generador solo emite un conjunto cerrado de plantillas de instrucción. Los números del PDF
  **no se incrustan como inmediatos** en el código: las constantes viven en la memoria de
  registros o en tablas (`KTAB`, claves de las cadenas); los únicos inmediatos son fijos (1.0, 0.5,
  predicados, desplazamientos derivados del número de registro). Esto dificulta el *JIT spraying*,
  aunque el código no lo declara como objetivo.
- Los desplazamientos dependen del número de registros que asigna el compilador, con topes
  (`nk ≤ 256`, desplazamiento en i32, `addr` en AArch64 rechaza ≥ 2^48). El código generado **no
  comprueba límites**: confía en que `psc` reserve `nregs × 64` bytes, lo que hace siempre a partir
  de los mismos datos.
- Autocomprobaciones al compilar (§4.8): si el nativo no coincide, se descarta.

#### 4.8 Cómo se verifica que el JIT da el mismo resultado

Varias capas:

1. **Al compilar, en producción**:
   - `selfCheckLoop` (`psc.zig:597`): ejecuta 3 vueltas del bucle nativo y del núcleo portátil
     sobre valores fijos (−1.7, −0.5, 0, 0.3, 1.2, 45, −135.25, 16000.37) y compara bit a bit
     (dos NaN cuentan como iguales).
   - `selfCheckBatch` (`:643`): lo mismo para el paso por lotes, comparando salidas y entradas.
   - `verifyModNative` (`:4730`): cadenas modulares contra i64 exacto.
   - El núcleo simple de `jit.compile` **no** tiene autocomprobación.
2. **Pruebas unitarias** (`zig build test`): `jit igual al cálculo directo` (`jit.zig:1419`),
   `psc igual al intérprete` y siguientes (`psc.zig:4790-5160`, comparación bit a bit contra
   `ps.run`), codificación de instrucciones AArch64 (`jit_a64.zig:1582`), y que el paso de
   Mandelbrot quepa en registros con 4 cuartos sin movimientos.
3. **Arnés AArch64** (§5): emulador en cualquier máquina, contraste de la codificación con el
   ensamblador de LLVM y QEMU sin sistema operativo con programas enteros en tres variantes.
4. **CI**: `ci/verificar.sh` dibuja los PDF de la arena con la versión base y la nueva, con y sin
   JIT, y compara las imágenes byte a byte (cada modo contra la base); en macOS ARM64 se ejecutan
   las pruebas con `-Da64jit=true`.

### 5. Arnés `tools/a64test`

Permite desarrollar y probar el JIT AArch64 sin una máquina ARM.

| Fichero | Papel |
|---|---|
| `common.zig` | `refRun`/`refStep`: la semántica de `Kernel.run` con 8 carriles; generadores aleatorios de núcleos (`randKernel`) y de programas tipo 4 (`randProgram`); comparación (`same`) |
| `emu.zig` | Emulador del subconjunto de AArch64 que emite `jit_a64.zig` (FPCR = 0, NaN por defecto `0x7FF8…`, propagación de NaN de ARM, `FMAXNM`) y desensamblador a sintaxis LLVM |
| `host.zig` | `zig build a64host`: ejecuta núcleos aleatorios y los de programas reales en el emulador y compara con la referencia; `--asm x.s x.bin` vuelca el listado y los bytes |
| `cmp_enc.py` | Compara los bytes del JIT con los que produce `zig cc -target aarch64-linux-none` para el listado |
| `run_host.sh` | Todo lo anterior en un comando (`N` casos, por defecto 3000) |
| `bare.zig`, `bare.ld` | `zig build a64bare`: ELF sin SO para `qemu-system-aarch64 -M virt`: arranque propio en EL1, FP/SIMD, MMU identidad, UART PL011, salida por *semihosting*; da su propia memoria de código (`zpdf_jit_mem`) |
| `run.sh` | Compila y lanza QEMU (`-cpu max -m 1G`); variables `ZIG`, `QEMU`, `A64CPU` (por defecto `apple_m1`), `QCPU` |
| `extract.py` | Saca el flujo `/FunctionType 4` de un PDF (`singularidad_oraculo.pdf`, `singularidad_firmamento.pdf` de la arena) para `-Da64progs` |

Limitaciones declaradas en el propio código:

- El emulador usa NaN por defecto de ARM y la referencia corre en x86: los NaN se comparan como
  "ambos NaN"; "la verdad bit a bit la da QEMU" (`emu.zig:1-8`).
- QEMU no modela las cachés: la secuencia `dc cvau / ic ivau` se ejecuta pero no se pone a prueba
  (`bare.zig:1-10`).
- En QEMU, `wholeProgram` (`bare.zig:284`) compila cada programa con tres variantes — sin JIT
  (cambia `std.os.environ` para simular `ZPDF_NOJIT`), con JIT y con el JIT fallando al pedir
  memoria — y exige igualdad estricta con la variante sin JIT.

### 6. Sombreados (`shading.zig`)

#### 6.1 Carga e instancia

`load` (`src/render/shading.zig:90`) lee `/ShadingType`, el espacio de color (un `/Pattern` se
sustituye por su espacio base), `/BBox`, `/Background` (convertido a RGB si tiene suficientes
componentes) y `/Function` (una o un array, a través de la caché `getFunction`). Valida que las
funciones tengan 2 entradas en el tipo 1 y 1 en los demás; si no, el sombreado no pinta nada
(commit 3338ac4, ISO 32000 8.7.4.5). Los sombreados se cachean por número de objeto en
`Renderer.shadings` (`interp.zig:1583`).

Para los tipos 2, 3 y las mallas con función se construye una **LUT de 1024 colores RGB**
(`buildLut`, `:184`) muestreando la función (o funciones) en el dominio de `t` y convirtiendo a
RGB. `lutAt` (`:68`) interpola linealmente entre entradas.

`Inst` (`:473`) es un sombreado colocado en el dispositivo: matriz inversa, región, búfer
precalculado opcional y dos banderas:

- `use_bg`: solo si se usa **como patrón** y hay `/Background` (la norma ignora `/Background` en
  el operador `sh`).
- `clip_bbox`: recorte por centro de píxel a la `/BBox` (`clipRow`, `:545`).

Uso de `/BBox` (commit 3338ac4):

- Con `sh` (`paintShading`, `interp.zig:7209`): la región se interseca con la caja de dispositivo
  de la `/BBox`; el recorte fino por píxel solo se activa si la matriz tiene giro (si no, la
  intersección ya es exacta).
- Como patrón (`resolvePaint`, `interp.zig:5000`): siempre se recorta por píxel. Fuera de la caja
  se pinta el fondo si hay `/Background` o nada (`setBg`, `:571`). Ver "Límites conocidos" sobre
  esta elección.

El contorno que se rellena con `sh` es el dominio transformado (tipo 1) o la región entera.

#### 6.2 Tipo 1 (función de dos variables)

Por cada centro de píxel se aplica la inversa de `Matrix · CTM`; los puntos dentro de `/Domain`
se evalúan y los de fuera toman el fondo (o transparente).

- Bajo demanda (`compute`, `:579`): por trozos de 128 puntos con `evalPoints` (`:793`), que usa
  `evalMany` si hay una función.
- **Precalculado en paralelo** (`precompute`, `:908`) si no es patrón y la región tiene ≥ 4096
  píxeles (`Inst.init`, `:517`): a un búfer RGBA8.
  - Con una función tipo 4 compilada `streamable()`: un `SJob` (`:843`) por hilo llama a
    `evalStream`, que pide píxeles a un contador atómico común de 256 en 256. Así los motores por
    lotes nunca se quedan con pocos carriles ocupados al final de una banda.
  - Si no, bandas de 4 filas, una llamada a `evalMany` por banda (más puntos por llamada reparten
    mejor los carriles del compilador).
  - Con varias funciones o fondo: fila a fila con `compute`.
- Atajo para RGB: si el espacio es RGB y hay ≥ 3 salidas, se recorta a `[0, 1]` sin pasar por
  `toRGB`.

#### 6.3 Tipo 2 (axial)

`s = ((p − p0) · (p1 − p0)) / |p1 − p0|²`; fuera de `[0, 1]` se usa el extremo si `/Extend` lo
pide o el fondo si no (`compute`, `:605`). El color sale de la LUT en
`t = t0 + s · (t1 − t0)`. Se calcula por centro de píxel, sin sobremuestreo.

#### 6.4 Tipo 3 (radial)

`radialS` (`:742`) resuelve la ecuación cuadrática del círculo interpolado
`|p − c(s)| = r(s)` con `a = |Δc|² − Δr²`, `b`, `c` y discriminante; prueba primero la raíz mayor
(la que se pinta encima), descarta las que darían radio negativo y aplica `/Extend` por cada
extremo. Si `|a| < 1e-12` (caso lineal), una sola raíz `c / 2b`. `radialRow8` (`:669`) hace lo
mismo para 8 píxeles con vectores de `f64` **con las mismas operaciones por píxel** (resultado
idéntico al escalar); si `a` es casi cero, devuelve `false` y se usa el escalar.

#### 6.5 Mallas: tipos 4 a 7

**Lectura** (`parseMesh`, `:222`): `BitReader` con `BitsPerCoordinate` (1–32), `BitsPerComponent`
(1–16) y `BitsPerFlag` (0–8), `/Decode` obligatorio. Los vértices se guardan como
`Vertex { x: f32, y: f32, c: [3]f32 }` en espacio de usuario; **el color se convierte a RGB al
leer** (con función, `c[0]` guarda `t` y el color sale de la LUT al rasterizar).

- Tipo 4 (forma libre): flags 0 (triángulo nuevo), 1 (`vb, vc, nuevo`) y 2 (`va, vc, nuevo`).
- Tipo 5 (reticular): `VerticesPerRow` vértices por fila; la lectura de vértices se hace en
  paralelo por tramos de 65536 (cada vértice ocupa un número fijo de bits). Los triángulos se
  derivan de la retícula (`triIdx`, `:1021`).
- Tipos 6 (Coons) y 7 (tensor): 12 o 16 puntos de control y 4 colores; con flag ≠ 0 se reutilizan
  4 puntos y 2 colores de la arista compartida del parche anterior. En el tipo 6, los 4 puntos
  interiores se calculan con la fórmula de Coons (`tessellatePatch`, `:388`). Cada parche se
  evalúa como superficie de Bézier bicúbica en una **rejilla fija de 8×8** (128 triángulos), con
  el color interpolado **bilinealmente en (u, v)** entre los 4 colores de las esquinas.

**Rasterizado** (`rasterMesh`, `:1041`):

1. Vértices a dispositivo una sola vez, en paralelo (recortados a ±1e7 y pasados a `f32`).
2. Triángulos repartidos en **bandas de 8 filas** conservando el orden del fichero (recuento,
   desplazamientos y relleno en paralelo por trozos de 65536 triángulos).
3. Cada banda, en paralelo, recorre sus triángulos en orden y pinta los **centros de píxel**
   cubiertos con coordenadas baricéntricas (tolerancia `−1e-6` para no dejar grietas entre
   triángulos vecinos). **Gana el último triángulo** que cubre un centro. Resultado RGBA8 opaco.

**Retículas grandes al vuelo** (`LatticeSrc`, `:1217`; `rasterLattice`, `:1298`): un tipo 5 con
flujo comprimido ≥ 1 MB y campos múltiplos de 8 bits no se descodifica a una tabla de vértices
(20 bytes por vértice, unas 3 veces los datos). Se guarda cómo leerlo y, al rasterizar, el flujo
se descomprime por olas con `pinflate` (solo Flate sin parámetros, sin cifrado, ≥ 4 MB;
`canStream`, `:1359`) o por la vía general, y se procesa por tandas de 4 MB (`LatRaster`, `:1379`)
quedándose solo con la última fila de cada tanda. En cada tanda: en paralelo por filas, vértices a
dispositivo y colores; en paralelo por franjas del resultado (verticales u horizontales según la
mayor extensión), triángulos en orden. Cada píxel pertenece a una sola franja, así que "gana el
último" sin atómicos. Con gris o RGB de 8 bits, el color sale de una tabla de 256 entradas. Al
terminar se liberan las páginas del flujo proyectado (`platform.releasePages`). El resultado es el
mismo que `rasterMesh`.

**Caché de mallas** (`MeshSlot`, `:463`; `Inst.init`, `:484`): dos casillas en el `Renderer`
(`mesh_cache`). Una malla con el mismo sombreado y la misma matriz cuya región contiene la pedida
se reutiliza (caso típico: máscara suave y pintura). Se sustituye la menos reciente que nadie esté
usando, y solo si el búfer ocupa ≤ 64 MB.

#### 6.6 Precisión, suavizado y paralelismo (resumen)

| Aspecto | Tipo 1 | Tipos 2/3 | Mallas |
|---|---|---|---|
| Muestreo | Centro de píxel | Centro de píxel | Centro de píxel |
| Suavizado interior | No | No | No |
| Borde | El del relleno (dominio o región) | El del relleno | Binario por centro |
| Color | Función exacta (f64), salida 8 bits si precalculado | LUT de 1024 + interpolación lineal | RGB por vértice, interpolación en RGB (f32) |
| Paralelismo | `evalStream` por hilo o bandas de 4 filas | No (bajo demanda por fila) | Vértices, binning y bandas en paralelo |

Además, `interp.zig:8264` (`shadingMask`) calcula directamente la luminosidad de una máscara suave
cuyo grupo solo pinta un sombreado sin giro, sin pixmap intermedio (detalle de [03-interprete.md](03-interprete.md)).

### 7. Patrones de mosaico

#### 7.1 Carga y alcance de las copias

`Tiling.load` (`src/render/pattern.zig:27`) lee `/BBox`, `/XStep`, `/YStep` (cero o no finitos →
error), `PaintType` (2 = sin color; cualquier otro valor se trata como coloreado),
`/Resources` y el contenido. Se cachea por número de objeto (`getTiling`, `interp.zig:3511`), y al
cargar un mosaico de la página se **descomprimen en paralelo** los contenidos de los mosaicos
anidados que alcanza por sus `/Resources /Pattern` (`prefetchTilings`, `interp.zig:3437`; solo Flate
sin parámetros, < 1 MB, sin cifrado, hasta 4096 objetos).

`reach` (`pattern.zig:50`) dice a cuántas copias de distancia, en cada eje, puede llegar al periodo
el contenido de una celda cuya `/BBox` es mayor que el paso:
`n = ceil(ancho_BBox / |paso|) + 1`. Si `nx · ny ≤ 2048` (`MAX_REACH`) se usan exactos; si no,
como mucho 8 por eje. Antes del commit 3172faf ("mosaicos con celda mucho mayor que el paso") el
alcance estaba fijado a 4 (media) u 8 (textura) por eje, y con celdas mucho mayores que el paso
faltaba contenido.

Un mosaico no puede pintarse dentro de sí mismo, ni a través de otros: `Renderer.enter`
(`interp.zig:3143`) lleva la lista de objetos activos (commit f12b135: "cortar solo por
profundidad no basta: con dos llamadas a sí mismo son 2^n dibujos").

#### 7.2 Elección de estrategia

`fillTiling` (`interp.zig:5583`) decide; si devuelve `false`, el relleno usa la **textura**
(§7.6) a través de `resolvePaint`.

```mermaid
flowchart TD
  A[relleno con patrón PatternType 1] --> B{"celda < 1 px · ss · avg_k<br/>y no fina en multipasada?"}
  B -->|sí| AVG["color medio de la celda<br/>tileAverage"]
  B -->|no| C{PaintType 2?}
  C -->|sí| TEX["textura de un periodo<br/>pattern.Inst"]
  C -->|no| D{"rango de copias y ≤ 4096 copias?"}
  D -->|no| TEX
  D -->|sí| E{"ss == 1 y sin ZPDF_NOSS?"}
  E -->|sí| SS["fillTilingSS<br/>4×4 muestras; 16/4 pasadas si lleva otros mosaicos dentro"]
  E -->|no| F{"alfa 1, Normal, sin SMask?"}
  F -->|no| TEX
  F -->|sí| DIR["copias directas con recorte<br/>drawTileCopies + grabación"]
```

(`ss` es el sobremuestreo del lienzo en curso: 1 en la página, 4 dentro de una pasada de
`fillTilingSS`.)

#### 7.3 Color medio de celdas diminutas

Si la celda mide menos de `TILE_AVG_PX = 1` píxel (por `ss` y por el factor `ZPDF_AVGK`), se rellena
con su color medio: en cada píxel cabe al menos una celda entera, así que su media es la del mosaico.
Las mayores se muestrean, con 4 muestras por celda o más. Para la media (`tileAverage`,
`interp.zig:6556`) se dibuja un periodo
en un lienzo de 16×16 píxeles con **cobertura exacta** y una copia en coma flotante (para no
acumular redondeos de 8 bits nivel a nivel en mosaicos anidados, que a su vez usan su media), y se
promedia. Se cachea por número de objeto (`tile_avg`). Con `PaintType 2`, el color es el de la
pintura y la media solo aporta el alfa.

#### 7.4 Dibujo directo con grabación

`drawTileCopies` (`interp.zig:5682`) dibuja cada copia que toca el recorte, recortada a su `/BBox`
por centro de píxel (las contiguas no dejan costuras). Para no reinterpretar el contenido miles de
veces:

- La primera copia **interior** se dibuja grabando sus rellenos (`Recording`); las demás interiores
  los **repiten desplazados** (`replay`, `:6002`).
- La primera copia del borde se graba aparte en un lienzo desechable sin el recorte de `c`
  (`recordAside`, `:5842`); si lo grabado cabe en la caja de la copia, sirve también para el borde.
- Si el periodo es un número entero de píxeles y `ss > 1`, se dibuja una copia y se **estampa**
  (`stampTileCopies`, `:6037`).

#### 7.5 Mosaicos por muestras, en una o varias pasadas

`fillTilingSS` (`interp.zig:6122`) es la ruta normal en la página. Cada pasada (`fillTilingPass`,
`:6171`) dibuja la zona a **4×4 muestras por píxel sin suavizado**, cada muestra por su centro: cada
muestra cae en una sola copia, como en la geometría exacta, y la media de las 16 da el borde
suavizado **sin las costuras** de componer copias semitransparentes. La zona se procesa por bandas
de ~1 M píxeles de ancho total, con rellenos aplazados y reducción 4×4 en paralelo. Si el periodo
es entero y sin giro, `stampTiling1x` (`:6315`) evita el lienzo de muestras.

Commit 39c5f66 ("mosaicos en 16 pasadas con celdas de un píxel"): con 16 muestras por píxel, los
motivos menores que un píxel (mosaicos dentro de mosaicos) salían con ruido. Desde entonces la zona se
dibuja varias veces con las muestras corridas una fracción de muestra (`sample_shift`) y se
promedia en acumuladores `u16`. Desde la 0.1.7 (commit b05fad2) solo pasa por ahí un mosaico **con otros
patrones en sus recursos** (`nested`, `interp.zig:6128`), que son los que tienen motivos menores que una
muestra; los demás van en una pasada, de 5 a 25 veces más rápidos en PDFs reales:

- Zona ≤ 2^21 píxeles: 16 pasadas (256 muestras distintas por píxel); ≤ 2^23: 4 pasadas; más: 1
  (`TILE_PASS_AREA`, `interp.zig:1033`).
- Orden de las 16 posiciones según una **matriz de Bayer** (`TILE_ORDER`, `:1037`): si hay que
  parar antes, las hechas siguen bien repartidas.
- **Límite por trabajo, no por tiempo**: se mide el trabajo de la primera pasada (operadores +
  copias, `ops_count + tile_copies`) y el número de pasadas se limita a
  `clamp(2^21 / trabajo, 1, 16)` (`TILE_PASS_WORK`). Así "el dibujo no depende de lo ocupada que
  esté la máquina". Solo hay un corte por reloj a los 20 s para casos que tardarían minutos.
- Durante las pasadas (`tile_multi`), las celdas de 0,5 px o más ya no se sustituyen por su media
  si sus copias caben en el límite directo (`TILE_AVG_MULTI_PX`): hay muestras de sobra.

#### 7.6 Textura de un periodo y su caché

`pattern.Inst.init` (`pattern.zig:73`) dibuja **un periodo** en una textura alineada con el espacio
del patrón, a la resolución del dispositivo: `tw = ceil(|M·(xstep, 0)|)`, `th` igual, ambos
recortados a `[1, 1024]` píxeles. Se dibujan todas las copias vecinas que tocan el periodo
(`reach`) con su recorte de `/BBox`. El sombreador (`rowThunk`, `:141`) transforma cada centro de
píxel al espacio de la textura y hace **muestreo bilineal con repetición** (`sampleWrap`, `:163`,
premultiplicado).

Caché: clave `TexKey { patrón, tw, th, ss, avg }` (`:60`) en `Renderer.tile_tex`; se guarda si el
total no supera 256 MB (si no, la textura es propia de la instancia y se libera al acabar). La
profundidad de anidamiento se limita a 40.

#### 7.7 PaintType 1 y 2

- **PaintType 1** (coloreado): la celda se pinta con sus propios colores.
- **PaintType 2** (sin color): la celda se dibuja tal cual (los operadores de color de su
  contenido no importan) y de ella solo se usa la **cobertura/alfa**; el color es el de la pintura
  actual convertido a RGB (`under`). Por eso no pasa por el dibujo directo: va a la textura (o a la
  media si es diminuta), donde el sombreador sustituye RGB por `under` y conserva el alfa
  (`pattern.zig:152`).

## Decisiones de diseño y tradeoffs

### D1. El intérprete como referencia y el contrato bit a bit

- **Qué se hizo**: `ps.zig` define la semántica; compilador, motores vectoriales y JIT deben
  coincidir bit a bit (salvo el signo de un cero en salidas, §3.1). `op1`/`op2` se comparten;
  `trig.zig` define un `sin`/`cos` propio que también implementan los dos JIT.
- **Alternativas**: tolerancia numérica (comparar con épsilon), `libm` en cada ruta, FMA y
  reasociación para velocidad, evaluación en `f32`.
- **Por qué**: permite verificar el JIT y las optimizaciones de forma automática y estricta
  (imágenes idénticas con y sin JIT en CI, pruebas que comparan bits), y hace que el dibujo no
  dependa de la máquina.
- **Coste**: no se puede usar FMA (`FMLA`) ni `f32`; hay que imitar exactamente la selección de
  instrucciones de LLVM (operandos de `max`, predicados de comparación); `sin`/`cos` con un
  polinomio propio (error < 1,7e-15, no correctamente redondeado); las identidades algebraicas solo
  se aplican si son exactas o demostradas (psc_nan).

### D2. Compilar a un grafo eliminando la pila

- **Qué**: ejecución simbólica con hash-consing; la pila desaparece y se obtiene un DAG de
  operaciones puras.
- **Alternativas**: vectorizar directamente el intérprete de pila (un bytecode por carril);
  traducir PostScript a código de pila nativo.
- **Por qué**: un DAG permite eliminar subexpresiones comunes, asignar registros, vectorizar sin
  divergencia y comparar tramos por "significado" para encontrar bucles.
- **Coste**: no se admiten programas con altura de pila dinámica (`copy`/`index`/`roll` con
  operando calculado, ramas desequilibradas): esos van al intérprete escalar. Memoria del grafo
  (hasta 4 M nodos) y tiempo de compilación proporcional al tamaño del programa.

### D3. Condicionales como selecciones

- **Qué**: `if`/`ifelse` con condición variable se convierte en `sel` y se calculan ambas ramas.
- **Alternativas**: saltos por carril con máscaras de ejecución; agrupar carriles por rama.
- **Por qué**: SIMD sin divergencia y código lineal fácil de traducir a JIT.
- **Coste**: trabajo de las dos ramas siempre; en programas con ramas muy desiguales se pierde.
  La detección de punto fijo y de ciclos (D4) recupera el caso dominante: cuando un carril
  "escapa", las selecciones lo congelan.

### D4. Bucles por tramos repetidos, núcleo/contadores y saltos de ciclo

- **Qué**: reconocer rachas de tramos equivalentes como bucles; detectar ciclos del núcleo (Brent
  + ventana fija + punto fijo) y saltar periodos enteros sumando a los contadores.
- **Alternativas**: ejecutar el programa desenrollado tal cual (millones de instrucciones por
  punto); memoización de estados.
- **Por qué**: los PDF de la arena contienen funciones con miles de pasos de iteración por punto;
  sin esto son inviables. El salto solo se hace con enteros exactos (< 2^52), así que es exacto.
- **Coste**: la parte más compleja del motor (miles de líneas y varios motores); está muy orientada
  a un tipo de programa (tiempo de escape). Programas reales de tipo 4 (cortos, sin repetición) no
  se benefician, aunque tampoco pagan mucho: van por el prefijo.

### D5. Forma canónica condicionada por NaN y ceros

- **Qué**: normalizar el grafo (commit 4185022) para que variantes sintácticas del mismo paso
  formen un único bucle; las reescrituras inseguras con NaN solo con prueba de `psc_nan`, y las
  que cambian el signo de un cero solo sin `atan`/`exp`.
- **Alternativas**: no normalizar (los bucles se partían en trozos) o normalizar sin pruebas
  (resultados distintos con NaN).
- **Coste**: un análisis de intervalos adicional (con topes) y complejidad; ante la duda no se
  reescribe y el bucle puede quedar partido.

### D6. Varios motores de ejecución en lugar de uno

- **Qué**: 8 carriles con JIT, 16 portátiles, 256 por lotes, 1024 en línea con enteros, cadenas
  modulares i16.
- **Por qué**: cada uno ataca un cuello distinto: despacho de instrucciones (lotes, en línea),
  tamaño de código (en línea), carriles ociosos al final (lotes persistentes, `evalStream`),
  aritmética modular (i16).
- **Coste**: matriz de pruebas grande (con/sin JIT, con/sin lotes, máscaras…), muchas variables
  de entorno de diagnóstico y más superficie para errores (ejemplo: la escritura fuera de
  `Plan.pin` en 708eaea).

### D7. Reconocimiento de cadenas modulares

- **Qué**: detectar recurrencias `(x, y) → (y, (x + a·y² + c·y + k) mod d)` y calcularlas en i16
  con certificación exhaustiva por `d`.
- **Alternativas**: dejarlas en `f64` con `vmod` (exacto pero lento).
- **Por qué**: rendimiento en un patrón concreto de programas (las pruebas y comentarios no dicen
  qué PDF lo motiva; probablemente uno de la arena).
- **Coste**: código muy específico; si el patrón cambia ligeramente se pierde la vía rápida (el
  resultado sigue siendo correcto por la vía general).

### D8. Ensamblador propio en vez de una biblioteca

- **Qué**: codificar a mano VEX (x86) y palabras AArch64.
- **Alternativas**: LLVM/asmjit/Cranelift; generar C y compilarlo; no tener JIT.
- **Por qué**: el proyecto no tiene dependencias; el conjunto de operaciones es pequeño.
- **Coste**: código por arquitectura; validación propia de la codificación (contraste con el
  ensamblador de LLVM en `cmp_enc.py`); operaciones no soportadas (`mod`, bits, `exp`…) quedan
  fuera.

### D9. JIT x86 solo en Windows

- **Qué**: el generador x86 usa la ABI Win64 y la memoria de `VirtualAlloc`.
- **Por qué**: la plataforma x86 probada del proyecto es Windows (README).
- **Coste**: Linux x86-64 (y macOS x86-64) no tienen JIT: mismo resultado, más lento con tipo 4.
  Habilitarlo exigiría adaptar prólogo/epílogo y registros de argumentos a System V y usar
  `mmap`/`mprotect`.

### D10. JIT AArch64 activado por defecto con salidas de emergencia

- **Qué**: `-Da64jit=true` por defecto; `-Da64jit=false` y `ZPDF_NOJIT=1` como respaldo.
- **Por qué**: la velocidad en Apple Silicon; el riesgo se reduce con autocomprobaciones, el arnés
  y la CI en `macos-15`.
- **Coste**: depende de la política de memoria ejecutable del sistema (hardened runtime con una
  sola región `MAP_JIT`); los núcleos simples (`jit.compile`) no se autocomprueban.

### D11. Autocomprobación con valores de muestra

- **Qué**: antes de aceptar un bucle o paso nativo, ejecutarlo junto al portátil con 8 valores
  fijos y comparar bits.
- **Alternativas**: confiar en el generador; verificación formal.
- **Coste**: tiempo de compilación y cobertura parcial (pocos valores; no recorre NaN ni valores
  enormes, ni ramas que esos valores no activen).

### D12. Memoria de código ligada a la vida del proceso

- **Qué**: las funciones se cargan en la arena del `Renderer`, y `Renderer.deinit`
  (`interp.zig:1545`) libera el mapa `fns` sin llamar a `psc.deinit`; las páginas ejecutables de
  cada núcleo (`mmap`/`VirtualAlloc`) **no se liberan**.
- **Por qué** (inferido): simplicidad de vidas; normalmente hay pocas funciones tipo 4 por
  documento.
- **Coste**: una aplicación que abra muchos documentos con muchas funciones tipo 4 acumula páginas
  de código (una región por núcleo, redondeada a página).

### D13. LUT de 1024 entradas para axiales, radiales y mallas con función

- **Qué**: muestrear la función una vez y luego interpolar.
- **Alternativas**: evaluar la función por píxel (exacto).
- **Por qué**: la evaluación por píxel de funciones tipo 3/0 anidadas es cara; la LUT es O(1).
- **Coste**: error en discontinuidades o detalles más finos que 1/1023 del dominio (p. ej.
  funciones de stitching con escalones bruscos o tipo 0 con más de 1024 muestras): el escalón se
  suaviza en una celda de la LUT.

### D14. Precalcular el tipo 1 en paralelo a 8 bits

- **Qué**: con ≥ 4096 píxeles y no como patrón, se evalúa toda la región de una vez en paralelo a
  RGBA8.
- **Por qué**: el tipo 1 con funciones tipo 4 es el caso más caro de todo el motor; en lote los
  carriles del compilador se aprovechan; `evalStream` evita colas de carriles ociosos.
- **Coste**: memoria `4 · área` y cuantización a 8 bits antes de componer; como patrón se evalúa
  bajo demanda, sin paralelismo propio.

### D15. Mallas por centro de píxel y teselado fijo

- **Qué**: rasterizado por centros sin suavizado ("gana el último"), parches en rejilla 8×8 fija,
  color convertido a RGB en el vértice.
- **Alternativas**: cobertura analítica, subdivisión adaptativa (por tamaño en dispositivo o por
  diferencia de color, como recomienda la norma), interpolación en el espacio de origen.
- **Por qué**: sencillez, determinismo y paralelismo por bandas sin atómicos.
- **Coste**: bordes exteriores de la malla dentados; parches muy grandes o muy curvados muestran
  facetas; en espacios no lineales (CMYK, Lab, ICC) la interpolación en RGB difiere de la de la
  norma; coordenadas de usuario en `f32` pierden precisión con valores grandes (~0,06 unidades a
  1e6).

### D16. Retículas grandes leídas al vuelo

- **Qué**: no materializar los vértices de un tipo 5 grande; descomprimir y rasterizar por tandas.
- **Por qué**: la tabla de vértices ocupa unas 3 veces los datos; con flujos de cientos de MB es
  la diferencia entre caber o no en memoria.
- **Coste**: segundo camino de rasterizado que debe dar lo mismo que `rasterMesh` (se cuida
  reproduciendo las mismas operaciones `f64`/`f32`); solo con campos alineados a byte.

### D17. Cuatro estrategias de mosaico

- **Qué**: media, dibujo directo con grabación, muestras 4×4 en varias pasadas y textura.
- **Alternativas**: una sola textura repetida (lo clásico).
- **Por qué**: la textura con suavizado deja costuras entre copias y difumina; dibujar cada copia
  con geometría exacta da bordes fieles; las celdas sub-píxel necesitan muchas muestras o una
  media. Commits 39c5f66 y 3172faf ajustan precisamente fidelidad en estos casos.
- **Coste**: complejidad alta y tiempo: 16 pasadas son hasta 16 veces el trabajo de dibujo (por eso
  el límite por trabajo, y que solo las lleven los mosaicos con otros dentro); el corte a 20 s introduce una (rara) dependencia del reloj.

### D18. Media de color para celdas diminutas

- **Qué**: por debajo de 1 px por celda, se pinta el color medio.
- **Por qué**: evita muaré y ruido, y no hay que dibujar millones de copias.
- **Coste**: se pierde el batido de las celdas de menos de un píxel con la rejilla, salvo en multipasada; con
  `PaintType 2` la media solo da el alfa.

### D19. Textura limitada a 1024 px y bilineal

- **Coste**: celdas más grandes que 1024 px de dispositivo se ven a menor resolución (borrosas);
  el bilineal difumina ligeramente las líneas finas. Caché de 256 MB como máximo.

### D20. Límite de alcance de copias vecinas (2048)

- **Qué**: con `/BBox` mucho mayor que el paso, se dibujan todas las copias vecinas si son ≤ 2048;
  si no, solo 8 por eje.
- **Coste**: celdas extremadamente solapadas (más de 2048 copias contribuyendo a un periodo)
  pierden el contenido lejano.

## Límites conocidos / robustez

- **Funciones**: `/Order 3` en tipo 0 no se implementa. Tipo 2 con `t < 0` y `N` no entero da NaN.
  Total de muestras tipo 0 ≤ 2^26 y flujos ≤ 256 MB. Anidamiento de tipo 3 ≤ 8 y ≤ 65536 funciones
  por raíz.
- **PostScript**: radix (`16#..`) no admitido; sin tipos (todo `f64`); errores PostScript
  sustituidos por valores (tabla §2.2); 100 M instrucciones por punto en el intérprete.
- **Compilador**: programas con pila dinámica van al intérprete escalar (lento: sin vectores ni
  JIT). La equivalencia bit a bit tiene la excepción del signo de un cero en las salidas.
- **Posible divergencia sin descartar**: el paso por lotes nativo (`compileBatchOne`,
  `psc.zig:694`) no excluye `sin`/`cos`, y el `sin`/`cos` del JIT solo es idéntico a `trig.vtrig`
  para |a| < 2^45 (`jit.zig:175`), donde `vtrig` usa `libm`. Con ángulos enormes en un programa con
  bucle por lotes, el resultado con JIT podría diferir del intérprete. No he encontrado un
  mecanismo que lo impida; conviene verificarlo.
- **JIT**: sin JIT en Linux/macOS x86-64 ni en Windows ARM64; en Windows solo con AVX en tiempo de
  compilación; con hardened runtime en macOS solo el primer núcleo obtiene `MAP_JIT`; las páginas
  de código no se liberan (D12); el núcleo simple no se autocomprueba.
- **Sombreados dañados**: una malla de parches con los datos cortados acaba ahí (`shading.zig:338`; con
  `/BitsPerFlag 0` antes no terminaba), y si la función da menos salidas que componentes tiene el color, las
  que faltan valen 0 (`outRGB`, `shading.zig:784`).
- **Sombreados**: sin suavizado interno; LUT de 1024 (D13); parches 8×8 fijos; vértices `f32`;
  interpolación de color en RGB.
- **`/BBox` y `/Background` en patrones de sombreado**: fuera de la `/BBox` se pinta el fondo si
  hay `/Background` (`clipRow` → `setBg`). La norma (8.7.4.3) describe `/BBox` como un recorte
  temporal adicional, lo que sugiere no pintar nada fuera, ni siquiera el fondo. Es una elección
  explícita del código ("fuera de ella, el fondo o nada", `shading.zig:481`); no está claro si es
  intencionada frente a la norma.
- **Mosaicos**: textura ≤ 1024 px; alcance ≤ 2048 copias; profundidad ≤ 40 (texturas) o 60
  (medias); un mosaico no puede contenerse a sí mismo; corte por reloj a 20 s en multipasada.
- **Robustez general**: todas las cargas devuelven `error.Bad` ante datos inválidos y el objeto
  simplemente no pinta; las cachés marcan `null` antes de cargar para cortar ciclos.

## Rendimiento

No hay cifras publicadas en el código para estas rutas; lo que sigue es la estructura de costes y
cómo medirla.

- **Tipo 4**: el coste está dominado por los programas con miles de pasos por punto. Las piezas que
  más influyen, en orden: detección de bucles y saltos de ciclo (evitan pasos), JIT de bucle con
  estado en registros (8 carriles, sin tocar memoria), motor por lotes (amortiza el despacho), y
  `evalStream` (evita carriles ociosos). La compilación misma puede costar en programas de megas:
  `ps.parse` y `compileSegs` memorizan tramos por texto y por clase para no repetir trabajo.
- **Intérprete escalar**: cuando la compilación falla, cada punto ejecuta el programa entero en
  escalar; con programas largos es órdenes de magnitud más lento que la vía compilada.
- **Sombreados**: tipo 1 paralelo por hilos; tipos 2/3 por fila bajo demanda (radial vectorizado de
  8 en 8); mallas en paralelo por bandas; retículas enormes en flujo con memoria acotada a tandas de
  4 MB.
- **Mosaicos**: el número de pasadas se adapta al trabajo medido; la grabación y el estampado evitan
  reinterpretar el contenido; la media evita millones de copias; las texturas y medias se cachean;
  los contenidos de mosaicos anidados se descomprimen en paralelo.
- **Cómo medir**: `zig-out/bin/dbg-psc programa.ps` (compilación y lote de 1M puntos, supone 2
  entradas y 3 salidas); `ZPDF_DEBUG=1` (tiempos de lectura/compilación de cada función, bucles
  detectados, estadísticas `pasos vec / carriles / escalares` del tipo 1, tiempos de malla);
  `ZPDF_PROF=1` (trabajo de una pasada de mosaico y tiempos por categoría); los tiempos de
  `ci/verificar.sh` comparan base y nueva versión con y sin JIT.

## Opciones y variables de entorno

| Opción | Dónde se lee | Efecto |
|---|---|---|
| `-Da64jit=false` | `build.zig:22` | Desactiva el JIT AArch64 en compilación (por defecto `true`) |
| `-Dcpu=…` / `-Dtarget=…` | `build.zig` | En Windows x86-64, el JIT requiere compilar con AVX (AVX2 para módulos y máscaras) |
| `-Da64cpu=…`, `-Da64progs=DIR` | `build.zig:140-160` | CPU de LLVM del arnés QEMU (`apple_m1`) y carpeta con `oraculo.ps`/`firmamento.ps` |
| `ZPDF_NOJIT=1` | `psc.zig` (al compilar cada función) | Sin código nativo (núcleos, bucles, lotes, cadenas modulares) |
| `ZPDF_NOREGJIT=1` | `psc.zig:736` | Sin bucle nativo con estado en registros |
| `ZPDF_NOBATCH=1` | `psc.zig:3769` | Sin motor por lotes (usa `runLoop` de 16 carriles) |
| `ZPDF_NOMASK=1` | `psc.zig:1904`, `:3757` | Sin máscaras de "sin cambios" en bucles |
| `ZPDF_NOMOD=1` | `psc.zig:3696` | Sin reconocimiento de cadenas modulares |
| `ZPDF_DEBUG=1` | varios | Trazas de compilación, bucles, sombreados y mosaicos |
| `ZPDF_PROF=1` | `interp.zig:833` | Perfiles; imprime el trabajo de la primera pasada de un mosaico |
| `ZPDF_NOSS=1` | `interp.zig:1498` | Sin mosaicos por muestras (`fillTilingSS`) |
| `ZPDF_NOREC=1` | `interp.zig:1498` | Sin grabación y repetición de copias de mosaico |
| `ZPDF_TEX=1` | `interp.zig:1498` | Prefiere la textura para celdas pequeñas con muchas copias cuando `ss > 1` |
| `ZPDF_AVGK=x` | `interp.zig:1498` | Multiplica el umbral de celda bajo el que se usa el color medio |
| `ZPDF_NODEFER=1` | `interp.zig:1498` | Sin rellenos aplazados (afecta también a las pasadas de mosaico) |

## Cómo depurar / puntos de extensión

**Depurar una función tipo 4**

1. Extraer el programa: `python tools/a64test/extract.py fichero.pdf prog.ps`.
2. `zig build` y `zig-out/bin/dbg-psc prog.ps`: errores de compilación, valores en 5 puntos y
   tiempo del lote (nota: supone `m = 2`, `n = 3`).
3. Comparar rutas: ejecutar con y sin `ZPDF_NOJIT=1`, `ZPDF_NOBATCH=1`, `ZPDF_NOMOD=1`,
   `ZPDF_NOMASK=1`, `ZPDF_NOREGJIT=1`; si una variante cambia la imagen, el fallo está en esa ruta.
4. `ZPDF_DEBUG=1` muestra `psc: bucle j: R x P tramos, paso de N instrucciones, … nativo, lotes,
   alterno, lotes_jit` y, si procede, `psc: modchain d=…, rondas=…, nivel=…, jit=…`.
5. Para una prueba de regresión, `checkSame`/`checkSameDom` (`psc.zig:4769`, `:5040`) comparan
   bit a bit compilado e intérprete.

**Depurar el JIT AArch64 sin ARM**: `tools/a64test/run_host.sh [carpeta_pdfs]` (emulador +
codificación contra LLVM); con QEMU, `tools/a64test/run.sh`. En macOS, `zig run -lc
ci/jitprobe.zig` dice si `MAP_JIT` y W^X por hilo funcionan.

**Depurar sombreados y mosaicos**: `ZPDF_DEBUG=1` imprime `sh tipo K region …`, tiempos de malla
(`malla: descomprimir/leer/rasterizar`, `retícula al vuelo`) y, para mosaicos,
`mosaico N: celda WxH px, C copias, …` y los tiempos por banda de las pasadas. `ZPDF_NOSS`,
`ZPDF_NOREC` y `ZPDF_AVGK` aíslan estrategias.

**Puntos de extensión**

- *Nueva operación en el JIT*: añadirla a `supported` en `jit.zig:154` y `jit_a64.zig:38`, emitirla
  en todos los generadores (cuerpo en memoria, bucle de registros, paso por lotes) con la misma
  semántica que `Kernel.run`; añadirla a `refRun` (`tools/a64test/common.zig:16`) y al emulador
  (`emu.zig`) y comprobar la codificación con `run_host.sh`.
- *Nueva reescritura canónica*: en `Builder.un/bin/sel` (`psc.zig:107-250`); solo si es exacta en
  `f64`, o condicionada a `nonan`/`zerosSame`. Añadir un caso a las pruebas `formas distintas del
  mismo paso` o `con NaN posible`.
- *JIT x86 en Linux*: variante System V del prólogo/epílogo y de los registros de argumentos en
  `jit.zig`, y `codeAlloc`/`codeSeal` con `mmap`/`mprotect` en `platform.zig`; luego relajar
  `is_x86`.
- *`/Order 3` en tipo 0*: en `evalSampled` (`function.zig:103`).
- *Subdivisión adaptativa de parches*: sustituir la rejilla fija `N = 8` de `tessellatePatch`
  (`shading.zig:424`).
- *Liberar código nativo*: recorrer `Renderer.fns` en `deinit` y llamar a `psc.deinit` para las
  funciones tipo 4 compiladas.

## Glosario breve

- **Carril (lane)**: posición de un vector SIMD; aquí, un punto de evaluación.
- **Tramo**: trozo del programa del nivel superior que acaba en un `if`/`ifelse`.
- **Clase de tramo**: tramos con el mismo grafo de salidas (misma función).
- **Fase**: bucle reconocido (racha de tramos repetidos) más el código hasta el siguiente.
- **Núcleo / contadores**: variables de un paso que determinan el futuro / que solo se incrementan
  en función del núcleo.
- **Hash-consing**: crear cada nodo una sola vez, indexado por su contenido.
- **Prefijo / sufijo**: código antes del primer bucle / después del último.
- **W^X**: política "escribible o ejecutable, nunca ambas".
- **`MAP_JIT`**: indicador de `mmap` de macOS para regiones de código generado con W^X por hilo.
- **LUT**: tabla de consulta de 1024 colores muestreados de la función de un sombreado.
- **`ss`**: sobremuestreo del lienzo en curso (1 en página; 4 en las pasadas de mosaico).
- **Celda / periodo**: contenido del patrón recortado a `/BBox` / rectángulo `XStep × YStep` que
  se repite.
