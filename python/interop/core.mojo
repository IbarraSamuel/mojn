"""CPython interoperability implementation for `mojn`."""

from std.collections import Array, ImmSpan, List, Optional
from std.ffi import _Global, c_char, c_int, c_long, c_size_t
from std.math import isinf, isnan
from std.memory import MutPointer, Pointer, bitcast, unsafe_memcpy
from std.python import Python, PythonObject
from std.python._cpython import (
    GILReleased,
    Py_ssize_t,
    PyObjectPtr,
    PyTypeObjectPtr,
)
from std.python.bindings import PythonModuleBuilder
from mojn import JsonDocument, Mode, open_cursor
from mojn.mmap_file import MappedFile
from mojn.tape.cursor import (
    _parse_pointer_index,
    _segment_has_tilde,
    _unescape_pointer_segment,
)
from mojn.tape.decode import (
    decode_float64,
    decode_float64_unchecked,
    decode_int64,
    decode_string,
    decode_string_unchecked,
    decode_uint64,
)
from mojn.tape.node import NO_NODE, Node, NodeFlags, NodeKind
from mojn.tape.reader import MAX_JSON_DEPTH, parse_tape
from mojn.types.ser import _JsonBuf, _write_node_as_json
from mojn.types.store import _Store

comptime _MAX_SER_DEPTH: Int = MAX_JSON_DEPTH
comptime _FLAG_SORT_KEYS: Int = 1 << 0
comptime _FLAG_ENSURE_ASCII: Int = 1 << 1
comptime _FLAG_ALLOW_NAN: Int = 1 << 2
comptime _HEX_LOWER: StaticString = "0123456789abcdef"

comptime _PyObjectIsInstanceFn = def(PyObjectPtr, PyObjectPtr) thin abi(
    "C"
) -> c_int
comptime _PyBytesAsStringFn = def(PyObjectPtr) thin abi("C") -> Optional[
    ImmPointer[Byte, ImmUntrackedOrigin]
]
comptime _PyBytesSizeFn = def(PyObjectPtr) thin abi("C") -> Py_ssize_t
comptime _PyBytesFromStringAndSizeFn = def(
    ImmPointer[Byte, ImmUntrackedOrigin], Py_ssize_t
) thin abi("C") -> PyObjectPtr
comptime _PyByteArrayAsStringFn = def(PyObjectPtr) thin abi("C") -> Optional[
    ImmPointer[Byte, ImmUntrackedOrigin]
]
comptime _PyByteArraySizeFn = def(PyObjectPtr) thin abi("C") -> Py_ssize_t
comptime _PyLongFromStringFn = def(
    ImmPointer[c_char, ImmUntrackedOrigin],
    Optional[
        MutPointer[ImmPointer[c_char, ImmUntrackedOrigin], MutUntrackedOrigin]
    ],
    c_int,
) thin abi("C") -> PyObjectPtr
comptime _PyObjectCallOneArgFn = def(PyObjectPtr, PyObjectPtr) thin abi(
    "C"
) -> PyObjectPtr


struct _PyCache(Movable):
    """Cached CPython C-API function pointers and frequently used Python types.
    """

    var is_instance: _PyObjectIsInstanceFn
    var bytes_as_string: _PyBytesAsStringFn
    var bytes_size: _PyBytesSizeFn
    var bytes_from_string_and_size: _PyBytesFromStringAndSizeFn
    var bytearray_as_string: _PyByteArrayAsStringFn
    var bytearray_size: _PyByteArraySizeFn
    var long_from_string: _PyLongFromStringFn
    var has_call_one_arg: Bool
    var call_one_arg: _PyObjectCallOneArgFn

    var initialized_types: Bool
    var str_type: PythonObject
    var str_type_ptr: PyTypeObjectPtr
    var bytes_type: PythonObject
    var bytearray_type: PythonObject
    var dict_type: PythonObject
    var list_type: PythonObject
    var list_type_ptr: PyTypeObjectPtr
    var tuple_type: PythonObject
    var tuple_type_ptr: PyTypeObjectPtr
    var mapping_abc: PythonObject
    var none_obj: PythonObject
    var decode_error_cls: PythonObject

    def __init__(out self):
        ref cpython = Python().cpython()
        var lib = cpython.lib.borrow()
        self.is_instance = lib.get_function[_PyObjectIsInstanceFn](
            "PyObject_IsInstance"
        )
        self.bytes_as_string = lib.get_function[_PyBytesAsStringFn](
            "PyBytes_AsString"
        )
        self.bytes_size = lib.get_function[_PyBytesSizeFn]("PyBytes_Size")
        self.bytes_from_string_and_size = lib.get_function[
            _PyBytesFromStringAndSizeFn
        ]("PyBytes_FromStringAndSize")
        self.bytearray_as_string = lib.get_function[_PyByteArrayAsStringFn](
            "PyByteArray_AsString"
        )
        self.bytearray_size = lib.get_function[_PyByteArraySizeFn](
            "PyByteArray_Size"
        )
        self.long_from_string = lib.get_function[_PyLongFromStringFn](
            "PyLong_FromString"
        )
        if cpython.lib.check_symbol("PyObject_CallOneArg"):
            self.has_call_one_arg = True
            self.call_one_arg = lib.get_function[_PyObjectCallOneArgFn](
                "PyObject_CallOneArg"
            )
        else:
            self.has_call_one_arg = False
            self.call_one_arg = _dummy_call_one_arg

        self.initialized_types = False
        self.str_type = PythonObject(None)
        self.str_type_ptr = PyTypeObjectPtr()
        self.bytes_type = PythonObject(None)
        self.bytearray_type = PythonObject(None)
        self.dict_type = PythonObject(None)
        self.list_type = PythonObject(None)
        self.list_type_ptr = PyTypeObjectPtr()
        self.tuple_type = PythonObject(None)
        self.tuple_type_ptr = PyTypeObjectPtr()
        self.mapping_abc = PythonObject(None)
        self.none_obj = PythonObject(None)
        self.decode_error_cls = PythonObject(None)

    def ensure_types(mut self) raises:
        if self.initialized_types:
            return
        ref cpython = Python().cpython()
        var builtins = Python.import_module("builtins")
        var abc_mod = Python.import_module("collections.abc")

        self.str_type = builtins.str
        self.bytes_type = builtins.bytes
        self.bytearray_type = builtins.bytearray
        self.dict_type = builtins.dict
        self.list_type = builtins.list
        self.tuple_type = builtins.tuple
        self.mapping_abc = abc_mod.Mapping
        self.none_obj = Python.none()

        var empty_str = PythonObject("")
        var empty_list = Python.list()
        var empty_tuple = Python.tuple()
        self.str_type_ptr = cpython.Py_TYPE(empty_str._obj_ptr)
        self.list_type_ptr = cpython.Py_TYPE(empty_list._obj_ptr)
        self.tuple_type_ptr = cpython.Py_TYPE(empty_tuple._obj_ptr)

        if self.decode_error_cls._obj_ptr == self.none_obj._obj_ptr:
            self.decode_error_cls = builtins.ValueError
        self.initialized_types = True


def _dummy_call_one_arg(a: PyObjectPtr, b: PyObjectPtr) abi("C") -> PyObjectPtr:
    return PyObjectPtr()


def _init_py_cache() -> _PyCache:
    return _PyCache()


comptime _PY_CACHE = _Global[
    StorageType=_PyCache,
    "MOJN_PY_CAPI_CACHE",
    _init_py_cache,
]


def _get_cache() raises -> MutPointer[_PyCache, MutUntrackedOrigin]:
    var cache = _PY_CACHE.get_or_create_ptr()
    cache[].ensure_types()
    return MutPointer[_PyCache, MutUntrackedOrigin](
        unsafe_from_address=Int(cache)
    )


# --- Python error helpers ---


def _raise_py_exc(exc_global: StaticString, msg: String) -> PythonObject:
    ref cpython = Python().cpython()
    var exc_type = cpython.get_error_global(exc_global)
    var msg_copy = msg
    cpython.PyErr_SetString(exc_type, msg_copy.as_c_string_span().ptr())
    return PythonObject(from_owned=PyObjectPtr())


def _raise_type_error(msg: String) -> PythonObject:
    return _raise_py_exc("PyExc_TypeError", msg)


def _raise_value_error(msg: String) -> PythonObject:
    return _raise_py_exc("PyExc_ValueError", msg)


def _raise_key_error(msg: String) -> PythonObject:
    return _raise_py_exc("PyExc_KeyError", msg)


def _raise_index_error(msg: String) -> PythonObject:
    return _raise_py_exc("PyExc_IndexError", msg)


def _raise_os_error(msg: String) -> PythonObject:
    return _raise_py_exc("PyExc_OSError", msg)


def _raise_decode_error(msg: String) -> PythonObject:
    ref cpython = Python().cpython()
    try:
        var cache = _get_cache()
        var msg_copy = msg
        cpython.PyErr_SetString(
            cache[].decode_error_cls._obj_ptr,
            msg_copy.as_c_string_span().ptr(),
        )
        return PythonObject(from_owned=PyObjectPtr())
    except:
        return _raise_value_error(msg)


