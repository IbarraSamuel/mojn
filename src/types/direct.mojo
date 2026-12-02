"""Zero-tape direct streaming JSON deserializer (`from_json[T]`, `try_from_json[T]`).

Skips building an intermediate flat tape or hash index when deserializing
directly into a known Mojo type `T`. Supports all `json_attr` annotations,
primitives, zero-copy `StringSpan` borrowed fields, containers, `__enum`,
`__union`, `OneOf`, and arbitrary structs.

Credits:
- Compile-time pre-quoted `"key":` speculative direct-matching fast path
  inspired by Stephen Berry's Glaze C++23 reflection JSON library
  (https://github.com/stephenberry/glaze, MIT).
"""

from std.builtin._enum import __Enum, __Union
from std.builtin.enum_like import EnumLike
from std.builtin.rebind import downcast
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import TypeList
from std.collections import Array, Dict, List, Set, Span
from std.memory import ImmPointer, MaybeUninit, MutPointer, Pointer, bitcast
from std.sys.info import size_of
from std.utils import Variant

from ..result import Result
from ..tape.decode import (
    _decode_string_to_buf_impl,
    decode_string,
)
from ..tape.fast_float import _is_8_digits, _parse_8_digits, parse_float64_at
from ..tape.key_index import _bytes_equal
from ..tape.lexer import is_valid_utf8_fast, scan_number, scan_string, skip_ws
from ..tape.node import NodeFlags
from .attr import (
    _effective_case_name,
    _effective_field_name,
    _field_alias_at,
    _field_alias_count,
    _field_has_default_init,
    _field_has_default_value,
    _field_is_flattened,
    _field_is_skipped,
    _struct_deny_unknown,
    _union_content,
    _union_tag,
    _write_field_default,
)
from .reflection import (
    _DictKeyType,
    _DictValType,
    _IsFieldlessEnum,
    _IsValidJsonUnion,
    _VariantConstructible,
    _destroy_partial_array,
    _destroy_partial_struct_mask,
    _destroy_partial_tuple,
    _init_union_from_case_tuple,
    _static_len,
    _struct_has_flattened_dict,
    _wrap_field_error,
    _wrap_index_error,
    _wrap_key_error,
)

comptime _MAX_DIRECT_DEPTH: Int = 512


