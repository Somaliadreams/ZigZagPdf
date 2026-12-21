"""Saca el programa de la función PostScript (tipo 4) de un PDF de la arena.
Uso: extract.py entrada.pdf salida.ps   (sin dependencias: busca el flujo con /FunctionType 4)"""
import re, sys, zlib

data = open(sys.argv[1], 'rb').read()
for m in re.finditer(rb'obj\s*<<(.*?)>>\s*stream\r?\n', data, re.S):
    d = m.group(1)
    if not re.search(rb'/FunctionType\s+4', d):
        continue
    s = m.end()
    raw = data[s:data.index(b'endstream', s)]
    if b'/FlateDecode' in d:
        raw = zlib.decompressobj().decompress(raw)
    open(sys.argv[2], 'wb').write(raw)
    print(f'{sys.argv[2]}: {len(raw)} bytes')
    break
else:
    sys.exit(f'{sys.argv[1]}: sin función tipo 4')
