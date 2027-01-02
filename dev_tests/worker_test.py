import sys, os, subprocess, tempfile, shutil, argparse
import numpy as np
from PIL import Image
sys.path.insert(0, sys.argv[1]); import omnifly_panorama_worker_rev35 as w

def faces(d, n=512):
    t=np.tan(np.radians(50))
    views=[(f'h{i:02d}',(np.sin(i*np.pi/6),np.cos(i*np.pi/6),0),(0,0,1)) for i in range(12)]
    views+=[('up',(0,0,1),(0,1,0)),('down',(0,0,-1),(0,-1,0))]
    for name,f,u in views:
        f=np.array(f,float); u=np.array(u,float); r=np.cross(f,u)
        a=np.linspace(-t,t,n)
        U,V=np.meshgrid(a,-a)
        p=f+U[...,None]*r+V[...,None]*u
        p/=np.linalg.norm(p,axis=2,keepdims=True)
        Image.fromarray(np.round((p+1)*127.5).astype(np.uint8)).save(os.path.join(d,name+'.png'))

def error(path):
    im=np.asarray(Image.open(path),float); H,W=im.shape[:2]
    lon=(np.arange(W)+.5)/W*2*np.pi-np.pi; lat=(.5-(np.arange(H)+.5)/H)*np.pi
    LON,LAT=np.meshgrid(lon,lat)
    exp=(np.stack([np.cos(LAT)*np.sin(LON),np.cos(LAT)*np.cos(LON),np.sin(LAT)],2)+1)*127.5
    e=np.abs(im-exp); return W,H,e.mean(),e.max()

def args(d,o,width): return argparse.Namespace(input=d,output=o,width=width,band=64,face_fov=100.0)
ok=True
def check(name,c):
    global ok; ok&=bool(c); print(('  OK   ' if c else '  FAIL ')+name)

base=tempfile.mkdtemp()
d=tempfile.mkdtemp(); faces(d); o=os.path.join(base,'a.png'); w.stitch(args(d,o,4096))
W,H,m,x=error(o); check(f'geometri {W}x{H}: ortalama hata {m:.2f}, en büyük {x:.1f} (0-255)', m<1 and x<6 and W==4096)
check('GPano etiketi var', b'GPano:ProjectionType="equirectangular"' in open(o,'rb').read(4000))
check('kaynak klasör silindi', not os.path.exists(d))

# bellek hatası taklidi: 4096 başarısız, alt çözünürlüğe inmeli
d=tempfile.mkdtemp(); faces(d,128); real=w._stitch_at; calls=[]
def fake(a,W,band):
    calls.append((W,band))
    if W>3072: raise MemoryError
    real(a,W,band)
w._stitch_at=fake; o=os.path.join(base,'b.png'); w.stitch(args(d,o,4096)); w._stitch_at=real
check(f'bellek yetmeyince küçültme: {calls}', Image.open(o).size==(3072,1536))

# eksik kare: çıkış kodu 1, hata dosyası, yarım çıktı yok
d=tempfile.mkdtemp(); faces(d,64); os.remove(os.path.join(d,'up.png')); o=os.path.join(base,'c.png')
p=subprocess.run([sys.executable,w.__file__,'--input',d,'--output',o,'--low-priority'])
check('eksik kare: anlaşılır hata', p.returncode==1 and '13/14' in open(o+'.error.txt').read() and not os.path.exists(o))
shutil.rmtree(base); sys.exit(0 if ok else 1)
