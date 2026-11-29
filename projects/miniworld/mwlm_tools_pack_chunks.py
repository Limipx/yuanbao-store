# -*- coding: utf-8 -*-
"""把 MWLM1 二进制与词表切成广播分片清单（JSON），供 worker 逐条推送。
   用法：python3 tools/pack_chunks.py model.mwlm vocab_v2.json chunks.json [分片KB]"""
import base64, json, sys, os

B85 = ''.join(chr(c) for c in range(33, 118))

def b85enc(b):
    out = []
    for i in range(0, len(b), 4):
        chunk = b[i:i+4]
        pad = 4 - len(chunk)
        chunk = chunk + b'\x00' * pad
        v = int.from_bytes(chunk, 'big')
        d = []
        for _ in range(5):
            d.append(B85[v % 85]); v //= 85
        out.append(''.join(reversed(d)))
    return ''.join(out)

def main(binp, vocp, outp, kb=32):
    blob = open(binp, 'rb').read()
    voc = open(vocp, 'rb').read()
    chunk = kb * 1024
    pk = ['MWLM/CH|%d|%d' % (len(blob), len(voc)), 'MWLM/HDR|' + b85enc(blob[:28])]
    vb = b85enc(voc)
    for i in range(0, len(vb), chunk):
        pk.append('MWLM/VOC|' + vb[i:i+chunk])
    idx = 0
    for i in range(0, len(blob), chunk):
        raw = blob[i:i+chunk]
        idx += 1
        pk.append('MWLM/PKG|%d|%d|%s' % (idx, len(raw), b85enc(raw)))
    pk.append('MWLM/EOT|%d' % idx)
    json.dump({'total': len(pk), 'chunks': idx, 'bytes': len(blob), 'packets': pk},
              open(outp, 'w'), ensure_ascii=False)
    print('chunks=%d weight=%d bytes=%d -> %s' % (len(pk), idx, len(blob), outp))

if __name__ == '__main__':
    a = sys.argv
    main(a[1], a[2], a[3], int(a[4]) if len(a) > 4 else 32)
