"""Resumen de ci/reales.sh: fallos, distancia a cada juez y diferencias con el consenso publicado.

    python3 ci/reales_resumen.py SALIDA MEDIR BIN CORPUS
"""
import json
import os
import subprocess
import sys

import numpy as np

salida, medir, bin_, corpus = sys.argv[1:5]
sys.path.insert(0, medir)
import reales  # noqa: E402

of = json.load(open(f'{salida}/corpus_oficial.json'))['paginas']
ci = json.load(open(f'{salida}/corpus_ci.json'))['paginas']
print('juzgables: %d publicadas, %d aquí' % (len(of), len(ci)))
print('solo publicadas:', sorted(set(of) - set(ci)))
print('solo aquí:', sorted(set(ci) - set(of)))
b = {l: dict(np.load(f'{salida}/bloques/{l}.npz')) for l in (*reales.JUECES, 'zigzagpdf')}
fallos = next(r for r in map(json.loads, open(f'{salida}/reales.jsonl')) if r['lector'] == 'zigzagpdf')['fallos']
os.makedirs(f'{salida}/img', exist_ok=True)
for n in sorted(set(fallos) | (set(of) - set(ci))):
    d = {j: round(reales.distintos(b['zigzagpdf'][n], b[j][n]), 4) for j in reales.JUECES
         if n in b[j] and n in b['zigzagpdf']}
    print(n, fallos.get(n, 'no se juzga aquí'), d, 'jueces', of.get(n, {}).get('jueces'))
    for l in b:
        subprocess.run([f'{bin_}/{l}', f'{corpus}/{n}.pdf', '800', f'{salida}/img/{n}.{l}', '1'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
