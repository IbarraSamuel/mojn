"""OpenAPI 3.1 / JSON Schema Draft 2020-12 emitter and `JsonSchemaOverride` trait.

Emits valid JSON Schema Draft 2020-12 directly through `ByteBufferSink` with
zero heap allocations on pre-sized sinks (`alloc_spy == 0` for acyclic schemas
and cyclic schemas up to 32 cyclic definitions).

Honors all `mojn` compile-time reflection types and `@__annotation(json_attr.*)`
modifiers:
- Primitives (`Bool`, signed/unsigned integers with exact `format`/bounds,
  `Float32`/`Float64`, `String`/`StaticString`/`StringSpan`, `NoneType`).
- `Optional[T]` (`anyOf: [<T>, {"type":"null"}]`, omitted from `required`).
- Containers (`List[T]`, `Set[T]` with `uniqueItems: true`, `Array[T, N]` with
  `minItems`/`maxItems`, `Dict[String, V]` with `additionalProperties`, and
  `Tuple[...]` with Draft 2020-12 `prefixItems` + `items: false`).
- Fieldless `__enum` (`enum: [...]` honoring `CaseStyle`), `__union` (untagged,
  internally tagged, and adjacently tagged with `oneOf` + OpenAPI 3.1
  `discriminator`), and `OneOf[*Ts]` (`oneOf`).
- Structs with `CaseStyle` (`rename_all`), `rename`, `alias` (`x-aliases`),
  `skip`, `skip_if_none`, `skip_if_empty`, `default` (with JSON default value),
  `default_init`, `deny_unknown_fields` (`additionalProperties: false`), and
  `flatten` (struct property splicing and `Dict[String, V]` `additionalProperties`).
- Custom codec overrides via `trait JsonSchemaOverride`.
- Runtime visited-type cycle detection (`$defs` / `$ref`) and hard `max_depth`
  guard raising `JsonError(kind=JsonErrorKind.max_depth)`.
"""

from std.collections import Array, ImmSpan, List, Span

from .._compat import (
    EnumLike,
    TypeList,
    __TupleLike,
    __Union,
    downcast,
)
from ..error import JsonError
from .attr import (
    _IsDefaultAttr,
    _effective_case_name,
    _effective_field_name,
    _field_alias_at,
    _field_alias_count,
    _field_has_default_init,
    _field_has_default_value,
    _field_is_flattened,
    _field_is_skipped,
    _field_skip_if_empty,
    _field_skip_if_none,
    _struct_deny_unknown,
    _union_content,
    _union_tag,
)
from .codec import JsonDeserializable, JsonSerializable
from .reflection import (
    _DictKeyType,
    _DictValType,
    _IsFieldlessEnum,
    _IsValidJsonUnion,
    _VariantConstructible,
    _static_len,
)
from .ser import _JsonBuf, _key_token_static, _write_json_buf
from .sink import ByteBufferSink

comptime DEFAULT_SCHEMA_MAX_DEPTH: Int = 32
comptime _SCHEMA_URI_2020_12: StaticString = (
    "https://json-schema.org/draft/2020-12/schema"
)


trait JsonSchemaOverride:
    """Custom OpenAPI 3.1 / JSON Schema Draft 2020-12 hook for custom codec types.

    Types implementing `JsonSchemaOverride` (such as `perno_web_mojn`'s
    `JsonBytes`, `JsonInlineStr[N]`, and `JsonRaw`) override default reflection
    in `write_json_schema[T]` and `json_schema[T]`.

    Contract:
    - `write_json_schema[S: ByteBufferSink](mut sink)` MUST write a single
      valid JSON Schema Draft 2020-12 JSON object (for example
      `'{"type":"string","contentEncoding":"base64"}'` or `'{}'`) into `sink`.
    """

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        """Write this type's JSON Schema Draft 2020-12 object into `sink`."""
        ...


# --- Stack-first string set for zero-alloc cycle & `$defs` tracking ---


struct _NameSet[INLINE_CAP: Int](Movable):
    """Fixed-inline-capacity `StaticString` set with lazy heap spill (`alloc_spy == 0`).
    """

    var inline: Array[StaticString, Self.INLINE_CAP]
    var count: Int
    var spill: List[StaticString]

    def __init__(out self):
        self.inline = Array[StaticString, Self.INLINE_CAP](fill="")
        self.count = 0
        self.spill = List[StaticString]()

    @inline(.always)
    def len(self) -> Int:
        return self.count

    @inline(.always)
    def is_empty(self) -> Bool:
        return self.count == 0

    def contains(self, name: StaticString) -> Bool:
        var inline_n = min(self.count, Self.INLINE_CAP)
        for i in range(inline_n):
            if self.inline[i] == name:
                return True
        if self.count > Self.INLINE_CAP:
            for i in range(len(self.spill)):
                if self.spill[i] == name:
                    return True
        return False

    def push(mut self, name: StaticString):
        if self.count < Self.INLINE_CAP:
            self.inline[self.count] = name
        else:
            self.spill.append(name)
        self.count += 1

    def pop(mut self):
        if self.count == 0:
            return
        self.count -= 1
        if self.count >= Self.INLINE_CAP:
            _ = self.spill.pop()

    def add_unique(mut self, name: StaticString) -> Bool:
        if self.contains(name):
            return False
        self.push(name)
        return True


