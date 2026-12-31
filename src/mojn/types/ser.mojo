"""High-throughput direct-buffer SIMD RFC 8259 JSON serializer (`to_json`, `to_json_pretty`, `write_json`).

Credits:
- Direct-to-`String` unchecked buffer writing, speculative SIMD copy-while-escaping,
  and 256-entry escape lookup table inspired by Stephen Berry's Glaze
  (https://github.com/stephenberry/glaze, MIT) and ByteDance's sonic-rs
  (https://github.com/cloudwego/sonic-rs, Apache-2.0).
"""

from std.bit import count_trailing_zeros
from std.collections import Array, Dict, ImmSpan, List, Set, Span
from std.memory import (
    ImmPointer,
    MutPointer,
    Pointer,
    bitcast,
    pack_bits,
    unsafe_memcpy,
)
from std.utils import Variant

from .._compat import (
    EnumLike,
    TypeList,
    __Enum,
    __TupleLike,
    __Union,
    downcast,
    get_static_string,
    global_constant,
    union_payload_ptr,
)

from ..result import Result
from ..tape.fmt_num import (
    MAX_FLOAT_BYTES,
    MAX_INT_BYTES,
    format_float,
    format_i64,
    format_u64,
)
from ..tape.lexer import _first_match_16
from ..tape.node import NO_NODE, Node, NodeFlags, NodeKind
from .attr import (
    _effective_case_name,
    _effective_field_name,
    _field_is_flattened,
    _field_is_skipped,
    _field_skip_if_empty,
    _field_skip_if_none,
    _union_content,
    _union_tag,
)
from .codec import JsonSerializable, JsonSerializer
from .reflection import (
    _DictKeyType,
    _DictValType,
    _IsFieldlessEnum,
    _IsValidJsonUnion,
    _VariantConstructible,
    _static_len,
)
from .sink import ByteBufferSink, _is_byte_buffer_sink

comptime _HEX_LOWER: StaticString = "0123456789abcdef"
comptime _SIMD_W: Int = 16
comptime _BUF_CAP: Int = 4096
comptime _SPACES_64: StaticString = (
    "                                                                "
)


def _build_esc_lut() -> Array[Byte, 256]:
    """256-entry JSON escape LUT: 0 = plain, 1 = \\u00XX, else 2nd escape byte.
    """
    var lut = Array[Byte, 256](fill=0)
    for i in range(32):
        lut[i] = Byte(1)
    lut[0x08] = Byte(ord("b"))
    lut[0x09] = Byte(ord("t"))
    lut[0x0A] = Byte(ord("n"))
    lut[0x0C] = Byte(ord("f"))
    lut[0x0D] = Byte(ord("r"))
    lut[ord('"')] = Byte(ord('"'))
    lut[ord("\\")] = Byte(ord("\\"))
    return lut^


comptime _ESC_LUT = _build_esc_lut()


# --- Compile-time JSON key quoting & escaping ---


def _escape_json_key_str(name: StaticString) -> String:
    """Return the JSON-escaped body of `name` (evaluated at compile time)."""
    var bytes = name.as_bytes()
    var n = len(bytes)
    var hex = _HEX_LOWER.unsafe_ptr()
    var out = String()
    for i in range(n):
        var b = bytes[i]
        match b:
            case 0x22:  # '"'
                out += '\\"'
            case 0x5C:  # '\\'
                out += "\\\\"
            case 0x0A:  # '\n'
                out += "\\n"
            case 0x0D:  # '\r'
                out += "\\r"
            case 0x09:  # '\t'
                out += "\\t"
            case 0x08:
                out += "\\b"
            case 0x0C:
                out += "\\f"
            case _ if b < Byte(0x20):
                var esc: Array[Byte, 6] = [
                    Byte(ord("\\")),
                    Byte(ord("u")),
                    Byte(ord("0")),
                    Byte(ord("0")),
                    hex[unsafe_offset=Int(b >> 4)],
                    hex[unsafe_offset=Int(b & 0x0F)],
                ]
                out += StringSpan(unsafe_from_utf8=Span(esc))
            case _:
                var ch = b
                out += StringSpan(
                    unsafe_from_utf8=Span(unsafe_ptr=Pointer(to=ch), length=1)
                )
    return out^


def _key_token_static[
    name: StaticString, prefix: StaticString, suffix: StaticString
]() -> StaticString:
    return get_static_string[
        String(prefix) + _escape_json_key_str(name) + String(suffix)
    ]()


def _struct_has_guaranteed_prior_field[T: AnyType, fi: Int]() -> Bool:
    """Return True if some field `j < fi` is unconditionally emitted."""
    comptime for j in range(fi):
        comptime if (
            not _field_is_skipped[T, j]()
            and not _field_is_flattened[T, j]()
            and not _field_skip_if_none[T, j]()
            and not _field_skip_if_empty[T, j]()
        ):
            return True
    return False


# --- 4 KB Stack-Buffered Byte Writer ---


