#!/usr/bin/env python3
"""Converts the whole palace in the Windows build, and its guide voices, into ../public.

usage: python3 tools/build.py <Gyeongbokgung program folder>
needs: numpy, ffmpeg, node with ooz-wasm (npm install in tools/, or OOZ_WASM=/path/to/ooz-wasm/index.js)
"""
import gzip,json,struct,subprocess,sys,tempfile
from pathlib import Path
import numpy as np
sys.path.insert(0,str(Path(__file__).parent))
import toc,mesh,level,binka,shaders,mobile

game=Path(sys.argv[1])/'Gyeongbokgung/Content'
out=Path(__file__).resolve().parent.parent/'public'; out.mkdir(exist_ok=True)
tmp=Path(tempfile.mkdtemp())

# materials whose pattern is large enough that merging corners would visibly bend it
EXACT={'M_AmiBrick','M_FloorBrick','M_GableBrick','M_Granite','M_Maru','M_Pavers','M_WallBrick','M_Wood',
       'M_Stone','M_Modern','M_City','M_Lattice','M_Ground',
       'M_RidgeWhite','M_RidgeDark'}     # thin ridge lines turn ragged when corners are merged
CELL=20000          # cm; buildings are merged per cell and material so the browser can cull them
# tree_keep: every n-th leaf card of a near tree is kept and enlarged to cover the same area
# forest_keep/forest_scale: every n-th mountain tree is kept and enlarged
# cluster: corners closer than this many metres are merged in untextured parts (0 = keep the original shape)
PROFILES={
 'palace':       dict(tree_keep=8, forest_keep=4, forest_scale=[1.6,1.25,1.6], texture=1024, ground=4096, cluster=0,    trunk=0,   terrain=0),
 'palace-mobile':dict(tree_keep=24,forest_keep=12,forest_scale=[2.6,1.4,2.6],  texture=512,  ground=2048, cluster=0.22, trunk=0.35,terrain=60, light=True),
}

t=toc.load(str(game/'Paks/Gyeongbokgung-Windows.utoc'))
files={p.split('Content/')[-1]:i for p,i in t['files'].items()}
def run(jobs):
    (tmp/'jobs.json').write_text(json.dumps({'ucas':str(game/'Paks/Gyeongbokgung-Windows.ucas'),'jobs':jobs}))
    subprocess.run(['node',str(Path(__file__).with_name('ex.mjs')),str(tmp/'jobs.json')],check=True)
