"""High-throughput SIMD RFC 8259 JSON serializer (`to_json`, `to_json_pretty`, `write_json`)."""

from std.bit import count_trailing_zeros
from std.builtin._enum import __Enum, __Union
from std.builtin.enum_like import EnumLike
from std.builtin.rebind import downcast
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import TypeList
from std.collections import Array, Dict, List, Set, Span
from std.memory import ImmPointer, pack_bits
from std.utils import Variant

from ..result import Result
from ..tape.decode import decode_string_to_writer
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
from .reflection import (
    _DictKeyType,
    _DictValType,
    _IsFieldlessEnum,
    _IsValidJsonUnion,
    _VariantConstructible,
    _static_len,
)

comptime _HEX_LOWER: StaticString = "0123456789abcdef"
comptime _SIMD_W: Int = 16


@inline(.never)
def _write_json_special_byte(b: Byte, mut writer: Some[Writer]):
    match b:
        case == Byte(ord('"')):
            writer.write('\\"')
        case == Byte(ord("\\")):
            writer.write("\\\\")
        case == Byte(ord("\n")):
            writer.write("\\n")
        case == Byte(ord("\r")):
            writer.write("\\r")
        case == Byte(ord("\t")):
            writer.write("\\t")
        case == Byte(0x08):
            writer.write("\\b")
        case == Byte(0x0C):
            writer.write("\\f")
        case _:
            var hex = _HEX_LOWER.unsafe_ptr()
            var esc: Array[Byte, 6] = [
                Byte(ord("\\")),
                Byte(ord("u")),
                Byte(ord("0")),
                Byte(ord("0")),
                hex[unsafe_offset=Int(b >> 4)],
                hex[unsafe_offset=Int(b & 0x0F)],
            ]
            writer.write_string(StringSpan(unsafe_from_utf8=Span(esc)))


def write_json_string(bytes: Span[Byte, _], mut writer: Some[Writer]):
    """Write a JSON-quoted string from UTF-8 bytes using a 16-byte SIMD scan."""
    writer.write('"')
    var n = len(bytes)
    var ptr = bytes.unsafe_ptr()
    var i = 0

    while i < n:
        var chunk_start = i
        while i + _SIMD_W <= n:
            var v = ptr.unsafe_load[width=_SIMD_W](i)
            var stop = (
                v.eq(Byte(ord('"'))) | v.eq(Byte(ord("\\"))) | v.lt(Byte(0x20))
            )
            if not any(stop):
                i += _SIMD_W
                continue
            i += Int(count_trailing_zeros(pack_bits(stop)))
            break
        while i < n:
            var b = ptr[unsafe_offset=i]
            if b == Byte(ord('"')) or b == Byte(ord("\\")) or b < Byte(0x20):
                break
            i += 1
        if i > chunk_start:
            writer.write_string(
                StringSpan(
                    unsafe_from_utf8=Span(
                        unsafe_ptr=ptr.unsafe_offset(chunk_start),
                        length=i - chunk_start,
                    )
                )
            )
        if i >= n:
            break
        _write_json_special_byte(ptr[unsafe_offset=i], writer)
        i += 1

    writer.write('"')


@inline(.always)
def _write_indent(mut writer: Some[Writer], spaces: Int):
    for _ in range(spaces):
        writer.write(" ")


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
    elif r.base_name() == "List" or r.base_name() == "Dict" or r.base_name() == "Set":
        comptime assert conforms_to(T, Sized)
        return len(rebind[downcast[T, Sized]](val)) == 0
    return False