struct _JsonBuf[W: AnyType, origin: MutOrigin](JsonSerializer, Movable):
    """High-throughput serializer buffer unified over `ByteBufferSink` and `Writer`.

    When `W` conforms to `ByteBufferSink` (including `String` via localized
    `__extension` and custom zero-copy buffers such as `perno.bytes.BytesMut`),
    writes directly into the destination's spare window (zero intermediate copy,
    zero flushes). For arbitrary `Writer` types, batches writes through a 4 KB
    stack buffer.
    """

    comptime _IS_SINK = _is_byte_buffer_sink[Self.W]()
    comptime _STACK_CAP = 1 if Self._IS_SINK else _BUF_CAP

    var buf: Array[Byte, Self._STACK_CAP]
    var sptr: MutPointer[Byte, MutUntrackedOrigin]
    var pos: Int
    var cap: Int
    var out: MutPointer[Self.W, Self.origin]

    @inline(.always)
    def __init__(out self, mut writer: Self.W, initial_hint: Int = 0):
        comptime assert Self._IS_SINK or conforms_to(
            Self.W, Writer
        ), "_JsonBuf destination must conform to ByteBufferSink or Writer"
        self.buf = Array[Byte, Self._STACK_CAP](uninitialized=True)
        self.out = Pointer(to=writer).unsafe_origin_cast[Self.origin]()
        comptime if Self._IS_SINK:
            ref sink = rebind[downcast[Self.W, ByteBufferSink]](writer)
            if initial_hint > 0 and sink.spare_cap() < initial_hint:
                sink.ensure_spare(initial_hint)
            self.sptr = sink.unsafe_spare_ptr()
            self.pos = 0
            self.cap = sink.spare_cap()
        else:
            self.sptr = self.buf.unsafe_ptr().unsafe_origin_cast[
                MutUntrackedOrigin
            ]()
            self.pos = 0
            self.cap = _BUF_CAP

    @inline(.always)
    def _dst_ptr(mut self) -> MutPointer[Byte, MutUntrackedOrigin]:
        comptime if Self._IS_SINK:
            return self.sptr
        else:
            return self.buf.unsafe_ptr().unsafe_origin_cast[
                MutUntrackedOrigin
            ]()

    @inline(.never)
    def _grow_sink(mut self, needed: Int):
        comptime if Self._IS_SINK:
            ref sink = rebind[downcast[Self.W, ByteBufferSink]](self.out[])
            if self.pos > 0:
                sink.unsafe_advance(self.pos)
                self.pos = 0
            sink.ensure_spare(max(needed, 256))
            self.sptr = sink.unsafe_spare_ptr()
            self.cap = sink.spare_cap()

    @inline(.always)
    def refresh_sink(mut self):
        """Re-sync cached sink pointer/capacity after external direct writes to `self.out[]`.
        """
        comptime if Self._IS_SINK:
            ref sink = rebind[downcast[Self.W, ByteBufferSink]](self.out[])
            self.sptr = sink.unsafe_spare_ptr()
            self.pos = 0
            self.cap = sink.spare_cap()

    @inline(.always)
    def flush(mut self):
        comptime if Self._IS_SINK:
            if self.pos > 0:
                ref sink = rebind[downcast[Self.W, ByteBufferSink]](self.out[])
                sink.unsafe_advance(self.pos)
                self.pos = 0
                self.sptr = sink.unsafe_spare_ptr()
                self.cap = sink.spare_cap()
        else:
            if self.pos > 0:
                ref w = rebind[downcast[Self.W, Writer]](self.out[])
                w.write_string(
                    StringSpan(
                        unsafe_from_utf8=Span(
                            unsafe_ptr=self.buf.unsafe_ptr(), length=self.pos
                        )
                    )
                )
                self.pos = 0

    @inline(.always)
    def ensure(mut self, n: Int):
        comptime if Self._IS_SINK:
            if self.pos + n > self.cap:
                self._grow_sink(n)
        else:
            if self.pos + n > _BUF_CAP:
                self.flush()

    @inline(.always)
    def put_byte(mut self, b: Byte):
        self.ensure(1)
        self._dst_ptr()[unsafe_offset=self.pos] = b
        self.pos += 1

    @inline(.always)
    def put_bytes(mut self, ptr: ImmPointer[Byte, _], n: Int):
        if n == 0:
            return
        comptime if Self._IS_SINK:
            self.ensure(n)
            unsafe_memcpy(
                dest=self.sptr.unsafe_offset(self.pos), src=ptr, count=n
            )
            self.pos += n
        else:
            if self.pos + n <= _BUF_CAP:
                unsafe_memcpy(
                    dest=self.buf.unsafe_ptr().unsafe_offset(self.pos),
                    src=ptr,
                    count=n,
                )
                self.pos += n
                return
            self.flush()
            if n <= _BUF_CAP:
                unsafe_memcpy(dest=self.buf.unsafe_ptr(), src=ptr, count=n)
                self.pos = n
            else:
                ref w = rebind[downcast[Self.W, Writer]](self.out[])
                w.write_string(
                    StringSpan(unsafe_from_utf8=Span(unsafe_ptr=ptr, length=n))
                )

    @inline(.always)
    def put_quoted_raw(mut self, ptr: ImmPointer[Byte, _], n: Int, colon: Bool):
        """Write `\"<raw>\"` (or `\"<raw>\":` when `colon=True`) in one ensured copy.
        """
        var extra = 3 if colon else 2
        comptime if Self._IS_SINK:
            self.ensure(n + extra)
            var dst = self.sptr.unsafe_offset(self.pos)
            dst[unsafe_offset=0] = Byte(ord('"'))
            if n > 0:
                unsafe_memcpy(dest=dst.unsafe_offset(1), src=ptr, count=n)
            dst[unsafe_offset=n + 1] = Byte(ord('"'))
            if colon:
                dst[unsafe_offset=n + 2] = Byte(ord(":"))
            self.pos += n + extra
        else:
            self.put_byte(Byte(ord('"')))
            self.put_bytes(ptr, n)
            self.put_byte(Byte(ord('"')))
            if colon:
                self.put_byte(Byte(ord(":")))

    @inline(.always)
    def put_static[s: StaticString](mut self):
        comptime N = len(s.as_bytes())
        comptime if N == 0:
            return
        elif N == 1:
            self.put_byte(s.as_bytes()[0])
        else:
            var sp = materialize[s]().as_bytes()
            self.put_bytes(sp.unsafe_ptr(), N)

    @inline(.always)
    def put_bool(mut self, v: Bool):
        self.ensure(5)
        var p = self._dst_ptr().unsafe_offset(self.pos)
        if v:
            p.unsafe_store[width=4](0, bitcast[.uint8, 4](UInt32(0x65757274)))
            self.pos += 4
        else:
            p.unsafe_store[width=4](0, bitcast[.uint8, 4](UInt32(0x736C6166)))
            p[unsafe_offset=4] = Byte(ord("e"))
            self.pos += 5

    @inline(.always)
    def put_null(mut self):
        self.ensure(4)
        var p = self._dst_ptr().unsafe_offset(self.pos)
        p.unsafe_store[width=4](0, bitcast[.uint8, 4](UInt32(0x6C6C756E)))
        self.pos += 4

    @inline(.always)
    def put_i64(mut self, v: Int64):
        self.ensure(MAX_INT_BYTES)
        self.pos += format_i64(v, self._dst_ptr().unsafe_offset(self.pos))

    @inline(.always)
    def put_u64(mut self, v: UInt64):
        self.ensure(MAX_INT_BYTES)
        self.pos += format_u64(v, self._dst_ptr().unsafe_offset(self.pos))

    @inline(.always)
    def put_float[
        dtype: DType
    ](mut self, v: Scalar[dtype]) where dtype == .float64 or dtype == .float32:
        self.ensure(MAX_FLOAT_BYTES)
        self.pos += format_float[dtype](
            v, self._dst_ptr().unsafe_offset(self.pos)
        )

    @inline(.always)
    def put_indent(mut self, spaces: Int):
        var rem = spaces
        var sp = _SPACES_64.unsafe_ptr()
        while rem > 0:
            var chunk = 64 if rem > 64 else rem
            self.put_bytes(sp, chunk)
            rem -= chunk

    @inline(.never)
    def _put_special_byte(mut self, b: Byte):
        self.ensure(6)
        var p = self._dst_ptr().unsafe_offset(self.pos)
        ref lut = global_constant[_ESC_LUT]()
        var esc = lut[Int(b)]
        if esc > 1:
            p[unsafe_offset=0] = Byte(ord("\\"))
            p[unsafe_offset=1] = esc
            self.pos += 2
        else:
            var hex = _HEX_LOWER.unsafe_ptr()
            p[unsafe_offset=0] = Byte(ord("\\"))
            p[unsafe_offset=1] = Byte(ord("u"))
            p[unsafe_offset=2] = Byte(ord("0"))
            p[unsafe_offset=3] = Byte(ord("0"))
            p[unsafe_offset=4] = hex[unsafe_offset=Int(b >> 4)]
            p[unsafe_offset=5] = hex[unsafe_offset=Int(b & 0x0F)]
            self.pos += 6

    @inline(.always)
    def _put_json_string_chunk_unchecked(
        mut self, ptr: ImmPointer[Byte, _], start: Int, end: Int
    ):
        """Speculative 16-byte SIMD copy-while-escaping into pre-ensured direct buffer.
        """
        var dst = self._dst_ptr()
        var op = self.pos
        var i = start
        ref lut = global_constant[_ESC_LUT]()
        var hex = _HEX_LOWER.unsafe_ptr()

        while i + _SIMD_W <= end:
            var v = ptr.unsafe_load[width=_SIMD_W](i)
            dst.unsafe_store[width=_SIMD_W](op, v)
            var stop = (
                v.eq(Byte(ord('"'))) | v.eq(Byte(ord("\\"))) | v.lt(Byte(0x20))
            )
            var idx = _first_match_16(stop)
            if idx == _SIMD_W:
                i += _SIMD_W
                op += _SIMD_W
                continue
            i += idx
            op += idx
            var b = ptr[unsafe_offset=i]
            var esc = lut[Int(b)]
            if esc > 1:
                dst[unsafe_offset=op] = Byte(ord("\\"))
                dst[unsafe_offset=op + 1] = esc
                op += 2
            else:
                dst[unsafe_offset=op] = Byte(ord("\\"))
                dst[unsafe_offset=op + 1] = Byte(ord("u"))
                dst[unsafe_offset=op + 2] = Byte(ord("0"))
                dst[unsafe_offset=op + 3] = Byte(ord("0"))
                dst[unsafe_offset=op + 4] = hex[unsafe_offset=Int(b >> 4)]
                dst[unsafe_offset=op + 5] = hex[unsafe_offset=Int(b & 0x0F)]
                op += 6
            i += 1

        while i < end:
            var b = ptr[unsafe_offset=i]
            var esc = lut[Int(b)]
            if esc == 0:
                dst[unsafe_offset=op] = b
                op += 1
            elif esc > 1:
                dst[unsafe_offset=op] = Byte(ord("\\"))
                dst[unsafe_offset=op + 1] = esc
                op += 2
            else:
                dst[unsafe_offset=op] = Byte(ord("\\"))
                dst[unsafe_offset=op + 1] = Byte(ord("u"))
                dst[unsafe_offset=op + 2] = Byte(ord("0"))
                dst[unsafe_offset=op + 3] = Byte(ord("0"))
                dst[unsafe_offset=op + 4] = hex[unsafe_offset=Int(b >> 4)]
                dst[unsafe_offset=op + 5] = hex[unsafe_offset=Int(b & 0x0F)]
                op += 6
            i += 1

        self.pos = op

    @inline(.always)
    def put_json_string(mut self, bytes: ImmSpan[Byte, _]):
        """Write a JSON-quoted string from UTF-8 bytes with SIMD copy-while-escaping.
        """
        var n = len(bytes)
        var ptr = bytes.unsafe_ptr()

        comptime if Self._IS_SINK:
            if n <= 2048:
                # One upfront ensure covers worst-case 6x escaping + 16B SIMD slack.
                self.ensure(n * 6 + 18)
                self.sptr[unsafe_offset=self.pos] = Byte(ord('"'))
                self.pos += 1
                self._put_json_string_chunk_unchecked(ptr, 0, n)
                self.sptr[unsafe_offset=self.pos] = Byte(ord('"'))
                self.pos += 1
                return
            self.put_byte(Byte(ord('"')))
            var off = 0
            while off < n:
                var end = min(n, off + 2048)
                self.ensure((end - off) * 6 + 16)
                self._put_json_string_chunk_unchecked(ptr, off, end)
                off = end
            self.put_byte(Byte(ord('"')))
            return

        self.put_byte(Byte(ord('"')))
        var i = 0
        while i < n:
            var chunk_start = i
            while i + _SIMD_W <= n:
                var v = ptr.unsafe_load[width=_SIMD_W](i)
                var stop = (
                    v.eq(Byte(ord('"')))
                    | v.eq(Byte(ord("\\")))
                    | v.lt(Byte(0x20))
                )
                var idx = _first_match_16(stop)
                if idx == _SIMD_W:
                    i += _SIMD_W
                    continue
                i += idx
                break
            while i < n:
                var b = ptr[unsafe_offset=i]
                if (
                    b == Byte(ord('"'))
                    or b == Byte(ord("\\"))
                    or b < Byte(0x20)
                ):
                    break
                i += 1
            if i > chunk_start:
                self.put_bytes(ptr.unsafe_offset(chunk_start), i - chunk_start)
            if i >= n:
                break
            self._put_special_byte(ptr[unsafe_offset=i])
            i += 1

        self.put_byte(Byte(ord('"')))

    # --- `JsonSerializer` conformance ---

    @inline(.always)
    def write_null(mut self):
        self.put_null()

    @inline(.always)
    def write_bool(mut self, v: Bool):
        self.put_bool(v)

    @inline(.always)
    def write_i64(mut self, v: Int64):
        self.put_i64(v)

    @inline(.always)
    def write_u64(mut self, v: UInt64):
        self.put_u64(v)

    @inline(.always)
    def write_f64(mut self, v: Float64):
        self.put_float[.float64](v)

    @inline(.always)
    def write_f32(mut self, v: Float32):
        self.put_float[.float32](v)

    @inline(.always)
    def write_str(mut self, s: StringSpan):
        self.put_json_string(s.as_bytes())

    @inline(.always)
    def write_raw_json(mut self, raw: StringSpan):
        var b = raw.as_bytes()
        self.put_bytes(b.unsafe_ptr(), len(b))

    @inline(.always)
    def begin_object(mut self):
        self.put_byte(Byte(ord("{")))

    @inline(.always)
    def end_object(mut self):
        self.put_byte(Byte(ord("}")))

    @inline(.always)
    def write_key(mut self, key: StringSpan):
        self.put_json_string(key.as_bytes())
        self.put_byte(Byte(ord(":")))

    @inline(.always)
    def begin_array(mut self):
        self.put_byte(Byte(ord("[")))

    @inline(.always)
    def end_array(mut self):
        self.put_byte(Byte(ord("]")))

    @inline(.always)
    def write_comma(mut self):
        self.put_byte(Byte(ord(",")))

    @inline(.always)
    def write_value[V: AnyType](mut self, ref val: V):
        _write_json_buf[False](val, self, 0, 0)