struct _SchemaState[origin: ImmOrigin](Movable):
    """Per-call state shared across cycle scanning, schema emission, and `$defs` emission.
    """

    var max_depth: Int
    var ref_prefix: StringSpan[Self.origin]
    var active: _NameSet[64]
    var cyclic: _NameSet[32]
    var emitted_defs: _NameSet[32]
    var visited_defs: _NameSet[64]
    var defs_first: Bool

    def __init__(out self, max_depth: Int, ref_prefix: StringSpan[Self.origin]):
        self.max_depth = max_depth
        self.ref_prefix = ref_prefix
        self.active = _NameSet[64]()
        self.cyclic = _NameSet[32]()
        self.emitted_defs = _NameSet[32]()
        self.visited_defs = _NameSet[64]()
        self.defs_first = True


# --- Compile-time type helpers ---


def _is_primitive_schema_type[T: AnyType]() -> Bool:
    comptime match T:
        case (
            == Bool |
            == Int |
            == Int64 |
            == Int32 |
            == Int16 |
            == Int8 |
            == UInt |
            == UInt64 |
            == UInt32 |
            == UInt16 |
            == UInt8 |
            == Float64 |
            == Float32 |
            == String |
            == StaticString |
            == NoneType
        ):
            return True
        case _:
            return False


def _is_plain_user_struct[T: AnyType]() -> Bool:
    """Return True only for reflected user structs (excluding primitives, std containers, enums, unions, codecs).
    """
    comptime if _is_primitive_schema_type[T]():
        return False
    comptime if conforms_to(T, JsonSchemaOverride) or conforms_to(
        T, JsonSerializable
    ) or conforms_to(T, JsonDeserializable):
        return False
    comptime r = reflect[T]
    comptime bname = r.base_name()
    comptime if (
        bname == "StringSpan"
        or bname == "Optional"
        or bname == "List"
        or bname == "Array"
        or bname == "Set"
        or bname == "Dict"
        or conforms_to(T, __TupleLike)
        or conforms_to(T, _VariantConstructible)
        or _IsFieldlessEnum[T]
        or conforms_to(T, __Union)
    ):
        return False
    return r.is_struct()


def _is_schema_field_required[T: AnyType, fi: Int]() -> Bool:
    """Return True if struct field `fi` of `T` belongs in JSON Schema `required`.
    """
    comptime FT = reflect[T].field_types()[fi]
    return (
        not _field_is_skipped[T, fi]()
        and not _field_is_flattened[T, fi]()
        and not _field_has_default_value[T, fi]()
        and not _field_has_default_init[T, fi]()
        and not _field_skip_if_none[T, fi]()
        and not _field_skip_if_empty[T, fi]()
        and reflect[FT].base_name() != "Optional"
    )


def _struct_has_flattened_dict_deep[T: AnyType]() -> Bool:
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()
    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]() and _field_is_flattened[
            T, fi
        ]():
            comptime FT = ftypes[fi]
            comptime if reflect[FT].base_name() == "Dict":
                return True
            elif _is_plain_user_struct[FT]():
                comptime if _struct_has_flattened_dict_deep[FT]():
                    return True
    return False


def _struct_has_any_required_deep[T: AnyType]() -> Bool:
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()
    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = ftypes[fi]
            comptime if _field_is_flattened[T, fi]():
                comptime if _is_plain_user_struct[FT]():
                    comptime if _struct_has_any_required_deep[FT]():
                        return True
            elif _is_schema_field_required[T, fi]():
                return True
    return False


# --- Formatting helpers for `$defs` names & `$ref` pointers ---


def _is_safe_def_byte(b: Byte) -> Bool:
    return (
        (b >= Byte(ord("A")) and b <= Byte(ord("Z")))
        or (b >= Byte(ord("a")) and b <= Byte(ord("z")))
        or (b >= Byte(ord("0")) and b <= Byte(ord("9")))
        or b == Byte(ord("."))
        or b == Byte(ord("_"))
        or b == Byte(ord("-"))
    )


def _write_safe_def_name(name: StaticString, mut jb: _JsonBuf[_, _]):
    """Write `name` sanitized to OpenAPI 3.1 `^[A-Za-z0-9._-]+$` (safe for JSON & RFC 6901).
    """
    var bytes = name.as_bytes()
    var n = len(bytes)
    if n == 0:
        jb.put_static["_"]()
        return
    jb.ensure(n)
    for i in range(n):
        var b = bytes[i]
        jb.put_byte(b if _is_safe_def_byte(b) else Byte(ord("_")))


def _write_escaped_bytes_body(bytes: ImmSpan[Byte, _], mut jb: _JsonBuf[_, _]):
    """Write JSON-escaped UTF-8 bytes without surrounding quotes."""
    var n = len(bytes)
    for i in range(n):
        var b = bytes[i]
        if b == Byte(ord('"')) or b == Byte(ord("\\")) or b < Byte(0x20):
            jb._put_special_byte(b)
        else:
            jb.put_byte(b)


def _write_ref_entry(
    name: StaticString,
    mut jb: _JsonBuf[_, _],
    ref state: _SchemaState[_],
):
    jb.put_static['"$ref":"']()
    _write_escaped_bytes_body(state.ref_prefix.as_bytes(), jb)
    _write_safe_def_name(name, jb)
    jb.put_byte(Byte(ord('"')))


def _write_field_default_json[T: AnyType, fi: Int](mut jb: _JsonBuf[_, _]):
    """Serialize field `fi`'s first `json_attr.default(...)` value as JSON."""
    var attrs = reflect[T].field_annotations[fi]()
    comptime FT = type_of(attrs).Ts
    var written = False
    comptime for i in range(FT.length):
        comptime if conforms_to(FT[i], _IsDefaultAttr):
            if not written:
                comptime AttrT = FT[i]
                ref val_ref = reflect[AttrT].field_ref[0](attrs[i])
                _write_json_buf[False](val_ref, jb, 0, 0)
                written = True