def _write_struct_fields[
    T: AnyType, pretty: Bool
](
    ref val: T,
    mut writer: Some[Writer],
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
                            writer.write(",")
                        first = False
                        comptime if pretty:
                            writer.write("\n")
                            _write_indent(writer, (depth + 1) * indent)
                        write_json_string(entry.key.as_bytes(), writer)
                        comptime if pretty:
                            writer.write(": ")
                        else:
                            writer.write(":")
                        _write_json_impl[pretty](
                            entry.value, writer, depth + 1, indent
                        )
                elif reflect[FT].is_struct():
                    _write_struct_fields[FT, pretty](
                        field, writer, first, depth, indent
                    )
                else:
                    comptime assert (
                        False
                    ), "json_attr.flatten requires a struct or Dict[String, V]"
            else:
                var emit = True
                comptime if _field_skip_if_none[T, fi]():
                    if _is_value_none(field):
                        emit = False
                comptime if _field_skip_if_empty[T, fi]():
                    if _is_value_empty(field):
                        emit = False
                if emit:
                    if not first:
                        writer.write(",")
                    first = False
                    comptime if pretty:
                        writer.write("\n")
                        _write_indent(writer, (depth + 1) * indent)
                    comptime fname = _effective_field_name[T, fi]()
                    write_json_string(materialize[fname]().as_bytes(), writer)
                    comptime if pretty:
                        writer.write(": ")
                    else:
                        writer.write(":")
                    _write_json_impl[pretty](field, writer, depth + 1, indent)


def _write_json_impl[
    T: AnyType, //, pretty: Bool
](ref val: T, mut writer: Some[Writer], depth: Int, indent: Int):
    comptime r = reflect[T]
    comptime bname = r.base_name()

    comptime if T == Bool:
        writer.write("true" if rebind[Bool](val) else "false")
    elif T == Int:
        writer.write(rebind[Int](val))
    elif T == Int64:
        writer.write(rebind[Int64](val))
    elif T == Int32:
        writer.write(rebind[Int32](val))
    elif T == Int16:
        writer.write(rebind[Int16](val))
    elif T == Int8:
        writer.write(rebind[Int8](val))
    elif T == UInt:
        writer.write(rebind[UInt](val))
    elif T == UInt64:
        writer.write(rebind[UInt64](val))
    elif T == UInt32:
        writer.write(rebind[UInt32](val))
    elif T == UInt16:
        writer.write(rebind[UInt16](val))
    elif T == UInt8:
        writer.write(rebind[UInt8](val))
    elif T == Float64:
        writer.write(rebind[Float64](val))
    elif T == Float32:
        writer.write(rebind[Float32](val))
    elif T == String:
        write_json_string(rebind[String](val).as_bytes(), writer)
    elif T == StaticString:
        write_json_string(rebind[StaticString](val).as_bytes(), writer)
    elif bname == "StringSpan":
        comptime assert conforms_to(T, Writable)
        var s = String(rebind[downcast[T, Writable]](val))
        write_json_string(s.as_bytes(), writer)
    elif T == NoneType:
        writer.write("null")
    elif bname == "Optional":
        comptime assert conforms_to(T, Boolable & EnumLike)
        ref opt = rebind[downcast[T, Boolable & EnumLike]](val)
        if not Bool(opt):
            writer.write("null")
        else:
            ref pt = opt._unsafe_get_enum_payload[1]()
            comptime assert conforms_to(type_of(pt), __TupleLike)
            _write_json_impl[pretty](pt[0], writer, depth, indent)
    elif bname == "List":
        comptime assert conforms_to(T, Iterable)
        comptime RawElem = downcast[T, Iterable].IteratorType[
            origin_of()
        ].Element
        comptime assert conforms_to(RawElem, Copyable & Deinitable)
        comptime Elem = downcast[RawElem, Copyable & Deinitable]
        ref lst = rebind[List[Elem]](val)
        var n = len(lst)
        if n == 0:
            writer.write("[]")
            return
        writer.write("[")
        for i in range(n):
            if i > 0:
                writer.write(",")
            comptime if pretty:
                writer.write("\n")
                _write_indent(writer, (depth + 1) * indent)
            _write_json_impl[pretty](lst[i], writer, depth + 1, indent)
        comptime if pretty:
            writer.write("\n")
            _write_indent(writer, depth * indent)
        writer.write("]")
    elif bname == "Array":
        comptime assert conforms_to(T, Iterable & Movable & Deinitable)
        comptime RawElem = downcast[T, Iterable].IteratorType[
            origin_of()
        ].Element
        comptime assert conforms_to(RawElem, Copyable & Deinitable)
        comptime Elem = downcast[RawElem, Copyable & Deinitable]
        comptime N = _static_len[downcast[T, Movable & Deinitable]]()
        ref arr = rebind[Array[Elem, N]](val)
        if N == 0:
            writer.write("[]")
            return
        writer.write("[")
        for i in range(N):
            if i > 0:
                writer.write(",")
            comptime if pretty:
                writer.write("\n")
                _write_indent(writer, (depth + 1) * indent)
            _write_json_impl[pretty](arr[i], writer, depth + 1, indent)
        comptime if pretty:
            writer.write("\n")
            _write_indent(writer, depth * indent)
        writer.write("]")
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
            writer.write("[]")
            return
        writer.write("[")
        var first = True
        for elem in s:
            if not first:
                writer.write(",")
            first = False
            comptime if pretty:
                writer.write("\n")
                _write_indent(writer, (depth + 1) * indent)
            _write_json_impl[pretty](elem, writer, depth + 1, indent)
        comptime if pretty:
            writer.write("\n")
            _write_indent(writer, depth * indent)
        writer.write("]")
    elif bname == "Dict":
        comptime assert conforms_to(T, Iterable)
        comptime K = _DictKeyType[downcast[T, Iterable]]
        comptime V = _DictValType[downcast[T, Iterable]]
        comptime assert K == String, "JSON object Dict keys must be String"
        comptime assert conforms_to(V, Copyable & Deinitable)
        ref d = rebind[Dict[String, downcast[V, Copyable & Deinitable]]](val)
        if len(d) == 0:
            writer.write("{}")
            return
        writer.write("{")
        var first = True
        for entry in d.items():
            if not first:
                writer.write(",")
            first = False
            comptime if pretty:
                writer.write("\n")
                _write_indent(writer, (depth + 1) * indent)
            write_json_string(entry.key.as_bytes(), writer)
            comptime if pretty:
                writer.write(": ")
            else:
                writer.write(":")
            _write_json_impl[pretty](entry.value, writer, depth + 1, indent)
        comptime if pretty:
            writer.write("\n")
            _write_indent(writer, depth * indent)
        writer.write("}")
    elif conforms_to(T, __TupleLike):
        comptime elts = TypeList[
            Trait=AnyType, downcast[T, __TupleLike].__element_types
        ]()
        ref tup = rebind[downcast[T, __TupleLike]](val)
        comptime if elts.length == 0:
            writer.write("[]")
            return
        writer.write("[")
        comptime for i in range(elts.length):
            comptime if i > 0:
                writer.write(",")
            comptime if pretty:
                writer.write("\n")
                _write_indent(writer, (depth + 1) * indent)
            _write_json_impl[pretty](tup[i], writer, depth + 1, indent)
        comptime if pretty:
            writer.write("\n")
            _write_indent(writer, depth * indent)
        writer.write("]")
    elif conforms_to(T, _VariantConstructible):
        comptime Ts = TypeList[
            Trait=AnyType, downcast[T, _VariantConstructible]._variant_types
        ]()
        ref v = rebind[Variant[*Ts]](r.field_ref[0](val))
        comptime for i in range(Ts.length):
            if v.isa[Ts[i]]():
                _write_json_impl[pretty](v[Ts[i]], writer, depth, indent)
                return
    elif _IsFieldlessEnum[T]:
        comptime E = downcast[T, EnumLike]
        ref ev = rebind[E](val)
        var disc = ev._get_enum_discriminant()
        comptime ncases = TypeList[Trait=AnyType, E._enum_case_types].length
        comptime for ci in range(ncases):
            if disc == ci:
                comptime cname = _effective_case_name[E, ci]()
                write_json_string(materialize[cname]().as_bytes(), writer)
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
                    uv._unsafe_get_enum_payload[ci]()
                )

                comptime if case .Some(tag_key) = tag_opt:
                    comptime if case .Some(content_key) = content_opt:
                        # Adjacently tagged: {"type": "case", "data": payload}
                        writer.write("{")
                        comptime if pretty:
                            writer.write("\n")
                            _write_indent(writer, (depth + 1) * indent)
                        write_json_string(
                            materialize[tag_key]().as_bytes(), writer
                        )
                        writer.write(": " if pretty else ":")
                        write_json_string(
                            materialize[cname]().as_bytes(), writer
                        )
                        comptime if elem_ts.length == 1:
                            writer.write(",")
                            comptime if pretty:
                                writer.write("\n")
                                _write_indent(writer, (depth + 1) * indent)
                            write_json_string(
                                materialize[content_key]().as_bytes(), writer
                            )
                            writer.write(": " if pretty else ":")
                            _write_json_impl[pretty](
                                payload_tup[0], writer, depth + 1, indent
                            )
                        elif elem_ts.length > 1:
                            writer.write(",")
                            comptime if pretty:
                                writer.write("\n")
                                _write_indent(writer, (depth + 1) * indent)
                            write_json_string(
                                materialize[content_key]().as_bytes(), writer
                            )
                            writer.write(": " if pretty else ":")
                            _write_json_impl[pretty](
                                payload_tup, writer, depth + 1, indent
                            )
                        comptime if pretty:
                            writer.write("\n")
                            _write_indent(writer, depth * indent)
                        writer.write("}")
                    else:
                        # Internally tagged: {"type": "case", ...struct_fields}
                        writer.write("{")
                        var first = False
                        comptime if pretty:
                            writer.write("\n")
                            _write_indent(writer, (depth + 1) * indent)
                        write_json_string(
                            materialize[tag_key]().as_bytes(), writer
                        )
                        writer.write(": " if pretty else ":")
                        write_json_string(
                            materialize[cname]().as_bytes(), writer
                        )
                        comptime if elem_ts.length == 1 and reflect[
                            elem_ts[0]
                        ].is_struct():
                            _write_struct_fields[elem_ts[0], pretty](
                                payload_tup[0], writer, first, depth, indent
                            )
                        comptime if pretty:
                            writer.write("\n")
                            _write_indent(writer, depth * indent)
                        writer.write("}")
                else:
                    # Untagged / externally tagged:
                    # Unit case -> "case_name"; single-payload -> direct payload (untagged)
                    comptime if elem_ts.length == 0:
                        write_json_string(
                            materialize[cname]().as_bytes(), writer
                        )
                    elif elem_ts.length == 1:
                        _write_json_impl[pretty](
                            payload_tup[0], writer, depth, indent
                        )
                    else:
                        _write_json_impl[pretty](
                            payload_tup, writer, depth, indent
                        )
                return
    elif r.is_struct():
        writer.write("{")
        var first = True
        _write_struct_fields[T, pretty](val, writer, first, depth, indent)
        comptime if pretty:
            if not first:
                writer.write("\n")
                _write_indent(writer, depth * indent)
        writer.write("}")
    else:
        comptime assert False, String(t"to_json: unsupported type '{r.name()}'")