def write_json_string(bytes: ImmSpan[Byte, _], mut writer: Some[Writer]):
    """Write a JSON-quoted string from UTF-8 bytes using a 16-byte SIMD scan."""
    var jb = _JsonBuf[type_of(writer), origin_of(writer)](writer)
    jb.put_json_string(bytes)
    jb.flush()


def _is_value_none[T: AnyType](ref val: T) -> Bool:
    comptime if reflect[T].base_name() == "Optional":
        comptime assert conforms_to(T, Boolable)
        return not Bool(rebind[downcast[T, Boolable]](val))
    return False


def _is_value_empty[T: AnyType](ref val: T) -> Bool:
    comptime r = reflect[T]
    comptime if T == String:
        return rebind[String](val).byte_length() == 0
    elif r.base_name() == "Optional":
        comptime assert conforms_to(T, Boolable)
        return not Bool(rebind[downcast[T, Boolable]](val))
    elif (
        r.base_name() == "List"
        or r.base_name() == "Dict"
        or r.base_name() == "Set"
    ):
        comptime assert conforms_to(T, Sized)
        return len(rebind[downcast[T, Sized]](val)) == 0
    return False


def _write_struct_fields[
    T: AnyType, pretty: Bool, known_first_start: Bool = False
](
    ref val: T,
    mut jb: _JsonBuf[_, _],
    mut first: Bool,
    depth: Int,
    indent: Int,
):
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()

    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = ftypes[fi]
            ref field = r.field_ref[fi](val)

            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() == "Dict":
                    comptime assert conforms_to(FT, Iterable)
                    comptime K = _DictKeyType[downcast[FT, Iterable]]
                    comptime V = _DictValType[downcast[FT, Iterable]]
                    comptime assert (
                        K == String
                    ), "Flattened Dict keys must be String"
                    comptime assert conforms_to(V, Copyable & Deinitable)
                    ref d = rebind[
                        Dict[String, downcast[V, Copyable & Deinitable]]
                    ](field)
                    for entry in d.items():
                        if not first:
                            jb.put_byte(Byte(ord(",")))
                        first = False
                        comptime if pretty:
                            jb.put_byte(Byte(ord("\n")))
                            jb.put_indent((depth + 1) * indent)
                        jb.put_json_string(entry.key.as_bytes())
                        comptime if pretty:
                            jb.put_static[": "]()
                        else:
                            jb.put_byte(Byte(ord(":")))
                        _write_json_buf[pretty](
                            entry.value, jb, depth + 1, indent
                        )
                elif reflect[FT].is_struct():
                    _write_struct_fields[FT, pretty, False](
                        field, jb, first, depth, indent
                    )
                else:
                    comptime assert (
                        False
                    ), "json_attr.flatten requires a struct or Dict[String, V]"
            else:
                comptime HAS_SKIP_COND = (
                    _field_skip_if_none[T, fi]()
                    or _field_skip_if_empty[T, fi]()
                )
                var emit = True
                comptime if _field_skip_if_none[T, fi]():
                    if _is_value_none(field):
                        emit = False
                comptime if _field_skip_if_empty[T, fi]():
                    if _is_value_empty(field):
                        emit = False
                if emit:
                    comptime fname = _effective_field_name[T, fi]()
                    comptime if not pretty:
                        comptime KEY_ONLY = _key_token_static[
                            fname, '"', '":'
                        ]()
                        comptime SEP_KEY = _key_token_static[
                            fname, ',"', '":'
                        ]()
                        comptime ALWAYS_NOT_FIRST = _struct_has_guaranteed_prior_field[
                            T, fi
                        ]()
                        comptime if ALWAYS_NOT_FIRST:
                            jb.put_static[SEP_KEY]()
                            first = False
                        elif known_first_start and fi == 0:
                            jb.put_static[KEY_ONLY]()
                            first = False
                        else:
                            if first:
                                jb.put_static[KEY_ONLY]()
                                first = False
                            else:
                                jb.put_static[SEP_KEY]()
                    else:
                        if not first:
                            jb.put_byte(Byte(ord(",")))
                        first = False
                        jb.put_byte(Byte(ord("\n")))
                        jb.put_indent((depth + 1) * indent)
                        comptime PRETTY_KEY = _key_token_static[
                            fname, '"', '": '
                        ]()
                        jb.put_static[PRETTY_KEY]()
                    _write_json_buf[pretty](field, jb, depth + 1, indent)