def _set_decode_error_type(exc_cls: PythonObject) raises -> PythonObject:
    var cache = _get_cache()
    cache[].decode_error_cls = exc_cls
    return PythonObject(None)


# --- Input buffer extraction ---


struct _InputBytes(Movable):
    """Borrowed or owned UTF-8 input bytes extracted from Python `str`/`bytes`/`bytearray`.
    """

    var ptr: Optional[ImmPointer[Byte, ImmUntrackedOrigin]]
    var length: Int
    var owned: List[Byte]
    var ok: Bool

    def __init__(out self):
        self.ptr = None
        self.length = 0
        self.owned = List[Byte]()
        self.ok = False

    def as_span(ref self) -> ImmSpan[Byte, ImmUntrackedOrigin]:
        if len(self.owned) > 0:
            return ImmSpan[Byte, ImmUntrackedOrigin](
                unsafe_ptr=self.owned.unsafe_ptr()
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[ImmUntrackedOrigin](),
                length=len(self.owned),
            )
        if case .some(p) = self.ptr:
            return ImmSpan[Byte, ImmUntrackedOrigin](
                unsafe_ptr=p, length=self.length
            )
        return ImmSpan[Byte, ImmUntrackedOrigin]()


def _extract_input_bytes(obj: PythonObject) raises -> _InputBytes:
    """Extract UTF-8 bytes from a Python `str`, `bytes`, or `bytearray`."""
    ref cpython = Python().cpython()
    var cache = _get_cache()
    var out = _InputBytes()

    if cache[].is_instance(obj._obj_ptr, cache[].str_type._obj_ptr) > 0:
        var opt_span = cpython.PyUnicode_AsUTF8AndSize(obj._obj_ptr)
        if case .some(span) = opt_span:
            var bytes = span.as_bytes()
            out.ptr = bytes.unsafe_ptr().unsafe_origin_cast[
                ImmUntrackedOrigin
            ]()
            out.length = len(bytes)
            out.ok = True
            return out^
        return out^

    if cache[].is_instance(obj._obj_ptr, cache[].bytes_type._obj_ptr) > 0:
        var sz = Int(cache[].bytes_size(obj._obj_ptr))
        if sz < 0:
            return out^
        var opt_ptr = cache[].bytes_as_string(obj._obj_ptr)
        if case .some(p) = opt_ptr:
            out.ptr = p
            out.length = sz
            out.ok = True
            return out^
        if sz == 0:
            out.ok = True
            return out^
        return out^

    if cache[].is_instance(obj._obj_ptr, cache[].bytearray_type._obj_ptr) > 0:
        var sz = Int(cache[].bytearray_size(obj._obj_ptr))
        if sz < 0:
            return out^
        if sz > 0:
            var opt_ptr = cache[].bytearray_as_string(obj._obj_ptr)
            if case .some(p) = opt_ptr:
                # SAFETY: All `sz` bytes are initialized by `unsafe_memcpy`.
                out.owned = List[Byte](unsafe_uninit_length=sz)
                unsafe_memcpy(dest=out.owned.unsafe_ptr(), src=p, count=sz)
            else:
                return out^
        out.length = sz
        out.ok = True
        return out^

    _ = _raise_type_error("Expected str, bytes, or bytearray for JSON input")
    return out^


def _is_none(
    obj: PythonObject, cache: MutPointer[_PyCache, MutUntrackedOrigin]
) -> Bool:
    return obj._obj_ptr == cache[].none_obj._obj_ptr


def _parse_mode_arg(mode_obj: PythonObject) raises -> Int:
    """Parse mode string: 0 = strict, 1 = trusted, -1 = invalid."""
    var cache = _get_cache()
    if _is_none(mode_obj, cache):
        return 0
    var s = String(py=mode_obj)
    if s == "strict":
        return 0
    if s == "trusted":
        return 1
    return -1


# --- Fast tape -> Python object conversion ---


def _py_str_from_span(span: ImmSpan[Byte, _]) raises -> PythonObject:
    ref cpython = Python().cpython()
    var ptr = cpython.PyUnicode_DecodeUTF8(StringSpan(unsafe_from_utf8=span))
    if not ptr:
        raise Error("PYERR")
    return PythonObject(from_owned=ptr)


def _py_bytes_from_span(
    span: ImmSpan[Byte, _], cache: MutPointer[_PyCache, MutUntrackedOrigin]
) raises -> PythonObject:
    var p = cache[].bytes_from_string_and_size(
        span.unsafe_ptr()
        .unsafe_mut_cast[False]()
        .unsafe_origin_cast[ImmUntrackedOrigin](),
        Py_ssize_t(len(span)),
    )
    if not p:
        raise Error("PYERR")
    return PythonObject(from_owned=p)


def _call_one_arg(
    callable_obj: PythonObject,
    arg: PythonObject,
    cache: MutPointer[_PyCache, MutUntrackedOrigin],
) raises -> PythonObject:
    if cache[].has_call_one_arg:
        var res_ptr = cache[].call_one_arg(callable_obj._obj_ptr, arg._obj_ptr)
        if not res_ptr:
            raise Error("PYERR")
        return PythonObject(from_owned=res_ptr)
    return callable_obj(arg)


def _key_to_py[
    mode: Mode
](ref node: Node, doc_ptr: ImmPointer[Byte, _]) raises -> PythonObject:
    var key_span = ImmSpan[Byte, ImmUntrackedOrigin](
        unsafe_ptr=doc_ptr.unsafe_offset(
            Int(node.key_start)
        ).unsafe_origin_cast[ImmUntrackedOrigin](),
        length=Int(node.key_len),
    )
    comptime if mode == Mode.Eager:
        return _py_str_from_span(key_span)
    else:
        if (node.key_flags & NodeFlags.HAS_ESCAPE) == 0:
            return _py_str_from_span(key_span)
        comptime if mode == Mode.Strict:
            var decoded = decode_string_unchecked(key_span, node.key_flags)
            return _py_str_from_span(decoded.as_bytes())
        else:
            var res = decode_string(key_span, node.key_flags)
            if res.is_err():
                raise res^.unsafe_take_error()
            var decoded = res^.unsafe_take_value()
            return _py_str_from_span(decoded.as_bytes())


def _py_big_int_from_span(
    raw: ImmSpan[Byte, _], cache: MutPointer[_PyCache, MutUntrackedOrigin]
) raises -> PythonObject:
    var s = String(StringSpan(unsafe_from_utf8=raw))
    var ptr = cache[].long_from_string(
        s.as_c_string_span().ptr().unsafe_origin_cast[ImmUntrackedOrigin](),
        None,
        c_int(10),
    )
    _ = s^
    if not ptr:
        raise Error("PYERR")
    return PythonObject(from_owned=ptr)