def write_json[T: AnyType](ref val: T, mut writer: Some[Writer]):
    """Serialize any supported Mojo value or struct to compact RFC 8259 JSON into `writer`.
    """
    _write_json_impl[False](val, writer, 0, 0)


def write_json_pretty[
    T: AnyType
](ref val: T, mut writer: Some[Writer], indent: Int = 2):
    """Serialize any supported Mojo value or struct to pretty-printed RFC 8259 JSON into `writer`.
    """
    _write_json_impl[True](val, writer, 0, indent)


def to_json[T: AnyType](ref val: T) -> String:
    """Serialize any supported Mojo value or struct into a compact RFC 8259 JSON `String`.
    """
    var out = String()
    write_json(val, out)
    return out^


def to_json_pretty[T: AnyType](ref val: T, indent: Int = 2) -> String:
    """Serialize any supported Mojo value or struct into a pretty-printed RFC 8259 JSON `String`.
    """
    var out = String()
    write_json_pretty(val, out, indent=indent)
    return out^


def try_to_json[T: AnyType](ref val: T) -> Result[String]:
    """Non-raising serialization wrapper returning `Result[String]`."""
    return .Ok(to_json(val))


# --- Tape-node JSON writer (powers `Json.write_to` and `JsonDocument.write_to`) ---


