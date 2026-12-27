#!/usr/bin/env python3
"""Extracts one building (Geunjeongjeon) and its guide voice from the Windows build into ../public.

usage: python3 tools/build.py <Gyeongbokgung program folder>
needs: numpy, ffmpeg, node with ooz-wasm (npm install in tools/, or OOZ_WASM=/path/to/ooz-wasm/index.js)
"""
import json,struct,subprocess,sys,tempfile
from pathlib import Path
import numpy as np
sys.path.insert(0,str(Path(__file__).parent))
import toc,mesh,binka

game=Path(sys.argv[1])/'Gyeongbokgung/Content'
out=Path(__file__).resolve().parent.parent/'public'; out.mkdir(exist_ok=True)
tmp=Path(tempfile.mkdtemp())

# Base colours are compiled into shaders in the cooked build, so these are hand-picked approximations.
COLOR={'M_Granite':'b9b3a6','M_Stone':'a8a296','M_Pavers':'9d968a','M_Bronze':'5e4b32','M_Phoenix':'aaa294',
 'M_Statue':'a39d90','M_Lacquer':'7a2a1c','M_Pillar':'8a3221','M_DCBeam':'3f7d68','M_DCHead':'3f7d68',
 'M_DCEdge':'d8d3bf','M_DCArm':'3c7a5e','M_DCGreen':'4f8f72','M_DCSoro':'2f6a78','M_DCPanel':'c98a5a',
 'M_DCRafterEnd':'d9b25a','M_DCBuyeon':'4a8a6a','M_Tile':'3a3d40','M_TileEnd':'55585a','M_RidgeWhite':'d9d5cb',
 'M_RidgeDark':'34373a','M_GableBrick':'8d6a52','M_Wood':'6e4a2f','M_Gold':'c9a13b','M_Cushion':'8c2430',
 'M_FloorBrick':'6f6a62','M_Door':'7a3424','M_Transom':'7a3424'}

