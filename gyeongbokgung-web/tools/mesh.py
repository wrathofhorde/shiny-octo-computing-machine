"""Reads LOD0 geometry and material slot names from a cooked UE 5.9 StaticMesh, without a .usmap."""
import struct,numpy as np
def positions(d):
    # FPositionVertexBuffer: Stride=12, NumVertices=N, bulk ElementSize=12, Count=N, N*float3
    pat=struct.pack('<I',12); i=0; res=[]
    while True:
        i=d.find(pat,i)
        if i<0: return res
        if i+16<=len(d):
            s,n,es,c=struct.unpack_from('<4I',d,i)
            if es==12 and n==c and 3<=n<5_000_000 and i+16+12*n<=len(d): res.append((i,n))
        i+=1
def names(d,o):
    n,sb=struct.unpack_from('<II',d,o); o+=16+8*n
    lens=[struct.unpack_from('>H',d,o+2*i)[0] for i in range(n)]; o+=2*n
    out=[]
    for L in lens:
        if L&0x8000:
            L&=0x7fff; o+=o&1; out.append(d[o:o+2*L].decode('utf-16le')); o+=2*L
        else: out.append(d[o:o+L].decode('latin1')); o+=L
    return out
def materials(d):
    f=struct.unpack_from('<IIIIIIiiiiiii',d,0)
    _,hsize,_,_,_,_,_,imp,exp,_,_,_,ipn=f
    pk=names(d,ipn) if ipn>0 else []
    imports=[struct.unpack_from('<Q',d,o)[0] for o in range(imp,exp,8)]
    def pkg(neg):
        k=-neg-1
        if not 0<=k<len(imports) or imports[k]>>62!=2: return None
        p=(imports[k]>>32)&0x3fffffff
        return pk[p] if p<len(pk) and '/Materials/' in pk[p] else None
    # StaticMaterials: int32 count, then fixed-size entries that start with a (negative) package index.
    # Look only where a material's index actually occurs instead of testing every byte.
    best=[]
    for neg in range(-1,-len(imports)-1,-1):
        if pkg(neg) is None: continue
        pat=struct.pack('<i',neg); first=d.find(pat,hsize)
        while first>=0:
            o=first-4; c=struct.unpack_from('<i',d,o)[0]
            if 1<=c<=24:
                for s in (36,40,44):
                    if o+4+s*c>len(d): continue
                    m=[pkg(struct.unpack_from('<i',d,o+4+s*j)[0]) for j in range(c)]
                    if all(m) and len(m)>len(best): best=m
            first=d.find(pat,first+1)
    return [x.split('/')[-1] for x in best]
def lod(d):
    i,n=positions(d)[0]
    pos=np.frombuffer(d,'<f4',3*n,i+16).reshape(n,3)
    q=i+16+12*n+2
    nuv,nv,full,hi=struct.unpack_from('<4I',d,q); q+=16
    assert nv==n and not hi
    es,c=struct.unpack_from('<II',d,q); q+=8
    tan=np.frombuffer(d,'i1',es*c,q).reshape(n,8); q+=es*c
    nrm=tan[:,4:7].astype('f4')/127
    es,c=struct.unpack_from('<II',d,q); q+=8
    uv=np.frombuffer(d,'<f4' if full else '<f2',2*c,q).reshape(n,nuv,2)[:,0].astype('f4'); q+=es*c
    q+=2; st,cv=struct.unpack_from('<II',d,q); q+=8
    color=None
    if cv:
        es,c=struct.unpack_from('<II',d,q); q+=8; color=np.frombuffer(d,'u1',es*c,q).reshape(n,4); q+=es*c
    b32,es,cnt=struct.unpack_from('<III',d,q); q+=12
    idx=np.frombuffer(d,'<u4' if b32 else '<u2',cnt//(4 if b32 else 2),q).astype('u4')
    assert es==1 and idx.max()<n
    for o in range(i-4,max(0,i-4000),-1):
        ns=struct.unpack_from('<i',d,o)[0]
        if not 1<=ns<=32 or o+4+40*ns>i: continue
        secs=[struct.unpack_from('<10I',d,o+4+40*j) for j in range(ns)]
        if secs[0][1]==0 and all(s[1]+3*s[2]<=len(idx) and s[0]<32 and s[4]<n and max(s[5:])<2 for s in secs) and sum(3*s[2] for s in secs)==len(idx):
            return pos,nrm,uv,color,idx,[(s[0],s[1],3*s[2]) for s in secs]
    raise ValueError('sections not found')
