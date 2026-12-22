import subprocess,json,statistics as st,sys
S=435792701
def run(b,f,l,pp):
    r=subprocess.run([b,f,str(l),'/tmp/x',*map(str,pp)],capture_output=True,text=True).stdout
    return [json.loads(x)['s']*1000 for x in r.splitlines() if '"pagina"' in x]
P='../pa/out/'; import glob
per=glob.glob(P+'*pergamino*.pdf')[0]; ab=glob.glob(P+'*abismo*.pdf')[0]
R={k:{'salto':[],'scroll':[],'zoom':[],'gigante':[]} for k in('v010','v011')}
for i in range(15):
    for k in (('v010','v011') if i%2 else ('v011','v010')):
        b='./'+k
        t=run(b,per,992,[500000//5000*50]+list(range(101,121))) if False else run(b,per,992,[60]+list(range(61,81)))
        R[k]['salto'].append(t[0]); R[k]['scroll'].append(st.median(t[1:]))
        R[k]['zoom'].append(run(b,per,3968,[1])[0]); R[k]['gigante'].append(run(b,ab,992,[1])[0])
for m in ('scroll','salto','zoom','gigante'):
    print('AB',m,*[f"{k} med {st.median(R[k][m]):.2f} min {min(R[k][m]):.2f}" for k in R],flush=True)
