// Prueba de la API en C: zpdf_test A.pdf B.pdf
// Abre dos documentos y los dibuja a la vez desde dos hilos, en RGB (con relleno entre filas) y en
// RGBA, y comprueba que salen iguales que dibujándolos uno tras otro.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "zpdf.h"

#ifdef _WIN32
#include <windows.h>
typedef HANDLE hilo_t;
static DWORD WINAPI entrada(LPVOID p);
static int lanzar(hilo_t *h, void *arg) { return (*h = CreateThread(NULL, 0, entrada, arg, 0, NULL)) != NULL; }
static void esperar(hilo_t h) { WaitForSingleObject(h, INFINITE); CloseHandle(h); }
#else
#include <pthread.h>
typedef pthread_t hilo_t;
static void *entrada(void *p);
static int lanzar(hilo_t *h, void *arg) { return pthread_create(h, NULL, entrada, arg) == 0; }
static void esperar(hilo_t h) { pthread_join(h, NULL); }
#endif

enum { LADO = 400, RELLENO = 13 };

typedef struct {
    zpdf_doc *doc;
    int w, h;
    unsigned char *rgba;
    unsigned char *rgb; // con stride w*3 + RELLENO
    int rc;
} trabajo;

static int dibujar(trabajo *t) {
    int rc = zpdf_render_page(t->doc, 0, t->w, t->h, ZPDF_RGBA, t->rgba, 0);
    if (rc) return rc;
    return zpdf_render_page(t->doc, 0, t->w, t->h, ZPDF_RGB, t->rgb, (size_t)t->w * 3 + RELLENO);
}

#ifdef _WIN32
static DWORD WINAPI entrada(LPVOID p) { trabajo *t = p; t->rc = dibujar(t); return 0; }
#else
static void *entrada(void *p) { trabajo *t = p; t->rc = dibujar(t); return NULL; }
#endif

static int preparar(trabajo *t, const char *ruta) {
    char err[128];
    t->doc = zpdf_open_file(ruta, err, sizeof err);
    if (!t->doc) { fprintf(stderr, "abrir %s: %s\n", ruta, err); return 0; }
    zpdf_page_info pi;
    if (zpdf_get_page_info(t->doc, 0, &pi) != ZPDF_OK) return 0;
    printf("%s: %d páginas, caja [%g %g %g %g] uu=%g rot=%d -> %gx%g pt\n", ruta, zpdf_page_count(t->doc),
           pi.x0, pi.y0, pi.x1, pi.y1, pi.user_unit, pi.rotate, pi.width, pi.height);
    if (pi.width >= pi.height) { t->w = LADO; t->h = (int)(LADO * pi.height / pi.width + 0.5); }
    else { t->h = LADO; t->w = (int)(LADO * pi.width / pi.height + 0.5); }
    t->rgba = malloc((size_t)t->w * t->h * 4);
    t->rgb = malloc(((size_t)t->w * 3 + RELLENO) * t->h);
    return t->rgba && t->rgb;
}

// ¿RGB y RGBA dicen lo mismo, y A es 255?
static int coherente(const trabajo *t) {
    for (int y = 0; y < t->h; y++)
        for (int x = 0; x < t->w; x++) {
            const unsigned char *a = t->rgba + ((size_t)y * t->w + x) * 4;
            const unsigned char *b = t->rgb + (size_t)y * ((size_t)t->w * 3 + RELLENO) + (size_t)x * 3;
            if (a[3] != 255 || a[0] != b[0] || a[1] != b[1] || a[2] != b[2]) return 0;
        }
    return 1;
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "uso: %s A.pdf B.pdf\n", argv[0]); return 2; }
    printf("zpdf %s\n", zpdf_version());
    char err[128];
    if (zpdf_open_file("no-existe.pdf", err, sizeof err) != NULL || !err[0]) { puts("FALLO: abrir lo que no existe"); return 1; }
    printf("abrir lo que no existe: %s\n", err);

    trabajo t[2] = {0}, u[2] = {0};
    for (int i = 0; i < 2; i++)
        if (!preparar(&t[i], argv[1 + i]) || !preparar(&u[i], argv[1 + i])) return 1;
    if (zpdf_render_page(t[0].doc, 99999999, 10, 10, ZPDF_RGB, t[0].rgb, 0) != ZPDF_ERR_PAGE) { puts("FALLO: página inexistente"); return 1; }
    if (zpdf_render_page(t[0].doc, 0, 10, 10, 5, t[0].rgb, 0) != ZPDF_ERR_ARG) { puts("FALLO: formato"); return 1; }

    // uno tras otro
    for (int i = 0; i < 2; i++) {
        u[i].rc = dibujar(&u[i]);
        if (u[i].rc) { printf("FALLO: dibujar %d: %s\n", i, zpdf_error_string(u[i].rc)); return 1; }
        if (!coherente(&u[i])) { printf("FALLO: RGB y RGBA no coinciden (%d)\n", i); return 1; }
    }
    // a la vez
    hilo_t h[2];
    for (int i = 0; i < 2; i++) if (!lanzar(&h[i], &t[i])) { puts("FALLO: hilo"); return 1; }
    for (int i = 0; i < 2; i++) esperar(h[i]);
    for (int i = 0; i < 2; i++) {
        if (t[i].rc) { printf("FALLO: dibujar a la vez %d: %s\n", i, zpdf_error_string(t[i].rc)); return 1; }
        if (memcmp(t[i].rgba, u[i].rgba, (size_t)t[i].w * t[i].h * 4) != 0) { printf("FALLO: a la vez != en serie (%d)\n", i); return 1; }
    }
    for (int i = 0; i < 2; i++) {
        zpdf_close(t[i].doc); zpdf_close(u[i].doc);
        free(t[i].rgba); free(t[i].rgb); free(u[i].rgba); free(u[i].rgb);
    }
    zpdf_close(NULL);
    puts("bien");
    return 0;
}