def _node_to_py[
    mode: Mode, has_parse_float: Bool, has_parse_int: Bool
](
    node_idx: UInt32,
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    cache: MutPointer[_PyCache, MutUntrackedOrigin],
    parse_float: PythonObject,
    parse_int: PythonObject,
) raises -> PythonObject:
    ref cpython = Python().cpython()
    ref node = nodes_ptr[unsafe_offset=Int(node_idx)]

    match node.kind:
        case .Object:
            var d_ptr = cpython.PyDict_New()
            if not d_ptr:
                raise Error("PYERR")
            var d_obj = PythonObject(from_owned=d_ptr)
            var curr = node.first_child
            while curr != NO_NODE:
                ref child = nodes_ptr[unsafe_offset=Int(curr)]
                var k_obj = _key_to_py[mode](child, doc_ptr)
                var v_obj = _node_to_py[mode, has_parse_float, has_parse_int](
                    curr, doc_ptr, nodes_ptr, cache, parse_float, parse_int
                )
                if (
                    cpython.PyDict_SetItem(
                        d_obj._obj_ptr, k_obj._obj_ptr, v_obj._obj_ptr
                    )
                    != 0
                ):
                    raise Error("PYERR")
                curr = child.next_sibling
            return d_obj^

        case .Array:
            var n = Int(node.len)
            var l_ptr = cpython.PyList_New(Py_ssize_t(n))
            if not l_ptr:
                raise Error("PYERR")
            var l_obj = PythonObject(from_owned=l_ptr)
            var curr = node.first_child
            var idx = 0
            while curr != NO_NODE:
                var v_obj = _node_to_py[mode, has_parse_float, has_parse_int](
                    curr, doc_ptr, nodes_ptr, cache, parse_float, parse_int
                )
                if (
                    cpython.PyList_SetItem(
                        l_obj._obj_ptr, Py_ssize_t(idx), v_obj^.steal_data()
                    )
                    != 0
                ):
                    raise Error("PYERR")
                idx += 1
                curr = nodes_ptr[unsafe_offset=Int(curr)].next_sibling
            return l_obj^

        case .String:
            var raw = ImmSpan[Byte, ImmUntrackedOrigin](
                unsafe_ptr=doc_ptr.unsafe_offset(
                    Int(node.start)
                ).unsafe_origin_cast[ImmUntrackedOrigin](),
                length=Int(node.len),
            )
            comptime if mode == Mode.Eager:
                return _py_str_from_span(raw)
            else:
                if (node.flags & NodeFlags.HAS_ESCAPE) == 0:
                    return _py_str_from_span(raw)
                comptime if mode == Mode.Strict:
                    var s = decode_string_unchecked(raw, node.flags)
                    return _py_str_from_span(s.as_bytes())
                else:
                    var res = decode_string(raw, node.flags)
                    if res.is_err():
                        raise res^.unsafe_take_error()
                    var s = res^.unsafe_take_value()
                    return _py_str_from_span(s.as_bytes())

        case .Integer:
            comptime if has_parse_int and mode != Mode.Eager:
                var raw = ImmSpan[Byte, ImmUntrackedOrigin](
                    unsafe_ptr=doc_ptr.unsafe_offset(
                        Int(node.start)
                    ).unsafe_origin_cast[ImmUntrackedOrigin](),
                    length=Int(node.len),
                )
                var raw_py = _py_str_from_span(raw)
                return _call_one_arg(parse_int, raw_py, cache)
            else:
                comptime if mode == Mode.Eager:
                    if node.has_flag(NodeFlags.IS_UNSIGNED):
                        var p = cpython.PyLong_FromSize_t(
                            c_size_t(node.unpack_u64())
                        )
                        if not p:
                            raise Error("PYERR")
                        return PythonObject(from_owned=p)
                    var iv = Int64(node.unpack_u64())
                    var p = cpython.PyLong_FromSsize_t(Py_ssize_t(iv))
                    if not p:
                        raise Error("PYERR")
                    return PythonObject(from_owned=p)
                else:
                    var raw = ImmSpan[Byte, ImmUntrackedOrigin](
                        unsafe_ptr=doc_ptr.unsafe_offset(
                            Int(node.start)
                        ).unsafe_origin_cast[ImmUntrackedOrigin](),
                        length=Int(node.len),
                    )
                    var ri = decode_int64(raw)
                    if ri.is_ok():
                        var p = cpython.PyLong_FromSsize_t(
                            Py_ssize_t(ri.unsafe_take_value())
                        )
                        if not p:
                            raise Error("PYERR")
                        return PythonObject(from_owned=p)
                    var ru = decode_uint64(raw)
                    if ru.is_ok():
                        var p = cpython.PyLong_FromSize_t(
                            c_size_t(ru.unsafe_take_value())
                        )
                        if not p:
                            raise Error("PYERR")
                        return PythonObject(from_owned=p)
                    # Arbitrary-precision integer (> 64 bits)
                    return _py_big_int_from_span(raw, cache)

        case .Float:
            comptime if has_parse_float and mode != Mode.Eager:
                var raw = ImmSpan[Byte, ImmUntrackedOrigin](
                    unsafe_ptr=doc_ptr.unsafe_offset(
                        Int(node.start)
                    ).unsafe_origin_cast[ImmUntrackedOrigin](),
                    length=Int(node.len),
                )
                comptime if mode == Mode.Trusted:
                    var check = decode_float64(raw)
                    if not check.is_ok():
                        raise Error("Invalid JSON float value")
                var raw_py = _py_str_from_span(raw)
                return _call_one_arg(parse_float, raw_py, cache)
            else:
                var fv: Float64
                comptime if mode == Mode.Eager:
                    var bits = node.unpack_u64()
                    fv = bitcast[.float64, 1](bits)
                else:
                    var raw = ImmSpan[Byte, ImmUntrackedOrigin](
                        unsafe_ptr=doc_ptr.unsafe_offset(
                            Int(node.start)
                        ).unsafe_origin_cast[ImmUntrackedOrigin](),
                        length=Int(node.len),
                    )
                    comptime if mode == Mode.Strict:
                        fv = decode_float64_unchecked(raw)
                    else:
                        var res = decode_float64(raw)
                        if not res.is_ok():
                            raise Error("Invalid JSON float value")
                        fv = res.unsafe_take_value()
                var p = cpython.PyFloat_FromDouble(fv)
                if not p:
                    raise Error("PYERR")
                return PythonObject(from_owned=p)

        case .Boolean:
            var bv = node.has_flag(NodeFlags.BOOL_TRUE)
            var p = cpython.PyBool_FromLong(c_long(1) if bv else c_long(0))
            if not p:
                raise Error("PYERR")
            return PythonObject(from_owned=p)

        case .Null | .Empty:
            return PythonObject(None)


def _eager_doc_to_py(
    ref doc: JsonDocument[Mode.Eager, ImmUntrackedOrigin],
    node_idx: UInt32,
) raises -> PythonObject:
    var cache = _get_cache()
    var r = doc.root()
    return _node_to_py[Mode.Eager, False, False](
        node_idx,
        r.doc_ptr,
        r.nodes_ptr,
        cache,
        PythonObject(None),
        PythonObject(None),
    )


def _node_kind_name(kind: NodeKind) -> StaticString:
    match kind:
        case .Null:
            return "null"
        case .Boolean:
            return "boolean"
        case .Integer:
            return "integer"
        case .Float:
            return "float"
        case .String:
            return "string"
        case .Array:
            return "array"
        case .Object:
            return "object"
        case .Empty:
            return "missing"


# --- Lazy NativeDocument type exposed to Python ---