def _write_node_as_json[
    is_eager: Bool
](
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    node_idx: UInt32,
    mut writer: Some[Writer],
):
    if node_idx == NO_NODE:
        writer.write("null")
        return
    ref n = nodes_ptr[unsafe_offset=Int(node_idx)]
    match n.kind:
        case .Null | .Empty:
            writer.write("null")
        case .Boolean:
            writer.write("true" if n.has_flag(NodeFlags.BOOL_TRUE) else "false")
        case .Integer:
            comptime if is_eager:
                if n.has_flag(NodeFlags.IS_UNSIGNED):
                    writer.write(n.unpack_u64())
                else:
                    writer.write(Int64(n.unpack_u64()))
            else:
                writer.write_string(
                    StringSpan(
                        unsafe_from_utf8=Span(
                            unsafe_ptr=doc_ptr.unsafe_offset(Int(n.start)),
                            length=Int(n.len),
                        )
                    )
                )
        case .Float:
            comptime if is_eager:
                var bits = n.unpack_u64()
                var fv = Pointer(to=bits).unsafe_bitcast[Float64]()[]
                writer.write(fv)
            else:
                writer.write_string(
                    StringSpan(
                        unsafe_from_utf8=Span(
                            unsafe_ptr=doc_ptr.unsafe_offset(Int(n.start)),
                            length=Int(n.len),
                        )
                    )
                )
        case .String:
            var raw = Span(
                unsafe_ptr=doc_ptr.unsafe_offset(Int(n.start)),
                length=Int(n.len),
            )
            comptime if is_eager:
                write_json_string(raw, writer)
            else:
                if not n.has_flag(NodeFlags.HAS_ESCAPE):
                    writer.write('"')
                    writer.write_string(StringSpan(unsafe_from_utf8=raw))
                    writer.write('"')
                else:
                    # Raw source slice already contains valid JSON escapes.
                    writer.write('"')
                    writer.write_string(StringSpan(unsafe_from_utf8=raw))
                    writer.write('"')
        case .Array:
            writer.write("[")
            var curr = n.first_child
            var first = True
            while curr != NO_NODE:
                if not first:
                    writer.write(",")
                first = False
                _write_node_as_json[is_eager](doc_ptr, nodes_ptr, curr, writer)
                curr = nodes_ptr[unsafe_offset=Int(curr)].next_sibling
            writer.write("]")
        case .Object:
            writer.write("{")
            var curr = n.first_child
            var first = True
            while curr != NO_NODE:
                if not first:
                    writer.write(",")
                first = False
                ref c = nodes_ptr[unsafe_offset=Int(curr)]
                var kspan = Span(
                    unsafe_ptr=doc_ptr.unsafe_offset(Int(c.key_start)),
                    length=Int(c.key_len),
                )
                comptime if is_eager:
                    write_json_string(kspan, writer)
                else:
                    writer.write('"')
                    writer.write_string(StringSpan(unsafe_from_utf8=kspan))
                    writer.write('"')
                writer.write(":")
                _write_node_as_json[is_eager](doc_ptr, nodes_ptr, curr, writer)
                curr = c.next_sibling
            writer.write("}")
