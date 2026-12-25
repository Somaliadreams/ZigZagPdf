# Documentación técnica de ZigZagPdf (`zpdf`)

Referencia interna de cómo funciona el motor y **por qué** está hecho así: estructuras, algoritmos,
decisiones de diseño con sus alternativas y costes, límites conocidos y cómo depurar cada parte.

> **Versión documentada:** 0.1.6 (commit `29be458`). Las referencias `fichero:línea` apuntan a ese
> commit; con el tiempo las líneas se desplazan. Si una cita no cuadra, busca el nombre de la
> función o del campo que la acompaña.

Para compilar y usar el motor, mira el [README principal](../README.md). Esta carpeta es para quien
va a leer, mantener o cambiar el código.

---

## Índice de capítulos

| # | Capítulo | Qué cubre | Ficheros principales |
|---|---|---|---|
| 01 | [Arquitectura general](01-arquitectura.md) | Capas y dependencias entre módulos, API en C, CLI, recorrido completo de `zpdf_render_page`, pool de hilos, memoria, compilación, plataformas, errores, licencia | `build.zig`, `capi.zig`, `main.zig`, `parallel.zig`, `heap.zig`, `platform.zig` |
| 02 | [Lectura del documento](02-documento.md) | Objetos, xref compacta, object streams, reparación de ficheros rotos, cifrado, filtros y predictores, Deflate propio, en paralelo y en dos etapas, árbol de páginas | `syntax.zig`, `doc.zig`, `crypt.zig`, `filters.zig`, `inflate.zig`, `pinflate.zig`, `symflate.zig` |
| 03 | [Intérprete de contenidos y composición](03-interprete.md) | `Renderer`/`Ctx`/`GState`, léxico del contenido, operadores, lienzo perezoso y sus barreras, paralelismo dentro de la página, formularios, grupos, transparencia, reducción 4×4 | `interp.zig`, `render.zig`, `ppar.zig`, `cstream.zig`, `canvas.zig`, `knockout.zig`, `recs.zig` |
| 04 | [Rasterización, geometría y recortes](04-rasterizacion.md) | Cobertura por área exacta, aplanado de Bézier, trazos y guiones, trazos más finos que un píxel, recortes, solapes y costuras, trazados gigantes, nubes de agujas | `raster.zig`, `geom.zig`, `recorte.zig`, `solape.zig`, `bigpath.zig`, `nube.zig` |
| 05 | [Fuentes y dibujo de texto](05-fuentes.md) | Type 1/TrueType/CFF/Type 0/Type 3, de código a glifo, anchos, escritura vertical, sustitución por fuentes del sistema, caché de contornos, modos `Tr`, texto diminuto | `text.zig`, `ttf.zig`, `cff.zig`, `type1.zig`, `encodings.zig`, `dingbats.zig` |
| 06 | [Imágenes y color](06-imagenes-color.md) | Recorrido de una imagen, reducción en dos etapas, máscaras, caché por página, JPEG, JPEG 2000, JBIG2, CCITT, espacios de color | `image.zig`, `jpeg.zig`, `jpx/*`, `jbig2.zig`, `ccitt.zig`, `color.zig` |
| 07 | [Funciones, JIT, sombreados y patrones](07-funciones-sombreados.md) | Funciones 0/2/3/4, compilador PostScript `psc`, JIT x86-64 y AArch64, arnés `a64test`, sombreados 1–7, patrones de mosaico | `function.zig`, `ps.zig`, `psc.zig`, `jit.zig`, `jit_a64.zig`, `shading.zig`, `pattern.zig` |
| 08 | [Texto, búsqueda, navegación y visor](08-texto.md) | Intérprete de extracción propio, posición de glifos, líneas y palabras, Unicode, orden de lectura, búsqueda, outline y enlaces, visor de Windows | `textx/*`, `main.zig`, `viewer_win32.zig`, `viewer/*` |
| 09 | [Pruebas, CI y herramientas](09-pruebas-ci.md) | Estrategia de calidad en capas, `zig build test`, workflows, banco pdf-arena y su nota, herramientas `dbg-*`, medir memoria y pila, cómo añadir pruebas | `.github/workflows/*`, `ci/*`, `test_contenido.zig`, `arena.zig` |