struct NativeDocument(Movable, Writable):
    """Owning native `JsonDocument[Mode.Eager]` exposed to Python for lazy O(1) queries.
    """

    var doc: JsonDocument[Mode.Eager, ImmUntrackedOrigin]

    def __init__(
        out self, var doc: JsonDocument[Mode.Eager, ImmUntrackedOrigin]
    ):
        self.doc = doc^

    def write_to(self, mut w: Some[Writer]):
        w.write("NativeDocument(nodes=", len(self.doc.nodes), ")")

    def write_repr_to(self, mut w: Some[Writer]):
        self.write_to(w)

    @staticmethod
    def root_idx(py_self: PythonObject) raises -> PythonObject:
        var self_ptr = py_self.downcast_value_ptr[Self]()
        return PythonObject(Int(self_ptr[].doc.root_idx))

    @staticmethod
    def node_kind(
        py_self: PythonObject, node_idx_obj: PythonObject
    ) raises -> PythonObject:
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var idx = Int(py=node_idx_obj)
        if idx < 0 or idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        var k = _node_kind_name(self_ptr[].doc.nodes[idx].kind)
        return PythonObject(String(k))

    @staticmethod
    def node_len(
        py_self: PythonObject, node_idx_obj: PythonObject
    ) raises -> PythonObject:
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var idx = Int(py=node_idx_obj)
        if idx < 0 or idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        ref node = self_ptr[].doc.nodes[idx]
        if node.kind != NodeKind.Object and node.kind != NodeKind.Array:
            return _raise_type_error("JSON scalar value has no len()")
        return PythonObject(Int(node.len))

    @staticmethod
    def object_get_idx(
        py_self: PythonObject, node_idx_obj: PythonObject, key_obj: PythonObject
    ) raises -> PythonObject:
        ref cpython = Python().cpython()
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var idx = Int(py=node_idx_obj)
        if idx < 0 or idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        ref node = self_ptr[].doc.nodes[idx]
        if node.kind != NodeKind.Object:
            return _raise_type_error("JSON value is not an object")
        var opt_span = cpython.PyUnicode_AsUTF8AndSize(key_obj._obj_ptr)
        guard case .some(span) = opt_span else:
            return PythonObject(from_owned=PyObjectPtr())
        var key_bytes = span.as_bytes()
        var arena_ptr = (
            self_ptr[].doc.store.arena.unsafe_ptr().unsafe_mut_cast[False]()
        )
        var nodes_ptr = (
            self_ptr[].doc.nodes.unsafe_ptr().unsafe_mut_cast[False]()
        )
        var child = self_ptr[].doc.store.key_index.find_by_bytes(
            UInt32(idx), key_bytes, nodes_ptr, arena_ptr
        )
        if child == NO_NODE:
            return PythonObject(-1)
        return PythonObject(Int(child))

    @staticmethod
    def array_get_idx(
        py_self: PythonObject,
        node_idx_obj: PythonObject,
        index_obj: PythonObject,
    ) raises -> PythonObject:
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var idx = Int(py=node_idx_obj)
        if idx < 0 or idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        ref node = self_ptr[].doc.nodes[idx]
        if node.kind != NodeKind.Array:
            return _raise_type_error("JSON value is not an array")
        var n = Int(node.len)
        var elem_idx = Int(py=index_obj)
        if elem_idx < 0:
            elem_idx += n
        if elem_idx < 0 or elem_idx >= n:
            return _raise_index_error("JSON array index out of range")
        var child_idx: UInt32
        if node.has_flag(NodeFlags.CONTIGUOUS):
            child_idx = node.first_child + UInt32(elem_idx)
        elif node.has_flag(NodeFlags.SLOTTED):
            child_idx = self_ptr[].doc.store.array_slots[
                Int(node.start) + elem_idx
            ]
        else:
            var curr = node.first_child
            var step = 0
            while step < elem_idx and curr != NO_NODE:
                curr = self_ptr[].doc.nodes[Int(curr)].next_sibling
                step += 1
            child_idx = curr
        if child_idx == NO_NODE:
            return _raise_index_error("JSON array index out of range")
        return PythonObject(Int(child_idx))

    @staticmethod
    def pointer_idx(
        py_self: PythonObject,
        node_idx_obj: PythonObject,
        pointer_obj: PythonObject,
    ) raises -> PythonObject:
        ref cpython = Python().cpython()
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var start_idx = Int(py=node_idx_obj)
        if start_idx < 0 or start_idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        var opt_span = cpython.PyUnicode_AsUTF8AndSize(pointer_obj._obj_ptr)
        guard case .some(ptr_span) = opt_span else:
            return PythonObject(from_owned=PyObjectPtr())

        var raw = ptr_span.as_bytes()
        var n = len(raw)
        if n == 0:
            return PythonObject(start_idx)
        var pptr = raw.unsafe_ptr()
        if pptr[unsafe_offset=0] != Byte(ord("/")):
            return _raise_value_error(
                "Invalid RFC 6901 JSON Pointer: non-empty pointer must start"
                " with '/'."
            )

        var arena_ptr = (
            self_ptr[].doc.store.arena.unsafe_ptr().unsafe_mut_cast[False]()
        )
        var nodes_ptr = (
            self_ptr[].doc.nodes.unsafe_ptr().unsafe_mut_cast[False]()
        )
        var curr_idx = UInt32(start_idx)
        var pos = 1
        while True:
            var seg_start = pos
            while pos < n and pptr[unsafe_offset=pos] != Byte(ord("/")):
                pos += 1
            var seg = StringSpan(unsafe_from_utf8=raw[seg_start:pos])
            ref cur_node = nodes_ptr[unsafe_offset=Int(curr_idx)]

            if cur_node.kind == NodeKind.Object:
                var next_idx: UInt32
                if _segment_has_tilde(seg):
                    var decoded: String
                    try:
                        decoded = _unescape_pointer_segment(seg)
                    except e:
                        return _raise_value_error(String(e))
                    next_idx = self_ptr[].doc.store.key_index.find_by_bytes(
                        curr_idx, decoded.as_bytes(), nodes_ptr, arena_ptr
                    )
                else:
                    next_idx = self_ptr[].doc.store.key_index.find_by_bytes(
                        curr_idx, seg.as_bytes(), nodes_ptr, arena_ptr
                    )
                if next_idx == NO_NODE:
                    return PythonObject(-1)
                curr_idx = next_idx
            elif cur_node.kind == NodeKind.Array:
                var elem_idx = _parse_pointer_index(seg)
                var count = Int(cur_node.len)
                if elem_idx < 0 or elem_idx >= count:
                    return PythonObject(-1)
                if cur_node.has_flag(NodeFlags.CONTIGUOUS):
                    curr_idx = cur_node.first_child + UInt32(elem_idx)
                elif cur_node.has_flag(NodeFlags.SLOTTED):
                    curr_idx = self_ptr[].doc.store.array_slots[
                        Int(cur_node.start) + elem_idx
                    ]
                else:
                    var c = cur_node.first_child
                    var step = 0
                    while step < elem_idx and c != NO_NODE:
                        c = nodes_ptr[unsafe_offset=Int(c)].next_sibling
                        step += 1
                    curr_idx = c
                if curr_idx == NO_NODE:
                    return PythonObject(-1)
            else:
                return PythonObject(-1)

            if pos >= n:
                return PythonObject(Int(curr_idx))
            pos += 1

    @staticmethod
    def object_keys(
        py_self: PythonObject, node_idx_obj: PythonObject
    ) raises -> PythonObject:
        ref cpython = Python().cpython()
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var idx = Int(py=node_idx_obj)
        if idx < 0 or idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        ref node = self_ptr[].doc.nodes[idx]
        if node.kind != NodeKind.Object:
            return _raise_type_error("JSON value is not an object")
        var n = Int(node.len)
        var l_ptr = cpython.PyList_New(Py_ssize_t(n))
        if not l_ptr:
            return PythonObject(from_owned=PyObjectPtr())
        var l_obj = PythonObject(from_owned=l_ptr)
        var arena_ptr = (
            self_ptr[].doc.store.arena.unsafe_ptr().unsafe_mut_cast[False]()
        )
        var nodes_ptr = (
            self_ptr[].doc.nodes.unsafe_ptr().unsafe_mut_cast[False]()
        )
        var curr = node.first_child
        var i = 0
        while curr != NO_NODE:
            ref child = nodes_ptr[unsafe_offset=Int(curr)]
            var k_obj = _key_to_py[Mode.Eager](child, arena_ptr)
            if (
                cpython.PyList_SetItem(
                    l_obj._obj_ptr, Py_ssize_t(i), k_obj^.steal_data()
                )
                != 0
            ):
                return PythonObject(from_owned=PyObjectPtr())
            i += 1
            curr = child.next_sibling
        return l_obj^

    @staticmethod
    def node_to_py(
        py_self: PythonObject, node_idx_obj: PythonObject
    ) raises -> PythonObject:
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var idx = Int(py=node_idx_obj)
        if idx < 0 or idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        try:
            return _eager_doc_to_py(self_ptr[].doc, UInt32(idx))
        except e:
            ref cpython = Python().cpython()
            if cpython.PyErr_Occurred():
                return PythonObject(from_owned=PyObjectPtr())
            raise e^

    @staticmethod
    def node_to_json(
        py_self: PythonObject, node_idx_obj: PythonObject
    ) raises -> PythonObject:
        var self_ptr = py_self.downcast_value_ptr[Self]()
        var idx = Int(py=node_idx_obj)
        if idx < 0 or idx >= len(self_ptr[].doc.nodes):
            return _raise_index_error("Node index out of range")
        var json_out = String(
            capacity_bytes=max(256, len(self_ptr[].doc.nodes) * 16)
        )
        var py = Python()
        with GILReleased(py):
            var arena_ptr = (
                self_ptr[].doc.store.arena.unsafe_ptr().unsafe_mut_cast[False]()
            )
            var nodes_ptr = (
                self_ptr[].doc.nodes.unsafe_ptr().unsafe_mut_cast[False]()
            )
            _write_node_as_json[True](
                arena_ptr, nodes_ptr, UInt32(idx), json_out, 256
            )
        return _py_str_from_span(json_out.as_bytes())


# --- Top-level parsing, validation, and JSON Pointer functions ---


def _dispatch_node_to_py[
    mode: Mode
](
    root_idx: UInt32,
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    cache: MutPointer[_PyCache, MutUntrackedOrigin],
    parse_float: PythonObject,
    has_parse_float: Bool,
    parse_int: PythonObject,
    has_parse_int: Bool,
) raises -> PythonObject:
    if has_parse_float:
        if has_parse_int:
            return _node_to_py[mode, True, True](
                root_idx, doc_ptr, nodes_ptr, cache, parse_float, parse_int
            )
        return _node_to_py[mode, True, False](
            root_idx, doc_ptr, nodes_ptr, cache, parse_float, parse_int
        )
    if has_parse_int:
        return _node_to_py[mode, False, True](
            root_idx, doc_ptr, nodes_ptr, cache, parse_float, parse_int
        )
    return _node_to_py[mode, False, False](
        root_idx, doc_ptr, nodes_ptr, cache, parse_float, parse_int
    )


def _loads_impl[
    mode: Mode
](
    bytes: ImmSpan[Byte, ImmUntrackedOrigin],
    parse_float: PythonObject,
    has_parse_float: Bool,
    parse_int: PythonObject,
    has_parse_int: Bool,
) raises -> PythonObject:
    comptime strict = mode != Mode.Trusted
    var nodes = List[Node]()
    var root_idx = UInt32(0)
    var err_msg = String()
    var failed = False

    var py = Python()
    with GILReleased(py):
        var res = parse_tape[strict, False, False](bytes)
        if res.is_err():
            err_msg = String(res^.unsafe_take_error())
            failed = True
        else:
            var n, _, _, _, ridx = res^.unsafe_take_value().into_parts()
            nodes = n^
            root_idx = ridx

    if failed:
        return _raise_decode_error(err_msg)

    var cache = _get_cache()
    var doc_ptr = bytes.unsafe_ptr()
    var nodes_ptr = nodes.unsafe_ptr().unsafe_mut_cast[False]()
    try:
        return _dispatch_node_to_py[mode](
            root_idx,
            doc_ptr,
            nodes_ptr,
            cache,
            parse_float,
            has_parse_float,
            parse_int,
            has_parse_int,
        )
    except e:
        ref cpython = Python().cpython()
        if cpython.PyErr_Occurred():
            return PythonObject(from_owned=PyObjectPtr())
        return _raise_decode_error(String(e))


def py_loads(
    data_obj: PythonObject,
    parse_float: PythonObject,
    parse_int: PythonObject,
    mode_obj: PythonObject,
) raises -> PythonObject:
    var mode_id = _parse_mode_arg(mode_obj)
    if mode_id < 0:
        return _raise_value_error("mode must be 'strict' or 'trusted'")
    var inp = _extract_input_bytes(data_obj)
    if not inp.ok:
        return PythonObject(from_owned=PyObjectPtr())
    var cache = _get_cache()
    var has_pf = not _is_none(parse_float, cache)
    var has_pi = not _is_none(parse_int, cache)
    var bytes = inp.as_span()
    var res: PythonObject
    if mode_id == 0:
        res = _loads_impl[Mode.Strict](
            bytes, parse_float, has_pf, parse_int, has_pi
        )
    else:
        res = _loads_impl[Mode.Trusted](
            bytes, parse_float, has_pf, parse_int, has_pi
        )
    _ = inp^
    return res^


