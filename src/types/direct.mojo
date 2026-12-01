"""Zero-tape direct streaming JSON deserializer (`from_json[T]`, `try_from_json[T]`).

Skips building an intermediate flat tape or hash index when deserializing
directly into a known Mojo type `T`. Supports all `json_attr` annotations,
primitives, containers, `__enum`, `__union`, `OneOf`, and arbitrary structs.
"""

from std.builtin._enum import __Enum, __Union
from std.builtin.enum_like import EnumLike
from std.builtin.rebind import downcast
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import TypeList
from std.collections import Array, Dict, List, Set, Span
from std.memory import ImmPointer, MaybeUninit, Pointer
from std.utils import Variant

from ..result import Result
from ..tape.decode import (
    _decode_string_to_buf_impl,
    decode_float64,
    decode_int64,
    decode_string,
    decode_uint64,
)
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
        if self.consume_literal("true"):
            return True
        if self.consume_literal("false"):
            return False
        raise Error("Expected JSON boolean.")

    @inline(.always)
    def parse_int64(mut self) raises -> Int64:
        self.skip_ws()
        var is_float = False
        var err_pos = 0
        var end = scan_number[True](
            self.ptr, self.pos, self.n, is_float, err_pos
        )
        if end < 0 or is_float:
            raise Error("Expected JSON integer.")
        var r = decode_int64(self.data[self.pos : end])
        if not r.is_ok():
            raise Error("JSON integer out of Int64 range.")
        self.pos = end
        return r.unsafe_take_value()

    @inline(.always)
    def parse_uint64(mut self) raises -> UInt64:
        self.skip_ws()
        var is_float = False
        var err_pos = 0
        var end = scan_number[True](
            self.ptr, self.pos, self.n, is_float, err_pos
        )
        if end < 0 or is_float:
            raise Error("Expected JSON unsigned integer.")
        var r = decode_uint64(self.data[self.pos : end])
        if not r.is_ok():
            raise Error("JSON integer out of UInt64 range.")
        self.pos = end
        return r.unsafe_take_value()

    @inline(.always)
    def parse_float64(mut self) raises -> Float64:
        self.skip_ws()
        var is_float = False
        var err_pos = 0
        var end = scan_number[True](
            self.ptr, self.pos, self.n, is_float, err_pos
        )
        if end < 0:
            raise Error("Expected JSON number.")
        var r = decode_float64(self.data[self.pos : end])
        if not r.is_ok():
            raise Error("Invalid JSON float.")
        self.pos = end
        return r.unsafe_take_value()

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
def _key_matches_static(
    raw: Span[Byte, _], has_esc: Bool, target: StaticString
) raises -> Bool:
    var tb = target.as_bytes()
    if not has_esc:
        return len(raw) == len(tb) and _bytes_equal(
            raw.unsafe_ptr(), tb.unsafe_ptr(), len(tb)
        )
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
        var nodes, key_index, array_slots, root_idx = tape^.into_parts()
        var store = _Store(key_index^, array_slots^)
        var doc = JsonDocument[Mode.Strict, reader.origin](
            obj_slice,
            nodes^,
            store^,
            root_idx,
        )
        return doc.take[T]()

    var storage = MaybeUninit[T]()
    var initialized = List[Bool](length=nfields, fill=False)
    var struct_ptr = storage.unsafe_ptr()

    try:
        reader.skip_ws()
        if not reader.eof() and reader.ptr[unsafe_offset=reader.pos] == Byte(
            ord("}")
        ):
            reader.pos += 1
        else:
            while True:
                var k_start, k_len, k_esc = reader.parse_raw_string()
                var k_raw = reader.data[k_start : k_start + k_len]
                reader.expect_byte(Byte(ord(":")))

                var matched = False
                comptime for fi in range(nfields):
                    comptime if not _field_is_skipped[T, fi]():
                        comptime PRIMARY = _effective_field_name[T, fi]()
                        var primary_s: StaticString = materialize[PRIMARY]()
                        var is_hit = _key_matches_static(
                            k_raw, k_esc, primary_s
                        )
                        comptime ALIAS_N = _field_alias_count[T, fi]()
                        comptime for ai in range(ALIAS_N):
                            if not is_hit:
                                comptime ALIAS = _field_alias_at[T, fi, ai]()
                                is_hit = _key_matches_static(
                                    k_raw, k_esc, materialize[ALIAS]()
                                )
                        if is_hit:
                            matched = True
                            comptime FT = ftypes[fi]
                            comptime assert conforms_to(
                                FT, Movable & Deinitable
                            )
                            comptime FT_MD = downcast[FT, Movable & Deinitable]
                            try:
                                var parsed = _direct_parse[FT_MD](reader)
                                ref field_ref = r.field_ref[fi](struct_ptr[])
                                var fptr = Pointer(to=field_ref).unsafe_bitcast[
                                    FT_MD
                                ]()
                                if initialized[fi]:
                                    fptr.unsafe_deinit_pointee()
                                fptr.unsafe_write(parsed^)
                                initialized[fi] = True
                            except err:
                                raise _wrap_field_error(err, primary_s)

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
        comptime for fi in range(nfields):
            comptime FT = ftypes[fi]
            comptime assert conforms_to(FT, Movable & Deinitable)
            comptime FT_MD = downcast[FT, Movable & Deinitable]
            if not initialized[fi]:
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
                    initialized[fi] = True
                elif reflect[FT].base_name() == "Optional":
                    comptime assert conforms_to(FT, EnumLike)
                    comptime Case1 = TypeList[
                        Trait=AnyType, downcast[FT, EnumLike]._enum_case_types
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
                    initialized[fi] = True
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
        var items = List[Elem]()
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
        var nodes, key_index, array_slots, root_idx = tape^.into_parts()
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
