import argparse, os, sys, math, shutil, gc, traceback
import numpy as np
from PIL import Image, PngImagePlugin, ImageOps
try:
    import pi_heif
    pi_heif.register_heif_opener()
except Exception:
    pi_heif = None
try:
    import pillow_avif
except Exception:
    pillow_avif = None

def V(v): return np.asarray(v,dtype=np.float32)
def load(path): return np.asarray(Image.open(path).convert('RGB'),dtype=np.uint8)
def basis(forward, up):
    F=V(forward); F/=np.linalg.norm(F)
    U=V(up); U/=np.linalg.norm(U)
    R=np.cross(F,U); R/=np.linalg.norm(R)
    U=np.cross(R,F); U/=np.linalg.norm(U)
    return F,U,R

def sample_bilinear(img,u,v):
    # u, v: yalnız bu görünüme düşen piksellerin 1 boyutlu dizileri
    h,w=img.shape[:2]
    xf=np.clip((u+1)*.5*(w-1),0,w-1); yf=np.clip((1-(v+1)*.5)*(h-1),0,h-1)
    x0=xf.astype(np.int32); y0=yf.astype(np.int32)
    x1=np.minimum(x0+1,w-1); y1=np.minimum(y0+1,h-1)
    wx=(xf-x0).astype(np.float32)[:,None]; wy=(yf-y0).astype(np.float32)[:,None]
    top=img[y0,x0]*(1-wx)+img[y0,x1]*wx
    bottom=img[y1,x0]*(1-wx)+img[y1,x1]*wx
    return top*(1-wy)+bottom*wy

def smoothstep(a,b,x):
    t=np.clip((x-a)/(b-a),0,1); return t*t*(3-2*t)

def xmp(w,h):
    return f'''<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:GPano="http://ns.google.com/photos/1.0/panorama/" GPano:UsePanoramaViewer="True" GPano:ProjectionType="equirectangular" GPano:FullPanoWidthPixels="{w}" GPano:FullPanoHeightPixels="{h}" GPano:CroppedAreaImageWidthPixels="{w}" GPano:CroppedAreaImageHeightPixels="{h}" GPano:CroppedAreaLeftPixels="0" GPano:CroppedAreaTopPixels="0"/></rdf:RDF></x:xmpmeta>'''

def convert_for_viewer(input_path, output_path):
    with Image.open(input_path) as im:
        try: im.seek(0)
        except Exception: pass
        im=ImageOps.exif_transpose(im)
        if im.mode not in ('RGB','RGBA'):
            im=im.convert('RGBA' if 'A' in im.getbands() else 'RGB')
        os.makedirs(os.path.dirname(output_path),exist_ok=True)
        im.save(output_path,'PNG',compress_level=1)

def lower_priority():
    # SketchUp akıcı kalsın diye birleştirme düşük öncelikte çalışır.
    try:
        import ctypes
        k=ctypes.windll.kernel32
        k.GetCurrentProcess.restype=ctypes.c_void_p
        k.SetPriorityClass.argtypes=[ctypes.c_void_p,ctypes.c_uint32]
        k.SetPriorityClass(k.GetCurrentProcess(),0x00004000)  # BELOW_NORMAL
    except Exception:
        pass

def stitch(a):
    if not a.input: raise RuntimeError('--input gerekli')
    # Riskli parametreleri güvenli aralığa çek.
    W=min(max(a.width,1024),8192)
    band=min(max(a.band,16),256)
    # Bellek yetmezse bir alt çözünürlükle yeniden dene.
    widths=[W]+[w for w in (6144,4096,3072,2048) if w<W]
    for attempt,width in enumerate(widths):
        try:
            _stitch_at(a,width,band if attempt==0 else 32)
            break
        except MemoryError:
            if attempt==len(widths)-1: raise
        gc.collect()
    # Kaynak kareler yalnız başarıdan sonra silinir.
    shutil.rmtree(a.input, ignore_errors=True)

