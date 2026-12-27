# UE Bink Audio (ABEU v1, DCT, "Binka 2" coefficient layout), mono or stereo. Written from the format as implemented in FFmpeg/vgmstream.
import struct,sys,wave,numpy as np
RLE=[2,3,4,5,6,8,9,10,11,12,13,14,15,16,32,64]
CRIT=[100,200,300,400,510,630,770,920,1080,1270,1480,1720,2000,2320,2700,3150,3700,4400,5300,6400,7700,9500,12000,15500,24500]
class Bits:
    def __init__(s,b): s.v=int.from_bytes(b,'little'); s.p=0; s.n=len(b)*8
    def get(s,k):
        if s.p+k>s.n: raise EOFError
        r=(s.v>>s.p)&((1<<k)-1); s.p+=k; return r
def decode(ubulk,uasset,out):
    u=open(uasset,'rb').read(); h=u.find(b'ABEU')
    _,ver,ch,_p,rate,samples=struct.unpack_from('<4sBBHII',u,h); assert ver==1 and ch in (1,2)
    N=512 if rate<22050 else 1024 if rate<44100 else 2048; ov=N//16
    half=(rate+1)//2; nb=1
    while nb<25 and half>CRIT[nb-1]: nb+=1
    bands=[2]+[(CRIT[i-1]*N//half)&~1 for i in range(1,nb)]+[N]
    table=np.exp(np.arange(96)*0.15289164787221953)
    basis=np.cos(np.pi*np.outer(2*np.arange(N)+1,np.arange(N))/(2*N)); basis[:,0]=0.5
    basis*=2/np.sqrt(N)
    d=open(ubulk,'rb').read(); p=d.find(b'\x99\x99'); pcm=[]; prev=None
    while d[p:p+2]==b'\x99\x99':
        size,=struct.unpack_from('<H',d,p+2); p+=4; limit=None
        if size==0xffff: size,limit=struct.unpack_from('<HH',d,p); p+=4
        b=Bits(d[p:p+size]); p+=size
        b.get(2)
        xs=[]
        for _channel in range(ch):
            c=np.zeros(N)
            for i in (0,1):
                e=b.get(5); c[i]=np.ldexp(b.get(23),e-23)*(-1 if b.get(1) else 1)
            quant=[table[min(b.get(7),95)] for _ in range(nb)]
            i=2; k=0; q=quant[0]
            while i<N:
                j=min(i+(RLE[b.get(4)]*8 if b.get(1) else 8),N); w=b.get(4)
                if w==0:
                    i=j
                    while bands[k]<i: q=quant[k]; k+=1
                    continue
                mags=[b.get(w) for _ in range(i,j)]
                for m in mags:
                    if bands[k]==i: q=quant[k]; k+=1
                    if m: c[i]=-q*m if b.get(1) else q*m
                    i+=1
            xs.append(basis@c)
        x=np.stack(xs,1)
        if prev is not None:
            r=(np.arange(ov*ch)/(ov*ch)).reshape(ov,ch); x[:ov]=prev*(1-r)+x[:ov]*r   # one ramp across the channels
        prev=x[N-ov:].copy()
        pcm.append(x[:N-ov][:limit//ch] if limit is not None else x[:N-ov])
    y=np.concatenate(pcm)[:samples]
    print(f'{len(y)/rate:.2f}s peak {np.abs(y).max():.0f} rms {np.sqrt((y**2).mean()):.0f}')
    with wave.open(out,'wb') as w:
        w.setnchannels(ch); w.setsampwidth(2); w.setframerate(rate)
        w.writeframes(np.clip(y,-32768,32767).astype('<i2').tobytes())
if __name__=='__main__': decode(*sys.argv[1:])