def _write_field_aliases_json[T: AnyType, fi: Int](mut jb: _JsonBuf[_, _]):
    comptime n_aliases = _field_alias_count[T, fi]()
    jb.put_static['"x-aliases":[']()
    comptime for ai in range(n_aliases):
        comptime if ai > 0:
            jb.put_byte(Byte(ord(",")))
        comptime alias_name = _field_alias_at[T, fi, ai]()
        comptime QUOTED = _key_token_static[alias_name, '"', '"']()
        jb.put_static[QUOTED]()
    jb.put_byte(Byte(ord("]")))


# --- Pass 1: Zero-alloc cycle detection & hard `max_depth` enforcement ---


def _scan_struct_fields_cycles[
    T: AnyType
](mut state: _SchemaState[_], depth: Int) raises JsonError:
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()

    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = ftypes[fi]
            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() == "Dict":
                    comptime assert conforms_to(FT, Iterable)
                    comptime K = _DictKeyType[downcast[FT, Iterable]]
                    comptime V = _DictValType[downcast[FT, Iterable]]
                    comptime assert (
                        K == String
                    ), "Flattened Dict keys must be String"
                    _scan_cycles[V](state, depth + 1)
                elif _is_plain_user_struct[FT]():
                    _scan_struct_fields_cycles[FT](state, depth)
                else:
                    comptime assert (
                        False
                    ), "json_attr.flatten requires a struct or Dict[String, V]"
            else:
                _scan_cycles[FT](state, depth + 1)


def _scan_cycles[
    T: AnyType
](mut state: _SchemaState[_], depth: Int) raises JsonError:
    if depth > state.max_depth:
        raise JsonError.max_depth("Maximum JSON Schema nesting depth exceeded.")

    comptime if _is_primitive_schema_type[T]():
        return

    comptime if conforms_to(T, JsonSchemaOverride):
        return

    comptime if conforms_to(T, JsonSerializable) or conforms_to(
        T, JsonDeserializable
    ):
        return

    comptime r = reflect[T]
    comptime bname = r.base_name()

    comptime if bname == "StringSpan":
        return
    elif bname == "Optional":
        comptime assert conforms_to(T, EnumLike)
        comptime Case1 = TypeList[
            Trait=AnyType, downcast[T, EnumLike]._enum_case_types
        ]()[1]
        comptime assert conforms_to(Case1, __TupleLike)
        comptime Inner = TypeList[
            Trait=AnyType, downcast[Case1, __TupleLike].__element_types
        ]()[0]
        _scan_cycles[Inner](state, depth)
    elif bname == "List":
        comptime assert conforms_to(T, IterableOwned)
        comptime Elem = downcast[T, IterableOwned].IteratorOwnedType.Element
        _scan_cycles[Elem](state, depth + 1)
    elif bname == "Array":
        comptime assert conforms_to(T, IterableOwned)
        comptime Elem = downcast[T, IterableOwned].IteratorOwnedType.Element
        _scan_cycles[Elem](state, depth + 1)
    elif bname == "Set":
        comptime assert conforms_to(T, Iterable)
        comptime Elem = downcast[T, Iterable].IteratorType[origin_of()].Element
        _scan_cycles[Elem](state, depth + 1)
    elif bname == "Dict":
        comptime assert conforms_to(T, Iterable)
        comptime K = _DictKeyType[downcast[T, Iterable]]
        comptime V = _DictValType[downcast[T, Iterable]]
        comptime assert K == String, "JSON object Dict keys must be String"
        _scan_cycles[V](state, depth + 1)
    elif conforms_to(T, __TupleLike):
        comptime elts = TypeList[
            Trait=AnyType, downcast[T, __TupleLike].__element_types
        ]()
        comptime for i in range(elts.length):
            _scan_cycles[elts[i]](state, depth + 1)
    elif conforms_to(T, _VariantConstructible):
        comptime Ts = TypeList[
            Trait=AnyType, downcast[T, _VariantConstructible]._variant_types
        ]()
        comptime for i in range(Ts.length):
            _scan_cycles[Ts[i]](state, depth + 1)
    elif _IsFieldlessEnum[T]:
        return
    elif conforms_to(T, __Union):
        comptime E = downcast[T, __Union]
        comptime assert _IsValidJsonUnion[E], "Unsupported __union for JSON"
        comptime TNAME = r.name()
        if state.active.contains(TNAME):
            _ = state.cyclic.add_unique(TNAME)
            return
        state.active.push(TNAME)
        comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
        comptime tag_opt = _union_tag[T]()
        comptime content_opt = _union_content[T]()
        try:
            comptime for ci in range(cases.length):
                comptime CaseT = cases[ci]
                comptime assert conforms_to(CaseT, __TupleLike)
                comptime elem_ts = TypeList[
                    Trait=AnyType, downcast[CaseT, __TupleLike].__element_types
                ]()
                comptime if case .some(_) = tag_opt:
                    comptime if case .some(_) = content_opt:
                        comptime if elem_ts.length == 1:
                            _scan_cycles[elem_ts[0]](state, depth + 1)
                        elif elem_ts.length > 1:
                            _scan_cycles[CaseT](state, depth + 1)
                    else:
                        comptime if elem_ts.length == 1 and _is_plain_user_struct[
                            elem_ts[0]
                        ]():
                            _scan_struct_fields_cycles[elem_ts[0]](state, depth)
                else:
                    comptime if elem_ts.length == 1:
                        _scan_cycles[elem_ts[0]](state, depth + 1)
                    elif elem_ts.length > 1:
                        _scan_cycles[CaseT](state, depth + 1)
        except err:
            state.active.pop()
            raise err^
        state.active.pop()
    elif r.is_struct():
        comptime TNAME = r.name()
        if state.active.contains(TNAME):
            _ = state.cyclic.add_unique(TNAME)
            return
        state.active.push(TNAME)
        try:
            _scan_struct_fields_cycles[T](state, depth)
        except err:
            state.active.pop()
            raise err^
        state.active.pop()
    else:
        comptime assert (
            False
        ), t"write_json_schema: unsupported type '{r.name()}'"