def _write_json_buf[
    T: AnyType, //, pretty: Bool
](ref val: T, mut jb: _JsonBuf[_, _], depth: Int, indent: Int):
    comptime r = reflect[T]
    comptime bname = r.base_name()

    comptime match T:
        case == Bool:
            jb.put_bool(rebind[Bool](val))
            return
        case == Int:
            jb.put_i64(Int64(rebind[Int](val)))
            return
        case == Int64:
            jb.put_i64(rebind[Int64](val))
            return
        case == Int32:
            jb.put_i64(Int64(rebind[Int32](val)))
            return
        case == Int16:
            jb.put_i64(Int64(rebind[Int16](val)))
            return
        case == Int8:
            jb.put_i64(Int64(rebind[Int8](val)))
            return
        case == UInt:
            jb.put_u64(UInt64(rebind[UInt](val)))
            return
        case == UInt64:
            jb.put_u64(rebind[UInt64](val))
            return
        case == UInt32:
            jb.put_u64(UInt64(rebind[UInt32](val)))
            return
        case == UInt16:
            jb.put_u64(UInt64(rebind[UInt16](val)))
            return
        case == UInt8:
            jb.put_u64(UInt64(rebind[UInt8](val)))
            return
        case == Float64:
            jb.put_float[.float64](rebind[Float64](val))
            return
        case == Float32:
            jb.put_float[.float32](rebind[Float32](val))
            return
        case == String:
            jb.put_json_string(rebind[String](val).as_bytes())
            return
        case == StaticString:
            jb.put_json_string(rebind[StaticString](val).as_bytes())
            return
        case == NoneType:
            jb.put_null()
            return
        case _:
            pass

    comptime if conforms_to(T, JsonSerializable):
        rebind[downcast[T, JsonSerializable]](val).write_json(jb)
        return

    comptime if bname == "StringSpan":
        ref sp = rebind[StringSpan[ImmOrigin(origin_of(val))]](val)
        jb.put_json_string(sp.as_bytes())
    elif bname == "Optional":
        comptime assert conforms_to(T, Boolable & EnumLike)
        ref opt = rebind[downcast[T, Boolable & EnumLike]](val)
        if not Bool(opt):
            jb.put_null()
        else:
            ref pt = opt._unsafe_get_enum_payload[1]()
            comptime assert conforms_to(type_of(pt), __TupleLike)
            _write_json_buf[pretty](pt[0], jb, depth, indent)
    elif bname == "List":
        comptime assert conforms_to(T, IterableOwned)
        comptime RawElem = downcast[T, IterableOwned].IteratorOwnedType.Element
        comptime assert conforms_to(RawElem, Movable & Deinitable)
        comptime Elem = downcast[RawElem, Movable & Deinitable]
        ref lst = rebind[List[Elem]](val)
        var n = len(lst)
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
            _write_json_buf[pretty](lst[i], jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("]")))
    elif bname == "Array":
        comptime assert conforms_to(T, IterableOwned & Movable & Deinitable)
        comptime RawElem = downcast[T, IterableOwned].IteratorOwnedType.Element
        comptime assert conforms_to(RawElem, Movable & Deinitable)
        comptime Elem = downcast[RawElem, Movable & Deinitable]
        comptime N = _static_len[downcast[T, Movable & Deinitable]]()
        ref arr = rebind[Array[Elem, N]](val)
        if N == 0:
            jb.put_static["[]"]()
            return
        jb.put_byte(Byte(ord("[")))
        for i in range(N):
            if i > 0:
                jb.put_byte(Byte(ord(",")))
            comptime if pretty:
                jb.put_byte(Byte(ord("\n")))
                jb.put_indent((depth + 1) * indent)
            _write_json_buf[pretty](arr[i], jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("]")))
    elif bname == "Set":
        comptime assert conforms_to(T, Iterable)
        comptime RawElem = downcast[T, Iterable].IteratorType[
            origin_of()
        ].Element
        comptime assert conforms_to(
            RawElem, Copyable & Hashable & Equatable & Deinitable
        )
        comptime Elem = downcast[
            RawElem, Copyable & Hashable & Equatable & Deinitable
        ]
        ref s = rebind[Set[Elem]](val)
        if len(s) == 0:
            jb.put_static["[]"]()
            return
        jb.put_byte(Byte(ord("[")))
        var first = True
        for elem in s:
            if not first:
                jb.put_byte(Byte(ord(",")))
            first = False
            comptime if pretty:
                jb.put_byte(Byte(ord("\n")))
                jb.put_indent((depth + 1) * indent)
            _write_json_buf[pretty](elem, jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("]")))
    elif bname == "Dict":
        comptime assert conforms_to(T, Iterable)
        comptime K = _DictKeyType[downcast[T, Iterable]]
        comptime V = _DictValType[downcast[T, Iterable]]
        comptime assert K == String, "JSON object Dict keys must be String"
        comptime assert conforms_to(V, Copyable & Deinitable)
        ref d = rebind[Dict[String, downcast[V, Copyable & Deinitable]]](val)
        if len(d) == 0:
            jb.put_static["{}"]()
            return
        jb.put_byte(Byte(ord("{")))
        var first = True
        for entry in d.items():
            if not first:
                jb.put_byte(Byte(ord(",")))
            first = False
            comptime if pretty:
                jb.put_byte(Byte(ord("\n")))
                jb.put_indent((depth + 1) * indent)
            jb.put_json_string(entry.key.as_bytes())
            comptime if pretty:
                jb.put_static[": "]()
            else:
                jb.put_byte(Byte(ord(":")))
            _write_json_buf[pretty](entry.value, jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("}")))
    elif conforms_to(T, __TupleLike):
        comptime elts = TypeList[
            Trait=AnyType, downcast[T, __TupleLike].__element_types
        ]()
        ref tup = rebind[downcast[T, __TupleLike]](val)
        comptime if elts.length == 0:
            jb.put_static["[]"]()
            return
        jb.put_byte(Byte(ord("[")))
        comptime for i in range(elts.length):
            comptime if i > 0:
                jb.put_byte(Byte(ord(",")))
            comptime if pretty:
                jb.put_byte(Byte(ord("\n")))
                jb.put_indent((depth + 1) * indent)
            _write_json_buf[pretty](tup[i], jb, depth + 1, indent)
        comptime if pretty:
            jb.put_byte(Byte(ord("\n")))
            jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("]")))
    elif conforms_to(T, _VariantConstructible):
        comptime Ts = TypeList[
            Trait=AnyType, downcast[T, _VariantConstructible]._variant_types
        ]()
        ref v = rebind[Variant[*Ts]](r.field_ref[0](val))
        comptime for i in range(Ts.length):
            if v.isa[Ts[i]]():
                _write_json_buf[pretty](v[Ts[i]], jb, depth, indent)
                return
    elif _IsFieldlessEnum[T]:
        comptime E = downcast[T, EnumLike]
        ref ev = rebind[E](val)
        var disc = ev._get_enum_discriminant()
        comptime ncases = TypeList[Trait=AnyType, E._enum_case_types].length
        comptime for ci in range(ncases):
            if disc == ci:
                comptime cname = _effective_case_name[E, ci]()
                comptime QUOTED = _key_token_static[cname, '"', '"']()
                jb.put_static[QUOTED]()
                return
    elif conforms_to(T, __Union):
        comptime E = downcast[T, __Union]
        comptime assert _IsValidJsonUnion[E], "Unsupported __union for JSON"
        ref uv = rebind[E](val)
        var disc = uv._get_enum_discriminant()
        comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
        comptime tag_opt = _union_tag[T]()
        comptime content_opt = _union_content[T]()

        comptime for ci in range(cases.length):
            if disc == ci:
                comptime cname = _effective_case_name[E, ci]()
                comptime CaseT = cases[ci]
                comptime assert conforms_to(CaseT, __TupleLike)
                comptime elem_ts = TypeList[
                    Trait=AnyType, downcast[CaseT, __TupleLike].__element_types
                ]()
                ref payload_tup = rebind[downcast[CaseT, __TupleLike]](
                    union_payload_ptr[E, ci](uv)[]
                )

                comptime if case .some(tag_key) = tag_opt:
                    comptime if case .some(content_key) = content_opt:
                        # Adjacently tagged: {"type": "case", "data": payload}
                        jb.put_byte(Byte(ord("{")))
                        comptime if pretty:
                            jb.put_byte(Byte(ord("\n")))
                            jb.put_indent((depth + 1) * indent)
                            comptime TK = _key_token_static[
                                tag_key, '"', '": '
                            ]()
                            jb.put_static[TK]()
                        else:
                            comptime TK = _key_token_static[
                                tag_key, '"', '":'
                            ]()
                            jb.put_static[TK]()
                        comptime CV = _key_token_static[cname, '"', '"']()
                        jb.put_static[CV]()
                        comptime if elem_ts.length == 1:
                            jb.put_byte(Byte(ord(",")))
                            comptime if pretty:
                                jb.put_byte(Byte(ord("\n")))
                                jb.put_indent((depth + 1) * indent)
                                comptime CK = _key_token_static[
                                    content_key, '"', '": '
                                ]()
                                jb.put_static[CK]()
                            else:
                                comptime CK = _key_token_static[
                                    content_key, '"', '":'
                                ]()
                                jb.put_static[CK]()
                            _write_json_buf[pretty](
                                payload_tup[0], jb, depth + 1, indent
                            )
                        elif elem_ts.length > 1:
                            jb.put_byte(Byte(ord(",")))
                            comptime if pretty:
                                jb.put_byte(Byte(ord("\n")))
                                jb.put_indent((depth + 1) * indent)
                                comptime CK = _key_token_static[
                                    content_key, '"', '": '
                                ]()
                                jb.put_static[CK]()
                            else:
                                comptime CK = _key_token_static[
                                    content_key, '"', '":'
                                ]()
                                jb.put_static[CK]()
                            _write_json_buf[pretty](
                                payload_tup, jb, depth + 1, indent
                            )
                        comptime if pretty:
                            jb.put_byte(Byte(ord("\n")))
                            jb.put_indent(depth * indent)
                        jb.put_byte(Byte(ord("}")))
                    else:
                        # Internally tagged: {"type": "case", ...struct_fields}
                        jb.put_byte(Byte(ord("{")))
                        var first = False
                        comptime if pretty:
                            jb.put_byte(Byte(ord("\n")))
                            jb.put_indent((depth + 1) * indent)
                            comptime TK = _key_token_static[
                                tag_key, '"', '": '
                            ]()
                            jb.put_static[TK]()
                        else:
                            comptime TK = _key_token_static[
                                tag_key, '"', '":'
                            ]()
                            jb.put_static[TK]()
                        comptime CV = _key_token_static[cname, '"', '"']()
                        jb.put_static[CV]()
                        comptime if elem_ts.length == 1 and reflect[
                            elem_ts[0]
                        ].is_struct():
                            _write_struct_fields[elem_ts[0], pretty, False](
                                payload_tup[0], jb, first, depth, indent
                            )
                        comptime if pretty:
                            jb.put_byte(Byte(ord("\n")))
                            jb.put_indent(depth * indent)
                        jb.put_byte(Byte(ord("}")))
                else:
                    # Untagged / externally tagged
                    comptime if elem_ts.length == 0:
                        comptime CV = _key_token_static[cname, '"', '"']()
                        jb.put_static[CV]()
                    elif elem_ts.length == 1:
                        _write_json_buf[pretty](
                            payload_tup[0], jb, depth, indent
                        )
                    else:
                        _write_json_buf[pretty](payload_tup, jb, depth, indent)
                return
    elif r.is_struct():
        jb.put_byte(Byte(ord("{")))
        var first = True
        _write_struct_fields[T, pretty, True](val, jb, first, depth, indent)
        comptime if pretty:
            if not first:
                jb.put_byte(Byte(ord("\n")))
                jb.put_indent(depth * indent)
        jb.put_byte(Byte(ord("}")))
    else:
        comptime assert False, t"to_json: unsupported type '{r.name()}'"