def py_load_file(
    path_obj: PythonObject,
    parse_float: PythonObject,
    parse_int: PythonObject,
    mode_obj: PythonObject,
) raises -> PythonObject:
    var mode_id = _parse_mode_arg(mode_obj)
    if mode_id < 0:
        return _raise_value_error("mode must be 'strict' or 'trusted'")
    var path = String(py=path_obj)
    var cache = _get_cache()
    var has_pf = not _is_none(parse_float, cache)
    var has_pi = not _is_none(parse_int, cache)

    var mapped_opt = Optional[MappedFile](None)
    var nodes = List[Node]()
    var root_idx = UInt32(0)
    var err_msg = String()
    var is_os_err = False
    var failed = False

    var py = Python()
    with GILReleased(py):
        try:
            var mf = MappedFile(path)
            var raw = mf.bytes()
            if mode_id == 0:
                var res = parse_tape[True, False, False](raw)
                if res.is_err():
                    err_msg = String(res^.unsafe_take_error())
                    failed = True
                else:
                    var n, _, _, _, ridx = res^.unsafe_take_value().into_parts()
                    nodes = n^
                    root_idx = ridx
                    mapped_opt = Optional(mf^)
            else:
                var res = parse_tape[False, False, False](raw)
                if res.is_err():
                    err_msg = String(res^.unsafe_take_error())
                    failed = True
                else:
                    var n, _, _, _, ridx = res^.unsafe_take_value().into_parts()
                    nodes = n^
                    root_idx = ridx
                    mapped_opt = Optional(mf^)
        except e:
            err_msg = String(e)
            is_os_err = True
            failed = True

    if failed:
        if is_os_err:
            return _raise_os_error(err_msg)
        return _raise_decode_error(err_msg)

    guard case .some(ref mf) = mapped_opt else:
        return _raise_os_error("Failed to map JSON file")

    var raw = mf.bytes()
    var doc_ptr = raw.unsafe_ptr()
    var nodes_ptr = nodes.unsafe_ptr().unsafe_mut_cast[False]()
    var out: PythonObject
    try:
        if mode_id == 0:
            out = _dispatch_node_to_py[Mode.Strict](
                root_idx,
                doc_ptr,
                nodes_ptr,
                cache,
                parse_float,
                has_pf,
                parse_int,
                has_pi,
            )
        else:
            out = _dispatch_node_to_py[Mode.Trusted](
                root_idx,
                doc_ptr,
                nodes_ptr,
                cache,
                parse_float,
                has_pf,
                parse_int,
                has_pi,
            )
    except e:
        ref cpython = Python().cpython()
        if cpython.PyErr_Occurred():
            return PythonObject(from_owned=PyObjectPtr())
        return _raise_decode_error(String(e))
    _ = mapped_opt^
    return out^


def py_parse(data_obj: PythonObject) raises -> PythonObject:
    """Parse JSON into an owned `NativeDocument` with the GIL released."""
    var inp = _extract_input_bytes(data_obj)
    if not inp.ok:
        return PythonObject(from_owned=PyObjectPtr())
    var bytes = inp.as_span()

    var doc_opt = Optional[JsonDocument[Mode.Eager, ImmUntrackedOrigin]](None)
    var err_msg = String()
    var failed = False
    var py = Python()
    with GILReleased(py):
        var res = parse_tape[True, True, True](bytes)
        if res.is_err():
            err_msg = String(res^.unsafe_take_error())
            failed = True
        else:
            var nodes, key_index, arena, array_slots, root_idx = (
                res^.unsafe_take_value().into_parts()
            )
            var store = _Store(key_index^, arena^, array_slots^)
            doc_opt = Optional(
                JsonDocument[Mode.Eager, ImmUntrackedOrigin](
                    ImmSpan[Byte, ImmUntrackedOrigin](),
                    nodes^,
                    store^,
                    root_idx,
                )
            )
    _ = inp^
    if failed:
        return _raise_decode_error(err_msg)
    return PythonObject(alloc=NativeDocument(doc_opt.take()))


def py_parse_file(path_obj: PythonObject) raises -> PythonObject:
    """Parse a JSON file via mmap into an owned `NativeDocument` with the GIL released.
    """
    var path = String(py=path_obj)
    var doc_opt = Optional[JsonDocument[Mode.Eager, ImmUntrackedOrigin]](None)
    var err_msg = String()
    var is_os_err = False
    var failed = False

    var py = Python()
    with GILReleased(py):
        try:
            var mf = MappedFile(path)
            var raw = mf.bytes()
            var res = parse_tape[True, True, True](raw)
            if res.is_err():
                err_msg = String(res^.unsafe_take_error())
                failed = True
            else:
                var nodes, key_index, arena, array_slots, root_idx = (
                    res^.unsafe_take_value().into_parts()
                )
                var store = _Store(key_index^, arena^, array_slots^)
                doc_opt = Optional(
                    JsonDocument[Mode.Eager, ImmUntrackedOrigin](
                        ImmSpan[Byte, ImmUntrackedOrigin](),
                        nodes^,
                        store^,
                        root_idx,
                    )
                )
            _ = mf^
        except e:
            err_msg = String(e)
            is_os_err = True
            failed = True

    if failed:
        if is_os_err:
            return _raise_os_error(err_msg)
        return _raise_decode_error(err_msg)
    return PythonObject(alloc=NativeDocument(doc_opt.take()))


def py_validate(
    data_obj: PythonObject, mode_obj: PythonObject
) raises -> PythonObject:
    """Validate RFC 8259 JSON completely in Mojo with the GIL released."""
    var mode_id = _parse_mode_arg(mode_obj)
    if mode_id < 0:
        return _raise_value_error("mode must be 'strict' or 'trusted'")
    var inp = _extract_input_bytes(data_obj)
    if not inp.ok:
        return PythonObject(from_owned=PyObjectPtr())
    var bytes = inp.as_span()
    var err_msg = String()
    var failed = False
    var py = Python()
    with GILReleased(py):
        if mode_id == 0:
            var res = parse_tape[True, False, False](bytes)
            if res.is_err():
                err_msg = String(res^.unsafe_take_error())
                failed = True
            else:
                _ = res^.unsafe_take_value()
        else:
            var res = parse_tape[False, False, False](bytes)
            if res.is_err():
                err_msg = String(res^.unsafe_take_error())
                failed = True
            else:
                _ = res^.unsafe_take_value()
    _ = inp^
    if failed:
        return _raise_decode_error(err_msg)
    return PythonObject(None)


def py_query_pointer(
    data_obj: PythonObject, pointer_obj: PythonObject, mode_obj: PythonObject
) raises -> PythonObject:
    """On-Demand Stage-1 RFC 6901 JSON Pointer query with zero tape for skipped branches.
    """
    var mode_id = _parse_mode_arg(mode_obj)
    if mode_id < 0:
        return _raise_value_error("mode must be 'strict' or 'trusted'")
    var inp = _extract_input_bytes(data_obj)
    if not inp.ok:
        return PythonObject(from_owned=PyObjectPtr())
    ref cpython = Python().cpython()
    var cache = _get_cache()
    if (
        cache[].is_instance(pointer_obj._obj_ptr, cache[].str_type._obj_ptr)
        <= 0
    ):
        _ = inp^
        return _raise_type_error("JSON Pointer must be a str")
    var pointer = String(py=pointer_obj)
    var bytes = inp.as_span()

    var nodes = List[Node]()
    var root_idx = UInt32(0)
    var slice_start = 0
    var err_msg = String()
    var err_kind = 0  # 0 = ok, 1 = decode error, 2 = value error (bad pointer), 3 = key error (not found)

    var py = Python()
    with GILReleased(py):
        try:
            var sub: ImmSpan[Byte, ImmUntrackedOrigin]
            if mode_id == 0:
                var cur = open_cursor[Mode.Strict](bytes)
                var found = cur.at_pointer(pointer)
                if not found:
                    err_kind = 3
                    sub = ImmSpan[Byte, ImmUntrackedOrigin]()
                else:
                    sub = cur.raw_span()
            else:
                var cur = open_cursor[Mode.Trusted](bytes)
                var found = cur.at_pointer(pointer)
                if not found:
                    err_kind = 3
                    sub = ImmSpan[Byte, ImmUntrackedOrigin]()
                else:
                    sub = cur.raw_span()

            if err_kind == 0:
                slice_start = Int(sub.unsafe_ptr()) - Int(bytes.unsafe_ptr())
                if mode_id == 0:
                    var res = parse_tape[True, False, False](sub)
                    if res.is_err():
                        err_msg = String(res^.unsafe_take_error())
                        err_kind = 1
                    else:
                        var n, _, _, _, ridx = (
                            res^.unsafe_take_value().into_parts()
                        )
                        nodes = n^
                        root_idx = ridx
                else:
                    var res = parse_tape[False, False, False](sub)
                    if res.is_err():
                        err_msg = String(res^.unsafe_take_error())
                        err_kind = 1
                    else:
                        var n, _, _, _, ridx = (
                            res^.unsafe_take_value().into_parts()
                        )
                        nodes = n^
                        root_idx = ridx
        except e:
            err_msg = String(e)
            if err_msg.startswith("Invalid RFC 6901"):
                err_kind = 2
            else:
                err_kind = 1

    if err_kind == 1:
        _ = inp^
        return _raise_decode_error(err_msg)
    if err_kind == 2:
        _ = inp^
        return _raise_value_error(err_msg)
    if err_kind == 3:
        _ = inp^
        return _raise_key_error(pointer)

    var sub_ptr = bytes.unsafe_ptr().unsafe_offset(slice_start)
    var nodes_ptr = nodes.unsafe_ptr().unsafe_mut_cast[False]()
    var none_py = PythonObject(None)
    var out: PythonObject
    try:
        if mode_id == 0:
            out = _node_to_py[Mode.Strict, False, False](
                root_idx, sub_ptr, nodes_ptr, cache, none_py, none_py
            )
        else:
            out = _node_to_py[Mode.Trusted, False, False](
                root_idx, sub_ptr, nodes_ptr, cache, none_py, none_py
            )
    except e:
        if cpython.PyErr_Occurred():
            _ = inp^
            return PythonObject(from_owned=PyObjectPtr())
        _ = inp^
        return _raise_decode_error(String(e))
    _ = inp^
    return out^