struct _DirectReader[origin: ImmOrigin](Movable):
    var data: Span[Byte, Self.origin]
    var ptr: Pointer[Byte, Self.origin]
    var n: Int
    var pos: Int
    var depth: Int

    @inline(.always)
    def __init__(out self, data: Span[Byte, Self.origin]):
        self.data = data
        self.ptr = data.unsafe_ptr()
        self.n = len(data)
        self.pos = 0
        self.depth = 0

    @inline(.always)
    def skip_ws(mut self):
        self.pos = skip_ws(self.ptr, self.pos, self.n)

    @inline(.always)
    def eof(self) -> Bool:
        return self.pos >= self.n

    @inline(.always)
    def peek(self) raises -> Byte:
        if self.pos >= self.n:
            raise Error("Unexpected end of JSON input.")
        return self.ptr[unsafe_offset=self.pos]

    @inline(.always)
    def expect_byte(mut self, expected: Byte) raises:
        if self.pos < self.n and self.ptr[unsafe_offset=self.pos] == expected:
            self.pos += 1
            return
        self.skip_ws()
        if self.peek() != expected:
            raise Error("Unexpected character in JSON.")
        self.pos += 1

    @inline(.always)
    def consume_literal(mut self, lit: StaticString) -> Bool:
        self.skip_ws()
        var lb = lit.as_bytes()
        var ln = len(lb)
        if self.pos + ln > self.n:
            return False
        if not _bytes_equal(
            self.ptr.unsafe_offset(self.pos), lb.unsafe_ptr(), ln
        ):
            return False
        self.pos += ln
        return True

    @inline(.always)
    def parse_bool(mut self) raises -> Bool:
        self.skip_ws()
        if self.pos >= self.n:
            raise Error("Expected JSON boolean.")
        var b = self.ptr[unsafe_offset=self.pos]
        if b == Byte(ord("t")):
            if self.pos + 4 <= self.n and bitcast[DType.uint32, 1](
                self.ptr.unsafe_load[width=4](self.pos)
            ) == UInt32(0x65757274):
                self.pos += 4
                return True
        elif b == Byte(ord("f")):
            if self.pos + 5 <= self.n and bitcast[DType.uint32, 1](
                self.ptr.unsafe_load[width=4](self.pos + 1)
            ) == UInt32(0x65736C61):
                self.pos += 5
                return False
        raise Error("Expected JSON boolean.")

    @inline(.always)
    def parse_int64(mut self) raises -> Int64:
        self.skip_ws()
        var p = self.pos
        var n = self.n
        var ptr = self.ptr
        if p >= n:
            raise Error("Expected JSON integer.")

        var neg = False
        var b = ptr[unsafe_offset=p]
        if b == Byte(ord("-")):
            neg = True
            p += 1
            if p >= n:
                raise Error("Expected JSON integer.")
            b = ptr[unsafe_offset=p]

        if b == Byte(ord("0")):
            p += 1
            if p < n:
                var nb = ptr[unsafe_offset=p]
                if (
                    (nb >= Byte(ord("0")) and nb <= Byte(ord("9")))
                    or nb == Byte(ord("."))
                    or nb == Byte(ord("e"))
                    or nb == Byte(ord("E"))
                ):
                    raise Error("Expected JSON integer.")
            self.pos = p
            return Int64(0)

        if b < Byte(ord("1")) or b > Byte(ord("9")):
            raise Error("Expected JSON integer.")

        var num_start = p
        var acc = UInt64(b - Byte(ord("0")))
        p += 1

        # SWAR 8-digit fast chunk if >= 8 bytes remain.
        if p + 8 <= n:
            var w = bitcast[DType.uint64, 1](ptr.unsafe_load[width=8](p))
            if _is_8_digits(w):
                acc = acc * 100_000_000 + _parse_8_digits(w)
                p += 8

        # Fast path: up to 18 digits can never overflow Int64 (max 19 digits).
        var fast_end = min(n, num_start + 18)
        while p < fast_end:
            var nb = ptr[unsafe_offset=p]
            var d = nb - Byte(ord("0"))
            if d > 9:
                if (
                    nb == Byte(ord("."))
                    or nb == Byte(ord("e"))
                    or nb == Byte(ord("E"))
                ):
                    raise Error("Expected JSON integer.")
                self.pos = p
                return Int64(UInt64(0) - acc) if neg else Int64(acc)
            acc = acc * 10 + UInt64(d)
            p += 1

        # Remaining digits (19th+): overflow-checked path.
        comptime _I64_MAX_U64: UInt64 = 9223372036854775807
        comptime _I64_MIN_ABS_U64: UInt64 = 9223372036854775808
        var limit = _I64_MIN_ABS_U64 if neg else _I64_MAX_U64
        var lim_div10 = limit // 10
        var lim_mod10 = limit % 10
        while p < n:
            var nb = ptr[unsafe_offset=p]
            var d_byte = nb - Byte(ord("0"))
            if d_byte > 9:
                if (
                    nb == Byte(ord("."))
                    or nb == Byte(ord("e"))
                    or nb == Byte(ord("E"))
                ):
                    raise Error("Expected JSON integer.")
                break
            var d = UInt64(d_byte)
            if acc > lim_div10 or (acc == lim_div10 and d > lim_mod10):
                raise Error("JSON integer out of Int64 range.")
            acc = acc * 10 + d
            p += 1

        self.pos = p
        if neg:
            if acc == _I64_MIN_ABS_U64:
                return Int64(-9223372036854775807) - 1
            return -Int64(acc)
        return Int64(acc)

    @inline(.always)
    def parse_uint64(mut self) raises -> UInt64:
        self.skip_ws()
        var p = self.pos
        var n = self.n
        var ptr = self.ptr
        if p >= n:
            raise Error("Expected JSON unsigned integer.")

        var b = ptr[unsafe_offset=p]
        if b == Byte(ord("0")):
            p += 1
            if p < n:
                var nb = ptr[unsafe_offset=p]
                if (
                    (nb >= Byte(ord("0")) and nb <= Byte(ord("9")))
                    or nb == Byte(ord("."))
                    or nb == Byte(ord("e"))
                    or nb == Byte(ord("E"))
                ):
                    raise Error("Expected JSON unsigned integer.")
            self.pos = p
            return UInt64(0)

        if b < Byte(ord("1")) or b > Byte(ord("9")):
            raise Error("Expected JSON unsigned integer.")

        var num_start = p
        var acc = UInt64(b - Byte(ord("0")))
        p += 1

        # Fast path: up to 19 digits can never overflow UInt64 (max 20 digits).
        var fast_end = min(n, num_start + 19)
        while p < fast_end:
            var nb = ptr[unsafe_offset=p]
            var d = nb - Byte(ord("0"))
            if d > 9:
                if (
                    nb == Byte(ord("."))
                    or nb == Byte(ord("e"))
                    or nb == Byte(ord("E"))
                ):
                    raise Error("Expected JSON unsigned integer.")
                self.pos = p
                return acc
            acc = acc * 10 + UInt64(d)
            p += 1

        comptime _U64_MAX_DIV10: UInt64 = 1844674407370955161
        comptime _U64_MAX_MOD10: UInt64 = 5
        while p < n:
            var nb = ptr[unsafe_offset=p]
            var d_byte = nb - Byte(ord("0"))
            if d_byte > 9:
                if (
                    nb == Byte(ord("."))
                    or nb == Byte(ord("e"))
                    or nb == Byte(ord("E"))
                ):
                    raise Error("Expected JSON unsigned integer.")
                break
            var d = UInt64(d_byte)
            if acc > _U64_MAX_DIV10 or (
                acc == _U64_MAX_DIV10 and d > _U64_MAX_MOD10
            ):
                raise Error("JSON integer out of UInt64 range.")
            acc = acc * 10 + d
            p += 1

        self.pos = p
        return acc

    @inline(.always)
    def parse_float64(mut self) raises -> Float64:
        self.skip_ws()
        var val, end, ok = parse_float64_at(self.ptr, self.pos, self.n)
        if not ok:
            raise Error("Expected JSON number.")
        self.pos = end
        return val

    @inline(.always)
    def parse_raw_string(mut self) raises -> Tuple[Int, Int, Bool]:
        """Scan a JSON string and return `(content_start, content_len, has_escape)`.
        """
        self.expect_byte(Byte(ord('"')))
        var has_esc = False
        var err_pos = 0
        var close_q = scan_string[True](
            self.ptr, self.pos, self.n, has_esc, err_pos
        )
        if close_q < 0:
            raise Error("Unterminated or invalid JSON string.")
        var s_start = self.pos
        var s_len = close_q - s_start
        self.pos = close_q + 1
        return (s_start, s_len, has_esc)

    @inline(.always)
    def parse_string(mut self) raises -> String:
        var s_start, s_len, has_esc = self.parse_raw_string()
        var raw = self.data[s_start : s_start + s_len]
        if not has_esc:
            return String(StringSpan(unsafe_from_utf8=raw))
        var res = decode_string(raw, NodeFlags.HAS_ESCAPE)
        return res^.take()

    @inline(.always)
    def parse_string_span(mut self) raises -> StringSpan[Self.origin]:
        """Borrow an unescaped JSON string as a zero-copy `StringSpan`."""
        var s_start, s_len, has_esc = self.parse_raw_string()
        if has_esc:
            raise Error(
                "Cannot borrow zero-copy StringSpan from escaped JSON string."
            )
        return StringSpan(unsafe_from_utf8=self.data[s_start : s_start + s_len])

    def skip_value(mut self) raises:
        self.skip_ws()
        var b = self.peek()
        if b == Byte(ord('"')):
            _ = self.parse_raw_string()
        elif b == Byte(ord("{")):
            if self.depth >= _MAX_DIRECT_DEPTH:
                raise Error("Maximum JSON nesting depth exceeded.")
            self.depth += 1
            self.pos += 1
            self.skip_ws()
            if not self.eof() and self.ptr[unsafe_offset=self.pos] == Byte(
                ord("}")
            ):
                self.pos += 1
                self.depth -= 1
                return
            while True:
                _ = self.parse_raw_string()
                self.expect_byte(Byte(ord(":")))
                self.skip_value()
                self.skip_ws()
                var sep = self.peek()
                if sep == Byte(ord(",")):
                    self.pos += 1
                elif sep == Byte(ord("}")):
                    self.pos += 1
                    self.depth -= 1
                    return
                else:
                    raise Error("Expected ',' or '}' in JSON object.")
        elif b == Byte(ord("[")):
            if self.depth >= _MAX_DIRECT_DEPTH:
                raise Error("Maximum JSON nesting depth exceeded.")
            self.depth += 1
            self.pos += 1
            self.skip_ws()
            if not self.eof() and self.ptr[unsafe_offset=self.pos] == Byte(
                ord("]")
            ):
                self.pos += 1
                self.depth -= 1
                return
            while True:
                self.skip_value()
                self.skip_ws()
                var sep = self.peek()
                if sep == Byte(ord(",")):
                    self.pos += 1
                elif sep == Byte(ord("]")):
                    self.pos += 1
                    self.depth -= 1
                    return
                else:
                    raise Error("Expected ',' or ']' in JSON array.")
        elif (
            self.consume_literal("true")
            or self.consume_literal("false")
            or self.consume_literal("null")
        ):
            return
        else:
            var is_float = False
            var err_pos = 0
            var end = scan_number[True](
                self.ptr, self.pos, self.n, is_float, err_pos
            )
            if end < 0:
                raise Error("Unexpected token in JSON.")
            self.pos = end