def _stitch_at(a,W,band):
    H=W//2
    fov=a.face_fov if 90.0<=a.face_fov<=130.0 else 100.0
    views=[]
    for i in range(12):
        ang=i*math.pi/6; path=os.path.join(a.input,f'h{i:02d}.png')
        if os.path.isfile(path): views.append((load(path),basis((math.sin(ang),math.cos(ang),0),(0,0,1))))
    for name,f,u in [('up',(0,0,1),(0,1,0)),('down',(0,0,-1),(0,-1,0))]:
        path=os.path.join(a.input,name+'.png')
        if os.path.isfile(path): views.append((load(path),basis(f,u)))
    if len(views)!=14: raise RuntimeError(f'Eksik panorama karesi: {len(views)}/14')
    tanh=math.tan(math.radians(fov/2)); out=Image.new('RGB',(W,H))
    lon=(np.arange(W,dtype=np.float32)+.5)/W*np.float32(2*np.pi)-np.float32(np.pi)
    sin_lon=np.sin(lon)[None,:]; cos_lon=np.cos(lon)[None,:]
    for y0 in range(0,H,band):
        y1=min(H,y0+band)
        lat=((.5-(np.arange(y0,y1,dtype=np.float32)+.5)/H)*np.float32(np.pi))[:,None]
        cl=np.cos(lat)
        X=(cl*sin_lon).ravel(); Y=(cl*cos_lon).ravel(); Z=np.repeat(np.sin(lat).ravel(),W)
        acc=np.zeros((X.size,3),np.float32); ws=np.zeros((X.size,1),np.float32)
        for img,(F,U,R) in views:
            den=X*F[0]+Y*F[1]+Z*F[2]
            idx=np.flatnonzero(den>0.2)
            if not idx.size: continue
            x,y,z,d=X[idx],Y[idx],Z[idx],den[idx]
            u=(x*R[0]+y*R[1]+z*R[2])/(d*tanh); v=(x*U[0]+y*U[1]+z*U[2])/(d*tanh)
            edge=np.maximum(np.abs(u),np.abs(v)); keep=edge<=1
            if not np.any(keep): continue
            idx,u,v,edge,d=idx[keep],u[keep],v[keep],edge[keep],d[keep]
            feather=1-smoothstep(.55,.98,edge)
            weight=((.02+.98*feather)*np.clip(d,0,1)**2.2).astype(np.float32)[:,None]
            acc[idx]+=sample_bilinear(img,u,v)*weight; ws[idx]+=weight
        rgb=np.clip(acc/np.maximum(ws,1e-6),0,255).astype(np.uint8).reshape(y1-y0,W,3)
        out.paste(Image.fromarray(rgb),(0,y0))
    os.makedirs(os.path.dirname(os.path.abspath(a.output)),exist_ok=True)
    meta=PngImagePlugin.PngInfo(); meta.add_text('ProjectionType','equirectangular'); meta.add_text('XML:com.adobe.xmp',xmp(W,H))
    temp=a.output+'.part'
    out.save(temp,'PNG',compress_level=1,pnginfo=meta)
    os.replace(temp,a.output)
    views.clear(); del out; gc.collect()

def main():
    ap=argparse.ArgumentParser()
    ap.add_argument('--convert'); ap.add_argument('--input'); ap.add_argument('--output',required=True)
    ap.add_argument('--width',type=int,default=4096); ap.add_argument('--height',type=int,default=2048)
    ap.add_argument('--face-fov',type=float,default=100.)
    ap.add_argument('--band',type=int,default=64); ap.add_argument('--low-priority',action='store_true')
    a=ap.parse_args()
    if a.low_priority: lower_priority()
    try:
        if a.convert: convert_for_viewer(a.convert,a.output)
        else: stitch(a)
    except BaseException:
        if not a.convert:
            try:
                with open(a.output+'.error.txt','w',encoding='utf-8') as f: f.write(traceback.format_exc())
            except OSError:
                pass
        sys.exit(1)

if __name__=='__main__': main()
