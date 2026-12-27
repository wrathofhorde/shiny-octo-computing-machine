"""Turns the compiled pixel shader of every material into a GLSL snippet for the viewer.

The cooked build has no material graphs, only Direct3D bytecode. The Shader Model 5 variant is plain DXBC, so this
disassembles it, keeps the instructions that feed base colour (o3), metallic (o2.x) and roughness (o2.z), leaves
out decal blending and debug branches, and rewrites the rest as GLSL.
"""
import struct

# --- shader library (chunk type 8) and grouped shader code (chunk type 9) ------------------------------------------
def _u(b): return struct.unpack('<I',b)[0]

def _library(d):
    o=4; out={}
    for key,size in (('maps',8),('hashes',8),('groupids',12),('mapentries',8),('entries',8),('groups',16),('indices',4)):
        n=_u(d[o:o+4]); o+=4
        out[key]=[d[o+i*size:o+i*size+size] for i in range(n)]; o+=n*size
    assert o==len(d)
    return out

def _pixel_shaders(library,index,group):
    off,n=struct.unpack('<2I',library['mapentries'][index])
    for k in range(off,off+n):
        e=struct.unpack('<Q',library['entries'][_u(library['indices'][k])])[0]
        if e&15!=3: continue    # frequency 3 = pixel
        d=group(library['groupids'][(e&0xffffffff)>>4])
        i=d.find(b'DXBC',e>>32)
        yield d[i:i+_u(d[i+24:i+28])]

# --- Direct3D bytecode -----------------------------------------------------------------------------------------
OPS={0:'add',1:'and',2:'break',3:'breakc',11:'ddx',12:'ddy',13:'discard',14:'div',15:'dp2',16:'dp3',17:'dp4',18:'else',21:'endif',22:'endloop',24:'eq',25:'exp',26:'frc',27:'ftoi',28:'ftou',29:'ge',30:'iadd',31:'if',32:'ieq',33:'ige',34:'ilt',35:'imad',36:'imax',37:'imin',38:'imul',39:'ine',40:'ineg',41:'ishl',42:'ishr',43:'itof',45:'ld',47:'log',48:'loop',49:'lt',50:'mad',51:'min',52:'max',54:'mov',55:'movc',56:'mul',57:'ne',59:'not',60:'or',62:'ret',64:'round_ne',65:'round_ni',66:'round_pi',67:'round_z',68:'rsq',69:'sample',72:'sample_l',73:'sample_d',74:'sample_b',75:'sqrt',77:'sincos',78:'udiv',79:'ult',80:'uge',81:'umul',82:'umad',85:'ushr',86:'utof',87:'xor',122:'deriv_rtx_coarse',123:'deriv_rtx_fine',124:'deriv_rty_coarse',125:'deriv_rty_fine',129:'rcp',138:'ubfe',139:'ibfe',140:'bfi',163:'ld_raw',167:'ld_structured'}
TWO_DEST={'sincos','udiv','umul','imul'}
NO_DEST={'if','breakc','discard','ret','else','endif','loop','endloop','break'}
def chunk(blob,name):
    n=struct.unpack_from('<I',blob,28)[0]
    for o in struct.unpack_from(f'<{n}I',blob,32):
        if blob[o:o+4]==name: return blob[o+8:o+8+struct.unpack_from('<I',blob,o+4)[0]]
def operand(t,p):
    tok=t[p]; p+=1
    n=tok&3; mode=(tok>>2)&3; typ=(tok>>12)&255; dim=(tok>>20)&3
    mod=0; ext=tok>>31
    while ext:
        e=t[p]; p+=1
        if e&63==1: mod=(e>>6)&255
        ext=e>>31
    sel=None
    if n==2: sel=('mask',(tok>>4)&15) if mode==0 else ('swz',[(tok>>(4+2*i))&3 for i in range(4)]) if mode==1 else ('one',(tok>>4)&3)
    if typ==4:
        cnt=4 if n==2 else 1
        vals=[struct.unpack('<f',struct.pack('<I',t[p+i]))[0] for i in range(cnt)]; raw=t[p:p+cnt]; p+=cnt
        return dict(type='imm',val=vals,raw=list(raw),mod=mod),p
    idx=[]
    for d in range(dim):
        rep=(tok>>(22+3*d))&7
        if rep==0: idx.append(t[p]); p+=1
        elif rep==2: o,p=operand(t,p); idx.append((0,o))
        elif rep==3: base=t[p]; p+=1; o,p=operand(t,p); idx.append((base,o))
        else: raise ValueError(rep)
    return dict(type=typ,idx=idx,sel=sel,mod=mod),p
def decode(blob):
    b=chunk(blob,b'SHEX') or chunk(blob,b'SHDR'); t=struct.unpack(f'<{len(b)//4}I',b); p=2; out=[]
    while p<len(t):
        tok=t[p]; op=tok&0x7ff
        if op==53: p+=t[p+1]; continue
        ln=(tok>>24)&127
        if op in OPS:
            q=p+1; e=tok>>31
            while e: e=t[q]>>31; q+=1
            args=[]
            while q<p+ln: a,q=operand(t,q); args.append(a)
            out.append(dict(op=OPS[op],sat=(tok>>13)&1,nz=(tok>>18)&1,args=args))
        elif not (88<=op<=106 or 143<=op<=162): out.append(dict(op=f'?{op}',args=[],sat=0))
        p+=ln
    return out
