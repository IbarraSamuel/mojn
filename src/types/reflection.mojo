"""Internal struct, tuple, array, union, variant, and cold-path error helpers."""

from std.builtin._enum import __Enum, __Union, __UnionStorage
from std.builtin.enum_like import EnumLike
from std.builtin.rebind import downcast
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import TypeList, _MLIR
from std.collections import Array, ImmSpan
from std.memory import ImmPointer, MaybeUninit, MutPointer, Pointer
from std.utils import Variant

from ..error import JsonError, JsonErrorKind
from ..mode import Mode
from ..tape.node import NO_NODE, Node, NodeKind
from .attr import (
    _effective_field_name,
    _field_alias_at,
    _field_alias_count,
    _field_is_flattened,
    _field_is_skipped,
)

comptime _JSON_ERR_PREFIX: StaticString = "JSON decode error at "

comptime _IsMovableDeinitable[T: AnyType]: Bool = conforms_to(
    T, Movable & Deinitable
)

comptime _IsValidUnionCaseTuple[CaseTuple: AnyType]: Bool = (
    TypeList[
        Trait=AnyType,
        downcast[CaseTuple, __TupleLike].__element_types,
    ].all[_IsMovableDeinitable]() if conforms_to(
        CaseTuple, __TupleLike
    ) else False
)

comptime _IsValidJsonUnion[E: __Union]: Bool = (
    TypeList[Trait=AnyType, E._enum_case_types].length > 0
    and TypeList[Trait=AnyType, E._enum_case_types].all[
        _IsValidUnionCaseTuple
    ]()
)

comptime _IsFieldlessEnum[T: AnyType]: Bool = (
    downcast[T, __Enum]._enum_has_no_payloads if conforms_to(
        T, __Enum
    ) else False
)

comptime _DictEntryType[DictT: Iterable] = downcast[
    reflect[DictT.IteratorType[origin_of()]].field_at[0].T, Iterator
].Element

comptime _DictKeyType[DictT: Iterable] = reflect[
    _DictEntryType[DictT]
].field_at[1].T

comptime _DictValType[DictT: Iterable] = reflect[
    _DictEntryType[DictT]
].field_at[2].T


trait _VariantConstructible(Movable & Deinitable):
    """Internal trait enabling reflection deserialization for `OneOf` wrappers.
    """

    comptime _variant_types: _MLIR.KGENParamListType[AnyType]

    @staticmethod
    def _from_variant(
        var v: Variant[*TypeList[Trait=AnyType, Self._variant_types]()]
    ) -> Self:
        ...


def _static_len[A: Movable & Deinitable]() -> Int:
    """Return the fixed length of a `Sized` array/tuple type `A` at compile time.
    """
    comptime assert conforms_to(A, Sized)
    var tmp = MaybeUninit[A]()
    var n = len(tmp.unsafe_ptr()[])
    tmp^.unsafe_forget()
    return n


def _init_union_from_case_tuple[
    E: __Union & Movable & Deinitable,
    case_idx: Int,
](var case_tuple: TypeList[Trait=AnyType, E._enum_case_types]()[case_idx]) -> E:
    """Construct case `case_idx` of union `E` directly from its `CaseTuple` payload.
    """
    comptime Storage = __UnionStorage[E._enum_case_types]
    comptime CaseT = TypeList[Trait=AnyType, E._enum_case_types]()[case_idx]
    comptime assert conforms_to(CaseT, Movable)
    var out_uninit = MaybeUninit[E]()
    var storage_ptr = out_uninit.unsafe_ptr().unsafe_bitcast[Storage]()
    __get_address_as_uninit_lvalue(storage_ptr._mlir_value) = Storage(
        unsafe_uninitialized=()
    )
    storage_ptr[]._discriminant() = Storage._Discriminant(from_int=case_idx)
    storage_ptr[].payload_ptr[case_idx]().unsafe_write(case_tuple^)
    return out_uninit^.unsafe_assume_init()