# --- High-throughput SIMD JSON Serializer (`dumps` / `dumps_bytes`) ---


def _put_u4_escape[W: Writer](mut jb: _JsonBuf[W, _], code_unit: UInt32):
    jb.ensure(6)
    var p = jb._dst_ptr().unsafe_offset(jb.pos)
    var hex = _HEX_LOWER.unsafe_ptr()
    p[unsafe_offset=0] = Byte(ord("\\"))
    p[unsafe_offset=1] = Byte(ord("u"))
    p[unsafe_offset=2] = hex[unsafe_offset=Int((code_unit >> 12) & 0xF)]
    p[unsafe_offset=3] = hex[unsafe_offset=Int((code_unit >> 8) & 0xF)]
    p[unsafe_offset=4] = hex[unsafe_offset=Int((code_unit >> 4) & 0xF)]
    p[unsafe_offset=5] = hex[unsafe_offset=Int(code_unit & 0xF)]
    jb.pos += 6


def _put_json_string_ascii[
    W: Writer
](bytes: ImmSpan[Byte, _], mut jb: _JsonBuf[W, _]):
    """Write a JSON-quoted string escaping all non-ASCII codepoints as `\\uXXXX`.
    """
    var n = len(bytes)
    var ptr = bytes.unsafe_ptr()
    jb.put_byte(Byte(ord('"')))
    var i = 0
    while i < n:
        var b = ptr[unsafe_offset=i]
        if b < Byte(0x80):
            match b:
                case 0x22:  # '"'
                    jb.put_static['\\"']()
                case 0x5C:  # '\\'
                    jb.put_static["\\\\"]()
                case 0x08:
                    jb.put_static["\\b"]()
                case 0x09:
                    jb.put_static["\\t"]()
                case 0x0A:
                    jb.put_static["\\n"]()
                case 0x0C:
                    jb.put_static["\\f"]()
                case 0x0D:
                    jb.put_static["\\r"]()
                case _ if b < Byte(0x20):
                    _put_u4_escape(jb, UInt32(b))
                case _:
                    jb.put_byte(b)
            i += 1
        elif (b & 0xE0) == 0xC0 and i + 1 < n:
            var cp = (UInt32(b & 0x1F) << 6) | UInt32(
                ptr[unsafe_offset=i + 1] & 0x3F
            )
            _put_u4_escape(jb, cp)
            i += 2
        elif (b & 0xF0) == 0xE0 and i + 2 < n:
            var cp = (
                (UInt32(b & 0x0F) << 12)
                | (UInt32(ptr[unsafe_offset=i + 1] & 0x3F) << 6)
                | UInt32(ptr[unsafe_offset=i + 2] & 0x3F)
            )
            _put_u4_escape(jb, cp)
            i += 3
        elif (b & 0xF8) == 0xF0 and i + 3 < n:
            var cp = (
                (UInt32(b & 0x07) << 18)
                | (UInt32(ptr[unsafe_offset=i + 1] & 0x3F) << 12)
                | (UInt32(ptr[unsafe_offset=i + 2] & 0x3F) << 6)
                | UInt32(ptr[unsafe_offset=i + 3] & 0x3F)
            )
            var adjusted = cp - 0x10000
            var hi = 0xD800 + (adjusted >> 10)
            var lo = 0xDC00 + (adjusted & 0x3FF)
            _put_u4_escape(jb, hi)
            _put_u4_escape(jb, lo)
            i += 4
        else:
            _put_u4_escape(jb, UInt32(b))
            i += 1
    jb.put_byte(Byte(ord('"')))


@inline(.always)
def _put_str[
    ensure_ascii: Bool, W: Writer
](bytes: ImmSpan[Byte, _], mut jb: _JsonBuf[W, _]):
    comptime if ensure_ascii:
        _put_json_string_ascii(bytes, jb)
    else:
        jb.put_json_string(bytes)


def _swap_idx(mut order: List[Int], a: Int, b: Int):
    var tmp = order[a]
    order[a] = order[b]
    order[b] = tmp


def _sort_key_indices(keys: List[String], mut order: List[Int]):
    """In-place introsort/quicksort of index array by lexicographic UTF-8 string order.
    """
    var n = len(order)
    if n <= 1:
        return
    # Insertion sort for small dicts (common case: <= 32 keys)
    if n <= 32:
        for i in range(1, n):
            var key_idx = order[i]
            ref key_str = keys[key_idx]
            var j = i - 1
            while j >= 0 and keys[order[j]] > key_str:
                order[j + 1] = order[j]
                j -= 1
            order[j + 1] = key_idx
        return
    # Iterative quicksort with median-of-three pivot
    var stack = List[Tuple[Int, Int]]()
    stack.append((0, n - 1))
    while len(stack) > 0:
        var lo, hi = stack.pop()
        if hi - lo <= 16:
            for i in range(lo + 1, hi + 1):
                var key_idx = order[i]
                ref key_str = keys[key_idx]
                var j = i - 1
                while j >= lo and keys[order[j]] > key_str:
                    order[j + 1] = order[j]
                    j -= 1
                order[j + 1] = key_idx
            continue
        var mid = (lo + hi) // 2
        if keys[order[mid]] < keys[order[lo]]:
            _swap_idx(order, lo, mid)
        if keys[order[hi]] < keys[order[lo]]:
            _swap_idx(order, lo, hi)
        if keys[order[hi]] < keys[order[mid]]:
            _swap_idx(order, mid, hi)
        var pivot_idx = order[mid]
        _swap_idx(order, mid, hi - 1)
        var i = lo
        var j = hi - 1
        while True:
            i += 1
            while keys[order[i]] < keys[pivot_idx]:
                i += 1
            j -= 1
            while keys[order[j]] > keys[pivot_idx]:
                j -= 1
            if i >= j:
                break
            _swap_idx(order, i, j)
        _swap_idx(order, i, hi - 1)
        if i - 1 > lo:
            stack.append((lo, i - 1))
        if hi > i + 1:
            stack.append((i + 1, hi))