def write_json[T: AnyType](ref val: T, mut writer: Some[Writer]):
    """Serialize any supported Mojo value or struct to compact RFC 8259 JSON into `writer`.

    Automatically takes the zero-copy direct-buffer path whenever `writer`
    conforms to `ByteBufferSink` (including `String` via localized `__extension`).
    """
    var jb = _JsonBuf[type_of(writer), origin_of(writer)](writer)
    _write_json_buf[False](val, jb, 0, 0)
    jb.flush()


def write_json_pretty[
    T: AnyType
](ref val: T, mut writer: Some[Writer], indent: Int = 2):
    """Serialize any supported Mojo value or struct to pretty-printed RFC 8259 JSON into `writer`.
    """
    var jb = _JsonBuf[type_of(writer), origin_of(writer)](writer)
    _write_json_buf[True](val, jb, 0, indent)
    jb.flush()


def write_json_to_sink[
    T: AnyType, S: ByteBufferSink
](ref val: T, mut sink: S, initial_hint: Int = 0):
    """Serialize `val` directly into any `ByteBufferSink` (zero copies, zero flushes).
    """
    var jb = _JsonBuf[S, origin_of(sink)](sink, initial_hint)
    _write_json_buf[False](val, jb, 0, 0)
    jb.flush()


def write_json_pretty_to_sink[
    T: AnyType, S: ByteBufferSink
](ref val: T, mut sink: S, indent: Int = 2, initial_hint: Int = 0):
    """Pretty-print `val` directly into any `ByteBufferSink`."""
    var jb = _JsonBuf[S, origin_of(sink)](sink, initial_hint)
    _write_json_buf[True](val, jb, 0, indent)
    jb.flush()


