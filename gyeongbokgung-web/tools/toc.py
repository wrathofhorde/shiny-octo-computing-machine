"""Minimal reader for an unencrypted UE IoStore table of contents (.utoc, version 8)."""
import struct
def load(utoc):
    d=open(utoc,'rb').read()
    ver=d[16]
    hsize,n,nb,besize,nm,mlen,bsize,dirsize,parts=struct.unpack_from('<9I',d,20)
    flags=d[80]; seeds,=struct.unpack_from('<I',d,84); psize,=struct.unpack_from('<Q',d,88); noph,=struct.unpack_from('<I',d,96)
    p=hsize
    ids=[d[p+i*12:p+i*12+12] for i in range(n)]; p+=12*n
    ol=[(int.from_bytes(d[p+i*10:p+i*10+5],'big'),int.from_bytes(d[p+i*10+5:p+i*10+10],'big')) for i in range(n)]; p+=10*n
    p+=4*seeds+4*noph
    blocks=[]
    for i in range(nb):
        e=d[p+i*12:p+i*12+12]
        blocks.append((int.from_bytes(e[0:5],'little'),int.from_bytes(e[5:8],'little'),int.from_bytes(e[8:11],'little'),e[11]))
    p+=12*nb
    methods=[d[p+i*mlen:p+(i+1)*mlen].rstrip(b'\0').decode() for i in range(nm)]; p+=nm*mlen
    if flags&4:
        hs,=struct.unpack_from('<i',d,p); p+=4+hs*2+20*nb
    di=d[p:p+dirsize]
    q=0
    def rd(fmt):
        nonlocal q
        v=struct.unpack_from(fmt,di,q); q+=struct.calcsize(fmt); return v
    def fstr():
        nonlocal q
        L,=rd('<i')
        if L<0: s=di[q:q-2*L-2].decode('utf-16le'); q+=-2*L
        else: s=di[q:q+L-1].decode('latin1'); q+=L
        return s
    mount=fstr()
    c,=rd('<i'); dirs=[rd('<4I') for _ in range(c)]
    c,=rd('<i'); files=[rd('<3I') for _ in range(c)]
    c,=rd('<i'); strs=[fstr() for _ in range(c)]
    out={}
    N=0xffffffff
    def walk(i,path):
        name,child,sib,f=dirs[i]
        if name!=N: path+=strs[name]+'/'
        while f!=N:
            fn,nxt,ud=files[f]; out[path+strs[fn]]=ud; f=nxt
        c=child
        while c!=N:
            walk(c,path); c=dirs[c][2]
    walk(0,mount)
    return dict(n=n,ids=ids,ol=ol,blocks=blocks,methods=methods,bsize=bsize,files=out)
