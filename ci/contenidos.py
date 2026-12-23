# Contenidos grandes para probar el reparto entre hilos: contenidos.py CARPETA [SEMILLAS]
import os,sys,zlib,random
D=sys.argv[1]+'/'
def pdf(name,content,res='',extra=[],cat='',z=False):
    if z: content=zlib.compress(content,1)
    objs=[b'<</Type/Catalog/Pages 2 0 R %s>>'%cat.encode(),b'<</Type/Pages/Kids[3 0 R]/Count 1>>',
      b'<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 600]/Contents 4 0 R/Resources<<%s>>>>'%res.encode(),
      b'<</Length %d%s>>stream\n'%(len(content),b'/Filter/FlateDecode' if z else b'')+content+b'\nendstream']+[e.encode() for e in extra]
    o=b'%PDF-1.7\n';off=[]
    for i,x in enumerate(objs,1): off.append(len(o)); o+=b'%d 0 obj\n'%i+x+b'\nendobj\n'
    s=len(o);o+=b'xref\n0 %d\n0000000000 65535 f \n'%(len(objs)+1)+b''.join(b'%010d 00000 n \n'%a for a in off)
    o+=b'trailer<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n'%(len(objs)+1,s)
    open(D+name,'wb').write(o)
F='<</Type/Font/Subtype/Type1/BaseFont/%s>>'
xy=lambda i:((i%1170)*.5+5,((i//1170)*.9)%590+5)
def tri(i,e=.3):
    x,y=xy(i); return '%.2f %.2f m %.2f %.2f l %.2f %.2f l h f'%(x,y,x+e,y,x+e,y+e)
# 1 trazo gigante, bloques con una curva de vez en cuando
L=['0.1 w']
for i in range(400000):
    x,y=xy(i)
    if i%90001==70000: L.append('%.2f %.2f m %.2f %.2f %.2f %.2f %.2f %.2f c h'%(x,y,x+9,y,x+9,y+9,x,y+9))
    else: L.append('%.2f %.2f m %.2f %.2f l %.2f %.2f l %.2f %.2f l h'%(x,y,x+3,y+.1,x+3,y+2,x+.5,y+3))
pdf('01.pdf',('\n'.join(L)+'\nB').encode())
# 2a color heredado y de trazo
L=['1 J 0.3 w 0 0 0 RG 0 0 0 rg']
for i in range(700000):
    if i%60000==59999: L.append('%s rg'%['1 0 0','0 0 0'][i//60000%2])
    x,y=xy(i); L.append(tri(i)+'\n%.2f %.2f m %.2f %.2f l S'%(x,y+.4,x,y+.4))
pdf('02.pdf','\n'.join(L).encode())
# 2b capa oculta
L=['1 0 0 rg']+[tri(i) for i in range(30000)]
for k in range(4):
    L+=['/OC /MC0 BDC']+[tri(i+30000) for i in range(180000)]+['EMC','0 0 1 rg']+[tri(i+200000*(k%2)) for i in range(60000)]
pdf('03.pdf','\n'.join(L).encode(),'/Properties<</MC0 5 0 R>>',['<</Type/OCG/Name(x)>>'],'/OCProperties<</OCGs[5 0 R]/D<</OFF[5 0 R]/Order[]>>>>')
# 2c TJ con desplazamiento antes de fijar la fuente
L=[]
for i in range(300000):
    x,y=xy(i); L.append('BT 1 0 0 1 %.2f %.2f Tm [-9000] TJ /F1 %s Tf (a) Tj ET'%(x*.3,y,'0.4' if i//37000%2 else '.2'))
    if i%37000==0: L.append('BT /F1 %d Tf ET'%(20+i//37000))
pdf('04.pdf','\n'.join(L).encode(),'/Font<</F1 5 0 R>>',[F%'Helvetica'])
# 2d/2e muchas fuentes
names=['Helvetica','Times-Roman','Courier','Helvetica-Bold','Times-Bold','Courier-Bold','Helvetica-Oblique','Times-Italic','Courier-Oblique','Times-BoldItalic','Symbol','ZapfDingbats']
L=[]
for i in range(400000):
    x,y=xy(i); f=12-(i//30000)%12
    if i%30000==0: L.append('/Fu%02d .4 Tf'%f)
    L.append('BT %.2f %.2f Td (a%d) Tj ET'%(x,y,i%10) if i%60000<50000 else 'BT /Fu%02d .3 Tf 1 0 0 1 %.2f %.2f Tm (b) Tj ET'%(f,x,y))
pdf('06.pdf','\n'.join(L).encode(),'/Font<<'+''.join('/Fu%02d %d 0 R'%(i+1,i+5) for i in range(12))+'>>',[F%n for n in names])
# 2e fuente nueva justo antes de cada corte de bloque (cstream: 128, 256 y luego 512 KB), sin texto hasta el siguiente
c=bytearray(b'/Fv00 .4 Tf 0 g\n'); cut=0; size=128<<10; i=0
for k in range(24):
    cut+=size; size=min(512<<10,size*2)
    while len(c)<cut-1500:
        x,y=xy(i); i+=1; c+=b'BT %.2f %.2f Td (a%d) Tj ET\n'%(x,y,i%10)
    c+=b'/Fv%02d .4 Tf\n'%(k+8)
    while len(c)<cut+200:
        i+=1; c+=tri(i).encode()+b'\n'
pdf('07.pdf',bytes(c),'/Font<<'+''.join('/Fv%02d %d 0 R'%(k,k+5) for k in range(32))+'>>',[F%names[k%10] for k in range(32)])
FN=['Helvetica','Times-Roman','Courier','Helvetica-Bold','Times-Bold','Courier-Bold','Symbol','ZapfDingbats']
def gen(seed):
    r=random.Random(seed); out=[]; size=0; goal=r.randint(3,8)*10**6; W=600; depth=0
    cols=['0 0 0','1 0 0','0 0 1','0.5 0.5 0.5']; i=0
    while size<goal:
        kind=r.randrange(7); s=r.choice([.05,.2,.6,3]); N=r.choice([5,400,6000,25000]); gaps=r.random()<.3; dec=r.randint(1,4)
        n=lambda v:'%.*f'%(dec,v)
        L=[]
        for _ in range(r.randint(0,3)):
            q=r.randrange(12)
            if q<3: L.append(r.choice(cols)+' rg')
            elif q==3: L.append(r.choice(cols)+' RG')
            elif q==4: L.append('%d J %.2f w'%(r.randrange(3),r.choice([.1,.3,.8])))
            elif q==5: L.append('BT /F%d %s Tf ET'%(r.randrange(14),r.choice(['.2','.4','1','9'])))
            elif q==6: L.append('/OC /MC%d BDC'%r.randrange(2)); depth+=1
            elif q==7: L.append('EMC'); depth-=1
            elif q==8: L.append('/P <</MCID %d>> BDC'%i); depth+=1
            elif q==9: L.append('%.1f Tc %d Tz %.1f TL'%(r.choice([0,.1]),r.choice([100,80]),r.choice([1,2])))
            elif q==10: L.append('/DeviceGray cs .3 sc')
            else: L.append('q'); L.append('1 0 0 1 %d %d cm'%(r.randrange(9),r.randrange(9))); L.append('Q' if r.random()<.5 else '')
        giant=kind>=5
        if giant: N*=3; L.append(r.choice(['0.1 w','1 w','0.05 w']))
        dy=max(s*1.5,.5); y0=r.uniform(0,W); fk=r.randrange(14); rare=r.random()<.5; mark=r.random()<.3
        for k in range(N):
            i+=1; x=(k*max(s*1.3,.4))%W; y=(y0+(k*max(s*1.3,.4)//W)*dy)%W; g=' '*(1+(k*7919)%23) if gaps else ' '
            T='%s %s m%s%s %s l %s %s l'%(n(x),n(y),g,n(x+s),n(y),n(x+s),n(y+s))
            if kind==0: t=T+' h f'
            elif kind==1: t=T+' h f\n%s %s m %s %s l S'%(n(x),n(y+.3),n(x),n(y+.3))
            elif kind==2: t='BT 1 0 0 1 %s %s Tm%s[%d] TJ /F%d .3 Tf (ab) Tj ET'%(n(x),n(y),g,-r.choice([500,4000]),fk)
            elif kind==3: t='BT%s%s %s Td [(a%d) -300 (b)] TJ ET'%(g,n(x),n(y),k%10)
            elif kind==4: t='%s rg '%r.choice(cols)+T+' h f'
            elif rare and r.random()<.0002: t='%s %s m %s %s %s %s %s %s c h'%tuple(n(v) for v in(x,y,x+9,y,x+9,y+9,x,y+9))
            else: t=T+(' h' if kind==5 else '')
            if mark and not giant and k%5==0: t='/Span BMC '+t+' EMC'
            L.append(t)
        if giant: L.append(r.choice(['f','B','S','f*','B*']))
        t='\n'.join(L); out.append(t); size+=len(t)
    c='\n'.join(out).encode(); fl=b''
    if r.random()<.6: c=zlib.compress(c,r.choice([1,6])); fl=b'/Filter/FlateDecode'
    if r.random()<.1: c=c[:-len(c)//4]
    F=r.sample(range(14),14); o=[b'<</Type/Catalog/Pages 2 0 R/OCProperties<</OCGs[5 0 R 6 0 R]/D<</OFF[5 0 R]/Order[]>>>>>>',b'<</Type/Pages/Kids[3 0 R]/Count 1>>',
     ('<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 600]/Contents 4 0 R/Resources<</Properties<</MC0 5 0 R/MC1 6 0 R>>/Font<<'+''.join('/F%d %d 0 R'%(k,7+k%8) for k in F)+'>>>>>>').encode(),
     b'<</Length %d%s>>stream\n'%(len(c),fl)+c+b'\nendstream',b'<</Type/OCG/Name(a)>>',b'<</Type/OCG/Name(b)>>']+[('<</Type/Font/Subtype/Type1/BaseFont/%s>>'%f).encode() for f in FN]
    f=b'%PDF-1.7\n'; X=[]
    for k,q in enumerate(o,1): X.append(len(f)); f+=b'%d 0 obj\n'%k+q+b'\nendobj\n'
    p=len(f); f+=b'xref\n0 %d\n0000000000 65535 f \n'%(len(o)+1)+b''.join(b'%010d 00000 n \n'%q for q in X)+b'trailer<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF'%(len(o)+1,p)
    open(D+'azar%d.pdf'%seed,'wb').write(f)
for s in sys.argv[2:]: gen(int(s))