def _estimate_json_capacity[T: AnyType](ref val: T) -> Int:
    comptime bname = reflect[T].base_name()
    comptime if bname == "List":
        comptime assert conforms_to(T, Sized)
        var n = len(rebind[downcast[T, Sized]](val))
        return max(64, n * 64)
    elif bname == "Dict":
        comptime assert conforms_to(T, Sized)
        var n = len(rebind[downcast[T, Sized]](val))
        return max(64, n * 48)
    return 128


def to_json[T: AnyType](ref val: T) -> String:
    """Serialize any supported Mojo value or struct into a compact RFC 8259 JSON `String`.
    """
    var out = String(capacity_bytes=_estimate_json_capacity(val))
    write_json(val, out)
    return out^


def to_json_pretty[T: AnyType](ref val: T, indent: Int = 2) -> String:
    """Serialize any supported Mojo value or struct into a pretty-printed RFC 8259 JSON `String`.
    """
    var out = String(capacity_bytes=_estimate_json_capacity(val) * 2)
    write_json_pretty(val, out, indent=indent)
    return out^


def try_to_json[T: AnyType](ref val: T) -> Result[String]:
    """Non-raising serialization wrapper returning `Result[String]`."""
    return .ok(to_json(val))


# --- Tape-node JSON writer (powers `Json.write_to` and `JsonDocument.write_to`) ---