def _destroy_partial_struct[
    T: Movable
](mut storage: MaybeUninit[T], initialized_fields: Int):
    """Destroy the first `initialized_fields` fields of a partially built struct.
    """
    comptime Tr = reflect[T]
    comptime field_types = Tr.field_types()
    comptime field_count = Tr.field_count()
    var struct_ptr = storage.unsafe_ptr()

    comptime for fi in reversed(range(field_count)):
        comptime TYPE = field_types[fi]
        comptime assert conforms_to(TYPE, Deinitable)
        if initialized_fields > fi:
            ref field = Tr.field_ref[fi](struct_ptr[])
            Pointer(to=field).unsafe_deinit_pointee()


def _destroy_partial_struct_mask[
    T: Movable, N: Int
](mut storage: MaybeUninit[T], ref initialized: Array[UInt64, N]):
    """Destroy arbitrary initialized fields of a partially built struct using a stack bitmask.
    """
    comptime Tr = reflect[T]
    comptime field_types = Tr.field_types()
    comptime field_count = Tr.field_count()
    var struct_ptr = storage.unsafe_ptr()

    comptime for fi in reversed(range(field_count)):
        comptime TYPE = field_types[fi]
        comptime assert conforms_to(TYPE, Deinitable)
        comptime word = fi >> 6
        comptime bit = UInt64(1) << UInt64(fi & 63)
        if (initialized[word] & bit) != 0:
            ref field = Tr.field_ref[fi](struct_ptr[])
            Pointer(to=field).unsafe_deinit_pointee()


def _destroy_partial_tuple[
    T: __TupleLike & Movable
](mut storage: MaybeUninit[T], initialized_elems: Int):
    """Destroy the first `initialized_elems` elements of a partially built `Tuple`.
    """
    comptime elts = TypeList[Trait=AnyType, T.__element_types]()
    var tup_ptr = storage.unsafe_ptr()

    comptime for i in reversed(range(elts.length)):
        comptime Elem = elts[i]
        comptime assert conforms_to(Elem, Deinitable)
        if initialized_elems > i:
            Pointer(to=tup_ptr[][i]).unsafe_deinit_pointee()


def _destroy_partial_array[
    Elem: Deinitable
](elem_ptr: MutPointer[Elem, _], initialized_elems: Int):
    """Destroy the first `initialized_elems` elements of a partially built `Array`.
    """
    for i in reversed(range(initialized_elems)):
        elem_ptr.unsafe_offset(i).unsafe_deinit_pointee()


def _struct_has_flattened_dict[T: AnyType]() -> Bool:
    comptime r = reflect[T]
    comptime types = r.field_types()
    comptime for fi in range(r.field_count()):
        comptime if not _field_is_skipped[T, fi]() and _field_is_flattened[
            T, fi
        ]():
            comptime if reflect[types[fi]].base_name() == "Dict":
                return True
    return False


def _struct_claims_key_bytes[T: AnyType](k_bytes: ImmSpan[Byte, _]) -> Bool:
    """Return True if `k_bytes` matches any non-skipped direct or flattened-struct field/alias of `T`.
    """
    comptime r = reflect[T]
    comptime types = r.field_types()
    comptime count = r.field_count()

    comptime for fi in range(count):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = types[fi]
            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() != "Dict" and reflect[
                    FT
                ].is_struct():
                    if _struct_claims_key_bytes[FT](k_bytes):
                        return True
            else:
                comptime PRIMARY = _effective_field_name[T, fi]()
                var primary_s: StaticString = materialize[PRIMARY]()
                if k_bytes == primary_s.as_bytes():
                    return True
                comptime ALIAS_N = _field_alias_count[T, fi]()
                comptime for ai in range(ALIAS_N):
                    comptime ALIAS = _field_alias_at[T, fi, ai]()
                    var alias_s: StaticString = materialize[ALIAS]()
                    if k_bytes == alias_s.as_bytes():
                        return True
    return False


# --- Cold-path error formatting & hierarchical path composition ---