# --- Pass 2: Schema body emission ---


def _emit_struct_props[
    T: AnyType, S: ByteBufferSink, origin: MutOrigin
](
    mut jb: _JsonBuf[S, origin],
    mut state: _SchemaState[_],
    mut first: Bool,
    depth: Int,
) raises JsonError:
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()

    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = ftypes[fi]
            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() == "Dict":
                    pass
                elif _is_plain_user_struct[FT]():
                    _emit_struct_props[FT](jb, state, first, depth)
                else:
                    comptime assert (
                        False
                    ), "json_attr.flatten requires a struct or Dict[String, V]"
            else:
                if not first:
                    jb.put_byte(Byte(ord(",")))
                first = False
                comptime fname = _effective_field_name[T, fi]()
                comptime KEY = _key_token_static[fname, '"', '":']()
                jb.put_static[KEY]()
                _emit_field_schema[T, fi, FT](jb, state, depth + 1)


def _emit_struct_required[T: AnyType](mut jb: _JsonBuf[_, _], mut first: Bool):
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()

    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = ftypes[fi]
            comptime if _field_is_flattened[T, fi]():
                comptime if _is_plain_user_struct[FT]():
                    _emit_struct_required[FT](jb, first)
            elif _is_schema_field_required[T, fi]():
                if not first:
                    jb.put_byte(Byte(ord(",")))
                first = False
                comptime fname = _effective_field_name[T, fi]()
                comptime QUOTED = _key_token_static[fname, '"', '"']()
                jb.put_static[QUOTED]()


def _emit_flattened_dict_additional_props[
    T: AnyType, S: ByteBufferSink, origin: MutOrigin
](
    mut jb: _JsonBuf[S, origin],
    mut state: _SchemaState[_],
    mut emitted: Bool,
    depth: Int,
) raises JsonError:
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()

    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]() and _field_is_flattened[
            T, fi
        ]():
            comptime FT = ftypes[fi]
            comptime if reflect[FT].base_name() == "Dict":
                if not emitted:
                    emitted = True
                    comptime assert conforms_to(FT, Iterable)
                    comptime V = _DictValType[downcast[FT, Iterable]]
                    jb.put_static[',"additionalProperties":']()
                    _emit_schema_object[V](jb, state, depth + 1, False)
            elif _is_plain_user_struct[FT]():
                _emit_flattened_dict_additional_props[FT](
                    jb, state, emitted, depth
                )


def _emit_field_schema[
    ParentT: AnyType, fi: Int, FT: AnyType, S: ByteBufferSink, origin: MutOrigin
](
    mut jb: _JsonBuf[S, origin],
    mut state: _SchemaState[_],
    depth: Int,
) raises JsonError:
    """Emit a struct field's schema object, injecting `default` and `x-aliases` when annotated.
    """
    comptime HAS_DEFAULT = _field_has_default_value[ParentT, fi]()
    comptime HAS_ALIASES = _field_alias_count[ParentT, fi]() > 0

    comptime if conforms_to(FT, JsonSchemaOverride):
        comptime if HAS_DEFAULT or HAS_ALIASES:
            jb.put_static['{"allOf":[']()
            jb.flush()
            downcast[FT, JsonSchemaOverride].write_json_schema(jb.out[])
            jb.refresh_sink()
            jb.put_byte(Byte(ord("]")))
            comptime if HAS_DEFAULT:
                jb.put_static[',"default":']()
                _write_field_default_json[ParentT, fi](jb)
            comptime if HAS_ALIASES:
                jb.put_byte(Byte(ord(",")))
                _write_field_aliases_json[ParentT, fi](jb)
            jb.put_byte(Byte(ord("}")))
        else:
            jb.flush()
            downcast[FT, JsonSchemaOverride].write_json_schema(jb.out[])
            jb.refresh_sink()
        return

    jb.put_byte(Byte(ord("{")))
    var has_entries = _emit_schema_body[FT](jb, state, depth, False)
    comptime if HAS_DEFAULT:
        if has_entries:
            jb.put_byte(Byte(ord(",")))
        jb.put_static['"default":']()
        _write_field_default_json[ParentT, fi](jb)
        has_entries = True
    comptime if HAS_ALIASES:
        if has_entries:
            jb.put_byte(Byte(ord(",")))
        _write_field_aliases_json[ParentT, fi](jb)
    jb.put_byte(Byte(ord("}")))


def _emit_schema_object[
    T: AnyType, S: ByteBufferSink, origin: MutOrigin
](
    mut jb: _JsonBuf[S, origin],
    mut state: _SchemaState[_],
    depth: Int,
    expanding_def: Bool,
) raises JsonError:
    comptime if conforms_to(T, JsonSchemaOverride):
        jb.flush()
        downcast[T, JsonSchemaOverride].write_json_schema(jb.out[])
        jb.refresh_sink()
        return
    jb.put_byte(Byte(ord("{")))
    _ = _emit_schema_body[T](jb, state, depth, expanding_def)
    jb.put_byte(Byte(ord("}")))