@fieldwise_init
struct _NodeSerFrame(TrivialRegisterPassable):
    var next_sibling: UInt32
    var is_object: Bool


comptime _INLINE_SER_STACK: Int = 64


def _write_node_as_json_buf[
    is_eager: Bool
](
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    root_idx: UInt32,
    mut jb: _JsonBuf[_, _],
):
    """Iterative zero-recursion, zero-heap-alloc (depth <= 64) flat-tape serializer.
    """
    if root_idx == NO_NODE:
        jb.put_null()
        return

    var inline_stack = Array[_NodeSerFrame, _INLINE_SER_STACK](
        uninitialized=True
    )
    var spill_stack = List[_NodeSerFrame]()
    var stack_len = 0
    var cur = root_idx

    while True:
        ref n = nodes_ptr[unsafe_offset=Int(cur)]
        var opened = False
        match n.kind:
            case .null | .empty:
                jb.put_null()
            case .boolean:
                jb.put_bool(n.has_flag(NodeFlags.bool_true))
            case .integer:
                comptime if is_eager:
                    if n.has_flag(NodeFlags.is_unsigned):
                        jb.put_u64(n.unpack_u64())
                    else:
                        jb.put_i64(Int64(n.unpack_u64()))
                else:
                    jb.put_bytes(
                        doc_ptr.unsafe_offset(Int(n.start)), Int(n.len)
                    )
            case .float:
                comptime if is_eager:
                    var bits = n.unpack_u64()
                    var fv = Pointer(to=bits).unsafe_bitcast[Float64]()[]
                    jb.put_float[.float64](fv)
                else:
                    jb.put_bytes(
                        doc_ptr.unsafe_offset(Int(n.start)), Int(n.len)
                    )
            case .string:
                comptime if is_eager:
                    var raw = Span(
                        unsafe_ptr=doc_ptr.unsafe_offset(Int(n.start)),
                        length=Int(n.len),
                    )
                    jb.put_json_string(raw)
                else:
                    jb.put_quoted_raw(
                        doc_ptr.unsafe_offset(Int(n.start)), Int(n.len), False
                    )
            case .array:
                jb.put_byte(Byte(ord("[")))
                var fc = n.first_child
                if fc == NO_NODE:
                    jb.put_byte(Byte(ord("]")))
                else:
                    var frame = _NodeSerFrame(
                        nodes_ptr[unsafe_offset=Int(fc)].next_sibling,
                        False,
                    )
                    if stack_len < _INLINE_SER_STACK:
                        inline_stack[stack_len] = frame
                    else:
                        spill_stack.append(frame)
                    stack_len += 1
                    cur = fc
                    opened = True
            case .object:
                jb.put_byte(Byte(ord("{")))
                var fc = n.first_child
                if fc == NO_NODE:
                    jb.put_byte(Byte(ord("}")))
                else:
                    ref c = nodes_ptr[unsafe_offset=Int(fc)]
                    comptime if is_eager:
                        var kspan = Span(
                            unsafe_ptr=doc_ptr.unsafe_offset(Int(c.key_start)),
                            length=Int(c.key_len),
                        )
                        jb.put_json_string(kspan)
                        jb.put_byte(Byte(ord(":")))
                    else:
                        jb.put_quoted_raw(
                            doc_ptr.unsafe_offset(Int(c.key_start)),
                            Int(c.key_len),
                            True,
                        )
                    var frame = _NodeSerFrame(c.next_sibling, True)
                    if stack_len < _INLINE_SER_STACK:
                        inline_stack[stack_len] = frame
                    else:
                        spill_stack.append(frame)
                    stack_len += 1
                    cur = fc
                    opened = True

        if opened:
            continue

        # Advance to next sibling or close finished containers.
        var has_next = False
        while stack_len > 0:
            var top_idx = stack_len - 1
            var top = (
                inline_stack[top_idx] if top_idx
                < _INLINE_SER_STACK else spill_stack[
                    top_idx - _INLINE_SER_STACK
                ]
            )
            var nxt = top.next_sibling
            if nxt != NO_NODE:
                jb.put_byte(Byte(ord(",")))
                ref c = nodes_ptr[unsafe_offset=Int(nxt)]
                if top.is_object:
                    comptime if is_eager:
                        var kspan = Span(
                            unsafe_ptr=doc_ptr.unsafe_offset(Int(c.key_start)),
                            length=Int(c.key_len),
                        )
                        jb.put_json_string(kspan)
                        jb.put_byte(Byte(ord(":")))
                    else:
                        jb.put_quoted_raw(
                            doc_ptr.unsafe_offset(Int(c.key_start)),
                            Int(c.key_len),
                            True,
                        )
                if top_idx < _INLINE_SER_STACK:
                    inline_stack[top_idx].next_sibling = c.next_sibling
                else:
                    spill_stack[
                        top_idx - _INLINE_SER_STACK
                    ].next_sibling = c.next_sibling
                cur = nxt
                has_next = True
                break
            stack_len -= 1
            if top_idx >= _INLINE_SER_STACK:
                _ = spill_stack.pop()
            jb.put_byte(Byte(ord("}")) if top.is_object else Byte(ord("]")))
        if not has_next:
            break


def _write_node_as_json[
    is_eager: Bool
](
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    node_idx: UInt32,
    mut writer: Some[Writer],
    initial_hint: Int = 256,
):
    var jb = _JsonBuf[type_of(writer), origin_of(writer)](writer, initial_hint)
    _write_node_as_json_buf[is_eager](doc_ptr, nodes_ptr, node_idx, jb)
    jb.flush()


def _write_node_as_json_to_sink[
    is_eager: Bool, S: ByteBufferSink
](
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    node_idx: UInt32,
    mut sink: S,
    initial_hint: Int = 0,
):
    var jb = _JsonBuf[S, origin_of(sink)](sink, initial_hint)
    _write_node_as_json_buf[is_eager](doc_ptr, nodes_ptr, node_idx, jb)
    jb.flush()
