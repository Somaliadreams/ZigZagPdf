// Adaptador de ZigZagPdf (zpdf) para pdf-arena (API en C: zpdf.h). Protocolo: ver ../comun.h.
// Se compila con `medir/arena.py compilar` (ver CMakeLists.txt de esta carpeta).
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "comun.h"
#include "zpdf.h"

enum { MAX_LADO = 16384 };

// PPM (P6) a partir de RGBA opaco, por bloques de filas.
static int escribir_ppm(const char *ruta, const unsigned char *rgba, int w, int h) {
    FILE *f = fopen(ruta, "wb");
    if (!f) return 0;
    int ok = fprintf(f, "P6\n%d %d\n255\n", w, h) > 0;
    enum { FILAS = 64 };
    unsigned char *rgb = (unsigned char *)malloc((size_t)w * FILAS * 3u);
    if (!rgb) ok = 0;
    for (int y = 0; ok && y < h; y += FILAS) {
        int filas = h - y < FILAS ? h - y : FILAS;
        size_t npx = (size_t)w * (size_t)filas;
        const unsigned char *s = rgba + (size_t)y * (size_t)w * 4u;
        for (size_t i = 0; i < npx; i++) {
            rgb[i * 3 + 0] = s[i * 4 + 0];
            rgb[i * 3 + 1] = s[i * 4 + 1];
            rgb[i * 3 + 2] = s[i * 4 + 2];
        }
        ok = fwrite(rgb, 1, npx * 3u, f) == npx * 3u;
    }
    free(rgb);
    return (fclose(f) == 0) && ok;
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "uso: %s FICHERO LADO_PX PREFIJO PAGINA [PAGINA...]\n", argv[0]);
        return 2;
    }
    const char *ruta = argv[1];
    const char *prefijo = argv[3];
    char *fin = NULL;
    long lado = strtol(argv[2], &fin, 10);
    if (!fin || *fin != '\0' || lado <= 0 || lado > MAX_LADO) {
        fprintf(stderr, "zpdf: el lado debe estar entre 1 y %d\n", MAX_LADO);
        return 2;
    }

    evento_motor("ZigZagPdf", zpdf_version());

    char err[256] = {0};
    double t0 = ahora();
    zpdf_doc *doc = zpdf_open_file(ruta, err, sizeof err);
    double dt_abrir = ahora() - t0;
    if (!doc) {
        evento_error("abrir", 0, err[0] ? err : "no se pudo abrir el PDF");
        return 1;
    }
    int paginas = zpdf_page_count(doc);
    evento_abrir(dt_abrir, paginas);

    int errores = 0;
    unsigned char *rgba = NULL;
    size_t rgba_cap = 0;
    for (int i = 4; i < argc; i++) {
        char *pfin = NULL;
        long pedida = strtol(argv[i], &pfin, 10);
        int n = (pfin && *pfin == '\0' && pedida > 0 && pedida <= INT_MAX) ? (int)pedida : 0;
        if (n < 1 || n > paginas) {
            evento_error("pagina", n, "la página no existe");
            errores++;
            continue;
        }

        double tp = ahora();
        zpdf_page_info info;
        int rc = zpdf_get_page_info(doc, n - 1, &info);
        if (rc != ZPDF_OK) {
            evento_error("pagina", n, zpdf_error_string(rc));
            errores++;
            continue;
        }
        // info.width/height: tamaño visible en puntos, con UserUnit y Rotate (612x792 si no vale)
        int wpx = 0, hpx = 0;
        encajar(info.width, info.height, (int)lado, &wpx, &hpx);
        size_t need = (size_t)wpx * (size_t)hpx * 4u;
        if (need > rgba_cap) {
            unsigned char *nb = (unsigned char *)realloc(rgba, need);
            if (!nb) {
                evento_error("pagina", n, "sin memoria");
                errores++;
                continue;
            }
            rgba = nb;
            rgba_cap = need;
        }
        // RGBA sin relleno entre filas: el motor dibuja directamente aquí
        rc = zpdf_render_page(doc, n - 1, wpx, hpx, ZPDF_RGBA, rgba, 0);
        double dt = ahora() - tp;
        if (rc != ZPDF_OK) {
            evento_error("pagina", n, zpdf_error_string(rc));
            errores++;
            continue;
        }
        evento_pagina(n, dt, info.width, info.height, wpx, hpx);

        // el PPM, fuera del tiempo medido
        char ppm[4096];
        if (strlen(prefijo) + 24 >= sizeof ppm) {
            fprintf(stderr, "zpdf: ruta de salida demasiado larga\n");
            errores++;
        } else {
            ruta_ppm(ppm, sizeof ppm, prefijo, n);
            if (!escribir_ppm(ppm, rgba, wpx, hpx)) {
                fprintf(stderr, "zpdf: no se pudo escribir %s\n", ppm);
                errores++;
            }
        }
    }

    free(rgba);
    zpdf_close(doc);
    return errores ? 1 : 0;
}
