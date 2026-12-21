"""Da de alta ZigZagPdf en una copia de pdf-arena (solo en la integración continua, no se publica).

    python3 ci/registrar.py RUTA_A_PDF_ARENA NOMBRE...
"""
import sys

raiz, nombres = sys.argv[1], sys.argv[2:]
p = f'{raiz}/medir/arena.py'
s = open(p, encoding='utf-8').read()
alta = ''.join(f"    '{n}': '',\n" for n in nombres)
ancla = "    'boquitapdf': '',\n"
assert s.count(ancla) >= 1, 'arena.py cambió: no encuentro el diccionario de lectores'
s = s.replace(ancla, ancla + alta, 1)
ancla = "'kret-pdf-engine', 'boquitapdf',"
assert ancla in s, 'arena.py cambió: no encuentro la lista de adaptadores en C'
s = s.replace(ancla, ancla + ''.join(f" '{n}'," for n in nombres), 1)
open(p, 'w', encoding='utf-8').write(s)
print('registrados:', ', '.join(nombres))