t=toc.load(str(game/'Paks/Gyeongbokgung-Windows.utoc'))
files={p.split('Content/')[-1]:i for p,i in t['files'].items()}
def extract(names):
    jobs=[]
    for n in names:
        off,ln=t['ol'][files[n]]; bs=t['bsize']
        jobs.append({'out':str(tmp/n),'skip':off%bs,'len':ln,
                     'blocks':t['blocks'][off//bs:(off+ln-1)//bs+1]})
    (tmp/'jobs.json').write_text(json.dumps({'ucas':str(game/'Paks/Gyeongbokgung-Windows.ucas'),'jobs':jobs}))
    subprocess.run(['node',str(Path(__file__).with_name('ex.mjs')),str(tmp/'jobs.json')],check=True)

meshes=sorted(n for n in files if n.startswith('Palace/Meshes/SM_GJJ_') and n.endswith('.uasset'))
extract(meshes)
parts={}
for n in meshes:
    d=(tmp/n).read_bytes()
    pos,nrm,uv,_,idx,secs=mesh.lod(d); slots=mesh.materials(d)
    # UE: cm, left handed, Z up -> glTF: m, right handed, Y up
    pos=pos[:,[0,2,1]]*0.01; nrm=nrm[:,[0,2,1]]
    for slot,first,count in secs:
        tri=idx[first:first+count].reshape(-1,3)
        a,b,c=(pos[tri[:,k]] for k in range(3))
        if (np.cross(b-a,c-a)*nrm[tri[:,0]]).sum()<0: tri=tri[:,[0,2,1]]
        used,local=np.unique(tri,return_inverse=True)
        # textures come out upside down with the stored V, so flip it
        parts.setdefault(slots[slot],[]).append((pos[used],nrm[used],uv[used]*[1,-1]+[0,1],local.reshape(-1).astype('<u4')))

def texture(material):
    """Returns PNG bytes for the material's T_ texture, or None."""
    name='Palace/Materials/T_'+material[2:]+'.uasset'
    if name not in files: return None
    extract([name]); d=(tmp/name).read_bytes(); o=d.find(b'PF_DXT1\0')
    w,h=struct.unpack_from('<2I',d,o-16); size=(w+3)//4*((h+3)//4)*8
    data=d[o+20:o+20+size]; assert len(data)==size
    dds=b'DDS '+struct.pack('<7I44x2I4s5I5I',124,0x81007,h,w,size,0,0,32,4,b'DXT1',0,0,0,0,0,0x1000,0,0,0,0)
    (tmp/'t.dds').write_bytes(dds+data)
    subprocess.run(['ffmpeg','-v','error','-y','-i',str(tmp/'t.dds'),str(tmp/'t.png')],check=True)
    return (tmp/'t.png').read_bytes()

def linear(hexcolor): return [(int(hexcolor[i:i+2],16)/255)**2.2 for i in (0,2,4)]+[1]
g={'asset':{'version':'2.0'},'scene':0,'scenes':[{'nodes':[]}],'nodes':[],'meshes':[],'materials':[],
   'accessors':[],'bufferViews':[],'buffers':[{}],'textures':[],'images':[],'samplers':[{}]}
buf=bytearray()
def view(raw):
    buf.extend(b'\0'*(-len(buf)%4)); g['bufferViews'].append({'buffer':0,'byteOffset':len(buf),'byteLength':len(raw)})
    buf.extend(raw); return len(g['bufferViews'])-1
def accessor(a,kind,ctype,bounds=False):
    x={'bufferView':view(a.tobytes()),'componentType':ctype,'count':len(a),'type':kind}
    if bounds: x.update(min=a.min(0).tolist(),max=a.max(0).tolist())
    g['accessors'].append(x); return len(g['accessors'])-1
for material,chunks in parts.items():
    base=0; idx=[]
    for p,_,_,i in chunks: idx.append(i+base); base+=len(p)
    pos,nrm,uv=(np.concatenate([c[k] for c in chunks]).astype('<f4') for k in range(3))
    nrm/=np.maximum(np.linalg.norm(nrm,axis=1,keepdims=True),1e-6)
    pbr={'metallicFactor':0.7 if material in ('M_Gold','M_Bronze') else 0,'roughnessFactor':0.45 if material in ('M_Gold','M_Bronze','M_Lacquer') else 0.85}
    png=texture(material)
    if png:
        g['images'].append({'bufferView':view(png),'mimeType':'image/png'})
        g['textures'].append({'source':len(g['images'])-1,'sampler':0}); pbr['baseColorTexture']={'index':len(g['textures'])-1}
    else: pbr['baseColorFactor']=linear(COLOR.get(material,'ff00ff'))
    g['materials'].append({'name':material,'pbrMetallicRoughness':pbr,'doubleSided':True})
    g['meshes'].append({'primitives':[{'attributes':{'POSITION':accessor(pos,'VEC3',5126,True),
        'NORMAL':accessor(nrm,'VEC3',5126),'TEXCOORD_0':accessor(uv,'VEC2',5126)},
        'indices':accessor(np.concatenate(idx),'SCALAR',5125),'material':len(g['materials'])-1}]})
    g['nodes'].append({'mesh':len(g['meshes'])-1,'name':material}); g['scenes'][0]['nodes'].append(len(g['nodes'])-1)
g['buffers'][0]['byteLength']=len(buf)
j=json.dumps(g).encode(); j+=b' '*(-len(j)%4); buf.extend(b'\0'*(-len(buf)%4))
(out/'geunjeongjeon.glb').write_bytes(struct.pack('<4sII',b'glTF',2,28+len(j)+len(buf))
    +struct.pack('<I4s',len(j),b'JSON')+j+struct.pack('<I4s',len(buf),b'BIN\0')+buf)

voice=json.loads((game/'Data/voice.json').read_text('utf-8-sig'))['근정전']
for lang in ('ko','en'):
    stem='Sounds/Voice/'+voice[lang]['file']
    extract([stem+'.uasset',stem+'.ubulk'])
    binka.decode(str(tmp/(stem+'.ubulk')),str(tmp/(stem+'.uasset')),str(tmp/'v.wav'))
    subprocess.run(['ffmpeg','-v','error','-y','-i',str(tmp/'v.wav'),'-b:a','64k',str(out/f'geunjeongjeon-{lang}.mp3')],check=True)
(out/'geunjeongjeon.json').write_text(json.dumps({l:voice[l]['text'] for l in ('ko','en')},ensure_ascii=False))
print('materials',len(g['materials']),'triangles',sum(len(c[3]) for v in parts.values() for c in v)//3,'glb MB',round((out/'geunjeongjeon.glb').stat().st_size/1e6,1),
      'missing colours',[m for m in parts if m not in COLOR and 'baseColorTexture' not in g['materials'][list(parts).index(m)]['pbrMetallicRoughness']])