def _write_py_json[
    pretty: Bool,
    sort_keys: Bool,
    ensure_ascii: Bool,
    allow_nan: Bool,
    has_default: Bool,
    W: Writer,
](
    val_ptr: PyObjectPtr,
    cache: MutPointer[_PyCache, MutUntrackedOrigin],
    default_fn: PythonObject,
    mut jb: _JsonBuf[W, _],
    depth: Int,
    indent: Int,
) raises:
    if depth > _MAX_SER_DEPTH:
        raise Error(
            "VALUE:Circular reference or maximum JSON nesting depth exceeded"
        )

    ref cpython = Python().cpython()

    # None
    if val_ptr == cache[].none_obj._obj_ptr:
        jb.put_null()
        return

    # Bool (must check before Int because bool subclasses int)
    if cpython.PyBool_Check(val_ptr) != 0:
        jb.put_bool(cpython.PyObject_IsTrue(val_ptr) != 0)
        return

    # String (exact fast path + subclass fallback)
    if (
        cpython.Py_TYPE(val_ptr) == cache[].str_type_ptr
        or cache[].is_instance(val_ptr, cache[].str_type._obj_ptr) > 0
    ):
        var opt_span = cpython.PyUnicode_AsUTF8AndSize(val_ptr)
        guard case .some(span) = opt_span else:
            raise Error("PYERR")
        _put_str[ensure_ascii](span.as_bytes(), jb)
        return

    # Int (64-bit fast path + arbitrary-precision fallback)
    if cpython.PyLong_Check(val_ptr) != 0:
        var iv = cpython.PyLong_AsSsize_t(val_ptr)
        if iv != -1 or not cpython.PyErr_Occurred():
            jb.put_i64(Int64(iv))
            return
        # Big integer (> 64-bit signed): clear OverflowError and format exact decimal via PyObject_Str
        cpython.PyErr_Clear()
        var str_ptr = cpython.PyObject_Str(val_ptr)
        if not str_ptr:
            raise Error("PYERR")
        var str_obj = PythonObject(from_owned=str_ptr)
        var opt_span = cpython.PyUnicode_AsUTF8AndSize(str_obj._obj_ptr)
        guard case .some(span) = opt_span else:
            raise Error("PYERR")
        var b = span.as_bytes()
        jb.put_bytes(b.unsafe_ptr(), len(b))
        return

    # Float (Dragonbox shortest round-trip)
    if cpython.PyFloat_Check(val_ptr) != 0:
        var fv = Float64(cpython.PyFloat_AsDouble(val_ptr))
        if cpython.PyErr_Occurred():
            raise Error("PYERR")
        if isnan(fv) or isinf(fv):
            comptime if allow_nan:
                if isnan(fv):
                    jb.put_static["NaN"]()
                elif fv > 0.0:
                    jb.put_static["Infinity"]()
                else:
                    jb.put_static["-Infinity"]()
                return
            else:
                raise Error(
                    "VALUE:Out of range float values are not JSON compliant"
                )
        jb.put_float[.float64](fv)
        return

    # Exact dict fast path via PyDict_Next (zero intermediate tuple allocations)
    if cpython.Py_TYPE(val_ptr) == cpython.PyDict_Type():
        var n = Int(cpython.PyObject_Length(val_ptr))
        if n < 0:
            raise Error("PYERR")
        if n == 0:
            jb.put_static["{}"]()
            return
        jb.put_byte(Byte(ord("{")))
        comptime if sort_keys:
            var keys = List[String](capacity=n)
            var vals = List[PyObjectPtr](capacity=n)
            var order = List[Int](capacity=n)
            var pos = Py_ssize_t(0)
            var k_ptr = PyObjectPtr()
            var v_ptr = PyObjectPtr()
            var idx = 0
            while (
                cpython.PyDict_Next(
                    val_ptr,
                    Pointer(to=pos),
                    Pointer(to=k_ptr),
                    Pointer(to=v_ptr),
                )
                != 0
            ):
                if cache[].is_instance(k_ptr, cache[].str_type._obj_ptr) <= 0:
                    raise Error("TYPE:JSON object keys must be strings")
                var opt_span = cpython.PyUnicode_AsUTF8AndSize(k_ptr)
                guard case .some(span) = opt_span else:
                    raise Error("PYERR")
                keys.append(String(span))
                vals.append(v_ptr)
                order.append(idx)
                idx += 1
            _sort_key_indices(keys, order)
            for i in range(len(order)):
                var oi = order[i]
                if i > 0:
                    jb.put_byte(Byte(ord(",")))
                comptime if pretty:
                    jb.put_byte(Byte(ord("\n")))
                    jb.put_indent((depth + 1) * indent)
                _put_str[ensure_ascii](keys[oi].as_bytes(), jb)
                comptime if pretty:
                    jb.put_static[": "]()
                else:
                    jb.put_byte(Byte(ord(":")))
                _write_py_json[
                    pretty, sort_keys, ensure_ascii, allow_nan, has_default
                ](vals[oi], cache, default_fn, jb, depth + 1, indent)
        else:
            var pos = Py_ssize_t(0)
            var k_ptr = PyObjectPtr()
            var v_ptr = PyObjectPtr()
            var first = True
            while (
                cpython.PyDict_Next(
                    val_ptr,
                    Pointer(to=pos),
                    Pointer(to=k_ptr),
                    Pointer(to=v_ptr),
                )
                != 0
            ):
                if cache[].is_instance(k_ptr, cache[].str_type._obj_ptr) <= 0:
                    raise Error("TYPE:JSON object keys must be strings")
                var opt_span = cpython.PyUnicode_AsUTF8AndSize(k_ptr)
                guard case .some(span) = opt_span else:
                    raise Error("PYERR")
                if not first:
                    jb.put_byte(Byte(ord(",")))
                first = False
                comptime if pretty:
                    jb.put_byte(Byte(ord("\n")))
                    jb.put_indent((depth + 1) * indent)
                _put_str[ensure_ascii](span.as_bytes(), jb)
                comptime if pretty:
                    jb.put_static[": "]()
                else:
                    jb.put_byte(Byte(ord(":")))
                _write_py_json[
                    pretty, sort_keys, ensure_ascii, allow_nan, has_default
                ](v_ptr, cache, default_fn, jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("}")))
        return

    # List fast path
    if (
        cpython.Py_TYPE(val_ptr) == cache[].list_type_ptr
        or cache[].is_instance(val_ptr, cache[].list_type._obj_ptr) > 0
    ):
        var n = Int(cpython.PyObject_Length(val_ptr))
        if n < 0:
            raise Error("PYERR")
        if n == 0:
            jb.put_static["[]"]()
            return
        jb.put_byte(Byte(ord("[")))
        for i in range(n):
            if i > 0:
                jb.put_byte(Byte(ord(",")))
            comptime if pretty:
                jb.put_byte(Byte(ord("\n")))
                jb.put_indent((depth + 1) * indent)
            var elem_ptr = cpython.PyList_GetItem(val_ptr, Py_ssize_t(i))
            if not elem_ptr:
                raise Error("PYERR")
            _write_py_json[
                pretty, sort_keys, ensure_ascii, allow_nan, has_default
            ](elem_ptr, cache, default_fn, jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("]")))
        return

    # Tuple fast path
    if (
        cpython.Py_TYPE(val_ptr) == cache[].tuple_type_ptr
        or cache[].is_instance(val_ptr, cache[].tuple_type._obj_ptr) > 0
    ):
        var n = Int(cpython.PyObject_Length(val_ptr))
        if n < 0:
            raise Error("PYERR")
        if n == 0:
            jb.put_static["[]"]()
            return
        jb.put_byte(Byte(ord("[")))
        for i in range(n):
            if i > 0:
                jb.put_byte(Byte(ord(",")))
            comptime if pretty:
                jb.put_byte(Byte(ord("\n")))
                jb.put_indent((depth + 1) * indent)
            var elem_ptr = cpython.PyTuple_GetItem(val_ptr, Py_ssize_t(i))
            if not elem_ptr:
                raise Error("PYERR")
            _write_py_json[
                pretty, sort_keys, ensure_ascii, allow_nan, has_default
            ](elem_ptr, cache, default_fn, jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("]")))
        return

    # Generic Mapping (e.g. OrderedDict, MappingProxyType, custom Mapping)
    if cache[].is_instance(val_ptr, cache[].mapping_abc._obj_ptr) > 0:
        var map_obj = PythonObject(from_borrowed=val_ptr)
        var items_iter = map_obj.items()
        var iter_ptr = cpython.PyObject_GetIter(items_iter._obj_ptr)
        if not iter_ptr:
            raise Error("PYERR")
        var iter_obj = PythonObject(from_owned=iter_ptr)
        var keys = List[String]()
        var vals = List[PythonObject]()
        while True:
            var pair_ptr = cpython.PyIter_Next(iter_obj._obj_ptr)
            if not pair_ptr:
                if cpython.PyErr_Occurred():
                    raise Error("PYERR")
                break
            var pair = PythonObject(from_owned=pair_ptr)
            var k_obj = pair[0]
            var v_obj = pair[1]
            if (
                cache[].is_instance(k_obj._obj_ptr, cache[].str_type._obj_ptr)
                <= 0
            ):
                raise Error("TYPE:JSON object keys must be strings")
            var opt_span = cpython.PyUnicode_AsUTF8AndSize(k_obj._obj_ptr)
            guard case .some(span) = opt_span else:
                raise Error("PYERR")
            keys.append(String(span))
            vals.append(v_obj^)
        var n = len(keys)
        if n == 0:
            jb.put_static["{}"]()
            return
        jb.put_byte(Byte(ord("{")))
        comptime if sort_keys:
            var order = List[Int](capacity=n)
            for i in range(n):
                order.append(i)
            _sort_key_indices(keys, order)
            for i in range(n):
                var oi = order[i]
                if i > 0:
                    jb.put_byte(Byte(ord(",")))
                comptime if pretty:
                    jb.put_byte(Byte(ord("\n")))
                    jb.put_indent((depth + 1) * indent)
                _put_str[ensure_ascii](keys[oi].as_bytes(), jb)
                comptime if pretty:
                    jb.put_static[": "]()
                else:
                    jb.put_byte(Byte(ord(":")))
                _write_py_json[
                    pretty, sort_keys, ensure_ascii, allow_nan, has_default
                ](vals[oi]._obj_ptr, cache, default_fn, jb, depth + 1, indent)
        else:
            for i in range(n):
                if i > 0:
                    jb.put_byte(Byte(ord(",")))
                comptime if pretty:
                    jb.put_byte(Byte(ord("\n")))
                    jb.put_indent((depth + 1) * indent)
                _put_str[ensure_ascii](keys[i].as_bytes(), jb)
                comptime if pretty:
                    jb.put_static[": "]()
                else:
                    jb.put_byte(Byte(ord(":")))
                _write_py_json[
                    pretty, sort_keys, ensure_ascii, allow_nan, has_default
                ](vals[i]._obj_ptr, cache, default_fn, jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("}")))
        return

    # Fallback `default` callback
    comptime if has_default:
        var borrowed = PythonObject(from_borrowed=val_ptr)
        var converted = _call_one_arg(default_fn, borrowed, cache)
        _write_py_json[pretty, sort_keys, ensure_ascii, allow_nan, has_default](
            converted._obj_ptr, cache, default_fn, jb, depth + 1, indent
        )
        return

    raise Error("TYPE:Object is not JSON serializable")