@inline(.always)
def _const_u32[s: StaticString, offset: Int]() -> UInt32:
    var b = s.as_bytes()
    return (
        UInt32(b[offset])
        | (UInt32(b[offset + 1]) << 8)
        | (UInt32(b[offset + 2]) << 16)
        | (UInt32(b[offset + 3]) << 24)
    )


@inline(.always)
def _const_u64[s: StaticString, offset: Int]() -> UInt64:
    return UInt64(_const_u32[s, offset]()) | (
        UInt64(_const_u32[s, offset + 4]()) << 32
    )


def _qkc_is_plain[target: StaticString]() -> Bool:
    """Return True if `target` needs no JSON escaping."""
    var b = target.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c == Byte(ord('"')) or c == Byte(ord("\\")) or c < Byte(0x20):
            return False
    return True


def _qkc_byte[target: StaticString, idx: Int]() -> Byte:
    """Byte `idx` of the literal `'\"' + target + '\":'`."""
    comptime klen = len(target.as_bytes())
    comptime if idx == 0:
        return Byte(ord('"'))
    elif idx <= klen:
        return target.as_bytes()[idx - 1]
    elif idx == klen + 1:
        return Byte(ord('"'))
    else:
        return Byte(ord(":"))


def _qkc_u32[target: StaticString, off: Int]() -> UInt32:
    return (
        UInt32(_qkc_byte[target, off]())
        | (UInt32(_qkc_byte[target, off + 1]()) << 8)
        | (UInt32(_qkc_byte[target, off + 2]()) << 16)
        | (UInt32(_qkc_byte[target, off + 3]()) << 24)
    )


def _qkc_u64[target: StaticString, off: Int]() -> UInt64:
    return UInt64(_qkc_u32[target, off]()) | (
        UInt64(_qkc_u32[target, off + 4]()) << 32
    )


@inline(.always)
def _match_quoted_key_colon[
    target: StaticString
](ptr: ImmPointer[Byte, _], pos: Int, n: Int) -> Bool:
    """Speculatively match `'\"' + target + '\":'` directly at `ptr[pos]` in 1-2 word compares.
    """
    comptime if not _qkc_is_plain[target]():
        return False
    comptime TOTAL = len(target.as_bytes()) + 3
    if pos + TOTAL > n:
        return False
    var p = ptr.unsafe_offset(pos)
    comptime if TOTAL == 3:
        return (
            p[unsafe_offset=0] == Byte(ord('"'))
            and p[unsafe_offset=1] == Byte(ord('"'))
            and p[unsafe_offset=2] == Byte(ord(":"))
        )
    elif TOTAL == 4:
        comptime W = _qkc_u32[target, 0]()
        return bitcast[DType.uint32, 1](p.unsafe_load[width=4](0)) == W
    elif TOTAL <= 7:
        comptime W0 = _qkc_u32[target, 0]()
        comptime W1 = _qkc_u32[target, TOTAL - 4]()
        return (
            bitcast[DType.uint32, 1](p.unsafe_load[width=4](0)) == W0
            and bitcast[DType.uint32, 1](p.unsafe_load[width=4](TOTAL - 4))
            == W1
        )
    elif TOTAL == 8:
        comptime W = _qkc_u64[target, 0]()
        return bitcast[DType.uint64, 1](p.unsafe_load[width=8](0)) == W
    elif TOTAL <= 16:
        comptime W0 = _qkc_u64[target, 0]()
        comptime W1 = _qkc_u64[target, TOTAL - 8]()
        return (
            bitcast[DType.uint64, 1](p.unsafe_load[width=8](0)) == W0
            and bitcast[DType.uint64, 1](p.unsafe_load[width=8](TOTAL - 8))
            == W1
        )
    else:
        comptime FULL_WORDS = (TOTAL - 1) // 8
        comptime for wi in range(FULL_WORDS):
            comptime W = _qkc_u64[target, wi * 8]()
            if bitcast[DType.uint64, 1](p.unsafe_load[width=8](wi * 8)) != W:
                return False
        comptime WLAST = _qkc_u64[target, TOTAL - 8]()
        return (
            bitcast[DType.uint64, 1](p.unsafe_load[width=8](TOTAL - 8)) == WLAST
        )


