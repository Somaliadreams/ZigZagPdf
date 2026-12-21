"""Compara los bytes que genera jit_a64.zig con los que da el ensamblador de LLVM para el
listado equivalente (a64host --asm x.s x.bin; zig cc -c x.s -o x.o). Uso: cmp_enc.py x.o x.bin"""
import struct, sys

def text_section(path):
    d = open(path, 'rb').read()
    assert d[:4] == b'\x7fELF' and d[4] == 2, 'ELF de 64 bits'
    shoff, = struct.unpack_from('<Q', d, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3A)
    secs = [struct.unpack_from('<IIQQQQIIQQ', d, shoff + i * shentsize) for i in range(shnum)]
    stro = secs[shstrndx][4]
    for s in secs:
        name = d[stro + s[0]:d.index(b'\0', stro + s[0])]
        if name == b'.text':
            return d[s[4]:s[4] + s[5]]
    raise SystemExit('sin .text')

llvm = text_section(sys.argv[1])
mine = open(sys.argv[2], 'rb').read()
lines = [l.strip() for l in open(sys.argv[3]).read().splitlines() if l.startswith('\t')] if len(sys.argv) > 3 else None
if len(llvm) != len(mine):
    print(f'tamaños distintos: llvm {len(llvm)} jit {len(mine)}')
bad = 0
for i in range(0, min(len(llvm), len(mine)), 4):
    a, = struct.unpack_from('<I', llvm, i)
    b, = struct.unpack_from('<I', mine, i)
    if a != b:
        bad += 1
        if bad <= 20:
            print(f'{i // 4}: llvm {a:08x} jit {b:08x}  {lines[i // 4] if lines else ""}')
print(f'{len(mine) // 4} instrucciones comparadas, {bad} distintas')
sys.exit(1 if bad or len(llvm) != len(mine) else 0)