N={0:'r',1:'v',2:'o',3:'x',6:'s',7:'t',8:'cb'}
def fmt(a):
    if a['type']=='imm': s='l('+','.join(f'{v:.6g}' if abs(v)<1e12 and (v==0 or abs(v)>1e-12) else f'0x{r:x}' for v,r in zip(a['val'],a['raw']))+')'
    else:
        s=N.get(a['type'],f"T{a['type']}_")
        idx=[str(i) if isinstance(i,int) else f'[{fmt(i[1])}+{i[0]}]' for i in a['idx']]
        if idx: s+=idx[0]+''.join(f'[{i}]' for i in idx[1:])
        if a['sel']:
            k,v=a['sel']
            s+='.'+(''.join(c for i,c in enumerate('xyzw') if v>>i&1) if k=='mask' else ''.join('xyzw'[i] for i in v) if k=='swz' else 'xyzw'[v])
    return {0:'{}',1:'-{}',2:'|{}|',3:'-|{}|'}[a['mod']].format(s)
def text(ins): return [f"{i['op']}{'_sat' if i['sat'] else ''} "+', '.join(fmt(a) for a in i['args']) for i in ins]

# --- slicing and GLSL ------------------------------------------------------------------------------------------
XYZW='xyzw'
def lanes(a):  # destination write mask
    k,v=a['sel']; return [i for i in range(4) if v>>i&1]
def used(a,dl,op):
    if a['type']!=0: return set()
    k,v=a['sel']
    r=a['idx'][0]
    if k=='one': return {(r,v)}
    n={'dp2':[0,1],'dp3':[0,1,2],'dp4':[0,1,2,3]}.get(op,dl)
    return {(r,v[i]) for i in n}
def output(ins,reg,lane):
    """index, source operand of the write to output register reg.lane"""
    for i in range(len(ins)-1,-1,-1):
        x=ins[i]
        if x['args'] and x['args'][0].get('type')==2 and x['args'][0]['idx']==[reg] and lane in lanes(x['args'][0]): return i,x['args'][-1]
def _slice(ins):
    ins=list(ins); flag=None
    for i,x in enumerate(ins):  # decals never apply here: keep the value from before the decal blend
        a=x['args']
        if x['op']=='lt' and a[2].get('type')==8 and a[2]['idx']==[0,223]:
            y=ins[i+1]['args'][0]; flag=(y['idx'][0],lanes(y)[0])
        elif x['op']=='movc' and flag and a[1].get('type')==0 and a[1]['idx'][0]==flag[0] and a[1]['sel'][1][0]==flag[1]:
            ins[i]=dict(op='mov',sat=0,args=[a[0],a[3]])
    for i,x in enumerate(ins):  # per-instance random (leaf tint): the viewer supplies it as "rnd"
        if x['op']=='ld_structured' and x['args'][2]['type']=='imm' and x['args'][2]['raw'][0]==12 and ins[i-1]['op']=='if' and ins[i+3]['op']=='endif':
            d=x['args'][0]
            for k in range(i-1,i+4): ins[k]=dict(op='nop',sat=0,args=[])
            ins[i]=dict(op='mov',sat=0,args=[d,dict(type='rnd',mod=0)])
            break
    outs={}; live=set(); need={}
    for name,reg,ls in (('col',3,(0,1,2)),('metal',2,(0,)),('rough',2,(2,))):
        for l in ls:
            i,src=output(ins,reg,l); need.setdefault(i,[]).append((name,l,src))
    top=max(need); keep=[]; blocks=[]   # [has kept instruction, endif index, else index]
    for i in range(top,-1,-1):
        x=ins[i]; op=x['op']; a=x['args']
        if i in need:
            for name,l,src_ in need[i]:
                live|=used(src_,[l],'mov'); outs[(name,l)]=(src_,l)
            keep.append(i)
            for blk in blocks: blk[0]=True
            continue
        if op=='endif': blocks.append([False,i,None]); continue
        if op=='else': blocks[-1][2]=i; continue
        if op=='if':
            has,end,els=blocks.pop()
            if has:
                keep+=[i,end]+([els] if els is not None else [])
                for y in a: live|=used(y,[0],op)
            continue
        if not a: continue
        dests=a[:2] if op in TWO_DEST else a[:1]; srcs=a[len(dests):]
        hit=False; dl=set()
        for dst in dests:
            if dst.get('type')==0:
                w={(dst['idx'][0],c) for c in lanes(dst)}
                if w&live:
                    hit=True; dl|=set(lanes(dst))
                    if not blocks: live-=w
        if hit:
            keep.append(i)
            for blk in blocks: blk[0]=True
            for y in srcs: live|=used(y,sorted(dl),op)
    return ins,sorted(keep),live,need
def num(v): 
    s=f'{v:.9g}'; return s if any(c in s for c in '.e') else s+'.0'
