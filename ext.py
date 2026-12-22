import re,zlib,sys
d=open(sys.argv[1],'rb').read()
big=[]
for m in re.finditer(rb'stream\r?\n',d):
    if d[m.start()-3:m.start()]==b'end': continue
    e=d.find(b'endstream',m.end())
    if e-m.end()>1000000: big.append((m.end(),e)); print(m.end(),e-m.end(),d[max(0,m.start()-200):m.start()][-120:])
s,e=big[0]
z=d[s:e]
open('c.z','wb').write(z)
o=zlib.decompressobj().decompress(z); print(len(o),len(big))
open('c.txt','wb').write(o)
import re
import sys; sys.exit()
    p=int(len(o)*frac); print('----',frac); print(o[p:p+500].decode('latin1'))