def _emit_schema_body[
    T: AnyType, S: ByteBufferSink, origin: MutOrigin
](
    mut jb: _JsonBuf[S, origin],
    mut state: _SchemaState[_],
    depth: Int,
    expanding_def: Bool,
) raises JsonError -> Bool:
    """Write the interior key-value pairs of `T`'s JSON Schema object (without outer `{}`).

    Returns `True` if at least one key-value entry was written, `False` for `{}`.
    """
    comptime match T:
        case == Bool:
            jb.put_static['"type":"boolean"']()
            return True
        case == Int8:
            jb.put_static[
                '"type":"integer","format":"int8","minimum":-128,"maximum":127'
            ]()
            return True
        case == Int16:
            jb.put_static[
                '"type":"integer","format":"int16","minimum":-32768,"maximum":32767'
            ]()
            return True
        case == Int32:
            jb.put_static[
                '"type":"integer","format":"int32","minimum":-2147483648,"maximum":2147483647'
            ]()
            return True
        case == Int | == Int64:
            jb.put_static['"type":"integer","format":"int64"']()
            return True
        case == UInt8:
            jb.put_static[
                '"type":"integer","format":"uint8","minimum":0,"maximum":255'
            ]()
            return True
        case == UInt16:
            jb.put_static[
                '"type":"integer","format":"uint16","minimum":0,"maximum":65535'
            ]()
            return True
        case == UInt32:
            jb.put_static[
                '"type":"integer","format":"uint32","minimum":0,"maximum":4294967295'
            ]()
            return True
        case == UInt | == UInt64:
            jb.put_static['"type":"integer","format":"uint64","minimum":0']()
            return True
        case == Float32:
            jb.put_static['"type":"number","format":"float"']()
            return True
        case == Float64:
            jb.put_static['"type":"number","format":"double"']()
            return True
        case == String | == StaticString:
            jb.put_static['"type":"string"']()
            return True
        case == NoneType:
            jb.put_static['"type":"null"']()
            return True
        case _:
            pass

    comptime if conforms_to(T, JsonSchemaOverride):
        jb.put_static['"allOf":[']()
        jb.flush()
        downcast[T, JsonSchemaOverride].write_json_schema(jb.out[])
        jb.refresh_sink()
        jb.put_byte(Byte(ord("]")))
        return True

    comptime if conforms_to(T, JsonSerializable) or conforms_to(
        T, JsonDeserializable
    ):
        # Custom codec without JsonSchemaOverride -> open JSON Schema `{}`.
        return False

    comptime r = reflect[T]
    comptime bname = r.base_name()

    comptime if bname == "StringSpan":
        jb.put_static['"type":"string"']()
        return True
    elif bname == "Optional":
        comptime assert conforms_to(T, EnumLike)
        comptime Case1 = TypeList[
            Trait=AnyType, downcast[T, EnumLike]._enum_case_types
        ]()[1]
        comptime assert conforms_to(Case1, __TupleLike)
        comptime Inner = TypeList[
            Trait=AnyType, downcast[Case1, __TupleLike].__element_types
        ]()[0]
        jb.put_static['"anyOf":[']()
        _emit_schema_object[Inner](jb, state, depth, False)
        jb.put_static[',{"type":"null"}]']()
        return True
    elif bname == "List":
        comptime assert conforms_to(T, IterableOwned)
        comptime Elem = downcast[T, IterableOwned].IteratorOwnedType.Element
        jb.put_static['"type":"array","items":']()
        _emit_schema_object[Elem](jb, state, depth + 1, False)
        return True
    elif bname == "Array":
        comptime assert conforms_to(T, IterableOwned & Movable & Deinitable)
        comptime Elem = downcast[T, IterableOwned].IteratorOwnedType.Element
        comptime N = _static_len[downcast[T, Movable & Deinitable]]()
        jb.put_static['"type":"array","items":']()
        _emit_schema_object[Elem](jb, state, depth + 1, False)
        jb.put_static[',"minItems":']()
        jb.put_i64(Int64(N))
        jb.put_static[',"maxItems":']()
        jb.put_i64(Int64(N))
        return True
    elif bname == "Set":
        comptime assert conforms_to(T, Iterable)
        comptime Elem = downcast[T, Iterable].IteratorType[origin_of()].Element
        jb.put_static['"type":"array","items":']()
        _emit_schema_object[Elem](jb, state, depth + 1, False)
        jb.put_static[',"uniqueItems":true']()
        return True
    elif bname == "Dict":
        comptime assert conforms_to(T, Iterable)
        comptime K = _DictKeyType[downcast[T, Iterable]]
        comptime V = _DictValType[downcast[T, Iterable]]
        comptime assert K == String, "JSON object Dict keys must be String"
        jb.put_static['"type":"object","additionalProperties":']()
        _emit_schema_object[V](jb, state, depth + 1, False)
        return True
    elif conforms_to(T, __TupleLike):
        comptime elts = TypeList[
            Trait=AnyType, downcast[T, __TupleLike].__element_types
        ]()
        jb.put_static['"type":"array","prefixItems":[']()
        comptime for i in range(elts.length):
            comptime if i > 0:
                jb.put_byte(Byte(ord(",")))
            _emit_schema_object[elts[i]](jb, state, depth + 1, False)
        jb.put_static['],"minItems":']()
        jb.put_i64(Int64(elts.length))
        jb.put_static[',"maxItems":']()
        jb.put_i64(Int64(elts.length))
        jb.put_static[',"items":false']()
        return True
    elif conforms_to(T, _VariantConstructible):
        comptime Ts = TypeList[
            Trait=AnyType, downcast[T, _VariantConstructible]._variant_types
        ]()
        jb.put_static['"oneOf":[']()
        comptime for i in range(Ts.length):
            comptime if i > 0:
                jb.put_byte(Byte(ord(",")))
            _emit_schema_object[Ts[i]](jb, state, depth + 1, False)
        jb.put_byte(Byte(ord("]")))
        return True
    elif _IsFieldlessEnum[T]:
        comptime E = downcast[T, EnumLike]
        comptime ncases = TypeList[Trait=AnyType, E._enum_case_types].length
        jb.put_static['"type":"string","enum":[']()
        comptime for ci in range(ncases):
            comptime if ci > 0:
                jb.put_byte(Byte(ord(",")))
            comptime cname = _effective_case_name[E, ci]()
            comptime QUOTED = _key_token_static[cname, '"', '"']()
            jb.put_static[QUOTED]()
        jb.put_byte(Byte(ord("]")))
        return True
    elif conforms_to(T, __Union):
        comptime E = downcast[T, __Union]
        comptime assert _IsValidJsonUnion[E], "Unsupported __union for JSON"
        comptime TNAME = r.name()
        if not expanding_def and state.cyclic.contains(TNAME):
            _write_ref_entry(TNAME, jb, state)
            return True

        comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
        comptime tag_opt = _union_tag[T]()
        comptime content_opt = _union_content[T]()
        comptime deny_unknown = _struct_deny_unknown[T]()

        jb.put_static['"oneOf":[']()
        comptime for ci in range(cases.length):
            comptime if ci > 0:
                jb.put_byte(Byte(ord(",")))
            comptime cname = _effective_case_name[E, ci]()
            comptime CaseT = cases[ci]
            comptime assert conforms_to(CaseT, __TupleLike)
            comptime elem_ts = TypeList[
                Trait=AnyType, downcast[CaseT, __TupleLike].__element_types
            ]()

            comptime if case .some(tag_key) = tag_opt:
                comptime TAG_PROP = _key_token_static[
                    tag_key, '"', '":{"const":"'
                ]()
                comptime CASE_LIT = _key_token_static[cname, "", '"}']()
                comptime TAG_REQ = _key_token_static[tag_key, '"', '"']()

                comptime if case .some(content_key) = content_opt:
                    # Adjacently tagged: {"<tag>": "<case>", "<content>": <payload>}
                    jb.put_static['{"type":"object","properties":{']()
                    jb.put_static[TAG_PROP]()
                    jb.put_static[CASE_LIT]()
                    comptime CONTENT_KEY_COLON = _key_token_static[
                        content_key, ',"', '":'
                    ]()
                    comptime CONTENT_REQ = _key_token_static[
                        content_key, ',"', '"'
                    ]()
                    comptime if elem_ts.length == 0:
                        jb.put_static['},"required":[']()
                        jb.put_static[TAG_REQ]()
                        jb.put_byte(Byte(ord("]")))
                    elif elem_ts.length == 1:
                        jb.put_static[CONTENT_KEY_COLON]()
                        _emit_schema_object[elem_ts[0]](
                            jb, state, depth + 1, False
                        )
                        jb.put_static['},"required":[']()
                        jb.put_static[TAG_REQ]()
                        comptime if reflect[
                            elem_ts[0]
                        ].base_name() != "Optional":
                            jb.put_static[CONTENT_REQ]()
                        jb.put_byte(Byte(ord("]")))
                    else:
                        jb.put_static[CONTENT_KEY_COLON]()
                        _emit_schema_object[CaseT](jb, state, depth + 1, False)
                        jb.put_static['},"required":[']()
                        jb.put_static[TAG_REQ]()
                        jb.put_static[CONTENT_REQ]()
                        jb.put_byte(Byte(ord("]")))
                    comptime if deny_unknown:
                        jb.put_static[',"additionalProperties":false']()
                    jb.put_byte(Byte(ord("}")))
                else:
                    # Internally tagged: {"<tag>": "<case>", ...struct_fields}
                    jb.put_static['{"type":"object","properties":{']()
                    jb.put_static[TAG_PROP]()
                    jb.put_static[CASE_LIT]()
                    comptime if elem_ts.length == 1 and _is_plain_user_struct[
                        elem_ts[0]
                    ]():
                        comptime PayloadT = elem_ts[0]
                        var first_prop = False
                        _emit_struct_props[PayloadT](
                            jb, state, first_prop, depth
                        )
                        jb.put_static['},"required":[']()
                        jb.put_static[TAG_REQ]()
                        var first_req = False
                        _emit_struct_required[PayloadT](jb, first_req)
                        jb.put_byte(Byte(ord("]")))
                        comptime if _struct_has_flattened_dict_deep[PayloadT]():
                            var emitted_ap = False
                            _emit_flattened_dict_additional_props[PayloadT](
                                jb, state, emitted_ap, depth
                            )
                        elif deny_unknown or _struct_deny_unknown[PayloadT]():
                            jb.put_static[',"additionalProperties":false']()
                    else:
                        jb.put_static['},"required":[']()
                        jb.put_static[TAG_REQ]()
                        jb.put_byte(Byte(ord("]")))
                        comptime if deny_unknown:
                            jb.put_static[',"additionalProperties":false']()
                    jb.put_byte(Byte(ord("}")))
            else:
                # Untagged union
                comptime if elem_ts.length == 0:
                    comptime CONST_OBJ = _key_token_static[
                        cname, '{"const":"', '"}'
                    ]()
                    jb.put_static[CONST_OBJ]()
                elif elem_ts.length == 1:
                    _emit_schema_object[elem_ts[0]](jb, state, depth + 1, False)
                else:
                    _emit_schema_object[CaseT](jb, state, depth + 1, False)

        jb.put_byte(Byte(ord("]")))
        comptime if case .some(tag_key) = tag_opt:
            comptime DISC = _key_token_static[
                tag_key, ',"discriminator":{"propertyName":"', '"}'
            ]()
            jb.put_static[DISC]()
        return True
    elif r.is_struct():
        comptime TNAME = r.name()
        if not expanding_def and state.cyclic.contains(TNAME):
            _write_ref_entry(TNAME, jb, state)
            return True

        jb.put_static['"type":"object","properties":{']()
        var first_prop = True
        _emit_struct_props[T](jb, state, first_prop, depth)
        jb.put_byte(Byte(ord("}")))

        comptime if _struct_has_any_required_deep[T]():
            jb.put_static[',"required":[']()
            var first_req = True
            _emit_struct_required[T](jb, first_req)
            jb.put_byte(Byte(ord("]")))

        comptime if _struct_has_flattened_dict_deep[T]():
            var emitted_ap = False
            _emit_flattened_dict_additional_props[T](
                jb, state, emitted_ap, depth
            )
        elif _struct_deny_unknown[T]():
            jb.put_static[',"additionalProperties":false']()

        return True
    else:
        comptime assert (
            False
        ), t"write_json_schema: unsupported type '{r.name()}'"