@inline(.never)
def _compute_node_line_col(
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    node_idx: UInt32,
) -> Tuple[Int, Int]:
    if node_idx == NO_NODE:
        return (0, 0)
    ref n = nodes_ptr[unsafe_offset=Int(node_idx)]
    var byte_offset = Int(n.start)
    if n.kind == NodeKind.string and byte_offset > 0:
        byte_offset -= 1
    var line = 1
    var line_start = 0
    for i in range(byte_offset):
        if doc_ptr[unsafe_offset=i] == Byte(ord("\n")):
            line += 1
            line_start = i + 1
    return (line, (byte_offset - line_start) + 1)


@inline(.never)
def _format_leaf_error[
    mode: Mode
](
    doc_ptr: ImmPointer[Byte, _],
    nodes_ptr: ImmPointer[Node, _],
    node_idx: UInt32,
    msg: StringSpan,
    kind: JsonErrorKind = .type_mismatch,
) -> JsonError:
    comptime if case .eager = mode:
        return JsonError(t"{_JSON_ERR_PREFIX}$: {msg}", kind=kind)
    else:
        var line, col = _compute_node_line_col(doc_ptr, nodes_ptr, node_idx)
        if line > 0:
            return JsonError(
                t"{_JSON_ERR_PREFIX}$ ({line}:{col}): {msg}",
                kind=kind,
                line=line,
                column=col,
            )
        return JsonError(t"{_JSON_ERR_PREFIX}$: {msg}", kind=kind)


@inline(.never)
def _wrap_field_error(err: JsonError, field_name: StaticString) -> JsonError:
    var s = err.message
    var prefix = StringSpan(_JSON_ERR_PREFIX)
    if s.startswith(prefix):
        var rest = s[byte = prefix.byte_length() :]
        if rest.startswith("$."):
            return JsonError(
                t"{_JSON_ERR_PREFIX}$.{field_name}.{rest[byte=2:]}",
                kind=err.kind,
                line=err.line,
                column=err.column,
            )
        if rest.startswith("$["):
            return JsonError(
                t"{_JSON_ERR_PREFIX}$.{field_name}{rest[byte=1:]}",
                kind=err.kind,
                line=err.line,
                column=err.column,
            )
        if rest.startswith("$"):
            return JsonError(
                t"{_JSON_ERR_PREFIX}$.{field_name}{rest[byte=1:]}",
                kind=err.kind,
                line=err.line,
                column=err.column,
            )
    return JsonError(
        t"{_JSON_ERR_PREFIX}$.{field_name}: {s}",
        kind=err.kind,
        line=err.line,
        column=err.column,
    )


@inline(.never)
def _wrap_key_error(err: JsonError, key: StringSpan) -> JsonError:
    var s = err.message
    var prefix = StringSpan(_JSON_ERR_PREFIX)
    if s.startswith(prefix):
        var rest = s[byte = prefix.byte_length() :]
        if rest.startswith("$."):
            return JsonError(
                t"{_JSON_ERR_PREFIX}$.{key}.{rest[byte=2:]}",
                kind=err.kind,
                line=err.line,
                column=err.column,
            )
        if rest.startswith("$["):
            return JsonError(
                t"{_JSON_ERR_PREFIX}$.{key}{rest[byte=1:]}",
                kind=err.kind,
                line=err.line,
                column=err.column,
            )
        if rest.startswith("$"):
            return JsonError(
                t"{_JSON_ERR_PREFIX}$.{key}{rest[byte=1:]}",
                kind=err.kind,
                line=err.line,
                column=err.column,
            )
    return JsonError(
        t"{_JSON_ERR_PREFIX}$.{key}: {s}",
        kind=err.kind,
        line=err.line,
        column=err.column,
    )


@inline(.never)
def _wrap_index_error(err: JsonError, index: Int) -> JsonError:
    var s = err.message
    var prefix = StringSpan(_JSON_ERR_PREFIX)
    if s.startswith(prefix):
        var rest = s[byte = prefix.byte_length() :]
        if rest.startswith("$"):
            return JsonError(
                t"{_JSON_ERR_PREFIX}$[{index}]{rest[byte=1:]}",
                kind=err.kind,
                line=err.line,
                column=err.column,
            )
    return JsonError(
        t"{_JSON_ERR_PREFIX}$[{index}]: {s}",
        kind=err.kind,
        line=err.line,
        column=err.column,
    )