def src(a,inputs):
    if a['type']=='rnd': return 'vec4(rnd)'
    if a['type']=='imm':
        v=a['val']; e=f'vec4({",".join(num(x) for x in v)})' if len(v)==4 else f'vec4({num(v[0])})'
    else:
        k,s=a['sel']; sw=''.join(XYZW[i] for i in s) if k=='swz' else XYZW[s]*4 if k=='one' else 'xyzw'
        t=a['type']
        if t==0: e=f"r{a['idx'][0]}.{sw}"
        elif t==1: inputs.add(f"v{a['idx'][0]}"); e=f"v{a['idx'][0]}.{sw}"
        elif t==8: inputs.add(f"cb{a['idx'][0]}[{a['idx'][1]}]"); e='vec4(0.0)'
        else: raise ValueError(t)
    return {0:'{}',1:'(-{})',2:'abs({})',3:'(-abs({}))'}[a['mod']].format(e)
BIN={'mul':'{}*{}','add':'{}+{}','div':'{}/{}','max':'max({},{})','min':'min({},{})','ge':'vec4(greaterThanEqual({},{}))','lt':'vec4(lessThan({},{}))','eq':'vec4(equal({},{}))','ne':'vec4(notEqual({},{}))','and':'{}*{}','or':'max({},{})'}
UN={'mov':'{}','round_ni':'floor({})','round_pi':'ceil({})','round_z':'trunc({})','round_ne':'roundEven({})','frc':'fract({})','sqrt':'sqrt({})','rsq':'inversesqrt({})','exp':'exp2({})','log':'log2({})','rcp':'1.0/{}','utof':'{}','itof':'{}','ftoi':'trunc({})','ftou':'trunc({})','deriv_rtx_coarse':'dFdx({})','deriv_rty_coarse':'dFdy({})','deriv_rtx_fine':'dFdx({})','deriv_rty_fine':'dFdy({})','ddx':'dFdx({})','ddy':'dFdy({})'}
def _body(ins):
    ins,keep,live,need=_slice(ins); inputs=set(); L=[]; regs=set()
    for i in keep:
        if i in need:
            for name,l,s in need[i]:
                e=src(s,inputs)+'.'+XYZW[l]
                L.append(f'o_{name}{"."+XYZW[l] if name=="col" else ""} = {e};')
            continue
        x=ins[i]; op=x['op']; a=x['args']
        if op=='if': L.append(f'if (({src(a[0],inputs)}).x {"!=" if x["nz"] else "=="} 0.0) {{'); continue
        if op=='else': L.append('} else {'); continue
        if op=='endif': L.append('}'); continue
        def put(d,e):
            if d.get('type')!=0: return
            r=d['idx'][0]; regs.add(r); w=''.join(XYZW[c] for c in lanes(d))
            if x['sat']: e=f'clamp({e},0.0,1.0)'
            L.append(f'r{r}.{w} = ({e}).{w};')
        if op=='sincos':
            s=src(a[2],inputs)
            if a[0].get('type')==0 and a[1].get('type')==0: raise ValueError('sincos with two outputs')
            put(a[0],f'sin({s})'); put(a[1],f'cos({s})'); continue
        v=[src(y,inputs) for y in (a[1:2] if op.startswith('sample') else a[1:])]
        if op in BIN: e=BIN[op].format(*v)
        elif op in UN: e=UN[op].format(*v)
        elif op=='mad': e=f'{v[0]}*{v[1]}+{v[2]}'
        elif op=='movc': e=f'mix({v[2]},{v[1]},vec4(notEqual({v[0]},vec4(0.0))))'
        elif op in ('dp2','dp3','dp4'):
            sw={'dp2':'xy','dp3':'xyz','dp4':'xyzw'}[op]; e=f'vec4(dot(({v[0]}).{sw},({v[1]}).{sw}))'
        elif op.startswith('sample'):
            e=f'texture2D(map, ({v[0]}).xy)'
            sw=a[2]['sel'][1]
        else: raise ValueError(op)
        put(a[0],e)
    regs|={r for r,_ in live}
    decl=''.join(f'vec4 r{r}=vec4(0.0);' for r in sorted(regs))
    assert not live,live
    return decl+'\n'+'\n'.join(L)

def _is_gbuffer(ins):
    return any(x['op']=='mov' and x['args'][0].get('type')==2 and x['args'][0]['idx']==[3] for x in ins)

def translate(libraries,group,materials):
    """libraries: the raw library chunks; group(id): decompressed code group; materials: {name: uasset bytes}.
    Returns {name: GLSL} for the Shader Model 5 variant of each material."""
    out={}
    for data in libraries:
        library=_library(data)
        for index,hash in enumerate(library['maps']):
            for name,asset in materials.items():
                if name in out or hash not in asset: continue
                for blob in sorted(_pixel_shaders(library,index,group),key=len,reverse=True):
                    if blob.find(b'SHEX')<0: break      # the Shader Model 6 library: skip
                    ins=decode(blob)
                    if _is_gbuffer(ins): out[name]=_body(ins); break
    missing=set(materials)-set(out)
    assert not missing,f'no shader for {sorted(missing)}'
    return out