# --- Pass 3 (only when cyclic types exist): emit `$defs` entries ---


def _emit_struct_fields_defs[
    T: AnyType, S: ByteBufferSink, origin: MutOrigin
](mut jb: _JsonBuf[S, origin], mut state: _SchemaState[_]) raises JsonError:
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()

    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = ftypes[fi]
            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() == "Dict":
                    comptime assert conforms_to(FT, Iterable)
                    comptime V = _DictValType[downcast[FT, Iterable]]
                    _emit_defs[V](jb, state)
                elif _is_plain_user_struct[FT]():
                    _emit_struct_fields_defs[FT](jb, state)
            else:
                _emit_defs[FT](jb, state)


def _emit_defs[
    T: AnyType, S: ByteBufferSink, origin: MutOrigin
](mut jb: _JsonBuf[S, origin], mut state: _SchemaState[_]) raises JsonError:
    comptime if _is_primitive_schema_type[T]():
        return
    comptime if conforms_to(T, JsonSchemaOverride):
        return
    comptime if conforms_to(T, JsonSerializable) or conforms_to(
        T, JsonDeserializable
    ):
        return

    comptime r = reflect[T]
    comptime bname = r.base_name()

    comptime if bname == "StringSpan":
        return
    elif bname == "Optional":
        comptime assert conforms_to(T, EnumLike)
        comptime Case1 = TypeList[
            Trait=AnyType, downcast[T, EnumLike]._enum_case_types
        ]()[1]
        comptime assert conforms_to(Case1, __TupleLike)
        comptime Inner = TypeList[
            Trait=AnyType, downcast[Case1, __TupleLike].__element_types
        ]()[0]
        _emit_defs[Inner](jb, state)
    elif bname == "List":
        comptime assert conforms_to(T, IterableOwned)
        comptime Elem = downcast[T, IterableOwned].IteratorOwnedType.Element
        _emit_defs[Elem](jb, state)
    elif bname == "Array":
        comptime assert conforms_to(T, IterableOwned)
        comptime Elem = downcast[T, IterableOwned].IteratorOwnedType.Element
        _emit_defs[Elem](jb, state)
    elif bname == "Set":
        comptime assert conforms_to(T, Iterable)
        comptime Elem = downcast[T, Iterable].IteratorType[origin_of()].Element
        _emit_defs[Elem](jb, state)
    elif bname == "Dict":
        comptime assert conforms_to(T, Iterable)
        comptime V = _DictValType[downcast[T, Iterable]]
        _emit_defs[V](jb, state)
    elif conforms_to(T, __TupleLike):
        comptime elts = TypeList[
            Trait=AnyType, downcast[T, __TupleLike].__element_types
        ]()
        comptime for i in range(elts.length):
            _emit_defs[elts[i]](jb, state)
    elif conforms_to(T, _VariantConstructible):
        comptime Ts = TypeList[
            Trait=AnyType, downcast[T, _VariantConstructible]._variant_types
        ]()
        comptime for i in range(Ts.length):
            _emit_defs[Ts[i]](jb, state)
    elif _IsFieldlessEnum[T]:
        return
    elif conforms_to(T, __Union):
        comptime E = downcast[T, __Union]
        comptime TNAME = r.name()
        if not state.visited_defs.add_unique(TNAME):
            return
        if state.cyclic.contains(TNAME) and state.emitted_defs.add_unique(
            TNAME
        ):
            if not state.defs_first:
                jb.put_byte(Byte(ord(",")))
            state.defs_first = False
            jb.put_byte(Byte(ord('"')))
            _write_safe_def_name(TNAME, jb)
            jb.put_static['":']()
            _emit_schema_object[T](jb, state, 0, True)

        comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
        comptime tag_opt = _union_tag[T]()
        comptime content_opt = _union_content[T]()
        comptime for ci in range(cases.length):
            comptime CaseT = cases[ci]
            comptime assert conforms_to(CaseT, __TupleLike)
            comptime elem_ts = TypeList[
                Trait=AnyType, downcast[CaseT, __TupleLike].__element_types
            ]()
            comptime if case .some(_) = tag_opt:
                comptime if case .some(_) = content_opt:
                    comptime if elem_ts.length == 1:
                        _emit_defs[elem_ts[0]](jb, state)
                    elif elem_ts.length > 1:
                        _emit_defs[CaseT](jb, state)
                else:
                    comptime if elem_ts.length == 1 and _is_plain_user_struct[
                        elem_ts[0]
                    ]():
                        _emit_struct_fields_defs[elem_ts[0]](jb, state)
            else:
                comptime if elem_ts.length == 1:
                    _emit_defs[elem_ts[0]](jb, state)
                elif elem_ts.length > 1:
                    _emit_defs[CaseT](jb, state)
    elif r.is_struct():
        comptime TNAME = r.name()
        if not state.visited_defs.add_unique(TNAME):
            return
        if state.cyclic.contains(TNAME) and state.emitted_defs.add_unique(
            TNAME
        ):
            if not state.defs_first:
                jb.put_byte(Byte(ord(",")))
            state.defs_first = False
            jb.put_byte(Byte(ord('"')))
            _write_safe_def_name(TNAME, jb)
            jb.put_static['":']()
            _emit_schema_object[T](jb, state, 0, True)
        _emit_struct_fields_defs[T](jb, state)