Todos los capítulos siguen la misma estructura: propósito y alcance, mapa de ficheros, cómo
funciona, **decisiones de diseño y tradeoffs**, límites y robustez, rendimiento, opciones y
variables de entorno, cómo depurar y glosario.

### Por dónde empezar

- **Recién llegado:** empieza por el 01 (capas y recorrido de una página), sigue con el 03 (el
  corazón del motor) y después lee lo que necesites.
- **Vas a tocar el dibujo:** lee el 03 y el 04, y sobre todo las secciones de determinismo y
  barreras del lienzo perezoso. Son las reglas que más fácil se rompen sin darse cuenta.
- **Un PDF se ve mal:** usa la sección «Cómo depurar» del capítulo correspondiente y la tabla de
  variables de entorno del [01](01-arquitectura.md#opciones-y-variables-de-entorno).
- **Vas a mandar un cambio:** lee el 09 para saber qué comprueba la CI y cómo reproducirlo en local.

---

## Visión de conjunto

`zpdf` es un motor PDF escrito en Zig 0.15.2 a partir de la norma ISO 32000. **No tiene ninguna
dependencia**: Deflate, JPEG, JPEG 2000, JBIG2, CCITT, los lectores de fuentes, el rasterizador y los
JIT son código propio (unas 64.000 líneas). Se ofrece como biblioteca estática con una API en C
mínima, como CLI (`zpdf`), como adaptador del banco pdf-arena (`zpdf-arena`) y, en Windows, como
visor (`zpdf-view`).

```mermaid
flowchart LR
    subgraph Entrada
        A[Fichero PDF<br/>proyectado en memoria]
    end
    subgraph Documento["02 · Documento"]
        B[xref / object streams<br/>reparación]
        C[Objetos + caché<br/>en la arena del Doc]
        D[Filtros<br/>Flate · LZW · ...]
    end
    subgraph Dibujo["03 · Intérprete"]
        E[Léxico del contenido]
        F[Operadores<br/>GState q/Q]
        G[Lienzo perezoso<br/>RGBA8 premultiplicado]
    end
    subgraph Piezas
        H[04 · Raster<br/>cobertura por área]
        I[05 · Fuentes]
        J[06 · Imágenes y color]
        K[07 · Sombreados<br/>funciones · JIT]
    end
    A --> B --> C --> D --> E --> F --> G
    F --> H & I & J & K --> G
    G --> L[Reducción 4×4<br/>composición sobre blanco]
    L --> M[Búfer RGB/RGBA<br/>del llamador]
    C --> N[08 · Extracción de texto<br/>búsqueda · navegación]
```

El recorrido de `zpdf_render_page`, paso a paso y con nombres de funciones reales, está en
[01 · Recorrido completo de `zpdf_render_page`](01-arquitectura.md).

---

## Principios que atraviesan todo el motor

Estas reglas aparecen en casi todos los capítulos. Conviene tenerlas presentes antes de cambiar nada.

1. **Determinismo bit a bit.** La imagen debe ser idéntica se dibuje con un hilo o con muchos, y con
   JIT o sin él. La CI usa esa igualdad como oráculo principal (serie = paralelo, JIT = intérprete,
   commit base = commit nuevo). Esto obliga a repartir el trabajo en bandas de altura fija, a sumar
   lo mismo en el mismo orden, a no usar FMA en el JIT y a tener un `trig.zig` propio.
   Ver [03](03-interprete.md), [04 · D7](04-rasterizacion.md), [07 · D1](07-funciones-sombreados.md) y [09 · D1](09-pruebas-ci.md).
   *Matiz:* el 04 señala dos sitios donde la igualdad podría no ser exacta (ver «Hallazgos»).

2. **Paralelismo dentro de la página, no entre páginas.** Un pool de hilos propio reparte los datos
   de una página (bandas, filas, bloques de inflate) y aplica especulación verificada. El contenido
   no se divide en bandas. Ver [01 · D6](01-arquitectura.md) y [03 · Paralelismo](03-interprete.md).

3. **Un documento, una llamada a la vez.** No hay estado global por documento, pero ni `Doc` ni
   `Renderer` son seguros entre hilos, y no hay cerrojo interno (`Doc.mutex` existe pero no se usa).
   Documentos distintos sí pueden usarse a la vez desde hilos distintos. El visor lo resuelve con un
   único hilo de trabajo dueño del documento.

4. **Tolerancia antes que rechazo.** `resolve` nunca falla: un objeto roto da `null`. Los errores de
   cada operador se ignoran salvo `OutOfMemory` y `Cancelled`. Las fuentes y las imágenes dañadas se
   recortan con topes fijos. `ZPDF_DEBUG=1` muestra lo que se traga.

5. **Cachés que viven lo que el documento.** Objetos, fuentes, contornos de glifos, funciones,
   texturas de grupos y mallas se guardan en arenas del `Doc` o del `Renderer` y no se desalojan
   hasta `zpdf_close`. Es rápido con documentos repetitivos, pero la memoria crece con documentos
   largos. El visor recicla el `Renderer`; la API en C no puede hacerlo.

6. **Memoria contenida.** El fichero se proyecta con mmap, no se copia, y `releasePages` devuelve al
   sistema lo que ya se ha leído. La xref ocupa 32 bits por objeto. Cada llamador fija su `max_out`
   contra las bombas de descompresión.

7. **Precisión donde se nota.** El lienzo es RGBA de 8 bits premultiplicado, con escapes puntuales a
   16 bits o a coma flotante para lo que se perdería al redondear: trazos más finos que un píxel,
   nubes de agujas, splats de texto diminuto y grupos.

8. **Muchos caminos especiales medidos.** Además del camino general hay atajos para contenidos
   patológicos: trazados gigantes (`bigpath`, el «abismo»), nubes de agujas (`nube`, el «ovillo»),
   recortes incrementales (`Onion`, la «cebolla»), mosaicos con celdas de un píxel… Cada uno existe
   por un PDF concreto del banco. Ganan velocidad, pero cuestan complejidad.

---

## Tradeoffs principales de un vistazo

Una selección de las decisiones más importantes de cada capítulo. La explicación completa
(alternativas, motivos, costes) está en la sección «Decisiones de diseño y tradeoffs» de cada uno.

| Decisión | Qué se gana | Qué se paga | Dónde |
|---|---|---|---|
| Sin dependencias, todo desde la norma | Control total, binario autónomo, licencia limpia, compilación cruzada trivial | Muchísimo código propio que mantener; cada formato (JPX, JBIG2, CFF…) es superficie de fallos | [01 · D1](01-arquitectura.md) |
| Zig 0.15.2 fijado exactamente | Compilaciones reproducibles; se evitan cambios del lenguaje | Atado a los fallos de esa versión (p. ej. SVE/SME en AArch64, que hubo que excluir) | [01 · D2](01-arquitectura.md) |
| API en C mínima (abrir, contar, geometría, dibujar, cerrar) | Contrato pequeño y estable | No expone texto, búsqueda, navegación ni el reciclado del `Renderer` | [01 · D3](01-arquitectura.md) |
| Sin cerrojo en el documento | Ningún coste de sincronización | El llamador debe serializar las llamadas sobre un mismo documento | [01 · D5](01-arquitectura.md), [02 · 4.11](02-documento.md) |
| Xref de una palabra sin generación | La mitad de memoria en ficheros con millones de objetos | No se distinguen generaciones; las entradas libres no se registran | [02 · 4.4](02-documento.md) |
| Inflate propio, paralelo y especulativo | Flujos enormes descomprimidos con todos los núcleos, con resultado exacto | Complejidad alta (marcadores `u16`, anillo con turno); no se comprueba Adler-32 | [02 · 4.12–4.14](02-documento.md) |
| Interpretar desde los bytes; tokens solo si se amortizan | Sin coste de tokenizar en la página normal | Dos caminos de léxico que mantener (`runWindow` y `cstream`) | [03 · 1](03-interprete.md) |
| Lienzo perezoso con barreras explícitas | Fusiona y aplaza escrituras: mucho más rápido | Cualquier escritura por otra vía necesita su barrera, o sale mal sin que nada avise | [03 · 7](03-interprete.md) |
| Página como grupo aislado solo si se nota | Sin coste extra en la mayoría de páginas | Lógica para detectar mezclas no neutras | [03 · 11](03-interprete.md) |
| Cobertura por área exacta en `f32` (sin supermuestreo) | Antialiasing exacto con coste proporcional a las aristas | Más difícil de hacer determinista; costuras entre piezas adyacentes que hay que tratar aparte (`solape`) | [04 · D1–D2](04-rasterizacion.md) |
| Trazo como unión de piezas rellenas con no cero | Sencillo y correcto con CTM anisótropas | Más aristas que un trazador de contorno exacto | [04 · D3](04-rasterizacion.md) |
| Contornos sin hinting, con caché por GID | Una caché que vale para cualquier tamaño o matriz; fiel a la geometría | Texto pequeño algo menos nítido que con hinting | [05 · 1–2](05-fuentes.md) |
| Fuentes del sistema sin fontconfig ni fuentes empaquetadas | Binario pequeño, sin dependencias | El resultado depende de la máquina; sin fuentes del sistema, ese texto no se ve | [05 · 4](05-fuentes.md) |
| Sin CMaps predefinidos de Adobe | Sin tablas enormes en el binario | El CJK antiguo sin fuente incrustada sale mal | [05 · 9](05-fuentes.md), [08 · 6](08-texto.md) |
| Reducción de imágenes en dos etapas | Calidad (media exacta del área) y velocidad | Dos caminos y una caché solo por página | [06 · 1–6](06-imagenes-color.md) |
| Sin gestión ICC; CMYK polinómico ajustado a PDFium | Sin motor de color; resultado parecido al de Chrome | No hay fidelidad colorimétrica real | [06 · 11](06-imagenes-color.md) |
| PostScript tipo 4 compilado a grafo y a código nativo | Funciones costosas (sombreados) varias veces más rápidas | 5.200 líneas de compilador y dos ensambladores; el código nativo no se libera nunca | [07 · D2–D12](07-funciones-sombreados.md) |
| JIT x86 solo en Windows; AArch64 activo por defecto | Solo se activa donde se ha podido verificar | Linux y macOS x86-64 van sin JIT (mismo resultado, más lento) | [07 · D9–D10](07-funciones-sombreados.md) |
| Intérprete de texto propio, separado del de dibujo | Extracción ligera y rápida | Lógica duplicada: hay correcciones que se han tenido que hacer en los dos lados | [08 · 1](08-texto.md) |
| Oráculo byte a byte contra otro commit | No hay imágenes de referencia que mantener | Solo detecta cambios, no si el resultado es correcto; para eso están los jueces externos de la arena | [09 · D1–D2, D9](09-pruebas-ci.md) |
| Solo M1 en cada push | CI barata | Linux x86-64 solo se comprueba a mano y Windows no está en ninguna CI | [09 · D4](09-pruebas-ci.md) |

---

## Hallazgos durante la documentación

Al leer el código para documentarlo han aparecido posibles fallos, código muerto y textos
desactualizados. **Ninguno se ha confirmado con un PDF.** Son conclusiones de leer el código y
conviene revisarlos uno a uno. El detalle está en el capítulo indicado.

### Posibles fallos o comportamientos dudosos

| Hallazgo | Dónde |
|---|---|
| Determinismo incompleto: `raster.fill` con más de 20.000 aristas solo reparte en bandas si hay más de un hilo, y los acumuladores por bloque de `bigpath` no coinciden bit a bit con la suma por bandas (la prueba usa una tolerancia de 1e-4) | [04 · D7](04-rasterizacion.md), `src/render/raster.zig:565`, `src/render/bigpath.zig:1700` |
| La caché de imágenes usa como clave el puntero del espacio de color; Indexed, CalRGB, Lab y Separation/DeviceN crean un espacio nuevo en cada carga y no aciertan nunca | [06 · Observaciones](06-imagenes-color.md), `src/render/image.zig:79` |
| Los espacios de color y sus funciones de tinta no se memorizan, y la arena del `Renderer` crece durante toda su vida | [06 · Observaciones](06-imagenes-color.md) |
| Predictor PNG con `/Columns` distinto de `Width` en la vía de streaming: se pone `pred = 1` y los bytes de filtro se leerían como muestras | [06 · Observaciones](06-imagenes-color.md), `src/render/image.zig:471` |
| Posible carrera: el índice de páginas descomprime object streams en paralelo, y si `/Filter` o `/DecodeParms` fueran indirectos se resolverían desde varios hilos | [02](02-documento.md) |
| `decodeStreamRaw` no comprueba `image_filter`, aunque su comentario dice que sí | [02](02-documento.md) |
| Los búferes `threadlocal` quizá no se liberan cuando `runWithStack` crea un hilo por llamada (posible fuga) | [01](01-arquitectura.md) |
| El seno del JIT solo coincide bit a bit con el de referencia si \|a\| < 2^45; el paso por lotes nativo no excluye `sin`/`cos` | [07](07-funciones-sombreados.md) |
| Fuera de la `/BBox` de un patrón de sombreado se pinta `/Background`; la norma sugiere no pintar nada | [07](07-funciones-sombreados.md) |
| Con un array en `/BM`, `applyExtGState` toma el primer nombre aunque no lo reconozca (`pageBlends` mira todos) | [03](03-interprete.md) |
| Las texturas de grupo no se liberan entre páginas; la sesión de texto del visor nunca libera páginas | [03](03-interprete.md), [08](08-texto.md) |

### Funcionalidad no implementada (según el código)

- `/Matte` en máscaras suaves, `/SMaskInData` y HTJ2K ([06](06-imagenes-color.md)).
- `/Group /CS`, sobreimpresión, `/TR` y `/HT` del estado gráfico, y `/VE` de OCMD ([03](03-interprete.md)).
- CMaps predefinidos de Adobe, tablas CID→Unicode y la lista AGL completa ([05](05-fuentes.md), [08](08-texto.md)).
- Manejadores de seguridad distintos del estándar; la contraseña solo llega por `ZPDF_PASSWORD` ([02](02-documento.md)).
- Selección y copia de texto en el visor, aunque la API (`charAt`, `rangeRects`, `textRange`) está preparada ([08](08-texto.md)).
- La API en C no expone texto, búsqueda ni navegación ([01](01-arquitectura.md)).

### Discrepancias entre documentación y código

| Texto | Realidad en el código | Dónde |
|---|---|---|
| `zpdf.h`: dibuja «en un hilo propio con pila de 16 MB» siempre | Solo si al hilo que llama le quedan menos de 4 MB de pila (el README lo dice bien) | `src/capi.zig:270-273` |
| `capi.zig`: lado máximo «como el adaptador de la arena» | 65536 frente a 16384 en `arena.zig` y en el adaptador C | `src/capi.zig:28` |
| `adaptador/zigzagpdf/README.md`: JIT «x86-64 con AVX2» | El JIT x86 exige Windows y AVX | `src/render/jit.zig:17-18` |
| README: JIT AArch64 «probado en emulador» | La CI lo ejecuta en macOS ARM real (macos-15); `jit_a64.zig:1499` tampoco está al día | [07](07-funciones-sombreados.md) |
| `build.zig`: TSan también «en las pruebas» | Los módulos de prueba no reciben `sanitize_thread` | `build.zig:56` |
| Campo `Doc.mutex` | Declarado y nunca usado | `src/doc.zig:137` |
| Cabecera de `inflate.zig`: raíz de 8 bits para distancias | El código usa 9 | [02](02-documento.md) |
| Comentario de `thinStroke`: la cobertura «se satura a 1» | El código calcula `1 − exp(−v)` | [04](04-rasterizacion.md) |
| `dbg_cff.zig`, `dbg_jpx.zig`, `dbg_bilevel.zig` | No tienen paso en `build.zig` y no compilan solos porque les falta `build_options` (el apaño está en el 09) | [09](09-pruebas-ci.md) |

---

## Variables de entorno más usadas

La tabla completa, con todas las variables que lee `src/` (también las del visor, `ZPDF_VIEW_*`), está en
[01 · Opciones y variables de entorno](01-arquitectura.md). Las más útiles:

| Variable | Efecto |
|---|---|
| `ZPDF_THREADS=N` | Número de hilos del pool |
| `ZPDF_NOJIT=1` | Desactiva el JIT (se lee al compilar cada función, no al evaluarla) |
| `ZPDF_DEBUG=1` | Muestra los errores que se tragan |
| `ZPDF_PROF=1` | Tiempos por categoría en `zpdf-arena` |
| `ZPDF_MEMREP=1` | Pico de memoria (con `-Dmemtrack=true`) |
| `ZPDF_PASSWORD` | Contraseña de un PDF cifrado |
| `ZPDF_NOPPAR` | Sin paralelismo dentro de la página: es la referencia del determinismo |
| `ZPDF_NOCACHE`, `ZPDF_NODEFER`, `ZPDF_NOREC`, `ZPDF_NOSS` | Desactivan caché de grupos, aplazamientos, grabaciones y mosaicos por muestras, para aislar fallos |

---

## Glosario del proyecto

El código y los commits usan nombres propios en español. Los más frecuentes:

| Término | Significado |
|---|---|
| **arena** (pdf-arena) | Banco externo de PDFs y jueces con el que se mide el motor; `zpdf-arena` es su adaptador. No confundir con `ArenaAllocator` |
| **nota de la arena** | Puntuación agregada del banco (`ci/nota.js`) que la CI usa como puerta |
| **jueces** | Motores maduros (MuPDF, PDFium, Poppler y PDFKit) cuyo voto decide qué es correcto en los PDFs reales (`ci/reales.sh`) |
| **abismo** | Trazado gigante, con millones de segmentos, tratado en flujo por `bigpath.zig` |
| **nube de agujas** / **ovillo** | Muchísimos segmentos diminutos; los trata `nube.zig` |
| **cebolla** (`Onion`) | Recortes anidados que se van estrechando, resueltos de forma incremental |
| **solape** | Píxel en el que se tocan bordes de piezas distintas; se trata en `solape.zig` para evitar costuras |
| **splat** | Mancha de tinta exacta para objetos más pequeños que un píxel (texto diminuto, puntos) |
| **lienzo perezoso** | El lienzo acumula y aplaza escrituras; las **barreras** (`preDirect`, `canvasReady`…) obligan a vaciarlas |
| **grabación** (`Recording`) | Dibujo de un formulario o grupo guardado para reproducirlo; una por cada estado heredado distinto |
| **racha de trazado** (`PathRun`) | Secuencia de operadores de trazado leída de una vez por el léxico |
| **pinflate** / **symflate** | Inflate en paralelo (especulativo) e inflate en dos etapas |
| **psc** | Compilador de funciones PostScript tipo 4 a un núcleo vectorial |

Cada capítulo tiene además su propio glosario.

---

## Mantener esta documentación

- Cuando un cambio altere un comportamiento descrito aquí, actualiza el capítulo en el mismo commit,
  sobre todo las secciones de decisiones y de límites.
- Las citas `fichero:línea` se desplazan. Al revisar un capítulo, comprueba que cada cita sigue
  señalando lo que dice el texto.
- Si resuelves algo de «Hallazgos», quítalo de aquí y del capítulo correspondiente.
- Los mensajes de commit explican muy bien el porqué de cada cambio: `git log --format='%h %s' --
  <fichero>` es la mejor fuente para ampliar una decisión.