@inline(.always)
def _key_matches_comptime[
    target: StaticString
](raw: Span[Byte, _], has_esc: Bool) raises -> Bool:
    comptime TLEN = len(target.as_bytes())
    if not has_esc:
        if len(raw) != TLEN:
            return False
        var rp = raw.unsafe_ptr()
        comptime if TLEN == 0:
            return True
        elif TLEN == 1:
            return rp[unsafe_offset=0] == target.as_bytes()[0]
        elif TLEN == 2:
            comptime W: UInt16 = UInt16(target.as_bytes()[0]) | (
                UInt16(target.as_bytes()[1]) << 8
            )
            return bitcast[DType.uint16, 1](rp.unsafe_load[width=2](0)) == W
        elif TLEN == 3:
            comptime W: UInt16 = UInt16(target.as_bytes()[0]) | (
                UInt16(target.as_bytes()[1]) << 8
            )
            comptime B2: Byte = target.as_bytes()[2]
            return (
                bitcast[DType.uint16, 1](rp.unsafe_load[width=2](0)) == W
                and rp[unsafe_offset=2] == B2
            )
        elif TLEN == 4:
            comptime W = _const_u32[target, 0]()
            return bitcast[DType.uint32, 1](rp.unsafe_load[width=4](0)) == W
        elif TLEN <= 7:
            comptime W0 = _const_u32[target, 0]()
            comptime W1 = _const_u32[target, TLEN - 4]()
            return (
                bitcast[DType.uint32, 1](rp.unsafe_load[width=4](0)) == W0
                and bitcast[DType.uint32, 1](rp.unsafe_load[width=4](TLEN - 4))
                == W1
            )
        elif TLEN == 8:
            comptime W = _const_u64[target, 0]()
            return bitcast[DType.uint64, 1](rp.unsafe_load[width=8](0)) == W
        elif TLEN <= 16:
            comptime W0 = _const_u64[target, 0]()
            comptime W1 = _const_u64[target, TLEN - 8]()
            return (
                bitcast[DType.uint64, 1](rp.unsafe_load[width=8](0)) == W0
                and bitcast[DType.uint64, 1](rp.unsafe_load[width=8](TLEN - 8))
                == W1
            )
        else:
            var tb = materialize[target]().as_bytes()
            return _bytes_equal(rp, tb.unsafe_ptr(), TLEN)
    return _key_matches_escaped_slow(raw, materialize[target]())


@inline(.never)
def _key_matches_escaped_slow(
    raw: Span[Byte, _], target: StaticString
) raises -> Bool:
    var tb = target.as_bytes()
    if len(raw) <= 256:
        var buf = Array[Byte, 256](uninitialized=True)
        var err_msg: StaticString = ""
        var written = _decode_string_to_buf_impl[True](
            raw, NodeFlags.HAS_ESCAPE, buf.unsafe_ptr(), err_msg
        )
        if written < 0:
            raise Error(err_msg)
        return written == len(tb) and _bytes_equal(
            buf.unsafe_ptr(), tb.unsafe_ptr(), len(tb)
        )
    var s = decode_string(raw, NodeFlags.HAS_ESCAPE).take()
    var sb = s.as_bytes()
    return len(sb) == len(tb) and _bytes_equal(
        sb.unsafe_ptr(), tb.unsafe_ptr(), len(tb)
    )


def _struct_has_any_skipped[T: AnyType]() -> Bool:
    comptime nfields = reflect[T].field_count()
    var found = False
    comptime for fi in range(nfields):
        comptime if _field_is_skipped[T, fi]():
            found = True
    return found


@inline(.always)
def _assign_parsed_field[
    T: Movable & Deinitable, fi: Int, N: Int
](
    mut reader: _DirectReader[_],
    struct_ptr: MutPointer[T, _],
    mut initialized: Array[UInt64, N],
    primary_s: StaticString,
) raises:
    comptime r = reflect[T]
    comptime FT = r.field_types()[fi]
    comptime assert conforms_to(FT, Movable & Deinitable)
    comptime FT_MD = downcast[FT, Movable & Deinitable]
    comptime word = fi >> 6
    comptime bit = UInt64(1) << UInt64(fi & 63)
    try:
        var parsed = _direct_parse[FT_MD](reader)
        ref field_ref = r.field_ref[fi](struct_ptr[])
        var fptr = Pointer(to=field_ref).unsafe_bitcast[FT_MD]()
        if (initialized[word] & bit) != 0:
            fptr.unsafe_deinit_pointee()
        fptr.unsafe_write(parsed^)
        initialized[word] |= bit
    except err:
        raise _wrap_field_error(err, primary_s)


def _struct_has_any_flatten[T: AnyType]() -> Bool:
    comptime nfields = reflect[T].field_count()
    var found = False
    comptime for fi in range(nfields):
        comptime if _field_is_flattened[T, fi]():
            found = True
    return found


