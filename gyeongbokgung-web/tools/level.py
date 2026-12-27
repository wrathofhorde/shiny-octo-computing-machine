"""Reads building transforms and instance matrices from the cooked level, without a .usmap.

The level uses two actor classes of its own. A building's "Mesh" component stores StaticMesh (property 4),
RelativeLocation (174) and RelativeRotation (175). An "Instances" component stores the mesh reference near
its start and the per-instance FMatrix array as a bulk array with 128-byte elements.
"""
import struct
import numpy as np
from mesh import names

def read(path):
    d=open(path,'rb').read()
    _,hsize,_,_,_,_,_,imp,exp,bundles,_,_,ipn=struct.unpack_from('<IIIIIIiiiiiii',d,0)
    for o in range(52,80,4):
        n,sb=struct.unpack_from('<II',d,o)
        if 0<n<100000 and 0<sb<10_000_000:
            try: name_map=names(d,o); break
            except (struct.error,IndexError,UnicodeDecodeError): pass
    packages=names(d,ipn)
    imports=[struct.unpack_from('<Q',d,o)[0] for o in range(imp,exp,8)]
    def mesh_of(index):
        if not -len(imports)<=index<0 or imports[-index-1]>>62!=2: return None
        p=packages[(imports[-index-1]>>32)&0x3fffffff]
        return p.split('/')[-1] if '/Meshes/' in p else None
    buildings=[]; instances=[]
    for o in range(exp,bundles,72):
        off,size,name=struct.unpack_from('<QQI',d,o)
        name=name_map[name&0x3fffffff]; b=d[hsize+off:hsize+off+size]
        if name=='Mesh':
            present,start=_properties(b)
            mesh=mesh_of(struct.unpack_from('<i',b,start)[0]); assert mesh
            # the transform vectors are the last values before a 20-byte tail
            vectors=[i for i in (174,175,176) if present.get(i)]
            values={i:struct.unpack_from('<3d',b,len(b)-20-24*(len(vectors)-k)) for k,i in enumerate(vectors)}
            location=values.get(174,(0,0,0)); pitch,yaw,roll=values.get(175,(0,0,0))
            assert abs(pitch)<1e-6 and abs(roll)<1e-6 and 176 not in values
            buildings.append((mesh,np.array(location),yaw))
        elif name=='Instances':
            mesh=next((m for i in range(180,260) if (m:=mesh_of(struct.unpack_from('<i',b,i)[0]))),None)
            if mesh: instances.append((mesh,_matrices(b)))
    return buildings,instances

def _properties(b):
    """Unversioned property header -> ({property index: has a non-zero value}, offset of the first value)."""
    o=0; fragments=[]
    while True:
        v,=struct.unpack_from('<H',b,o); o+=2
        fragments.append((v&0x7f,v&0x80,v>>9))
        if v&0x100: break
    zeros=sum(n for _,z,n in fragments if z); mask=0
    if zeros:
        length=1 if zeros<=8 else 2 if zeros<=16 else 4*((zeros+31)//32)
        mask=int.from_bytes(b[o:o+length],'little'); o+=length
    present={}; index=0; zi=0
    for skip,has_zero,count in fragments:
        index+=skip
        for _ in range(count):
            present[index]=not (has_zero and mask>>zi&1); zi+=bool(has_zero); index+=1
    return present,o

def _matrices(b):
    i=b.find(struct.pack('<I',128))
    while i>=0:
        n,=struct.unpack_from('<I',b,i+4)
        if 0<n<200_000 and i+8+128*n<=len(b):
            m=np.frombuffer(b,'<f8',16*n,i+8).reshape(n,4,4)
            if np.allclose(m[:,:,3],[0,0,0,1]): return m
        i=b.find(struct.pack('<I',128),i+1)
    raise ValueError('instance matrices not found')