# --- Public entry points ---


def write_json_schema[
    T: AnyType, S: ByteBufferSink
](
    mut sink: S,
    max_depth: Int = DEFAULT_SCHEMA_MAX_DEPTH,
    ref_prefix: StringSpan = "#/$defs/",
    include_schema_uri: Bool = False,
) raises JsonError:
    """Emit an OpenAPI 3.1 / JSON Schema Draft 2020-12 schema for `T` directly into `sink`.

    Parameters:
        T: Any Mojo type supported by `mojn` reflection (`to_json`/`from_json`) or
            implementing `JsonSchemaOverride`.
        S: Any `ByteBufferSink` (including `String` via localized `__extension`
            and custom zero-copy sinks such as `perno.bytes.BytesMut`).

    Args:
        sink: Destination buffer sink. Nothing is written if `max_depth` is exceeded.
        max_depth: Maximum schema nesting depth (`DEFAULT_SCHEMA_MAX_DEPTH = 32`).
            Raises `JsonError(kind=JsonErrorKind.max_depth)` if exceeded.
        ref_prefix: JSON Pointer prefix for cyclic `$ref` targets (default
            `"#/$defs/"`; OpenAPI 3.1 registries embedding component schemas under
            `#/components/schemas/<Name>` can pass `"#/components/schemas/<Name>/$defs/"`).
        include_schema_uri: When `True`, emits
            `"$schema":"https://json-schema.org/draft/2020-12/schema"` at the root.
    """
    if max_depth < 0:
        raise JsonError.max_depth("Schema max_depth must be non-negative.")

    var state = _SchemaState(max_depth, ref_prefix)
    _scan_cycles[T](state, 0)

    var jb = _JsonBuf[S, origin_of(sink)](sink)

    # Fast verbatim path for root `JsonSchemaOverride` with default flags.
    comptime if conforms_to(T, JsonSchemaOverride):
        if not include_schema_uri:
            downcast[T, JsonSchemaOverride].write_json_schema(jb.out[])
            jb.refresh_sink()
            return
        jb.put_static[
            '{"$schema":"https://json-schema.org/draft/2020-12/schema","allOf":['
        ]()
        jb.flush()
        downcast[T, JsonSchemaOverride].write_json_schema(jb.out[])
        jb.refresh_sink()
        jb.put_static["]}"]()
        jb.flush()
        return

    jb.put_byte(Byte(ord("{")))
    var has_entries = False
    if include_schema_uri:
        jb.put_static[
            '"$schema":"https://json-schema.org/draft/2020-12/schema"'
        ]()
        has_entries = True

    comptime IS_OPEN_CODEC = (
        not _is_primitive_schema_type[T]()
        and not conforms_to(T, JsonSchemaOverride)
        and (
            conforms_to(T, JsonSerializable)
            or conforms_to(T, JsonDeserializable)
        )
    )
    comptime TNAME = reflect[T].name()
    if state.cyclic.contains(TNAME):
        if has_entries:
            jb.put_byte(Byte(ord(",")))
        _write_ref_entry(TNAME, jb, state)
        has_entries = True
    else:
        comptime if not IS_OPEN_CODEC:
            if has_entries:
                jb.put_byte(Byte(ord(",")))
            var body_written = _emit_schema_body[T](jb, state, 0, False)
            has_entries = has_entries or body_written

    if not state.cyclic.is_empty():
        if has_entries:
            jb.put_byte(Byte(ord(",")))
        jb.put_static['"$defs":{']()
        _emit_defs[T](jb, state)
        jb.put_byte(Byte(ord("}")))

    jb.put_byte(Byte(ord("}")))
    jb.flush()


def json_schema[
    T: AnyType
](
    max_depth: Int = DEFAULT_SCHEMA_MAX_DEPTH,
    ref_prefix: StringSpan = "#/$defs/",
    include_schema_uri: Bool = False,
) raises JsonError -> String:
    """Return an OpenAPI 3.1 / JSON Schema Draft 2020-12 schema for `T` as a `String`.
    """
    var out = String(capacity_bytes=256)
    write_json_schema[T](
        out,
        max_depth=max_depth,
        ref_prefix=ref_prefix,
        include_schema_uri=include_schema_uri,
    )
    return out^