def _direct_parse_struct[
    T: Movable & Deinitable
](mut reader: _DirectReader[_]) raises -> T:
    if reader.depth >= _MAX_DIRECT_DEPTH:
        raise Error("Maximum JSON nesting depth exceeded.")
    reader.expect_byte(Byte(ord("{")))
    reader.depth += 1

    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()
    comptime deny_unknown = _struct_deny_unknown[T]()
    comptime has_flat_dict = _struct_has_flattened_dict[T]()

    comptime if _struct_has_any_flatten[T]():
        # Roll back `{` and parse via tape to handle arbitrarily interleaved flattened keys.
        reader.pos -= 1
        reader.depth -= 1
        var obj_start = reader.pos
        reader.skip_value()
        var obj_slice = reader.data[obj_start : reader.pos]
        from ..tape.reader import parse_tape
        from .document import JsonDocument
        from .store import _Store
        from ..mode import Mode

        var tape = parse_tape[True](obj_slice).take()
        var nodes, key_index, _, array_slots, root_idx = tape^.into_parts()
        var store = _Store(key_index^, array_slots^)
        var doc = JsonDocument[Mode.Strict, reader.origin](
            obj_slice,
            nodes^,
            store^,
            root_idx,
        )
        return doc.take[T]()

    comptime _MASK_WORDS = max(1, (nfields + 63) // 64)
    comptime _UNROLLED_FAST = (
        nfields > 0 and nfields <= 64 and not _struct_has_any_skipped[T]()
    )
    var storage = MaybeUninit[T]()
    var initialized = Array[UInt64, _MASK_WORDS](fill=0)
    var struct_ptr = storage.unsafe_ptr()
    var fast_count = 0

    try:
        var need_general_loop = True
        var fast_saw_comma = False

        comptime if _UNROLLED_FAST:
            var fast_ok = True
            comptime for fi in range(nfields):
                if fast_ok:
                    comptime if fi > 0:
                        if reader.pos < reader.n and reader.ptr[
                            unsafe_offset=reader.pos
                        ] <= Byte(0x20):
                            reader.skip_ws()
                        if reader.pos >= reader.n or reader.ptr[
                            unsafe_offset=reader.pos
                        ] != Byte(ord(",")):
                            fast_ok = False
                        else:
                            reader.pos += 1
                            fast_saw_comma = True
                    if fast_ok:
                        if reader.pos < reader.n and reader.ptr[
                            unsafe_offset=reader.pos
                        ] <= Byte(0x20):
                            reader.skip_ws()
                        comptime PRIMARY = _effective_field_name[T, fi]()
                        if _match_quoted_key_colon[PRIMARY](
                            reader.ptr, reader.pos, reader.n
                        ):
                            reader.pos += len(PRIMARY.as_bytes()) + 3
                            fast_saw_comma = False
                            comptime FT = ftypes[fi]
                            comptime assert conforms_to(
                                FT, Movable & Deinitable
                            )
                            comptime FT_MD = downcast[FT, Movable & Deinitable]
                            try:
                                var parsed = _direct_parse[FT_MD](reader)
                                ref field_ref = r.field_ref[fi](struct_ptr[])
                                Pointer(to=field_ref).unsafe_bitcast[
                                    FT_MD
                                ]().unsafe_write(parsed^)
                            except err:
                                raise _wrap_field_error(
                                    err, materialize[PRIMARY]()
                                )
                            fast_count = fi + 1
                        else:
                            fast_ok = False

            if fast_ok:
                if reader.pos < reader.n and reader.ptr[
                    unsafe_offset=reader.pos
                ] <= Byte(0x20):
                    reader.skip_ws()
                var sep = reader.peek()
                if sep == Byte(ord("}")):
                    reader.pos += 1
                    reader.depth -= 1
                    return storage^.unsafe_assume_init()
                elif sep == Byte(ord(",")):
                    reader.pos += 1
                    fast_saw_comma = True
                    initialized[0] = ~UInt64(0) if nfields == 64 else (
                        (UInt64(1) << UInt64(nfields)) - 1
                    )
                    fast_count = 0
                else:
                    raise Error("Expected ',' or '}' in JSON object.")
            elif fast_count > 0:
                initialized[0] = (UInt64(1) << UInt64(fast_count)) - 1
                var expected_after_fast = fast_count
                fast_count = 0
                if not fast_saw_comma:
                    if reader.pos < reader.n and reader.ptr[
                        unsafe_offset=reader.pos
                    ] <= Byte(0x20):
                        reader.skip_ws()
                    if reader.peek() != Byte(ord("}")):
                        raise Error("Expected ',' or '}' in JSON object.")
                    reader.pos += 1
                    need_general_loop = False
                _ = expected_after_fast

        if need_general_loop:
            var enter_loop = True
            if not fast_saw_comma:
                reader.skip_ws()
                if not reader.eof() and reader.ptr[
                    unsafe_offset=reader.pos
                ] == Byte(ord("}")):
                    reader.pos += 1
                    enter_loop = False
            if enter_loop:
                var expected_fi = 0
                while True:
                    var k_start, k_len, k_esc = reader.parse_raw_string()
                    var k_raw = reader.data[k_start : k_start + k_len]
                    reader.expect_byte(Byte(ord(":")))

                    var matched = False
                    # Fast path: predict JSON keys arrive in struct declaration order.
                    comptime for fi in range(nfields):
                        comptime if not _field_is_skipped[T, fi]():
                            if not matched and expected_fi == fi:
                                comptime PRIMARY = _effective_field_name[
                                    T, fi
                                ]()
                                if _key_matches_comptime[PRIMARY](k_raw, k_esc):
                                    matched = True
                                    expected_fi = fi + 1
                                    _assign_parsed_field[T, fi](
                                        reader,
                                        struct_ptr,
                                        initialized,
                                        materialize[PRIMARY](),
                                    )

                    # Fallback: scan remaining fields/aliases with immediate short-circuit.
                    if not matched:
                        var prev_expected = expected_fi
                        comptime for fi in range(nfields):
                            comptime if not _field_is_skipped[T, fi]():
                                if not matched:
                                    comptime PRIMARY = _effective_field_name[
                                        T, fi
                                    ]()
                                    var is_hit = False
                                    if prev_expected != fi:
                                        is_hit = _key_matches_comptime[PRIMARY](
                                            k_raw, k_esc
                                        )
                                    comptime ALIAS_N = _field_alias_count[
                                        T, fi
                                    ]()
                                    comptime for ai in range(ALIAS_N):
                                        if not is_hit:
                                            comptime ALIAS = _field_alias_at[
                                                T, fi, ai
                                            ]()
                                            is_hit = _key_matches_comptime[
                                                ALIAS
                                            ](k_raw, k_esc)
                                    if is_hit:
                                        matched = True
                                        expected_fi = fi + 1
                                        _assign_parsed_field[T, fi](
                                            reader,
                                            struct_ptr,
                                            initialized,
                                            materialize[PRIMARY](),
                                        )

                    if not matched:
                        comptime if deny_unknown and not has_flat_dict:
                            var kstr = decode_string(
                                k_raw, NodeFlags.HAS_ESCAPE
                            ).take() if k_esc else String(
                                StringSpan(unsafe_from_utf8=k_raw)
                            )
                            raise Error(String(t"Unknown JSON field '{kstr}'."))
                        reader.skip_value()

                    reader.skip_ws()
                    var sep = reader.peek()
                    if sep == Byte(ord(",")):
                        reader.pos += 1
                    elif sep == Byte(ord("}")):
                        reader.pos += 1
                        break
                    else:
                        raise Error("Expected ',' or '}' in JSON object.")

        # Populate skipped, Optional, or defaulted missing fields.
        comptime _ALL_POPULATED_FAST = (
            nfields > 0 and nfields <= 64 and not _struct_has_any_skipped[T]()
        )
        comptime _ALL_MASK: UInt64 = (
            ~UInt64(0) if nfields
            == 64 else ((UInt64(1) << UInt64(nfields)) - 1)
        )
        var need_missing_scan = True
        comptime if _ALL_POPULATED_FAST:
            if initialized[0] == _ALL_MASK:
                need_missing_scan = False

        if need_missing_scan:
            comptime for fi in range(nfields):
                comptime FT = ftypes[fi]
                comptime assert conforms_to(FT, Movable & Deinitable)
                comptime FT_MD = downcast[FT, Movable & Deinitable]
                comptime word = fi >> 6
                comptime bit = UInt64(1) << UInt64(fi & 63)
                if (initialized[word] & bit) == 0:
                    ref field_ref = r.field_ref[fi](struct_ptr[])
                    var fptr = Pointer(to=field_ref).unsafe_bitcast[FT_MD]()
                    comptime if _field_is_skipped[
                        T, fi
                    ]() or _field_has_default_value[
                        T, fi
                    ]() or _field_has_default_init[
                        T, fi
                    ]():
                        _write_field_default[T, fi](fptr)
                        initialized[word] |= bit
                    elif reflect[FT].base_name() == "Optional":
                        comptime assert conforms_to(FT, EnumLike)
                        comptime Case1 = TypeList[
                            Trait=AnyType,
                            downcast[FT, EnumLike]._enum_case_types,
                        ]()[1]
                        comptime assert conforms_to(Case1, __TupleLike)
                        comptime Inner = TypeList[
                            Trait=AnyType,
                            downcast[Case1, __TupleLike].__element_types,
                        ]()[0]
                        comptime assert conforms_to(Inner, Movable & Deinitable)
                        var none_val = Optional[
                            downcast[Inner, Movable & Deinitable]
                        ](None)
                        fptr.unsafe_write(rebind_var[FT_MD](none_val^))
                        initialized[word] |= bit
                    else:
                        comptime PRIMARY = _effective_field_name[T, fi]()
                        raise Error(
                            String(
                                t"Missing required JSON field"
                                t" '{materialize[PRIMARY]()}'."
                            )
                        )
    except err:
        reader.depth -= 1
        if fast_count > 0:
            initialized[0] |= ~UInt64(0) if fast_count == 64 else (
                (UInt64(1) << UInt64(fast_count)) - 1
            )
        _destroy_partial_struct_mask(storage, initialized)
        storage^.unsafe_forget()
        raise err^

    reader.depth -= 1
    return storage^.unsafe_assume_init()


def _direct_parse[
    T: Movable & Deinitable
](mut reader: _DirectReader[_]) raises -> T:
    comptime r = reflect[T]
    comptime bname = r.base_name()

    comptime if T == Bool:
        return rebind_var[T](reader.parse_bool())
    elif T == Int:
        return rebind_var[T](Int(reader.parse_int64()))
    elif T == Int64:
        return rebind_var[T](reader.parse_int64())
    elif T == Int32:
        var v = reader.parse_int64()
        if v < -2147483648 or v > 2147483647:
            raise Error("JSON integer out of Int32 range.")
        return rebind_var[T](Int32(v))
    elif T == Int16:
        var v = reader.parse_int64()
        if v < -32768 or v > 32767:
            raise Error("JSON integer out of Int16 range.")
        return rebind_var[T](Int16(v))
    elif T == Int8:
        var v = reader.parse_int64()
        if v < -128 or v > 127:
            raise Error("JSON integer out of Int8 range.")
        return rebind_var[T](Int8(v))
    elif T == UInt:
        return rebind_var[T](UInt(reader.parse_uint64()))
    elif T == UInt64:
        return rebind_var[T](reader.parse_uint64())
    elif T == UInt32:
        var v = reader.parse_uint64()
        if v > 4294967295:
            raise Error("JSON integer out of UInt32 range.")
        return rebind_var[T](UInt32(v))
    elif T == UInt16:
        var v = reader.parse_uint64()
        if v > 65535:
            raise Error("JSON integer out of UInt16 range.")
        return rebind_var[T](UInt16(v))
    elif T == UInt8:
        var v = reader.parse_uint64()
        if v > 255:
            raise Error("JSON integer out of UInt8 range.")
        return rebind_var[T](UInt8(v))
    elif T == Float64:
        return rebind_var[T](reader.parse_float64())
    elif T == Float32:
        return rebind_var[T](Float32(reader.parse_float64()))
    elif T == String:
        var s = reader.parse_string()
        return rebind_var[T](s^)
    elif T == StringSpan[reader.origin]:
        var sp = reader.parse_string_span()
        return rebind_var[T](sp)
    elif bname == "Optional":
        comptime assert conforms_to(T, EnumLike)
        comptime Case1 = TypeList[
            Trait=AnyType, downcast[T, EnumLike]._enum_case_types
        ]()[1]
        comptime assert conforms_to(Case1, __TupleLike)
        comptime Inner = TypeList[
            Trait=AnyType, downcast[Case1, __TupleLike].__element_types
        ]()[0]
        comptime assert conforms_to(Inner, Movable & Deinitable)
        comptime InnerMD = downcast[Inner, Movable & Deinitable]
        if reader.consume_literal("null"):
            var none_val = Optional[InnerMD](None)
            return rebind_var[T](none_val^)
        var inner_val = _direct_parse[InnerMD](reader)
        var some_val = Optional[InnerMD](inner_val^)
        return rebind_var[T](some_val^)
    elif bname == "List":
        if reader.depth >= _MAX_DIRECT_DEPTH:
            raise Error("Maximum JSON nesting depth exceeded.")
        comptime assert conforms_to(T, Iterable)
        comptime RawElem = downcast[T, Iterable].IteratorType[
            origin_of()
        ].Element
        comptime assert conforms_to(RawElem, Copyable & Deinitable)
        comptime Elem = downcast[RawElem, Copyable & Deinitable]
        reader.expect_byte(Byte(ord("[")))
        reader.depth += 1
        var init_cap = 0
        if reader.depth == 1:
            var rem = reader.n - reader.pos
            if rem > 64:
                comptime elem_est = max(64, size_of[Elem]() * 2)
                init_cap = min(8192, max(16, rem // elem_est))
        var items = List[Elem](capacity=init_cap)
        try:
            reader.skip_ws()
            if not reader.eof() and reader.ptr[
                unsafe_offset=reader.pos
            ] == Byte(ord("]")):
                reader.pos += 1
            else:
                var idx = 0
                while True:
                    try:
                        items.append(_direct_parse[Elem](reader))
                    except err:
                        raise _wrap_index_error(err, idx)
                    idx += 1
                    reader.skip_ws()
                    var sep = reader.peek()
                    if sep == Byte(ord(",")):
                        reader.pos += 1
                    elif sep == Byte(ord("]")):
                        reader.pos += 1
                        break
                    else:
                        raise Error("Expected ',' or ']' in JSON array.")
        except err:
            reader.depth -= 1
            raise err^
        reader.depth -= 1
        return rebind_var[T](items^)
    elif bname == "Array":
        if reader.depth >= _MAX_DIRECT_DEPTH:
            raise Error("Maximum JSON nesting depth exceeded.")
        comptime assert conforms_to(T, Iterable)
        comptime RawElem = downcast[T, Iterable].IteratorType[
            origin_of()
        ].Element
        comptime assert conforms_to(RawElem, Copyable & Deinitable)
        comptime Elem = downcast[RawElem, Copyable & Deinitable]
        comptime N = _static_len[T]()
        reader.expect_byte(Byte(ord("[")))
        reader.depth += 1
        var storage = MaybeUninit[Array[Elem, N]]()
        var base_ptr = storage.unsafe_ptr().unsafe_bitcast[Elem]()
        var idx = 0
        try:
            reader.skip_ws()
            if not reader.eof() and reader.ptr[
                unsafe_offset=reader.pos
            ] == Byte(ord("]")):
                reader.pos += 1
            else:
                while True:
                    if idx >= N:
                        raise Error(
                            String(t"JSON array exceeds fixed length {N}.")
                        )
                    try:
                        base_ptr.unsafe_offset(idx).unsafe_write(
                            _direct_parse[Elem](reader)
                        )
                    except err:
                        raise _wrap_index_error(err, idx)
                    idx += 1
                    reader.skip_ws()
                    var sep = reader.peek()
                    if sep == Byte(ord(",")):
                        reader.pos += 1
                    elif sep == Byte(ord("]")):
                        reader.pos += 1
                        break
                    else:
                        raise Error("Expected ',' or ']' in JSON array.")
            if idx != N:
                raise Error(
                    String(t"Expected JSON array of length {N}, got {idx}.")
                )
        except err:
            reader.depth -= 1
            _destroy_partial_array(base_ptr, idx)
            storage^.unsafe_forget()
            raise err^
        reader.depth -= 1
        return rebind_var[T](storage^.unsafe_assume_init())
    elif bname == "Set":
        if reader.depth >= _MAX_DIRECT_DEPTH:
            raise Error("Maximum JSON nesting depth exceeded.")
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
        reader.expect_byte(Byte(ord("[")))
        reader.depth += 1
        var out = Set[Elem]()
        try:
            reader.skip_ws()
            if not reader.eof() and reader.ptr[
                unsafe_offset=reader.pos
            ] == Byte(ord("]")):
                reader.pos += 1
            else:
                var idx = 0
                while True:
                    try:
                        out.add(_direct_parse[Elem](reader))
                    except err:
                        raise _wrap_index_error(err, idx)
                    idx += 1
                    reader.skip_ws()
                    var sep = reader.peek()
                    if sep == Byte(ord(",")):
                        reader.pos += 1
                    elif sep == Byte(ord("]")):
                        reader.pos += 1
                        break
                    else:
                        raise Error("Expected ',' or ']' in JSON array.")
        except err:
            reader.depth -= 1
            raise err^
        reader.depth -= 1
        return rebind_var[T](out^)
    elif bname == "Dict":
        if reader.depth >= _MAX_DIRECT_DEPTH:
            raise Error("Maximum JSON nesting depth exceeded.")
        comptime assert conforms_to(T, Iterable)
        comptime K = _DictKeyType[downcast[T, Iterable]]
        comptime V = _DictValType[downcast[T, Iterable]]
        comptime assert K == String, "JSON Dict keys must be String"
        comptime assert conforms_to(V, Copyable & Deinitable)
        comptime VC = downcast[V, Copyable & Deinitable]
        reader.expect_byte(Byte(ord("{")))
        reader.depth += 1
        var out = Dict[String, VC]()
        try:
            reader.skip_ws()
            if not reader.eof() and reader.ptr[
                unsafe_offset=reader.pos
            ] == Byte(ord("}")):
                reader.pos += 1
            else:
                while True:
                    var key = reader.parse_string()
                    reader.expect_byte(Byte(ord(":")))
                    try:
                        out[key^] = _direct_parse[VC](reader)
                    except err:
                        raise _wrap_key_error(err, key)
                    reader.skip_ws()
                    var sep = reader.peek()
                    if sep == Byte(ord(",")):
                        reader.pos += 1
                    elif sep == Byte(ord("}")):
                        reader.pos += 1
                        break
                    else:
                        raise Error("Expected ',' or '}' in JSON object.")
        except err:
            reader.depth -= 1
            raise err^
        reader.depth -= 1
        return rebind_var[T](out^)
    elif conforms_to(T, __TupleLike):
        if reader.depth >= _MAX_DIRECT_DEPTH:
            raise Error("Maximum JSON nesting depth exceeded.")
        comptime TupT = downcast[T, __TupleLike & Movable & Deinitable]
        comptime elts = TypeList[Trait=AnyType, TupT.__element_types]()
        reader.expect_byte(Byte(ord("[")))
        reader.depth += 1
        var storage = MaybeUninit[TupT]()
        var tup_ptr = storage.unsafe_ptr()
        var init_count = 0
        try:
            comptime for i in range(elts.length):
                comptime if i > 0:
                    reader.expect_byte(Byte(ord(",")))
                comptime E = elts[i]
                comptime assert conforms_to(E, Movable & Deinitable)
                comptime EMD = downcast[E, Movable & Deinitable]
                try:
                    var v = _direct_parse[EMD](reader)
                    Pointer(to=tup_ptr[][i]).unsafe_bitcast[EMD]().unsafe_write(
                        v^
                    )
                except err:
                    raise _wrap_index_error(err, i)
                init_count += 1
            reader.expect_byte(Byte(ord("]")))
        except err:
            reader.depth -= 1
            _destroy_partial_tuple(storage, init_count)
            storage^.unsafe_forget()
            raise err^
        reader.depth -= 1
        return rebind_var[T](storage^.unsafe_assume_init())
    elif _IsFieldlessEnum[T]:
        var s = reader.parse_string()
        comptime E = downcast[T, __Enum & Movable & Deinitable]
        comptime ncases = TypeList[Trait=AnyType, E._enum_case_types].length
        comptime for ci in range(ncases):
            comptime cname = _effective_case_name[E, ci]()
            if s == materialize[cname]():
                comptime CaseT = TypeList[Trait=AnyType, E._enum_case_types]()[
                    ci
                ]
                comptime assert conforms_to(CaseT, Movable)
                var empty = Tuple[]()
                return rebind_var[T](
                    _init_union_from_case_tuple[
                        downcast[T, __Union & Movable & Deinitable], ci
                    ](rebind_var[downcast[CaseT, Movable]](empty^))
                )
        raise Error(String(t"Unknown enum variant '{s}'."))
    elif conforms_to(T, _VariantConstructible) or conforms_to(T, __Union):
        # Backtrack over the current value slice and delegate to the tape view
        # so tagged/untagged unions and OneOf alternatives evaluate cleanly.
        reader.skip_ws()
        var val_start = reader.pos
        reader.skip_value()
        var slice = reader.data[val_start : reader.pos]
        from ..mode import Mode
        from ..tape.reader import parse_tape
        from .document import JsonDocument
        from .store import _Store

        var tape = parse_tape[True](slice).take()
        var nodes, key_index, _, array_slots, root_idx = tape^.into_parts()
        var store = _Store(key_index^, array_slots^)
        var doc = JsonDocument[Mode.Strict, reader.origin](
            slice,
            nodes^,
            store^,
            root_idx,
        )
        return doc.take[T]()
    elif r.is_struct():
        return _direct_parse_struct[T](reader)
    else:
        comptime assert False, String(
            t"from_json: unsupported target type '{r.name()}'"
        )


def from_json[
    T: Movable & Deinitable, *, validate_utf8: Bool = True
](raw: Span[Byte, _]) raises -> T:
    """Fast-path zero-tape JSON deserializer directly into `T` from UTF-8 bytes.
    """
    comptime if validate_utf8:
        if not is_valid_utf8_fast(raw):
            raise Error("JSON parse error: input is not valid UTF-8.")
    var reader = _DirectReader(raw)
    var result = _direct_parse[T](reader)
    reader.skip_ws()
    if not reader.eof():
        raise Error("Unexpected trailing content in JSON.")
    return result^


def from_json[
    T: Movable & Deinitable, *, validate_utf8: Bool = False
](raw: StringSpan) raises -> T:
    """Fast-path zero-tape JSON deserializer directly into `T` from a `StringSpan`.
    """
    return from_json[T, validate_utf8=validate_utf8](raw.as_bytes())


def try_from_json[T: Movable & Deinitable](raw: Span[Byte, _]) -> Result[T]:
    """Non-raising `from_json[T]` returning `Result[T]`."""
    try:
        return .Ok(from_json[T](raw))
    except err:
        return .Err(err^)


def try_from_json[T: Movable & Deinitable](raw: StringSpan) -> Result[T]:
    """Non-raising `from_json[T]` returning `Result[T]`."""
    try:
        return .Ok(from_json[T](raw))
    except err:
        return .Err(err^)
