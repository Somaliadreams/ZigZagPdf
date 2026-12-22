import subprocess, re, sys, os
V=sys.argv[1:]
def one(v,pdf,lado,pags,env=None):
    o=subprocess.run(['./'+v,pdf,str(lado),'o_'+v]+pags,stdout=subprocess.PIPE,env=dict(os.environ,**(env or {}))).stdout.decode()
    return [float(x)*1000 for x in re.findall(r'"paso":"pagina","n":\d+,"s":([\d.]+)',o)]
A='../pa/out/singularidad_abismo.pdf'
R={}
for r in range(15):
    for v in V:
        R.setdefault(v,[]).append(one(v,A,1008,['1'])[0])
for v in V: R[v].sort(); print(v,'gigante: min %.0f mediana %.0f'%(R[v][0],R[v][7]),flush=True)
a=[open('o_%s_p1.ppm'%v,'rb').read() for v in V]
print('iguales:',all(x==a[0] for x in a), 'dif max', max(max(abs(p-q) for p,q in zip(x[20:],a[0][20:])) for x in a))
