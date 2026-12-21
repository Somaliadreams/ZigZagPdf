"""Da de alta ZigZagPdf en una copia de pdf-arena (solo en la integración continua, no se publica).

    python3 ci/registrar.py RUTA_A_PDF_ARENA NOMBRE...

Con el registro por lector (medir/contrincantes/<id>.json) basta con crear un fichero por nombre; con
el arena.py antiguo (diccionario LECTORES en el propio fichero) se edita arena.py. La compilación la
hace ci/m1.sh, así que no hace falta tocar compilar().
"""
import json
import os
import sys

raiz, nombres = sys.argv[1], sys.argv[2:]
cont = f'{raiz}/medir/contrincantes'
if os.path.isdir(cont):
    for i, n in enumerate(nombres):
        with open(f'{cont}/{n}.json', 'w', encoding='utf-8') as f:
            json.dump({'id': n, 'orden': 900 + i, 'nota': '', 'comando': 'estandar'}, f, indent=2)
            f.write('\n')
else:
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
