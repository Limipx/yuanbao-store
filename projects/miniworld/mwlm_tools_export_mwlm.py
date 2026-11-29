# -*- coding: utf-8 -*-
"""MiniYuanYuan .pt -> MWLM1 二进制（int8 per-row 权重，f32 norm/scale）
   固定头部 + 固定排列顺序，Lua 端仅凭 cfg 即可推算全部偏移。"""
import json, os, struct, sys
import numpy as np
sys.path.insert(0, os.path.dirname(__file__))
import ptload
F32 = np.float32
MAGIC = b'MWLM1'; VER = 1

def qrow(w):
    amax = np.abs(w).max(axis=1)
    scale = np.where(amax < 1e-12, F32(1e-12), (amax / 127.0).astype(F32)).astype(F32)
    q = np.rint(w / scale[:, None]).clip(-127, 127).astype(np.int16) + 128
    return scale, q.astype(np.uint8)

def layout(c):
    """返回按导出顺序的条目清单（不读权重，纯尺寸推算）"""
    d=c['hidden_size']; nL=c['num_hidden_layers']; nh=c['num_attention_heads']
    nkv=c['num_key_value_heads']; hd=c['head_dim']; i=c['intermediate_size']
    V=c['vocab_size']; share=c.get('ffn_share_group') or 1
    ng=(nL+share-1)//share
    seq=[('q','embed',V,d),('f','fnorm',1,d)]
    for L in range(nL):
        seq += [('f',f'L{L}.an',1,d),('q',f'L{L}.wq',nh*hd,d),('q',f'L{L}.wk',nkv*hd,d),
                ('q',f'L{L}.wv',nkv*hd,d),('q',f'L{L}.wo',d,nh*hd),
                ('f',f'L{L}.qnorm',1,hd),('f',f'L{L}.knorm',1,hd),('f',f'L{L}.fn',1,d)]
    for g in range(ng):
        seq += [('q',f'G{g}.q',2*d,d),('q',f'G{g}.gate',i,2*d),
                ('q',f'G{g}.up',i,d),('q',f'G{g}.down',d,i)]
    return seq

def main(pt, out):
    o = ptload.load(pt); c = o['cfg']
    sd = {k: v.raw().astype(F32) for k, v in o['model'].items()}
    d=c['hidden_size']; nL=c['num_hidden_layers']; nh=c['num_attention_heads']
    nkv=c['num_key_value_heads']; hd=c['head_dim']; i=c['intermediate_size']
    V=c['vocab_size']; mp=c['max_position_embeddings']; eps=c['rms_norm_eps']; th=c['rope_theta']
    seq = layout(c)
    hdr = bytearray()
    hdr += MAGIC + bytes([VER])
    hdr += struct.pack('<HH', d, nL)
    hdr += struct.pack('<BB', nh, nkv)
    hdr += struct.pack('<H', hd)
    hdr += struct.pack('<H', i)
    hdr += struct.pack('<H', V)
    hdr += struct.pack('<H', mp)
    hdr += struct.pack('<ff', float(eps), float(th))
    assert len(hdr) == 28, len(hdr)
    map_ = {'embed':'model.embed_tokens.weight','fnorm':'model.norm.weight'}
    for L in range(nL):
        p=f'model.layers.{L}.'
        map_[f'L{L}.an']=p+'input_layernorm.weight'; map_[f'L{L}.wq']=p+'self_attn.q_proj.weight'
        map_[f'L{L}.wk']=p+'self_attn.k_proj.weight'; map_[f'L{L}.wv']=p+'self_attn.v_proj.weight'
        map_[f'L{L}.wo']=p+'self_attn.o_proj.weight'; map_[f'L{L}.qnorm']=p+'self_attn.q_norm.weight'
        map_[f'L{L}.knorm']=p+'self_attn.k_norm.weight'; map_[f'L{L}.fn']=p+'post_attention_layernorm.weight'
    for g in range((nL+(c.get('ffn_share_group') or 1)-1)//(c.get('ffn_share_group') or 1)):
        p=f'model.ffn_groups.{g}.'
        map_[f'G{g}.q']=p+'q.weight'; map_[f'G{g}.gate']=p+'gate_proj.weight'
        map_[f'G{g}.up']=p+'up_proj.weight'; map_[f'G{g}.down']=p+'down_proj.weight'
    blob=bytearray(hdr); man=[]
    for kind,name,r,cl in seq:
        w = sd[map_[name]]
        if w.ndim == 1: w = w.reshape(1, -1)
        assert w.shape == (r,cl), (name, w.shape, (r,cl))
        if kind=='q':
            sc,q = qrow(w)
            man.append({'n':name,'k':1,'r':r,'c':cl,'so':len(blob),'wo':len(blob)+4*r})
            blob += sc.astype('<f4').tobytes() + q.tobytes()
        else:
            man.append({'n':name,'k':0,'r':r,'c':cl,'so':-1,'wo':len(blob)})
            blob += np.ascontiguousarray(w.reshape(-1).astype('<f4')).tobytes()
    open(out,'wb').write(bytes(blob))
    json.dump({'ver':VER,'cfg':c,'hdr':28,'bytes':len(blob),'items':man},
              open(out+'.json','w'), ensure_ascii=False, indent=1)
    print('OK %s %.2f MB items=%d' % (out, len(blob)/1048576, len(seq)))

if __name__=='__main__':
    main(sys.argv[1], sys.argv[2])