def _dumps_dispatch[
    pretty: Bool, sort_keys: Bool, ensure_ascii: Bool, allow_nan: Bool
](
    val_ptr: PyObjectPtr,
    cache: MutPointer[_PyCache, MutUntrackedOrigin],
    default_fn: PythonObject,
    has_default: Bool,
    mut jb: _JsonBuf[String, _],
    indent: Int,
) raises:
    if has_default:
        _write_py_json[pretty, sort_keys, ensure_ascii, allow_nan, True](
            val_ptr, cache, default_fn, jb, 0, indent
        )
    else:
        _write_py_json[pretty, sort_keys, ensure_ascii, allow_nan, False](
            val_ptr, cache, default_fn, jb, 0, indent
        )


def _dumps_to_string(
    obj: PythonObject,
    indent_obj: PythonObject,
    flags_obj: PythonObject,
    default_fn: PythonObject,
    mut out: String,
) raises -> Int:
    """Serialize `obj` into `out`. Returns 0 on success, 1 on Python error already set.
    """
    var cache = _get_cache()
    var flags = Int(py=flags_obj)
    var sort_keys = (flags & _FLAG_SORT_KEYS) != 0
    var ensure_ascii = (flags & _FLAG_ENSURE_ASCII) != 0
    var allow_nan = (flags & _FLAG_ALLOW_NAN) != 0
    var has_default = not _is_none(default_fn, cache)

    var pretty = False
    var indent = 0
    if not _is_none(indent_obj, cache):
        indent = Int(py=indent_obj)
        if indent < 0:
            indent = 0
        pretty = True

    try:
        var jb = _JsonBuf[String, origin_of(out)](out, 256)
        if not pretty and not sort_keys and not ensure_ascii and not allow_nan:
            # Ultra-fast default compact UTF-8 RFC 8259 path
            _dumps_dispatch[False, False, False, False](
                obj._obj_ptr, cache, default_fn, has_default, jb, 0
            )
        elif pretty and not sort_keys and not ensure_ascii and not allow_nan:
            _dumps_dispatch[True, False, False, False](
                obj._obj_ptr, cache, default_fn, has_default, jb, indent
            )
        else:
            # Dispatch full option matrix
            if pretty:
                if sort_keys:
                    if ensure_ascii:
                        if allow_nan:
                            _dumps_dispatch[True, True, True, True](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                indent,
                            )
                        else:
                            _dumps_dispatch[True, True, True, False](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                indent,
                            )
                    else:
                        if allow_nan:
                            _dumps_dispatch[True, True, False, True](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                indent,
                            )
                        else:
                            _dumps_dispatch[True, True, False, False](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                indent,
                            )
                else:
                    if ensure_ascii:
                        if allow_nan:
                            _dumps_dispatch[True, False, True, True](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                indent,
                            )
                        else:
                            _dumps_dispatch[True, False, True, False](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                indent,
                            )
                    else:
                        _dumps_dispatch[True, False, False, True](
                            obj._obj_ptr,
                            cache,
                            default_fn,
                            has_default,
                            jb,
                            indent,
                        )
            else:
                if sort_keys:
                    if ensure_ascii:
                        if allow_nan:
                            _dumps_dispatch[False, True, True, True](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                0,
                            )
                        else:
                            _dumps_dispatch[False, True, True, False](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                0,
                            )
                    else:
                        if allow_nan:
                            _dumps_dispatch[False, True, False, True](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                0,
                            )
                        else:
                            _dumps_dispatch[False, True, False, False](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                0,
                            )
                else:
                    if ensure_ascii:
                        if allow_nan:
                            _dumps_dispatch[False, False, True, True](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                0,
                            )
                        else:
                            _dumps_dispatch[False, False, True, False](
                                obj._obj_ptr,
                                cache,
                                default_fn,
                                has_default,
                                jb,
                                0,
                            )
                    else:
                        _dumps_dispatch[False, False, False, True](
                            obj._obj_ptr, cache, default_fn, has_default, jb, 0
                        )
        jb.flush()
        return 0
    except e:
        ref cpython = Python().cpython()
        if cpython.PyErr_Occurred():
            return 1
        var msg = String(e)
        if msg.startswith("TYPE:"):
            _ = _raise_type_error(String(msg[byte=5:]))
            return 1
        if msg.startswith("VALUE:"):
            _ = _raise_value_error(String(msg[byte=6:]))
            return 1
        _ = _raise_value_error(msg)
        return 1


def py_dumps(
    obj: PythonObject,
    indent_obj: PythonObject,
    flags_obj: PythonObject,
    default_fn: PythonObject,
) raises -> PythonObject:
    """Serialize a Python object to a JSON `str`."""
    var out = String(capacity_bytes=256)
    if _dumps_to_string(obj, indent_obj, flags_obj, default_fn, out) != 0:
        return PythonObject(from_owned=PyObjectPtr())
    return _py_str_from_span(out.as_bytes())


def py_dumps_bytes(
    obj: PythonObject,
    indent_obj: PythonObject,
    flags_obj: PythonObject,
    default_fn: PythonObject,
) raises -> PythonObject:
    """Serialize a Python object directly to UTF-8 JSON `bytes`."""
    var cache = _get_cache()
    var out = String(capacity_bytes=256)
    if _dumps_to_string(obj, indent_obj, flags_obj, default_fn, out) != 0:
        return PythonObject(from_owned=PyObjectPtr())
    var res = _py_bytes_from_span(out.as_bytes(), cache)
    _ = out^
    return res^


# --- Module builder registration ---


def _register_bindings(mut mb: PythonModuleBuilder) raises:
    """Register all JSON functions and `NativeDocument` on `mb`."""
    _ = _PY_CACHE.get_or_create_ptr()

    _ = (
        mb.add_type[NativeDocument]("_mojn.NativeDocument")
        .def_method[NativeDocument.root_idx](
            "root_idx", "Return the root tape node index of the document."
        )
        .def_method[NativeDocument.node_kind](
            "node_kind", "Return the JSON kind string for the node at index."
        )
        .def_method[NativeDocument.node_len](
            "node_len", "Return child count of an object or array node."
        )
        .def_method[NativeDocument.object_get_idx](
            "object_get_idx",
            "Look up an object child index by key in O(1) (-1 if missing).",
        )
        .def_method[NativeDocument.array_get_idx](
            "array_get_idx",
            "Look up an array child index by integer offset in O(1).",
        )
        .def_method[NativeDocument.pointer_idx](
            "pointer_idx",
            "Navigate from a node via RFC 6901 JSON Pointer (-1 if missing).",
        )
        .def_method[NativeDocument.object_keys](
            "object_keys",
            "Return object keys in document order.",
        )
        .def_method[NativeDocument.node_to_py](
            "node_to_py",
            (
                "Materialize a node (scalar or subtree) into native Python"
                " objects."
            ),
        )
        .def_method[NativeDocument.node_to_json](
            "node_to_json",
            "Serialize a node subtree directly to compact RFC 8259 JSON.",
        )
    )

    mb.def_function[_set_decode_error_type](
        "_set_decode_error_type",
        "Register the Python JSONDecodeError exception class.",
    )
    mb.def_function[py_loads](
        "loads",
        "Parse a JSON string or UTF-8 bytes into native Python objects.",
    )
    mb.def_function[py_load_file](
        "load_file",
        "Memory-map and parse a JSON file directly into native Python objects.",
    )
    mb.def_function[py_parse](
        "parse",
        "Parse a JSON string or UTF-8 bytes into a lazy NativeDocument.",
    )
    mb.def_function[py_parse_file](
        "parse_file",
        "Memory-map and parse a JSON file into a lazy NativeDocument.",
    )
    mb.def_function[py_validate](
        "validate",
        "Validate RFC 8259 JSON input in Mojo with the GIL released.",
    )
    mb.def_function[py_query_pointer](
        "query_pointer",
        "Query an RFC 6901 JSON Pointer via zero-tape Stage-1 cursor.",
    )
    mb.def_function[py_dumps](
        "dumps",
        "Serialize a Python object to a JSON string.",
    )
    mb.def_function[py_dumps_bytes](
        "dumps_bytes",
        "Serialize a Python object directly to UTF-8 JSON bytes.",
    )


def _export_qualified_type(
    mod: PythonObject, qualified_name: String, short_name: String
) raises:
    """Re-bind a `mod.Type` qualified type name cleanly onto `mod.<short_name>`.
    """
    var builtins = Python.import_module("builtins")
    var ty = builtins.getattr(mod, qualified_name)
    _ = builtins.setattr(mod, short_name, ty)
    _ = builtins.delattr(mod, qualified_name)