def chunk(index,name):
    off,ln=t['ol'][index]; bs=t['bsize']
    return {'out':str(tmp/name),'skip':off%bs,'len':ln,'blocks':t['blocks'][off//bs:(off+ln-1)//bs+1]}
def extract(wanted): run([chunk(files[n],n) for n in wanted])

def material_shaders():
    """GLSL per material, translated from the compiled shaders (chunk type 8: libraries, 9: code groups)."""
    ids={i:cid for i,cid in enumerate(t['ids']) if cid[11] in (8,9)}
    run([chunk(i,f'shaders/{cid.hex()}') for i,cid in ids.items()])
    on_disk={cid.hex() for cid in ids.values()}
    libraries=[(tmp/f'shaders/{cid.hex()}').read_bytes() for cid in ids.values() if cid[11]==8]
    sizes={}
    for data in libraries:
        lib=shaders._library(data)
        for gid,g in zip(lib['groupids'],lib['groups']): sizes[gid.hex()]=struct.unpack('<4I',g)[2]
    run([{'src':str(tmp/f'shaders/{h}'),'out':str(tmp/f'shaders/{h}.raw'),'size':n} for h,n in sizes.items() if h in on_disk])
    return shaders.translate(libraries,lambda gid:(tmp/f'shaders/{gid.hex()}.raw').read_bytes(),
                             {p.stem:p.read_bytes() for p in (tmp/'Palace/Materials').glob('M_*.uasset')})

print('extracting',flush=True)
extract([n for n in files if n.startswith(('Palace/','Maps/Gyeongbokgung'))])
buildings,instances=level.read(tmp/'Maps/Gyeongbokgung.umap')
print('translating shaders',flush=True)
glsl=material_shaders()
patterned={n for n,code in glsl.items() if 'v2.' in code}     # these need the mesh's UVs
(out/'materials.json').write_text(json.dumps(glsl,separators=(',',':')))

cache={}
def load(name):
    """Sections of a mesh in UE units as (material, positions, uv, triangles), wound to face outwards."""
    if name not in cache:
        d=(tmp/f'Palace/Meshes/{name}.uasset').read_bytes()
        pos,nrm,uv,_,idx,secs=mesh.lod(d); slots=mesh.materials(d); parts=[]
        for slot,first,count in secs:
            tri=idx[first:first+count].reshape(-1,3)
            a,b,c=(pos[tri[:,k]].astype('f8') for k in range(3))
            # swapping Y and Z for glTF mirrors the mesh, so faces must wind against their UE normal
            if (np.cross(b-a,c-a)*nrm[tri[:,0]]).sum()>0: tri=tri[:,[0,2,1]]
            used,local=np.unique(tri,return_inverse=True)
            parts.append((slots[slot],pos[used].astype('f8'),uv[used],local.reshape(-1,3)))
        cache[name]=parts
    return cache[name]

def texture(material,limit):
    """JPEG bytes of the material's texture (at most limit px wide or high), or None."""
    d=(tmp/f'Palace/Materials/{material}.uasset').read_bytes()
    refs=[x.split('/')[-1] for x in mesh.names(d,struct.unpack_from('<IIIIIIiiiiiii',d,0)[12]) if '/T_' in x]
    if not refs: return None
    d=(tmp/f'Palace/Materials/{refs[0]}.uasset').read_bytes()
    for tag,fourcc,block in ((b'PF_DXT1\0',b'DXT1',8),(b'PF_DXT5\0',b'DXT5',16),(b'PF_B8G8R8A8\0',None,0)):
        p=d.find(tag)
        if p>=0: break
    else: raise ValueError(refs[0]+': unknown pixel format')
    w,h=struct.unpack_from('<2I',d,p-16)
    size=(w+3)//4*((h+3)//4)*block if fourcc else w*h*4
    bulk=tmp/f'Palace/Materials/{refs[0]}.ubulk'
    data=(bulk.read_bytes() if bulk.exists() else d[p+len(tag)+12:])[:size]
    assert len(data)==size,refs[0]
    if fourcc:
        (tmp/'t.dds').write_bytes(b'DDS '+struct.pack('<7I44x2I4s5I5I',124,0x81007,h,w,size,0,0,32,4,fourcc,0,0,0,0,0,0x1000,0,0,0,0)+data)
        source=['-i',str(tmp/'t.dds')]
    else:
        (tmp/'t.raw').write_bytes(data)
        source=['-f','rawvideo','-pixel_format','bgra','-video_size',f'{w}x{h}','-i',str(tmp/'t.raw')]
    subprocess.run(['ffmpeg','-v','error','-y',*source,'-vf',f"scale='min({limit},iw)':'min({limit},ih)':force_original_aspect_ratio=decrease",
                    '-q:v','3',str(tmp/'t.jpg')],check=True)
    return (tmp/'t.jpg').read_bytes()

def picture(path):
    """A PNG as JPEG bytes."""
    subprocess.run(['ffmpeg','-v','error','-y','-i',str(path),'-q:v','3',str(tmp/'b.jpg')],check=True)
    return (tmp/'b.jpg').read_bytes()

def phone_pictures():
    """Repeating roof pictures, and a baked picture and four quads for every bracket set."""
    print('baking bracket pictures',flush=True)
    (tmp/'panel.jpg').write_bytes(texture('M_DCPanel',1024))
    # only the full bracket sets; the shallow ones of two halls are small already and a panel cuts them off
    full={n:load(n) for n,_,_ in buildings if 'Bracket' in n and any(m=='M_DCSoro' for m,*_ in load(n))}
    return mobile.stripes(tmp),mobile.bake(full,tmp/'panel.jpg',tmp)

def to_gltf(p): return p[:,[0,2,1]]*0.01     # UE: cm, left handed, Z up -> glTF: m, right handed, Y up

def cluster(pos,uv,tri,size):
    """Vertex clustering: corners in the same size-metre box become one, collapsed and repeated faces go."""
    _,remap=np.unique(np.floor(pos/size).astype('i8'),axis=0,return_inverse=True)
    remap=remap.reshape(-1); count=np.bincount(remap)
    merged=np.stack([np.bincount(remap,pos[:,k])/count for k in range(3)],1)
    first=np.unique(remap,return_index=True)[1]
    tri=remap[tri]
    tri=tri[(tri[:,0]!=tri[:,1])&(tri[:,1]!=tri[:,2])&(tri[:,0]!=tri[:,2])]
    tri=tri[np.unique(np.sort(tri,axis=1),axis=0,return_index=True)[1]]
    if not len(tri): return merged[:0],uv[:0],tri
    used,local=np.unique(tri,return_inverse=True)
    return merged[used],uv[first][used],local.reshape(-1,3)

def build(stem,profile):
    g={'asset':{'version':'2.0'},'extensionsUsed':['KHR_mesh_quantization','EXT_mesh_gpu_instancing'],
       'extensionsRequired':['KHR_mesh_quantization','EXT_mesh_gpu_instancing'],'scene':0,'scenes':[{'nodes':[]}],
       'nodes':[],'meshes':[],'materials':[],'accessors':[],'bufferViews':[],'buffers':[{}],'textures':[],'images':[],'samplers':[{}]}
    buf=bytearray()
    def view(raw,stride=None):
        buf.extend(b'\0'*(-len(buf)%4))
        g['bufferViews'].append({'buffer':0,'byteOffset':len(buf),'byteLength':len(raw),**({'byteStride':stride} if stride else {})})
        buf.extend(raw); return len(g['bufferViews'])-1
    def accessor(a,kind,ctype,bounds=False,stride=None):
        x={'bufferView':view(a.tobytes(),stride),'componentType':ctype,'count':len(a),'type':kind}
        if bounds: x.update(min=a.min(0)[:3].tolist(),max=a.max(0)[:3].tolist())
        g['accessors'].append(x); return len(g['accessors'])-1
    def indices(tri):
        small=tri.max()<65535
        return accessor(tri.reshape(-1).astype('<u2' if small else '<u4'),'SCALAR',5123 if small else 5125)

    light=profile.get('light',False)
    stripes,brackets=phone_pictures() if light else ({},{})
    material_ids={}; textured=set()
    def material(name):
        """Colour, metalness and roughness come from materials.json; the glTF material carries only the texture."""
        def add(jpg):
            g['images'].append({'bufferView':view(jpg),'mimeType':'image/jpeg'})
            g['textures'].append({'source':len(g['images'])-1,'sampler':0}); return {'index':len(g['textures'])-1}
        if name not in material_ids:
            pbr={'metallicFactor':0,'roughnessFactor':0.9}; extra={}
            if name in stripes:
                colour,normal=stripes[name]; pbr['baseColorTexture']=add(colour); extra['normalTexture']=add(normal)
                if name=='tiled_top': pbr['roughnessFactor']=0.62
                textured.add(name)
            elif name.startswith('baked_'):
                pbr['baseColorTexture']=add(picture(brackets[name[6:]][3])); textured.add(name)
                # the sloped panel faces downward, so lift it to match the real pieces
                extra.update(emissiveTexture=pbr['baseColorTexture'],emissiveFactor=[0.5]*3)
            jpg=None if name in textured else texture(name,profile['ground' if name=='M_Ground' else 'texture'])
            if jpg: pbr['baseColorTexture']=add(jpg); textured.add(name)
            g['materials'].append({'name':name,'pbrMetallicRoughness':pbr,'doubleSided':True,**extra})
            material_ids[name]=len(g['materials'])-1
        return material_ids[name]
    def node(**n):
        g['nodes'].append(n); g['scenes'][0]['nodes'].append(len(g['nodes'])-1)
    print('placing',len(buildings),'buildings',flush=True)
    groups={}
    for name,location,yaw in buildings:
        c,s=np.cos(np.radians(yaw)),np.sin(np.radians(yaw))
        rotation=np.array([[c,s,0],[-s,c,0],[0,0,1]])   # row vectors
        parts=load(name)
        if light:
            if name in brackets: p,u,tr,_=brackets[name]; parts=[('baked_'+name,p,u,tr)]
            else: parts=mobile.simplify(parts)
        everything=np.concatenate([p for _,p,_,_ in parts])
        centre=(everything.min(0)+everything.max(0))/2@rotation+location
        cell=tuple((centre[:2]//CELL).astype(int))
        for mat,pos,uv,tri in parts:
            groups.setdefault((cell,mat),[]).append((pos@rotation+location,uv,tri))

    triangles=0
    for (cell,mat),chunks in sorted(groups.items()):
        m=material(mat); base=0; tris=[]
        for p,_,tri in chunks: tris.append(tri+base); base+=len(p)
        pos=to_gltf(np.concatenate([c[0] for c in chunks])); tri=np.concatenate(tris)
        uvs=np.concatenate([c[1] for c in chunks])
        size=profile['terrain'] if mat=='M_Terrain' else 0 if mat in EXACT or mat in textured else profile['cluster']
        if size: pos,uvs,tri=cluster(pos,uvs,tri,size)
        if not len(tri): continue
        # 16-bit positions relative to the group; no normals (the page shades flat), so equal corners can be welded
        centre=(pos.min(0)+pos.max(0))/2; step=max((pos.max(0)-pos.min(0)).max()/2/32767,1e-6)
        q=np.round((pos-centre)/step).astype('<i2')
        key=q.astype('f8')
        if mat in patterned or mat in textured:
            uv=uvs.astype('<f4'); key=np.hstack([key,uv])
        _,first,remap=np.unique(key,axis=0,return_index=True,return_inverse=True)
        tri=remap.reshape(-1)[tri]
        tri=tri[(tri[:,0]!=tri[:,1])&(tri[:,1]!=tri[:,2])&(tri[:,0]!=tri[:,2])]
        if not len(tri): continue
        q4=np.zeros((len(first),4),'<i2'); q4[:,:3]=q[first]
        attributes={'POSITION':accessor(q4,'VEC3',5122,True,8)}
        if mat in patterned or mat in textured: attributes['TEXCOORD_0']=accessor(uv[first],'VEC2',5126)
        g['meshes'].append({'primitives':[{'attributes':attributes,'indices':indices(tri),'material':m}]})
        node(mesh=len(g['meshes'])-1,translation=centre.tolist(),scale=[step]*3)
        triangles+=len(tri)

    def thin(mat,pos,uv,tri,keep):
        """Keeps every keep-th leaf or needle and enlarges it so the crown covers about the same area."""
        if keep==1 or not mat.startswith(('M_Leaf','M_Foliage')): return pos,uv,tri
        # broad leaves are cards of two triangles that share an edge; pine needles are single triangles
        paired=len(tri)>1 and len(np.intersect1d(tri[0],tri[1]))==2
        cards=np.arange(len(tri)//2 if paired else len(tri))[::keep]
        corners=np.concatenate([tri[2*cards],tri[2*cards+1]],axis=1) if paired else tri[cards]
        p=pos[corners]; centre=p.mean(1,keepdims=True); offset=p-centre
        if paired: p=centre+offset*np.sqrt(keep)
        else:       # a needle is thin, so widen it much more than it is lengthened
            far=np.take_along_axis(offset,np.linalg.norm(offset,axis=2).argmax(1)[:,None,None],1)
            axis=far/np.linalg.norm(far,axis=2,keepdims=True)
            along=(offset*axis).sum(2,keepdims=True)*axis
            p=centre+along*keep**0.3+(offset-along)*keep**0.7
        return p.reshape(-1,3),uv[corners].reshape(-1,2),np.arange(corners.size).reshape(-1,3)

    def quaternions(r):
        """Rotation matrices (n x 3 x 3, column convention) -> glTF quaternions x,y,z,w."""
        q=np.empty((len(r),4))
        for i,m in enumerate(r):
            k=np.array([[m[0,0]-m[1,1]-m[2,2],0,0,0],
                        [m[0,1]+m[1,0],m[1,1]-m[0,0]-m[2,2],0,0],
                        [m[0,2]+m[2,0],m[1,2]+m[2,1],m[2,2]-m[0,0]-m[1,1],0],
                        [m[2,1]-m[1,2],m[0,2]-m[2,0],m[1,0]-m[0,1],m[0,0]+m[1,1]+m[2,2]]])/3
            q[i]=np.linalg.eigh(k)[1][:,-1]
        return q

    print('placing instances',flush=True)
    for name,matrices in instances:
        forest=name.startswith('SM_Forest')
        if forest: matrices=matrices[::profile['forest_keep']]
        scale=np.linalg.norm(matrices[:,:3,:3],axis=2)
        rotation=(matrices[:,:3,:3]/scale[:,:,None]).transpose(0,2,1)
        assert np.all(np.linalg.det(rotation)>0.99),name
        swap=[0,2,1]
        rotation=rotation[:,swap][:,:,swap]; scale=scale[:,swap]; translation=to_gltf(matrices[:,3,:3])
        if forest: scale=scale*profile['forest_scale']
        prims=[]
        for mat,pos,uv,tri in load(name):
            m=material(mat)
            p,u,tr=thin(mat,pos,uv,tri,1 if forest or name=='SM_Lantern' else profile['tree_keep'])
            p=to_gltf(p)
            if profile['trunk'] and mat.startswith('M_Bark'): p,u,tr=cluster(p,u,tr,profile['trunk'])
            attributes={'POSITION':accessor(p.astype('<f4'),'VEC3',5126,True)}
            if mat in patterned: attributes['TEXCOORD_0']=accessor(u.astype('<f4'),'VEC2',5126)
            prims.append({'attributes':attributes,'indices':indices(tr),'material':m})
        cell=(translation[:,[0,2]]//(1500 if forest else 200)).astype(int)
        for c in np.unique(cell,axis=0):
            pick=(cell==c).all(1)
            g['meshes'].append({'primitives':prims})
            node(mesh=len(g['meshes'])-1,extensions={'EXT_mesh_gpu_instancing':{'attributes':{
                'TRANSLATION':accessor(translation[pick].astype('<f4'),'VEC3',5126),
                'ROTATION':accessor(quaternions(rotation[pick]).astype('<f4'),'VEC4',5126),
                'SCALE':accessor(scale[pick].astype('<f4'),'VEC3',5126)}}})
            triangles+=sum(g['accessors'][p['indices']]['count']//3 for p in prims)*int(pick.sum())

    g['buffers'][0]['byteLength']=len(buf)
    j=json.dumps(g,separators=(',',':')).encode(); j+=b' '*(-len(j)%4); buf.extend(b'\0'*(-len(buf)%4))
    glb=struct.pack('<4sII',b'glTF',2,28+len(j)+len(buf))+struct.pack('<I4s',len(j),b'JSON')+j+struct.pack('<I4s',len(buf),b'BIN\0')+buf
    (out/f'{stem}.glb.gz').write_bytes(gzip.compress(glb,6,mtime=0))
    print(stem,'glb MB',round(len(glb)/1e6,1),'gzip MB',round((out/f'{stem}.glb.gz').stat().st_size/1e6,1),
          'drawn triangles',triangles,'meshes',len(g['meshes']),'materials',len(g['materials']))

for stem,profile in PROFILES.items(): build(stem,profile)

def sound(stem,target,bitrate):
    stem='Sounds/'+stem
    extract([n for n in (stem+'.uasset',stem+'.ubulk') if n in files])
    binka.decode(str(tmp/(stem+'.ubulk')),str(tmp/(stem+'.uasset')),str(tmp/'v.wav'))
    subprocess.run(['ffmpeg','-v','error','-y','-i',str(tmp/'v.wav'),'-b:a',bitrate,str(out/target)],check=True)

print('sounds',flush=True)
sound('Wind_Loop','wind.mp3','96k'); sound('Insects_Loop','insects.mp3','96k')
data=game/'Data'
(out/'credits.txt').write_bytes((game.parent.parent/'CREDITS.txt').read_bytes())
def read(n): return json.loads((data/n).read_text('utf-8-sig'))
voice=read('voice.json'); english=read('english.json')['names']; stops=read('tour.json')['stops']
places=[]
for i,(ko,v) in enumerate(voice.items()):
    stop=next(s for s in stops if s['ko']==ko and not s['quiet'])
    look=stop['look']; here=stop['path'][-2:]
    for lang in ('ko','en'):
        sound('Voice/'+v[lang]['file'],f'voice-{i:02}-{lang}.mp3','64k')
    places.append({'ko':ko,'en':english.get(ko,ko),'text':{l:v[l]['text'] for l in ('ko','en')},
                   'target':[look[0]/100,look[1]/100],'from':[here[0]/100,here[1]/100]})
(out/'places.json').write_text(json.dumps(places,ensure_ascii=False))
