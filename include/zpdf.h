/* zpdf: motor PDF en Zig. API en C de la biblioteca estática (zig build lib).
 *
 * Enlazar con libzpdf.a (Unix) o zpdf.lib (Windows); en Unix, también con -lpthread -lm.
 *
 * Hilos: cada documento es independiente (sin estado global por documento). Un mismo documento
 * admite una llamada a la vez; documentos distintos se pueden usar a la vez desde hilos
 * distintos. zpdf_render_page reparte el dibujo entre todos los núcleos (variable de entorno
 * ZPDF_THREADS para fijar cuántos). Se puede llamar desde cualquier hilo: si al que llama le quedan
 * menos de 4 MB de pila, dibuja en un hilo propio con 16 MB. La imagen no depende del número de hilos.
 *
 * Índices de página: desde 0.
 */
#ifndef ZPDF_H
#define ZPDF_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Formatos de píxel de zpdf_render_page (bytes por píxel). */
#define ZPDF_RGB 3  /* R, G, B */
#define ZPDF_RGBA 4 /* R, G, B, A (A siempre 255: el fondo es blanco y opaco) */

/* Códigos de retorno (0 = bien). */
#define ZPDF_OK 0
#define ZPDF_ERR_ARG (-1)    /* argumento no válido */
#define ZPDF_ERR_PAGE (-2)   /* la página no existe o no se puede leer */
#define ZPDF_ERR_MEM (-3)    /* sin memoria */
#define ZPDF_ERR_RENDER (-4) /* error al dibujar */

typedef struct zpdf_doc zpdf_doc;

/* Geometría de una página. */
typedef struct zpdf_page_info {
    /* Caja efectiva (CropBox dentro de MediaBox), en unidades de usuario, sin girar. */
    double x0, y0, x1, y1;
    /* /UserUnit (1 si no hay). */
    double user_unit;
    /* /Rotate normalizado: 0, 90, 180 o 270. */
    int rotate;
    /* Tamaño visible en puntos: |x1-x0|·user_unit por |y1-y0|·user_unit, intercambiados si
     * rotate es 90 o 270. Si no es finito y positivo, 612 por 792. */
    double width, height;
} zpdf_page_info;

/* Versión del motor, p. ej. "0.1.11". */
const char *zpdf_version(void);

/* Abre un PDF (proyectado en memoria). NULL si falla; entonces, si err no es NULL, deja allí el
 * motivo (terminado en 0, como mucho err_size bytes). La ruta va en UTF-8 (en Windows vale
 * también la página de códigos ANSI). */
zpdf_doc *zpdf_open_file(const char *path, char *err, size_t err_size);

/* Abre un PDF ya en memoria. `data` debe seguir vivo hasta zpdf_close. */
zpdf_doc *zpdf_open_memory(const void *data, size_t len, char *err, size_t err_size);

/* Número de páginas (0 si doc es NULL). */
int zpdf_page_count(const zpdf_doc *doc);

/* Geometría de la página `index`. Devuelve ZPDF_OK o un código de error. */
int zpdf_get_page_info(zpdf_doc *doc, int index, zpdf_page_info *out);

/* Dibuja la página `index` entera, escalada a width×height píxeles (la rotación de /Rotate ya
 * aplicada), sobre fondo blanco, en `buf` con el formato `format` (ZPDF_RGB o ZPDF_RGBA).
 * `stride` es la distancia en bytes entre filas (0: width·format). Con ZPDF_RGBA y stride 0 se
 * dibuja directamente en buf, sin copia. Lado máximo: 65536. */
int zpdf_render_page(zpdf_doc *doc, int index, int width, int height, int format,
                     unsigned char *buf, size_t stride);

/* Texto de un código de error. */
const char *zpdf_error_string(int code);

/* Cierra el documento (NULL no hace nada). */
void zpdf_close(zpdf_doc *doc);

#ifdef __cplusplus
}
#endif

#endif /* ZPDF_H */
