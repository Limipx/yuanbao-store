"""不依赖 torch 读取 PyTorch zip 格式 .pt（仅推理用）"""
import zipfile, pickle, io, struct
import numpy as np

DT = {
 'FloatStorage':np.float32,'DoubleStorage':np.float64,'HalfStorage':np.float16,
 'LongStorage':np.int64,'IntStorage':np.int32,'ShortStorage':np.int16,
 'CharStorage':np.int8,'ByteStorage':np.uint8,'BoolStorage':np.bool_,
 'BFloat16Storage':np.float16,
}

class _Stub:
    def __init__(self,*a,**k): self.args=a
    def __repr__(self): return f'<{type(self).__name__}>'

class _Storage:
    def __init__(self, arr): self.a=arr
    def numpy(self): return self.a

class TensorStub:
    """仅记录 metadata + storage，供 __setstate__ 还原"""
    def __setstate__(self, state):
        d = dict(state) if isinstance(state,tuple) and len(state)==2 and isinstance(state[1],dict) else None
        if isinstance(state, tuple):
            self._sd, self._meta = state[0], (state[1] if len(state)>1 else {})
        else:
            self._sd, self._meta = state, {}
    def raw(self):
        st = self._sd
        arr = st.a
        meta = self._meta
        shape = tuple(meta.get('size', ())) or (arr.size,)
        stride = meta.get('stride')
        off = meta.get('storage_offset', 0)
        a = arr.reshape(-1)[off:off+int(np.prod(shape))]
        a = a.reshape(shape, order='C')
        return a

def load(path):
    z = zipfile.ZipFile(path)
    names = z.namelist()
    root = names[0].split('/')[0]
    pkl = [n for n in names if n.endswith('data.pkl')][0]

    def _rebuild_tensor_v2(storage, storage_offset, size, stride, requires_grad=False, backward_hooks=None, metadata=None):
        t = TensorStub.__new__(TensorStub)
        t._sd = storage
        t._meta = {'size': tuple(size), 'stride': tuple(stride), 'storage_offset': storage_offset}
        return t
    _rebuild_tensor = _rebuild_tensor_v2
    def _rebuild_parameter(data, requires_grad=False, backward_hooks=None):
        return data

    class U(pickle.Unpickler):
        def find_class(self, mod, name):
            if name.startswith('_rebuild'):
                return {'_rebuild_tensor_v2':_rebuild_tensor_v2,'_rebuild_tensor':_rebuild_tensor,
                        '_rebuild_parameter':_rebuild_parameter}.get(name, _rebuild_tensor_v2)
            if 'Tensor' in name and name.endswith('Storage'):
                return type(name,(object,),{})
            if name in ('float32','float16','bfloat16','int64','uint8','bool'): return name
            return type(name,(_Stub,),{})
        def persistent_load(self, pid):
            # ('storage', storage_type, key, location, numel) 或 (key, location, numel)
            stype = pid[1]
            dt = DT.get(getattr(stype,'__name__',''), None)
            if dt is None:
                dt = DT.get(str(stype), np.float32)
            key = pid[2]
            numel = int(pid[4])
            data = z.read(f'{root}/data/{key}')
            arr = np.frombuffer(data, dtype=dt, count=numel).copy()
            return _Storage(arr)
    obj = U(io.BytesIO(z.read(pkl))).load()
    return obj
