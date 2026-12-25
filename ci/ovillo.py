"""Banco del ovillo: el de pdf-arena con varias semillas, y variantes que la arena no usa.

    python3 ci/ovillo.py arena ZPDF_ARENA PDF_ARENA SEMILLA...    # PDF_ARENA: copia de pdf-arena
    python3 ci/ovillo.py variantes ZPDF_ARENA [VARIANTE...]

`arena` genera el ovillo de cada semilla y lo compara con la respuesta calculada de la arena y su testigo. Por
defecto con 4 líneas de muestreo por píxel, que añaden unas 0,3 de ruido (LINEAS=16 en el entorno: como la arena, más
lento). `variantes` rellena 80.000 agujas de otras formas (cinco lados, un lado curvo, sentidos mezclados, regla
par-impar, transparencia, recorte) y las compara con su cobertura, exacta a lo largo de cada línea de muestreo.

`dif` es la diferencia media por canal (0..255). `peor zona`: en `arena`, la mayor diferencia media de un bloque de
1/16 de página; en `variantes`, el mayor sesgo (una mancha sube mucho aquí; el grano repartido, no). Sale con 1 si algo
pasa de su límite. Necesita numpy y pillow.
"""
import json
import os
import subprocess
import sys
import tempfile
import zlib
from multiprocessing import Pool

import numpy as np
from PIL import Image

MAX_DIF, MAX_ZONA = 4, 8
P, L, AGUJAS = 500, 12, 80000  # variantes: lado de la página, líneas por píxel y agujas


def dibujar(exe, pdf, lado, prefijo):
    r = subprocess.run([exe, pdf, str(lado), prefijo, '1'], capture_output=True, text=True)
    paso = json.loads(r.stdout.strip().split('\n')[-1])
    if 's' not in paso:
        sys.exit(f'{pdf}: {paso}')
    return np.asarray(Image.open(prefijo + '_p1.ppm').convert('RGB')).astype(float), paso['s']


def zonas(d):
    h = min(d.shape[:2]) // 16
    return d[:h * 16, :h * 16].reshape(16, h, 16, h, -1).mean((1, 3, 4))


def informe(nombre, dif, zona, s, nota=''):
    mal = dif > MAX_DIF or zona > MAX_ZONA or (nota and nota != 'testigo ok')
    print(f'{nombre:12} dif {dif:6.2f}  peor zona {zona:6.1f}  {s:5.2f} s  {nota}{"  MAL" if mal else ""}', flush=True)
    return bool(mal)


# ---------------------------------------------------------------- el de la arena

def arena(exe, copia, semillas):
    sys.path[:0] = [copia, os.path.join(copia, 'medir')]
    import arena as A
    import generar as g
    import referencia as R
    lineas, exacta = int(os.environ.get('LINEAS', 4)), R.cobertura_agujas
    R.cobertura_agujas = lambda v, n, *_, **__: exacta(v, n, lineas)
    mal = 0
    for s in semillas:
        with tempfile.TemporaryDirectory() as d:
            subprocess.run([sys.executable, 'generar.py', 'ovillo', '--semilla', str(s), '--out', d], cwd=copia,
                           check=True, stdout=subprocess.DEVNULL)
            pdf = next(os.path.join(d, f) for f in os.listdir(d) if f.endswith('.pdf'))
            R.N = g.lado_ronda(s)  # (se apunta al generar el PDF: hay que leerlo después)
            img, t = dibujar(exe, pdf, R.N, os.path.join(d, 'z'))
        dif = np.abs(img - np.round(np.clip(R.ref_ovillo(s), 0, 1) * 255))
        mal += informe(f'{s}', dif.mean(), zonas(dif).max(), t, A.testigo_ovillo(img.astype(np.uint8), s) or 'testigo ok')
    return mal


# ---------------------------------------------------------------- variantes

VARIANTES = {  # forma, operador y opacidad
    'triangulo': ('triangulo', 'f', 1), 'mezclado': ('mezclado', 'f', 1), 'pentagono': ('pentagono', 'f', 1),
    'curva': ('curva', 'f', 1), 'par-impar': ('triangulo', 'f*', 1), 'alfa': ('triangulo', 'f', .5),
    'recorte': ('triangulo', f'W n 0 0 {P} {P} re f', 1),
}


def figuras(forma):
    """Las agujas, cada una como lista de contornos (operador, puntos), con 4 decimales."""
    a, w = np.linspace(0, 2 * np.pi, AGUJAS, endpoint=False), .012
    p = P / 2 + .47 * P * np.c_[np.cos(a), np.sin(a)]
    q = P / 2 + .47 * P * np.c_[np.cos(3 * a + .4), np.sin(3 * a + .4)]
    u = (q - p) / (np.hypot(*(q - p).T)[:, None] + 1e-9)
    v = np.c_[-u[:, 1], u[:, 0]] * w
    if forma == 'mezclado':
        v *= np.random.default_rng(5).choice([-1, 1], AGUJAS)[:, None]
    m = (p + q) / 2
    ops = {'pentagono': [('m', p + v), ('l', p - v), ('l', m - .8 * v), ('l', q), ('l', m + .8 * v)],
           'curva': [('m', p + v), ('l', p - v), ('c', m - .9 * v, m - .5 * v, q)]}
    return [(o, *(np.round(x, 4) for x in pts)) for o, *pts in ops.get(forma, [('m', p + v), ('l', p - v), ('l', q)])]


