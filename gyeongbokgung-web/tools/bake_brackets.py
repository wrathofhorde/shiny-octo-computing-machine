"""Run by Blender (see mobile.bake): bakes each bracket set onto the two pictures of its sloped panels.

usage: blender -b -P bake_brackets.py -- brackets.npz panel.png out_dir
"""
import sys
import bpy,numpy as np

source,panel_path,out=sys.argv[sys.argv.index('--')+1:]
# the original material shaders, simplified: a base colour, and a light line along the edges of each
# face (width in face coordinates) that is what makes the bracket pieces readable from the ground
COLOURS={'M_DCArm':(0.06,0.25,0.18),'M_DCSoro':(0.045,0.12,0.30),'M_DCEdge':(0.46,0.10,0.045),
         'M_DCGreen':(0.055,0.19,0.135),'M_DCRafterEnd':(0.11,0.23,0.17),'M_DCPanel':(0.3,0.3,0.3)}
LINES={'M_DCArm':(0.075,(0.72,0.70,0.60)),'M_DCSoro':(0.12,(0.72,0.70,0.62)),'M_DCEdge':(0.12,(0.75,0.42,0.12))}
D=np.load(source)
meshes={}
for key in D.files:
    name,*rest=key.split('|')
    if len(rest)==3: meshes.setdefault(name,{}).setdefault((int(rest[0]),rest[1]),{})[rest[2]]=D[key]

bpy.ops.wm.read_factory_settings(use_empty=True)
scene=bpy.context.scene; scene.render.engine='CYCLES'
try:
    prefs=bpy.context.preferences.addons['cycles'].preferences; prefs.compute_device_type='METAL'; prefs.get_devices()
    for d in prefs.devices: d.use=True
    scene.cycles.device='GPU'
except Exception as e: print('no GPU:',e)
scene.world=bpy.data.worlds.new('w'); scene.world.light_settings.distance=0.6
panel=bpy.data.images.load(panel_path)
materials={}
def material(name):
    if name not in materials:
        m=bpy.data.materials.new(name); m.use_nodes=True; b=m.node_tree.nodes['Principled BSDF']
        b.inputs['Base Color'].default_value=(*COLOURS.get(name,(0.2,0.2,0.2)),1); b.inputs['Roughness'].default_value=1
        if name=='M_DCPanel':
            t=m.node_tree.nodes.new('ShaderNodeTexImage'); t.image=panel
            m.node_tree.links.new(t.outputs['Color'],b.inputs['Base Color'])
        if name in LINES:
            width,line=LINES[name]; tree=m.node_tree
            def math(operation,x,y):
                n=tree.nodes.new('ShaderNodeMath'); n.operation=operation
                for i,v in enumerate((x,y)):
                    if isinstance(v,(int,float)): n.inputs[i].default_value=v
                    else: tree.links.new(v,n.inputs[i])
                return n.outputs[0]
            uv=tree.nodes.new('ShaderNodeSeparateXYZ')
            tree.links.new(tree.nodes.new('ShaderNodeTexCoord').outputs['UV'],uv.inputs[0])
            u,v=uv.outputs['X'],uv.outputs['Y']
            edge=math('MINIMUM',math('MINIMUM',u,math('SUBTRACT',1,u)),math('MINIMUM',v,math('SUBTRACT',1,v)))
            mix=tree.nodes.new('ShaderNodeMix'); mix.data_type='RGBA'
            tree.links.new(math('LESS_THAN',edge,width),mix.inputs['Factor'])
            mix.inputs['A'].default_value=(*COLOURS[name],1); mix.inputs['B'].default_value=(*line,1)
            tree.links.new(mix.outputs['Result'],b.inputs['Base Color'])
        materials[name]=m
    return materials[name]

def make(name,positions,triangles,corner_uv,mat):
    me=bpy.data.meshes.new(name); me.from_pydata(positions.tolist(),[],triangles.tolist()); me.materials.append(mat)
    me.uv_layers.new().data.foreach_set('uv',corner_uv.astype('f4').reshape(-1))
    o=bpy.data.objects.new(name,me); scene.collection.objects.link(o); return o

for name,parts in meshes.items():
    for o in list(scene.collection.objects): bpy.data.objects.remove(o)
    high=[make(f'{material_name}{i}',x['p'],x['t'],x['u'][x['t']].reshape(-1,2)*[1,-1]+[0,1],material(material_name))
          for (i,material_name),x in sorted(parts.items())]
    position=D[f'{name}|low|p']; uv=D[f'{name}|low|u']
    triangles=np.concatenate([np.array([[0,1,2],[0,2,3]])+4*i for i in range(4)])
    for i,t in enumerate(triangles):            # rays leave along the normal, so it must point outwards
        a,b,c=position[t]
        if np.cross(b-a,c-a)[:2]@position[t].mean(0)[:2]<0: triangles[i]=t[[0,2,1]]
    target=bpy.data.materials.new(name); target.use_nodes=True
    # opposite walls share one picture, so only the first two quads are baked
    low=make(name,position[:8],triangles[:4],uv[triangles[:4]].reshape(-1,2),target)
    node=target.node_tree.nodes.new('ShaderNodeTexImage'); target.node_tree.nodes.active=node
    bpy.ops.object.select_all(action='DESELECT')
    for o in high: o.select_set(True)
    low.select_set(True); bpy.context.view_layer.objects.active=low
    def run(kind,samples,**extra):
        image=bpy.data.images.new(name+kind,768,288,alpha=False)
        node.image=image; scene.cycles.samples=samples
        bpy.ops.object.bake(type=kind,use_selected_to_active=True,cage_extrusion=1.3,max_ray_distance=2.8,margin=6,**extra)
        pixels=np.empty(768*288*4,'f4'); image.pixels.foreach_get(pixels)
        return image,pixels.reshape(-1,4)
    colour,c=run('DIFFUSE',16,pass_filter={'COLOR'})
    _,occlusion=run('AO',256)
    c[:,:3]*=0.75+0.25*occlusion[:,:1]; colour.pixels.foreach_set(c.reshape(-1))
    colour.filepath_raw=f'{out}/{name}.png'; colour.file_format='PNG'; colour.save()
    print('baked',name,flush=True)
