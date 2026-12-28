"""Phone version of the roofs: tile ribs become a repeating picture, the bracket sets
under the eaves of the large halls become one sloped panel per side with a baked picture.

Everything here works on the mesh's own space (UE units: cm, Z up). Parts are (material, positions,
uv, triangles).A material name ending in '#...' is the same material but must not be clustered.
"""
import shutil,subprocess
from pathlib import Path
import numpy as np

PERIOD=36.2      # spacing of the tile ribs, cm
# Rafters stay as they are: under the eaves they are the same shape as bracket arms and beams.

def pieces(pos,tri):
    """Triangle groups that share corners."""
    _,weld=np.unique(np.round(pos,0),axis=0,return_inverse=True); weld=weld.reshape(-1)
    parent=np.arange(weld.max()+1)
    def find(a):
        while parent[a]!=a: parent[a]=parent[parent[a]]; a=parent[a]
        return a
    for a,b,c in weld[tri]:
        r=find(a); parent[find(b)]=r; parent[find(c)]=r
    out={}
    for i,a in enumerate(weld[tri[:,0]]): out.setdefault(find(a),[]).append(i)
    return [np.array(v) for v in out.values()]

def widths(points):
    """(narrow, long) horizontal size of a piece at any heading, and its long axis."""
    q=points[:,:2]-points[:,:2].mean(0)
    axes=np.linalg.svd(q,full_matrices=False)[2]; w=np.ptp(q@axes.T,axis=0); k=int(w.argmax())
    return w.min(),w.max(),axes[k]

def covering(a,b,c,xy):
    """Which triangles lie over or under the point, and their height there."""
    d=(b[:,1]-c[:,1])*(a[:,0]-c[:,0])+(c[:,0]-b[:,0])*(a[:,1]-c[:,1]); ok=np.abs(d)>1e-6; d=np.where(ok,d,1)
    u=((b[:,1]-c[:,1])*(xy[0]-c[:,0])+(c[:,0]-b[:,0])*(xy[1]-c[:,1]))/d
    v=((c[:,1]-a[:,1])*(xy[0]-c[:,0])+(a[:,0]-c[:,0])*(xy[1]-c[:,1]))/d
    w=1-u-v
    return ok&(u>=-0.01)&(v>=-0.01)&(w>=-0.01), u*a[:,2]+v*b[:,2]+w*c[:,2]

def strip_ribs(material,pos,uv,tri):
    """Removes ribs that have a surface behind them and gives that surface the repeating picture."""
    ribs=[]; rest=[]
    for index in pieces(pos,tri):
        points=pos[np.unique(tri[index])]; narrow,long,axis=widths(points)
        if narrow<30 and long>60: ribs.append((index,points,long,axis))
        else: rest.append(index)
    if not ribs or not rest: return [(material,pos,uv,tri)]
    surface=np.concatenate(rest); owner=np.concatenate([np.full(len(v),i) for i,v in enumerate(rest)])
    a,b,c=(pos[tri[surface,k]] for k in range(3))
    drop=np.zeros(len(tri),bool); carrying=set()
    for index,points,long,axis in ribs:
        centre=points[:,:2].mean(0); hit=None
        for step in (0,-0.25,0.25):
            over,z=covering(a,b,c,centre+axis*long*step)
            over&=(z>points[:,2].min()-80)&(z<points[:,2].max()+80)
            if over.any(): hit=over; break
        if hit is not None: drop[index]=True; carrying.update(owner[hit].tolist())
    n=np.cross(pos[tri[:,1]]-pos[tri[:,0]],pos[tri[:,2]]-pos[tri[:,0]])
    n/=np.maximum(np.linalg.norm(n,axis=1),1e-9)[:,None]
    tiled=np.zeros(len(tri),bool)
    for i in carrying: tiled[rest[i]]=True
    tiled&=(np.abs(n[:,2])>0.3)&~drop
    out=[]
    plain=tri[~drop&~tiled]
    if len(plain):
        used,local=np.unique(plain,return_inverse=True); out.append((material,pos[used],uv[used],local.reshape(-1,3)))
    # The picture repeats along the eave. Roofs mostly run along the mesh's own axes, so use those and
    # neighbouring triangles share corners; hexagonal and octagonal pavilions need their own headings.
    heading=np.degrees(np.arctan2(n[:,0],-n[:,1]))%180
    axis=np.round(heading/90)*90
    heading=np.where(np.abs(heading-axis)>25,np.round(heading/15)*15,axis)%180
    for angle in np.unique(heading[tiled]):
        pick=tri[tiled&(heading==angle)]
        used,local=np.unique(pick,return_inverse=True); p=pos[used]
        u=(p[:,0]*np.cos(np.radians(angle))+p[:,1]*np.sin(np.radians(angle)))/PERIOD
        out.append(('tiled_top',p,np.stack([u,np.full_like(u,0.5)],1),local.reshape(-1,3)))
    return out