def contenido(ops):
    col = [np.concatenate(pts, 1) for _, *pts in ops]
    fmt = ' '.join(' '.join(['%.4f'] * c.shape[1]) + ' ' + o for (o, *_), c in zip(ops, col)) + ' h'
    return '\n'.join(fmt % tuple(f) for f in np.concatenate(col, 1))


def aristas(ops):
    e, ini, cur = [], ops[0][1], ops[0][1]
    for o, *pts in ops[1:]:
        if o == 'c':
            p0, (p1, p2, p3) = cur, pts
            for t in np.linspace(0, 1, 17)[1:]:
                x = (1 - t)**3 * p0 + 3 * (1 - t)**2 * t * p1 + 3 * (1 - t) * t * t * p2 + t**3 * p3
                e.append(np.c_[cur, x])
                cur = x
        else:
            e.append(np.c_[cur, pts[0]])
            cur = pts[0]
    return np.concatenate(e + [np.c_[cur, ini]])


def _filas(args):
    e, f0, f1, par = args
    lo, hi = np.minimum(e[:, 1], e[:, 3]), np.maximum(e[:, 1], e[:, 3])
    r, out = np.random.default_rng(f0), np.zeros((f1 - f0, P))
    for f in range(f0, f1):
        for k in range(L):
            y = f + (k + r.random()) / L
            c = e[(lo <= y) & (hi > y)]
            if not len(c):
                continue
            x = c[:, 0] + (y - c[:, 1]) * (c[:, 2] - c[:, 0]) / (c[:, 3] - c[:, 1])
            o = np.argsort(x, kind='stable')
            x, vueltas = np.clip(x[o], 0, P), np.cumsum(np.where(c[:, 3] > c[:, 1], 1, -1)[o])[:-1]
            dentro = np.where(vueltas % 2 != 0 if par else vueltas != 0, np.diff(x), 0)
            out[f - f0] += np.diff(np.interp(np.arange(P + 1), x, np.r_[0, np.cumsum(dentro)]))
    return out / L


def cobertura(pool, e, par):
    """Media de la cobertura por líneas horizontales y por verticales (la fila 0, arriba)."""
    h, v = (np.concatenate(pool.map(_filas, [(x, i, i + 25, par) for i in range(0, P, 25)])) for x in (e, e[:, [1, 0, 3, 2]]))
    return ((h + v.T) / 2)[::-1]


def pdf(ruta, cont, alfa):
    z = zlib.compress(cont.encode(), 1)
    objs = [b'<</Type/Catalog/Pages 2 0 R>>', b'<</Type/Pages/Kids[3 0 R]/Count 1>>',
            b'<</Type/Page/Parent 2 0 R/MediaBox[0 0 %d %d]/Contents 4 0 R/Resources<</ExtGState<</G<</ca %g>>>>>>>>' % (P, P, alfa),
            b'<</Filter/FlateDecode/Length %d>>\nstream\n' % len(z) + z + b'\nendstream']
    out, off = b'%PDF-1.7\n', []
    for i, o in enumerate(objs, 1):
        off.append(len(out))
        out += b'%d 0 obj\n' % i + o + b'\nendobj\n'
    x = len(out)
    out += b'xref\n0 5\n0000000000 65535 f \n' + b''.join(b'%010d 00000 n \n' % p for p in off)
    with open(ruta, 'wb') as f:
        f.write(out + b'trailer\n<</Size 5/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n' % x)


def variantes(exe, nombres):
    mal = 0
    with Pool() as pool, tempfile.TemporaryDirectory() as d:
        for n in nombres or VARIANTES:
            forma, op, alfa = VARIANTES[n]
            ops, ruta = figuras(forma), os.path.join(d, 'v.pdf')
            pdf(ruta, f'/G gs 0 0 0 rg\n{contenido(ops)}\n{op}', alfa)
            img, t = dibujar(exe, ruta, P, os.path.join(d, 'z'))
            dif = img[:, :, 0] - 255 * (1 - alfa * cobertura(pool, aristas(ops), op == 'f*'))
            mal += informe(n, np.abs(dif).mean(), np.abs(zonas(dif)).max(), t)
    return mal


if __name__ == '__main__':
    if len(sys.argv) < 3 or sys.argv[1] not in ('arena', 'variantes') or sys.argv[1] == 'arena' and len(sys.argv) < 5:
        sys.exit(__doc__)
    exe = os.path.abspath(sys.argv[2])
    if sys.argv[1] == 'arena':
        sys.exit(arena(exe, os.path.abspath(sys.argv[3]), [int(s) for s in sys.argv[4:]]) > 0)
    sys.exit(variantes(exe, sys.argv[3:]) > 0)
