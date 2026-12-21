"""Resumen de la medida de la integración continua: tiempos por prueba y lector, y si las imágenes
de ZigZagPdf con y sin JIT son idénticas.

    python3 ci/resumen.py resultados.jsonl carpeta_de_ppm
"""
import glob, json, os, sys

res, ppm = sys.argv[1], sys.argv[2]
filas = [json.loads(l) for l in open(res, encoding='utf-8') if l.strip()]
ultimo = {}
for r in filas:
    ultimo[(r['pdf'], r['sesion'], r['lector'])] = r
lectores = sorted({k[2] for k in ultimo}, key=lambda l: (not l.startswith('zigzag'), l))
print('maquina:', filas[-1].get('maquina') if filas else '?')
print(f"{'prueba':28}" + ''.join(f'{l:>18}' for l in lectores))
for pdf, ses in sorted({(k[0], k[1]) for k in ultimo}):
    celdas = []
    for l in lectores:
        r = ultimo.get((pdf, ses, l))
        if not r:
            celdas.append('-'); continue
        pasos = r.get('pasos') or []
        pag = sum(p.get('s', 0) for p in pasos if p.get('paso') != 'abrir')
        abr = sum(p.get('s', 0) for p in pasos if p.get('paso') == 'abrir')
        celdas.append(f"{abr + pag:.4f}s {r.get('rss_mb', 0):.0f}MB" if r['estado'] == 'ok' else r['estado'])
    print(f'{pdf + " " + ses:28}' + ''.join(f'{c:>18}' for c in celdas))
iguales = distintas = 0
for f in sorted(glob.glob(os.path.join(ppm, 'zigzagpdf_*.ppm'))):
    g = f.replace('zigzagpdf_', 'zigzagpdf-jit_')
    if not os.path.exists(g):
        continue
    if open(f, 'rb').read() == open(g, 'rb').read():
        iguales += 1
    else:
        distintas += 1
        print('DISTINTA con JIT:', os.path.basename(f))
print(f'imágenes con y sin JIT: {iguales} idénticas, {distintas} distintas')
# dif como la arena: media del |error| por canal frente a medir/referencia.py (solo donde hay referencia)
try:
    import numpy as np

    def leer(ruta):
        d = open(ruta, 'rb').read()
        partes, pos = [], 0
        while len(partes) < 4:
            while d[pos:pos + 1].isspace(): pos += 1
            ini = pos
            while not d[pos:pos + 1].isspace(): pos += 1
            partes.append(d[ini:pos])
        w, h = int(partes[1]), int(partes[2])
        return np.frombuffer(d[pos + 1:pos + 1 + w * h * 3], np.uint8).reshape(h, w, 3).astype(np.int16)

    for ref in sorted(glob.glob(os.path.join(ppm, 'referencia_*.ppm'))):
        nombre = os.path.basename(ref)[len('referencia_'):-4]
        b = leer(ref)
        celdas = []
        for l in lectores:
            img = os.path.join(ppm, f'{l}_{nombre}.ppm')
            if os.path.exists(img):
                a = leer(img)
                celdas.append(f'{np.abs(a - b).mean():.4f}' if a.shape == b.shape else 'tamaño')
            else:
                celdas.append('-')
        print(f'{"dif " + nombre:28}' + ''.join(f'{c:>18}' for c in celdas))
except ImportError:
    print('sin numpy: no hay columna dif')
sys.exit(1 if distintas else 0)