def simplify(parts):
    out=[]
    for material,pos,uv,tri in parts:
        if material=='M_Tile': out+=strip_ribs(material,pos,uv,tri)
        else: out.append((material,pos,uv,tri))
    return out

def panels(parts):
    """The four sloped quads that stand in for a bracket set: from the wall panel up to the eave purlin."""
    everything=np.concatenate([p for _,p,_,_ in parts]); lo,hi=everything.min(0),everything.max(0)
    ax,ay=np.abs(np.concatenate([p for m,p,_,_ in parts if m=='M_DCPanel'])[:,:2]).max(0)
    tops=[]
    for material,pos,_,tri in parts:
        if material=='M_DCGreen': tops+=[pos[np.unique(tri[v]),2].max() for v in pieces(pos,tri) if len(v)==20]
    top=max(tops) if tops else max(p[:,2].max() for m,p,_,_ in parts if m=='M_DCEdge')
    ring=lambda x,y,z:[(x,-y,z),(x,y,z),(-x,y,z),(-x,-y,z)]
    low,high=ring(ax,ay,lo[2]),ring(hi[0],hi[1],top)
    return [np.array([low[i],low[j],high[j],high[i]]) for i,j in ((0,1),(1,2),(2,3),(3,0))]

def quad_uv(quad,side):
    """Opposite walls share a picture: rows 0 and 1 of the image."""
    along=quad[1]-quad[0]; along/=np.linalg.norm(along); s=(quad-quad[0])@along
    u=(s-s.min())/(s.max()-s.min())
    return np.stack([u,(side%2+np.array([0.03,0.03,0.97,0.97]))/2],1)

def bake(meshes,panel_picture,work):
    """meshes: {name: parts}. Returns {name: (positions, uv, triangles, png path)} using Blender."""
    data={}
    for name,parts in meshes.items():
        for i,(material,pos,uv,tri) in enumerate(parts):
            data[f'{name}|{i}|{material}|p']=pos*0.01; data[f'{name}|{i}|{material}|u']=uv; data[f'{name}|{i}|{material}|t']=tri
        quads=panels(parts)
        data[f'{name}|low|p']=np.concatenate(quads)*0.01
        data[f'{name}|low|u']=np.concatenate([quad_uv(q,s) for s,q in enumerate(quads)])
    np.savez(work/'brackets.npz',**data)
    blender=shutil.which('blender') or '/Applications/Blender.app/Contents/MacOS/Blender'
    command=[blender,'-b','--python-exit-code','1','-P',str(Path(__file__).with_name('bake_brackets.py')),'--',
             str(work/'brackets.npz'),str(panel_picture),str(work)]
    if shutil.which('render-queue'): command=['render-queue','run','--short','--name','경복궁 공포 텍스처 굽기','--']+command
    subprocess.run(command,check=True,stdout=subprocess.DEVNULL)
    fan=np.concatenate([np.array([[0,1,2],[0,2,3]])+4*i for i in range(4)])
    out={}
    for name in meshes:
        picture=work/f'{name}.png'; assert picture.exists(),name
        uv=data[f'{name}|low|u']
        out[name]=(data[f'{name}|low|p']*100,uv*[1,-1]+[0,1],fan,picture)     # glTF counts v from the top
    return out

def stripe(work,name,colour,width,groove,bump):
    """One period of tile ribs: colour with shaded gaps and the rounded profile as a normal map."""
    x=(np.arange(32)+0.5)/32; on=x<width; k=np.where(on,x/width*2-1,0)
    linear=np.clip(np.array(colour)[None,:]*np.where(on,1-0.25*k*k,groove)[:,None],0,1)
    srgb=np.where(linear<=0.0031308,12.92*linear,1.055*linear**(1/2.4)-0.055)*255
    slope=np.where(on,bump*k/np.sqrt(np.clip(1-(bump*k)**2,0.2,1)),0)
    n=np.stack([slope,np.zeros(32),np.ones(32)],1); n/=np.linalg.norm(n,axis=1,keepdims=True)
    out=[]
    for suffix,row in (('colour',srgb),('normal',(n*0.5+0.5)*255)):
        (work/'stripe.raw').write_bytes(np.tile(row[None],(8,1,1)).astype('u1').tobytes())
        path=work/f'{name}-{suffix}.jpg'
        subprocess.run(['ffmpeg','-v','error','-y','-f','rawvideo','-pix_fmt','rgb24','-s','32x8','-i',str(work/'stripe.raw'),
                        '-q:v','2',str(path)],check=True)
        out.append(path.read_bytes())
    return out

def stripes(work):
    return {'tiled_top':stripe(work,'tile',[0.092,0.094,0.097],0.206/0.362,0.55,0.92)}
