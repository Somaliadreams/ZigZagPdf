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
# (la diferencia con la referencia, y la nota, las saca ci/nota.js)
sys.exit(1 if distintas else 0)
