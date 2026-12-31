"""Unified 32-byte `Json` view, typed container views, zero-alloc iterators, and `take[T]()` reflection."""

from std.collections import Array, Dict, ImmSpan, List, MutSpan, Set, Span
from std.memory import ImmPointer, MaybeUninit, Pointer, unsafe_memcpy
from std.os import abort
from std.utils import Variant

from .._compat import (
    EnumLike,
    TypeList,
    _MLIR,
    __Enum,
    __TupleLike,
    __Union,
    downcast,
    rebind_var,
)

from ..error import JsonError, JsonErrorKind
from ..mode import Mode
from ..result import Result
from ..tape.decode import (
    _decode_string_to_buf_impl,
    decode_float64,
    decode_float64_unchecked,
    decode_int64,
    decode_int64_unchecked,
    decode_string,
    decode_string_to_writer,
    decode_string_unchecked,
    decode_uint64,
)
from ..tape.node import NO_NODE, Node, NodeFlags, NodeKind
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
from .codec import JsonDecoder, JsonDeserializable
from .kind import Kind, KindTag, _Kind
from .reflection import (
    _DictKeyType,
    _DictValType,
    _IsFieldlessEnum,
    _IsValidJsonUnion,
    _VariantConstructible,
    _destroy_partial_array,
    _destroy_partial_struct,
    _destroy_partial_tuple,
    _format_leaf_error,
    _init_union_from_case_tuple,
    _static_len,
    _struct_claims_key_bytes,
    _struct_has_flattened_dict,
    _wrap_field_error,
    _wrap_index_error,
    _wrap_key_error,
)
from .ser import _write_node_as_json, _write_node_as_json_to_sink
from .sink import ByteBufferSink
from .store import _Store

comptime KindPayload[id: Int, o: ImmOrigin, m: Mode] = TypeList.Of[
    NoneType,
    Bool,
    Int,
    Float64,
    String,
    JsonArray[o, m],
    JsonObject[o, m],
    NoneType,
    StringSpan[o],
]()[id]


# --- Iterators ---


struct JsonIter[
    origin: ImmOrigin,
    mode: Mode = .strict,
](
    Iterable,
    Iterator,
    Sized,
    TrivialRegisterPassable,
):
    """O(1)-step iterator over children of a `Json`, `JsonObject`, or `JsonArray`.
    """

    comptime Element = Json[Self.origin, Self.mode]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self

    var doc_ptr: ImmPointer[Byte, Self.origin]
    var nodes_ptr: ImmPointer[Node, Self.origin]
    var store_ptr: ImmPointer[_Store, Self.origin]
    var curr_idx: UInt32
    var remaining: UInt32

    @inline(.always)
    def __init__(
        out self,
        doc_ptr: ImmPointer[Byte, Self.origin],
        nodes_ptr: ImmPointer[Node, Self.origin],
        store_ptr: ImmPointer[_Store, Self.origin],
        curr_idx: UInt32,
        remaining: UInt32,
    ) __accesses(none Self.origin):
        self.doc_ptr = doc_ptr
        self.nodes_ptr = nodes_ptr
        self.store_ptr = store_ptr
        self.curr_idx = curr_idx
        self.remaining = remaining

    @inline(.always)
    def __iter__(self) -> Self __accesses(none Self.origin):
        return self

    @inline(.always)
    def __len__(self) -> Int __accesses(none Self.origin):
        return Int(self.remaining)

    @inline(.always)
    def __has_next__(self) -> Bool __accesses(none Self.origin):
        return self.curr_idx != NO_NODE

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Self.Element:
        if self.curr_idx == NO_NODE:
            raise StopIteration()
        var idx = self.curr_idx
        self.curr_idx = self.nodes_ptr[unsafe_offset=Int(idx)].next_sibling
        self.remaining -= 1
        return Json[Self.origin, Self.mode](
            self.doc_ptr, self.nodes_ptr, self.store_ptr, idx
        )


struct JsonItemIter[
    origin: ImmOrigin,
    mode: Mode = .strict,
](
    Iterable,
    Iterator,
    Sized,
    TrivialRegisterPassable,
):
    """Iterator yielding `(String, Json)` pairs of a JSON object in document order.
    """

    comptime Element = Tuple[String, Json[Self.origin, Self.mode]]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self

    var inner: JsonIter[Self.origin, Self.mode]

    @inline(.always)
    def __init__(
        out self, inner: JsonIter[Self.origin, Self.mode]
    ) __accesses(none Self.origin):
        self.inner = inner

    @inline(.always)
    def __iter__(self) -> Self __accesses(none Self.origin):
        return self

    @inline(.always)
    def __len__(self) -> Int __accesses(none Self.origin):
        return self.inner.__len__()

    @inline(.always)
    def __has_next__(self) -> Bool __accesses(none Self.origin):
        return self.inner.__has_next__()

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Self.Element:
        var v = self.inner.__next__()
        return (v.key(), v)


struct JsonKeyIter[
    origin: ImmOrigin,
    mode: Mode = .strict,
](
    Iterable,
    Iterator,
    Sized,
    TrivialRegisterPassable,
):
    """Iterator yielding decoded key `String`s of a JSON object."""

    comptime Element = String
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self

    var inner: JsonIter[Self.origin, Self.mode]

    @inline(.always)
    def __init__(
        out self, inner: JsonIter[Self.origin, Self.mode]
    ) __accesses(none Self.origin):
        self.inner = inner

    @inline(.always)
    def __iter__(self) -> Self __accesses(none Self.origin):
        return self

    @inline(.always)
    def __len__(self) -> Int __accesses(none Self.origin):
        return self.inner.__len__()

    @inline(.always)
    def __has_next__(self) -> Bool __accesses(none Self.origin):
        return self.inner.__has_next__()

    @inline(.always)
    def __next__(mut self) raises StopIteration -> String:
        var v = self.inner.__next__()
        return v.key()


struct JsonSpanItemIter[
    origin: ImmOrigin,
    mode: Mode = .strict,
](
    Iterable,
    Iterator,
    Sized,
    TrivialRegisterPassable,
):
    """Zero-allocation iterator yielding `(Optional[StringSpan], Json)` pairs.
    """

    comptime Element = Tuple[
        Optional[StringSpan[Self.origin]], Json[Self.origin, Self.mode]
    ]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self

    var inner: JsonIter[Self.origin, Self.mode]

    @inline(.always)
    def __init__(
        out self, inner: JsonIter[Self.origin, Self.mode]
    ) __accesses(none Self.origin):
        self.inner = inner

    @inline(.always)
    def __iter__(self) -> Self __accesses(none Self.origin):
        return self

    @inline(.always)
    def __len__(self) -> Int __accesses(none Self.origin):
        return self.inner.__len__()

    @inline(.always)
    def __has_next__(self) -> Bool __accesses(none Self.origin):
        return self.inner.__has_next__()

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Self.Element:
        var v = self.inner.__next__()
        return (v.key_span(), v)


struct JsonStrItemIter[origin: ImmOrigin](
    Iterable,
    Iterator,
    Sized,
    TrivialRegisterPassable,
):
    """Zero-allocation `Mode.eager` iterator yielding `(StringSpan, Json)` pairs.
    """

    comptime Element = Tuple[
        StringSpan[Self.origin], Json[Self.origin, Mode.eager]
    ]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self

    var inner: JsonIter[Self.origin, Mode.eager]

    @inline(.always)
    def __init__(
        out self, inner: JsonIter[Self.origin, Mode.eager]
    ) __accesses(none Self.origin):
        self.inner = inner

    @inline(.always)
    def __iter__(self) -> Self __accesses(none Self.origin):
        return self

    @inline(.always)
    def __len__(self) -> Int __accesses(none Self.origin):
        return self.inner.__len__()

    @inline(.always)
    def __has_next__(self) -> Bool __accesses(none Self.origin):
        return self.inner.__has_next__()

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Self.Element:
        var v = self.inner.__next__()
        return (v.key_str(), v)


# --- Core 32-byte Json View ---


struct Json[
    origin: ImmOrigin,
    mode: Mode = .strict,
](
    Boolable,
    Iterable,
    Sized,
    TrivialRegisterPassable,
    Writable,
):
    """Lightweight 32-byte view over a parsed JSON value on the flat tape.

    Offers both ergonomic checked access (`doc["a"][0].take[T]()`, `get`, `in`)
    and zero-overhead fast casts (`doc["a"][Kind.integer]`, `doc["s"][Kind.str]`).
    Missing lookups propagate safely as `KindTag.missing`.
    """

    comptime Element = Self
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = JsonIter[Self.origin, Self.mode]

    var doc_ptr: ImmPointer[Byte, Self.origin]
    var nodes_ptr: ImmPointer[Node, Self.origin]
    var store_ptr: ImmPointer[_Store, Self.origin]
    var node_idx: UInt32

    @inline(.always)
    def __init__(
        out self,
        doc_ptr: ImmPointer[Byte, Self.origin],
        nodes_ptr: ImmPointer[Node, Self.origin],
        store_ptr: ImmPointer[_Store, Self.origin],
        node_idx: UInt32,
    ) __accesses(none Self.origin):
        self.doc_ptr = doc_ptr
        self.nodes_ptr = nodes_ptr
        self.store_ptr = store_ptr
        self.node_idx = node_idx

    @inline(.always)
    def _missing(self) -> Self __accesses(none Self.origin):
        return Self(self.doc_ptr, self.nodes_ptr, self.store_ptr, NO_NODE)

    @inline(.always)
    def _node(self) -> ref[self.nodes_ptr.origin] Node:
        return self.nodes_ptr[unsafe_offset=Int(self.node_idx)]

    @inline(.always)
    def _raw_bytes(self) -> ImmSpan[Byte, Self.origin]:
        ref n = self._node()
        return ImmSpan[Byte, Self.origin](
            unsafe_ptr=self.doc_ptr.unsafe_offset(Int(n.start)),
            length=Int(n.len),
        )

    # --- Inspection ---

    @inline(.always)
    def is_missing(self) -> Bool __accesses(none Self.origin):
        return self.node_idx == NO_NODE

    @inline(.always)
    def is_null(self) -> Bool:
        return not self.is_missing() and self._node().kind == NodeKind.null

    @inline(.always)
    def __bool__(self) -> Bool __accesses(none Self.origin):
        return self.node_idx != NO_NODE

    @inline(.always)
    def kind(self) -> KindTag:
        if self.node_idx == NO_NODE:
            return .missing
        match self._node().kind:
            case .null:
                return .null
            case .boolean:
                return .boolean
            case .integer:
                return .integer
            case .float:
                return .float
            case .string:
                return .string
            case .array:
                return .array
            case .object:
                return .object
            case _:
                return .missing

    @inline(.always)
    def is_kind[id: Int](self, k: _Kind[id]) -> Bool:
        return self.kind() == _Kind[id]()

    @inline(.always)
    def __len__(self) -> Int:
        if self.node_idx == NO_NODE:
            return 0
        ref n = self._node()
        if n.kind == NodeKind.object or n.kind == NodeKind.array:
            return Int(n.len)
        return 0

    # --- Navigation (O(1) lookup, missing-chain propagation) ---

    @inline(.always)
    def _find_key_idx(self, key: ImmSpan[Byte, _]) -> UInt32:
        if self.node_idx == NO_NODE:
            return NO_NODE
        if self._node().kind != NodeKind.object:
            return NO_NODE
        return self.store_ptr[].key_index.find_by_bytes(
            self.node_idx, key, self.nodes_ptr, self.doc_ptr
        )

    @inline(.always)
    def _find_index(self, index: Int) -> UInt32:
        if self.node_idx == NO_NODE:
            return NO_NODE
        ref n = self._node()
        if n.kind != NodeKind.array:
            return NO_NODE
        var count = Int(n.len)
        var i = index + count if index < 0 else index
        if i < 0 or i >= count:
            return NO_NODE
        if n.has_flag(NodeFlags.contiguous):
            return n.first_child + UInt32(i)
        if n.has_flag(NodeFlags.slotted):
            return self.store_ptr[].array_slots[Int(n.start) + i]
        var curr = n.first_child
        var rem = i
        while rem > 0:
            curr = self.nodes_ptr[unsafe_offset=Int(curr)].next_sibling
            rem -= 1
        return curr

    @inline(.always)
    def __getitem__(self, key: StringSpan) -> Self:
        return Self(
            self.doc_ptr,
            self.nodes_ptr,
            self.store_ptr,
            self._find_key_idx(key.as_bytes()),
        )

    @inline(.always)
    def __getitem__(self, index: Int) -> Self:
        return Self(
            self.doc_ptr,
            self.nodes_ptr,
            self.store_ptr,
            self._find_index(index),
        )

    @inline(.always)
    def get(self, key: StringSpan) -> Optional[Self]:
        var idx = self._find_key_idx(key.as_bytes())
        if idx == NO_NODE:
            return None
        return Self(self.doc_ptr, self.nodes_ptr, self.store_ptr, idx)

    @inline(.always)
    def get(self, index: Int) -> Optional[Self]:
        var idx = self._find_index(index)
        if idx == NO_NODE:
            return None
        return Self(self.doc_ptr, self.nodes_ptr, self.store_ptr, idx)

    @inline(.always)
    def __contains__(self, key: StringSpan) -> Bool:
        return self._find_key_idx(key.as_bytes()) != NO_NODE

    # --- Fast Unchecked Kind Casts (`val[Kind.integer]`, `val[Kind.str]`, ...) ---
    # WARNING: These methods call `abort()` on missing or mismatched types.
    # For untrusted input / web handlers, use the non-trapping `as_*` /
    # `try_as_*` / `string_span()` / `take[T]()` / `try_take[T]()` APIs below.

    @inline(.always)
    def _unchecked_int64(self) -> Int64:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.integer:
            abort("Json[Kind.integer]: value is missing or not an integer.")
        comptime if case .eager = Self.mode:
            return Int64(self._node().unpack_u64())
        return decode_int64_unchecked(self._raw_bytes())

    @inline(.always)
    def _unchecked_float64(self) -> Float64:
        if self.node_idx == NO_NODE:
            abort("Json[Kind.float]: value is missing.")
        ref n = self._node()
        if n.kind == NodeKind.float:
            comptime if case .eager = Self.mode:
                var bits = n.unpack_u64()
                return Pointer(to=bits).unsafe_bitcast[Float64]()[]
            return decode_float64_unchecked(self._raw_bytes())
        if n.kind == NodeKind.integer:
            comptime if case .eager = Self.mode:
                if n.has_flag(NodeFlags.is_unsigned):
                    return Float64(n.unpack_u64())
                return Float64(Int64(n.unpack_u64()))
            return Float64(decode_int64_unchecked(self._raw_bytes()))
        abort("Json[Kind.float]: value is not a number.")

    @inline(.always)
    def _unchecked_bool(self) -> Bool:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.boolean:
            abort("Json[Kind.boolean]: value is missing or not a boolean.")
        return self._node().has_flag(NodeFlags.bool_true)

    @inline(.always)
    def _unchecked_string(self) -> String:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.string:
            abort("Json[Kind.string]: value is missing or not a string.")
        comptime if case .eager = Self.mode:
            return String(StringSpan(unsafe_from_utf8=self._raw_bytes()))
        return decode_string_unchecked(self._raw_bytes(), self._node().flags)

    @inline(.always)
    def _unchecked_str(self) -> StringSpan[Self.origin]:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.string:
            abort("Json[Kind.str]: value is missing or not a string.")
        comptime if case .eager = Self.mode:
            return StringSpan[Self.origin](unsafe_from_utf8=self._raw_bytes())
        if self._node().has_flag(NodeFlags.has_escape):
            abort(
                "Json[Kind.str]: escaped lazy string cannot be borrowed"
                " zero-copy; use Mode.eager or Kind.string."
            )
        return StringSpan[Self.origin](unsafe_from_utf8=self._raw_bytes())

    @inline(.always)
    def __getitem__[
        id: Int
    ](self, k: _Kind[id]) -> KindPayload[id, Self.origin, Self.mode]:
        """Unchecked fast cast via compile-time `Kind` token (`val[Kind.integer]`, `val[Kind.str]`).

        WARNING: Calls `abort()` (terminating the process) if the value is
        missing, has a different JSON kind, or (for `Kind.str`) is an escaped
        lazy string. Do NOT call on unvalidated untrusted input without first
        checking `kind()`; prefer `as_*()`, `try_as_*()`, `string_span()`, or
        `take[T]()` / `try_take[T]()`.
        """
        comptime match id:
            case 0:
                if (
                    self.node_idx == NO_NODE
                    or self._node().kind != NodeKind.null
                ):
                    abort("Json[Kind.null]: value is not null.")
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](None)
            case 1:
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](
                    self._unchecked_bool()
                )
            case 2:
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](
                    Int(self._unchecked_int64())
                )
            case 3:
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](
                    self._unchecked_float64()
                )
            case 4:
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](
                    self._unchecked_string()
                )
            case 5:
                if (
                    self.node_idx == NO_NODE
                    or self._node().kind != NodeKind.array
                ):
                    abort("Json[Kind.array]: value is not an array.")
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](
                    JsonArray[Self.origin, Self.mode](self)
                )
            case 6:
                if (
                    self.node_idx == NO_NODE
                    or self._node().kind != NodeKind.object
                ):
                    abort("Json[Kind.object]: value is not an object.")
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](
                    JsonObject[Self.origin, Self.mode](self)
                )
            case 8:
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](
                    self._unchecked_str()
                )
            case _:
                return rebind_var[KindPayload[id, Self.origin, Self.mode]](None)

    # --- Zero-Copy String, Key & Streaming Helpers ---

    @inline(.always)
    def string_span(self) -> Optional[StringSpan[Self.origin]]:
        """Borrow string bytes zero-copy if contiguous (always succeeds for strings in `Mode.eager`).
        """
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.string:
            return None
        comptime if case .eager = Self.mode:
            return StringSpan[Self.origin](unsafe_from_utf8=self._raw_bytes())
        if self._node().has_flag(NodeFlags.has_escape):
            return None
        return StringSpan[Self.origin](unsafe_from_utf8=self._raw_bytes())

    @inline(.always)
    def as_str(
        self,
    ) -> StringSpan[Self.origin] where Self.mode == Mode.eager:
        """Zero-copy borrowed string span in `Mode.eager`.

        WARNING: Calls `abort()` if this view is missing or not a JSON string.
        Prefer `string_span()` or `try_as_str()` on untrusted input.
        """
        return self._unchecked_str()

    # --- Non-Trapping Checked Accessors (`as_*` -> `Optional`, `try_as_*` -> `Result`) ---

    @inline(.always)
    def as_bool(self) -> Optional[Bool]:
        """Return the boolean value, or `None` if missing or not a JSON boolean.
        """
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.boolean:
            return None
        return self._node().has_flag(NodeFlags.bool_true)

    @inline(.always)
    def as_int64(self) -> Optional[Int64]:
        """Return the signed 64-bit integer, or `None` on mismatch or overflow.
        """
        try:
            return self._take_int64()
        except:
            return None

    @inline(.always)
    def as_uint64(self) -> Optional[UInt64]:
        """Return the unsigned 64-bit integer, or `None` on mismatch or overflow.
        """
        try:
            return self._take_uint64()
        except:
            return None

    @inline(.always)
    def as_float64(self) -> Optional[Float64]:
        """Return the numeric value as `Float64`, or `None` on mismatch."""
        try:
            return self._take_float64()
        except:
            return None

    @inline(.always)
    def as_string(self) -> Optional[String]:
        """Return the decoded string, or `None` if missing, non-string, or invalid escape.
        """
        try:
            return self._take_string()
        except:
            return None

    @inline(.always)
    def as_array(self) -> Optional[JsonArray[Self.origin, Self.mode]]:
        """Return a `JsonArray` view, or `None` if missing or not a JSON array.
        """
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.array:
            return None
        return JsonArray[Self.origin, Self.mode](self)

    @inline(.always)
    def as_object(self) -> Optional[JsonObject[Self.origin, Self.mode]]:
        """Return a `JsonObject` view, or `None` if missing or not a JSON object.
        """
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.object:
            return None
        return JsonObject[Self.origin, Self.mode](self)

    @inline(.always)
    def try_as_bool(self) -> Result[Bool]:
        """Non-trapping `Result[Bool]` accessor."""
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.boolean:
            return .err(
                _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Expected JSON boolean.",
                )
            )
        return .ok(self._node().has_flag(NodeFlags.bool_true))

    @inline(.always)
    def try_as_int64(self) -> Result[Int64]:
        """Non-trapping `Result[Int64]` accessor."""
        try:
            return .ok(self._take_int64())
        except err:
            return .err(err^)

    @inline(.always)
    def try_as_uint64(self) -> Result[UInt64]:
        """Non-trapping `Result[UInt64]` accessor."""
        try:
            return .ok(self._take_uint64())
        except err:
            return .err(err^)

    @inline(.always)
    def try_as_float64(self) -> Result[Float64]:
        """Non-trapping `Result[Float64]` accessor."""
        try:
            return .ok(self._take_float64())
        except err:
            return .err(err^)

    @inline(.always)
    def try_as_string(self) -> Result[String]:
        """Non-trapping `Result[String]` accessor."""
        try:
            return .ok(self._take_string())
        except err:
            return .err(err^)

    @inline(.always)
    def try_as_str(self) -> Result[StringSpan[Self.origin]]:
        """Non-trapping zero-copy `Result[StringSpan]` accessor."""
        if case .some(sp) = self.string_span():
            return .ok(sp)
        return .err(
            _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                (
                    "Cannot borrow zero-copy StringSpan (missing, non-string,"
                    " or escaped lazy string)."
                ),
            )
        )

    def write_string_to(self, mut w: Some[Writer]) raises JsonError:
        """Stream decoded string directly to `w` without heap allocation."""
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.string:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                "Expected JSON string.",
            )
        comptime if case .eager = Self.mode:
            w.write_string(StringSpan(unsafe_from_utf8=self._raw_bytes()))
        else:
            comptime validate = Self.mode == Mode.trusted
            decode_string_to_writer[validate](
                self._raw_bytes(), self._node().flags, w
            )

    def key(self) -> String:
        """Return this object member's decoded key as an owned `String`."""
        if self.node_idx == NO_NODE:
            return String()
        ref n = self._node()
        var raw = Span(
            unsafe_ptr=self.doc_ptr.unsafe_offset(Int(n.key_start)),
            length=Int(n.key_len),
        )
        comptime if case .eager = Self.mode:
            return String(StringSpan(unsafe_from_utf8=raw))
        return decode_string_unchecked(raw, n.key_flags)

    @inline(.always)
    def key_span(self) -> Optional[StringSpan[Self.origin]]:
        """Borrow this member's key zero-copy if unescaped (always `Some` in `Mode.eager`).
        """
        if self.node_idx == NO_NODE:
            return None
        ref n = self._node()
        var raw = ImmSpan[Byte, Self.origin](
            unsafe_ptr=self.doc_ptr.unsafe_offset(Int(n.key_start)),
            length=Int(n.key_len),
        )
        comptime if case .eager = Self.mode:
            return StringSpan[Self.origin](unsafe_from_utf8=raw)
        if (n.key_flags & NodeFlags.has_escape) != 0:
            return None
        return StringSpan[Self.origin](unsafe_from_utf8=raw)

    @inline(.always)
    def key_str(
        self,
    ) -> StringSpan[Self.origin] where Self.mode == Mode.eager:
        """Zero-copy borrowed key span in `Mode.eager`."""
        ref n = self._node()
        return StringSpan[Self.origin](
            unsafe_from_utf8=ImmSpan[Byte, Self.origin](
                unsafe_ptr=self.doc_ptr.unsafe_offset(Int(n.key_start)),
                length=Int(n.key_len),
            )
        )

    # --- Iteration ---

    @inline(.always)
    def __iter__(self) -> JsonIter[Self.origin, Self.mode]:
        if self.node_idx == NO_NODE:
            return JsonIter[Self.origin, Self.mode](
                self.doc_ptr, self.nodes_ptr, self.store_ptr, NO_NODE, 0
            )
        ref n = self._node()
        if n.kind != NodeKind.array and n.kind != NodeKind.object:
            return JsonIter[Self.origin, Self.mode](
                self.doc_ptr, self.nodes_ptr, self.store_ptr, NO_NODE, 0
            )
        return JsonIter[Self.origin, Self.mode](
            self.doc_ptr, self.nodes_ptr, self.store_ptr, n.first_child, n.len
        )

    @inline(.always)
    def items(self) -> JsonItemIter[Self.origin, Self.mode]:
        return JsonItemIter[Self.origin, Self.mode](self.__iter__())

    @inline(.always)
    def keys(self) -> JsonKeyIter[Self.origin, Self.mode]:
        return JsonKeyIter[Self.origin, Self.mode](self.__iter__())

    @inline(.always)
    def items_span(self) -> JsonSpanItemIter[Self.origin, Self.mode]:
        return JsonSpanItemIter[Self.origin, Self.mode](self.__iter__())

    @inline(.always)
    def eager_items(
        self,
    ) -> JsonStrItemIter[Self.origin] where Self.mode == Mode.eager:
        return JsonStrItemIter[Self.origin](
            rebind[JsonIter[Self.origin, Mode.eager]](self.__iter__())
        )

    # --- Checked Extraction & Compile-Time Reflection (`take[T]()`) ---

    def _take_int64(self) raises JsonError -> Int64:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.integer:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                "Expected JSON integer.",
            )
        comptime if case .eager = Self.mode:
            if self._node().has_flag(NodeFlags.is_unsigned):
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "JSON integer overflows Int64.",
                    .range_overflow,
                )
            return Int64(self._node().unpack_u64())
        var r = decode_int64(self._raw_bytes())
        if not r.is_ok():
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                "JSON integer out of Int64 range.",
                .range_overflow,
            )
        return r.unsafe_take_value()

    def _take_uint64(self) raises JsonError -> UInt64:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.integer:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                "Expected JSON integer.",
            )
        comptime if case .eager = Self.mode:
            var raw = self._node().unpack_u64()
            if (
                not self._node().has_flag(NodeFlags.is_unsigned)
                and Int64(raw) < 0
            ):
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Negative JSON integer cannot convert to unsigned.",
                    .range_overflow,
                )
            return raw
        var r = decode_uint64(self._raw_bytes())
        if not r.is_ok():
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                "JSON integer out of UInt64 range.",
                .range_overflow,
            )
        return r.unsafe_take_value()

    def _take_float64(self) raises JsonError -> Float64:
        if self.node_idx == NO_NODE:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                "Expected JSON number.",
            )
        ref n = self._node()
        if n.kind == NodeKind.float:
            comptime if case .eager = Self.mode:
                var bits = n.unpack_u64()
                return Pointer(to=bits).unsafe_bitcast[Float64]()[]
            var r = decode_float64(self._raw_bytes())
            if not r.is_ok():
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Invalid JSON float.",
                )
            return r.unsafe_take_value()
        if n.kind == NodeKind.integer:
            comptime if case .eager = Self.mode:
                if n.has_flag(NodeFlags.is_unsigned):
                    return Float64(n.unpack_u64())
                return Float64(Int64(n.unpack_u64()))
            var ri = decode_int64(self._raw_bytes())
            if ri.is_ok():
                return Float64(ri.unsafe_take_value())
            var rf = decode_float64(self._raw_bytes())
            if rf.is_ok():
                return rf.unsafe_take_value()
        raise _format_leaf_error[Self.mode](
            self.doc_ptr, self.nodes_ptr, self.node_idx, "Expected JSON number."
        )

    def _take_string(self) raises JsonError -> String:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.string:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                "Expected JSON string.",
            )
        comptime if case .eager = Self.mode:
            return String(StringSpan(unsafe_from_utf8=self._raw_bytes()))
        comptime if case .trusted = Self.mode:
            var res = decode_string(self._raw_bytes(), self._node().flags)
            if res.is_err():
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    String(res^.unsafe_take_error()),
                    .syntax,
                )
            return res^.unsafe_take_value()
        return decode_string_unchecked(self._raw_bytes(), self._node().flags)

    def _take_struct[T: Movable & Deinitable](self) raises JsonError -> T:
        if self.node_idx == NO_NODE or self._node().kind != NodeKind.object:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                String(
                    t"Expected JSON object for struct '{reflect[T].name()}'."
                ),
            )

        comptime if _struct_deny_unknown[
            T
        ]() and not _struct_has_flattened_dict[T]():
            for child in self:
                if case .some(kspan) = child.key_span():
                    if not _struct_claims_key_bytes[T](kspan.as_bytes()):
                        raise _format_leaf_error[Self.mode](
                            self.doc_ptr,
                            self.nodes_ptr,
                            child.node_idx,
                            String(t"Unknown field '{kspan}'."),
                            .unknown_field,
                        )
                else:
                    var k = child.key()
                    if not _struct_claims_key_bytes[T](k.as_bytes()):
                        raise _format_leaf_error[Self.mode](
                            self.doc_ptr,
                            self.nodes_ptr,
                            child.node_idx,
                            String(t"Unknown field '{k}'."),
                            .unknown_field,
                        )

        comptime r = reflect[T]
        comptime nfields = r.field_count()
        comptime ftypes = r.field_types()

        var storage = MaybeUninit[T]()
        var struct_ptr = storage.unsafe_ptr()
        var init_count = 0

        try:
            comptime for fi in range(nfields):
                comptime FT = ftypes[fi]
                comptime assert conforms_to(FT, Movable & Deinitable)
                comptime FT_MD = downcast[FT, Movable & Deinitable]
                ref field_ref = r.field_ref[fi](struct_ptr[])
                var field_ptr = Pointer(to=field_ref).unsafe_bitcast[FT_MD]()

                comptime if _field_is_skipped[T, fi]():
                    _write_field_default[T, fi](field_ptr)
                elif _field_is_flattened[T, fi]():
                    comptime if reflect[FT].base_name() == "Dict":
                        comptime assert conforms_to(FT, Iterable)
                        comptime K = _DictKeyType[downcast[FT, Iterable]]
                        comptime V = _DictValType[downcast[FT, Iterable]]
                        comptime assert (
                            K == String
                        ), "Flattened Dict keys must be String"
                        comptime assert conforms_to(V, Copyable & Deinitable)
                        comptime VC = downcast[V, Copyable & Deinitable]
                        var extra = Dict[String, VC]()
                        for child in self:
                            var k = child.key()
                            if not _struct_claims_key_bytes[T](k.as_bytes()):
                                try:
                                    extra[k^] = child.take[VC]()
                                except err:
                                    raise _wrap_key_error(err, k)
                        field_ptr.unsafe_write(rebind_var[FT_MD](extra^))
                    else:
                        var nested = self._take_struct[FT_MD]()
                        field_ptr.unsafe_write(nested^)
                else:
                    comptime PRIMARY = _effective_field_name[T, fi]()
                    var primary_s: StaticString = materialize[PRIMARY]()
                    var found_idx = self._find_key_idx(primary_s.as_bytes())
                    comptime ALIAS_N = _field_alias_count[T, fi]()
                    comptime for ai in range(ALIAS_N):
                        if found_idx == NO_NODE:
                            comptime ALIAS = _field_alias_at[T, fi, ai]()
                            var alias_s: StaticString = materialize[ALIAS]()
                            found_idx = self._find_key_idx(alias_s.as_bytes())

                    if found_idx != NO_NODE:
                        var child_view = Self(
                            self.doc_ptr,
                            self.nodes_ptr,
                            self.store_ptr,
                            found_idx,
                        )
                        try:
                            var val = child_view.take[FT_MD]()
                            field_ptr.unsafe_write(val^)
                        except err:
                            raise _wrap_field_error(err, primary_s)
                    else:
                        comptime if _field_has_default_value[
                            T, fi
                        ]() or _field_has_default_init[T, fi]():
                            _write_field_default[T, fi](field_ptr)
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
                            comptime assert conforms_to(
                                Inner, Movable & Deinitable
                            )
                            var none_val = Optional[
                                downcast[Inner, Movable & Deinitable]
                            ](None)
                            field_ptr.unsafe_write(rebind_var[FT_MD](none_val^))
                        else:
                            raise _format_leaf_error[Self.mode](
                                self.doc_ptr,
                                self.nodes_ptr,
                                self.node_idx,
                                String(
                                    t"Missing required field '{primary_s}'."
                                ),
                                .missing_field,
                            )
                init_count += 1
        except err:
            _destroy_partial_struct(storage, init_count)
            storage^.unsafe_forget()
            raise err^

        return storage^.unsafe_assume_init()

    def _take_variant_typelist[
        Trait: type_of(AnyType),
        values: _MLIR.KGENParamListType[Trait],
        //,
        ts: TypeList[Trait=Trait, values],
    ](self) raises JsonError -> Variant[*ts]:
        comptime for i in range(ts.length):
            comptime Alt = ts[i]
            comptime assert conforms_to(Alt, Movable & Deinitable)
            try:
                var v = self.take[downcast[Alt, Movable & Deinitable]]()
                return Variant[*ts](rebind_var[Alt](v^))
            except:
                pass
        raise _format_leaf_error[Self.mode](
            self.doc_ptr,
            self.nodes_ptr,
            self.node_idx,
            "JSON value did not match any variant alternative.",
        )

    def take[T: Movable & Deinitable](self) raises JsonError -> T:
        """Checked typed extraction / reflection deserialization into `T`."""
        comptime r = reflect[T]
        comptime bname = r.base_name()

        comptime match T:
            case == Bool:
                if (
                    self.node_idx == NO_NODE
                    or self._node().kind != NodeKind.boolean
                ):
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "Expected JSON boolean.",
                    )
                return rebind_var[T](self._node().has_flag(NodeFlags.bool_true))
            case == Int:
                return rebind_var[T](Int(self._take_int64()))
            case == Int64:
                return rebind_var[T](self._take_int64())
            case == Int32:
                var v = self._take_int64()
                if v < -2147483648 or v > 2147483647:
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "JSON integer out of Int32 range.",
                        .range_overflow,
                    )
                return rebind_var[T](Int32(v))
            case == Int16:
                var v = self._take_int64()
                if v < -32768 or v > 32767:
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "JSON integer out of Int16 range.",
                        .range_overflow,
                    )
                return rebind_var[T](Int16(v))
            case == Int8:
                var v = self._take_int64()
                if v < -128 or v > 127:
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "JSON integer out of Int8 range.",
                        .range_overflow,
                    )
                return rebind_var[T](Int8(v))
            case == UInt:
                return rebind_var[T](UInt(self._take_uint64()))
            case == UInt64:
                return rebind_var[T](self._take_uint64())
            case == UInt32:
                var v = self._take_uint64()
                if v > 4294967295:
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "JSON integer out of UInt32 range.",
                        .range_overflow,
                    )
                return rebind_var[T](UInt32(v))
            case == UInt16:
                var v = self._take_uint64()
                if v > 65535:
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "JSON integer out of UInt16 range.",
                        .range_overflow,
                    )
                return rebind_var[T](UInt16(v))
            case == UInt8:
                var v = self._take_uint64()
                if v > 255:
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "JSON integer out of UInt8 range.",
                        .range_overflow,
                    )
                return rebind_var[T](UInt8(v))
            case == Float64:
                return rebind_var[T](self._take_float64())
            case == Float32:
                return rebind_var[T](Float32(self._take_float64()))
            case == String:
                var s = self._take_string()
                return rebind_var[T](s^)
            case == StringSpan[Self.origin]:
                guard case .some(sp) = self.string_span() else:
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        (
                            "Cannot borrow zero-copy StringSpan (missing,"
                            " non-string, or escaped lazy string)."
                        ),
                    )
                return rebind_var[T](sp)
            case _:
                pass

        comptime if conforms_to(T, JsonDeserializable):
            var dec = _TapeDecoder[Self.origin, Self.mode](
                self.doc_ptr, self.nodes_ptr, self.store_ptr, self.node_idx
            )
            return rebind_var[T](
                downcast[T, JsonDeserializable].from_json_decoder(dec)
            )

        comptime if bname == "Optional":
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
            if self.is_missing() or self.is_null():
                var none_val = Optional[InnerMD](None)
                return rebind_var[T](none_val^)
            var inner_val = self.take[InnerMD]()
            var some_val = Optional[InnerMD](inner_val^)
            return rebind_var[T](some_val^)
        elif bname == "List":
            if self.node_idx == NO_NODE or self._node().kind != NodeKind.array:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Expected JSON array.",
                )
            comptime assert conforms_to(T, IterableOwned)
            comptime RawElem = downcast[
                T, IterableOwned
            ].IteratorOwnedType.Element
            comptime assert conforms_to(RawElem, Movable & Deinitable)
            comptime Elem = downcast[RawElem, Movable & Deinitable]
            var out = List[Elem](capacity=len(self))
            var idx = 0
            for child in self:
                try:
                    out.append(child.take[Elem]())
                except err:
                    raise _wrap_index_error(err, idx)
                idx += 1
            return rebind_var[T](out^)
        elif bname == "Array":
            if self.node_idx == NO_NODE or self._node().kind != NodeKind.array:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Expected JSON array.",
                )
            comptime assert conforms_to(T, IterableOwned)
            comptime RawElem = downcast[
                T, IterableOwned
            ].IteratorOwnedType.Element
            comptime assert conforms_to(RawElem, Movable & Deinitable)
            comptime Elem = downcast[RawElem, Movable & Deinitable]
            comptime N = _static_len[T]()
            if len(self) != N:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    String(
                        t"Expected JSON array of length {N}, got {len(self)}."
                    ),
                )
            var storage = MaybeUninit[Array[Elem, N]]()
            var base_ptr = storage.unsafe_ptr().unsafe_bitcast[Elem]()
            var idx = 0
            try:
                for child in self:
                    try:
                        base_ptr.unsafe_offset(idx).unsafe_write(
                            child.take[Elem]()
                        )
                    except err:
                        raise _wrap_index_error(err, idx)
                    idx += 1
            except err:
                _destroy_partial_array(base_ptr, idx)
                storage^.unsafe_forget()
                raise err^
            return rebind_var[T](storage^.unsafe_assume_init())
        elif bname == "Set":
            if self.node_idx == NO_NODE or self._node().kind != NodeKind.array:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Expected JSON array for Set.",
                )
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
            var out = Set[Elem]()
            var idx = 0
            for child in self:
                try:
                    out.add(child.take[Elem]())
                except err:
                    raise _wrap_index_error(err, idx)
                idx += 1
            return rebind_var[T](out^)
        elif bname == "Dict":
            if self.node_idx == NO_NODE or self._node().kind != NodeKind.object:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Expected JSON object for Dict.",
                )
            comptime assert conforms_to(T, Iterable)
            comptime K = _DictKeyType[downcast[T, Iterable]]
            comptime V = _DictValType[downcast[T, Iterable]]
            comptime assert K == String, "JSON Dict keys must be String"
            comptime assert conforms_to(V, Copyable & Deinitable)
            comptime VC = downcast[V, Copyable & Deinitable]
            var out = Dict[String, VC]()
            for child in self:
                var k = child.key()
                try:
                    out[k^] = child.take[VC]()
                except err:
                    raise _wrap_key_error(err, k)
            return rebind_var[T](out^)
        elif conforms_to(T, __TupleLike):
            if self.node_idx == NO_NODE or self._node().kind != NodeKind.array:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "Expected JSON array for Tuple.",
                )
            comptime TupT = downcast[T, __TupleLike & Movable & Deinitable]
            comptime elts = TypeList[Trait=AnyType, TupT.__element_types]()
            if len(self) != elts.length:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    String(
                        t"Expected JSON array of length {elts.length}, got"
                        t" {len(self)}."
                    ),
                )
            var storage = MaybeUninit[TupT]()
            var tup_ptr = storage.unsafe_ptr()
            var init_count = 0
            var it = self.__iter__()
            try:
                comptime for i in range(elts.length):
                    comptime E = elts[i]
                    comptime assert conforms_to(E, Movable & Deinitable)
                    comptime EMD = downcast[E, Movable & Deinitable]
                    var child: Self
                    try:
                        child = it.__next__()
                    except:
                        raise _format_leaf_error[Self.mode](
                            self.doc_ptr,
                            self.nodes_ptr,
                            self.node_idx,
                            "Unexpected end of JSON array for Tuple.",
                        )
                    try:
                        var v = child.take[EMD]()
                        Pointer(to=tup_ptr[][i]).unsafe_bitcast[
                            EMD
                        ]().unsafe_write(v^)
                    except err:
                        raise _wrap_index_error(err, i)
                    init_count += 1
            except err:
                _destroy_partial_tuple(storage, init_count)
                storage^.unsafe_forget()
                raise err^
            return rebind_var[T](storage^.unsafe_assume_init())
        elif conforms_to(T, _VariantConstructible):
            comptime VC = downcast[T, _VariantConstructible]
            comptime ts = TypeList[Trait=AnyType, VC._variant_types]()
            var v = self._take_variant_typelist[ts]()
            return rebind_var[T](VC._from_variant(v^))
        elif _IsFieldlessEnum[T]:
            var s = self._take_string()
            comptime E = downcast[T, __Enum & Movable & Deinitable]
            comptime ncases = TypeList[Trait=AnyType, E._enum_case_types].length
            comptime for ci in range(ncases):
                comptime cname = _effective_case_name[E, ci]()
                if s == materialize[cname]():
                    comptime CaseT = TypeList[
                        Trait=AnyType, E._enum_case_types
                    ]()[ci]
                    comptime assert conforms_to(CaseT, Movable)
                    var empty = Tuple[]()
                    var u = _init_union_from_case_tuple[
                        downcast[T, __Union & Movable & Deinitable], ci
                    ](rebind_var[downcast[CaseT, Movable]](empty^))
                    return rebind_var[T](u^)
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.node_idx,
                String(t"Unknown enum variant '{s}'."),
            )
        elif conforms_to(T, __Union):
            comptime E = downcast[T, __Union & Movable & Deinitable]
            comptime assert _IsValidJsonUnion[E], "Unsupported __union for JSON"
            comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
            comptime tag_opt = _union_tag[T]()
            comptime content_opt = _union_content[T]()

            comptime if case .some(tag_key) = tag_opt:
                if (
                    self.node_idx == NO_NODE
                    or self._node().kind != NodeKind.object
                ):
                    raise _format_leaf_error[Self.mode](
                        self.doc_ptr,
                        self.nodes_ptr,
                        self.node_idx,
                        "Expected JSON object for tagged union.",
                    )
                var tag_val = self[materialize[tag_key]()].take[String]()
                comptime for ci in range(cases.length):
                    comptime cname = _effective_case_name[E, ci]()
                    if tag_val == materialize[cname]():
                        comptime CaseT = cases[ci]
                        comptime assert conforms_to(CaseT, Movable)
                        comptime CaseM = downcast[CaseT, Movable]
                        comptime elem_ts = TypeList[
                            Trait=AnyType,
                            downcast[CaseT, __TupleLike].__element_types,
                        ]()
                        comptime if elem_ts.length == 0:
                            var empty = Tuple[]()
                            return rebind_var[T](
                                _init_union_from_case_tuple[E, ci](
                                    rebind_var[CaseM](empty^)
                                )
                            )
                        elif case .some(content_key) = content_opt:
                            var cview = self[materialize[content_key]()]
                            comptime if elem_ts.length == 1:
                                comptime P = downcast[
                                    elem_ts[0], Movable & Deinitable
                                ]
                                var p = cview.take[P]()
                                var tup = (p^,)
                                return rebind_var[T](
                                    _init_union_from_case_tuple[E, ci](
                                        rebind_var[CaseM](tup^)
                                    )
                                )
                            else:
                                var tup = cview.take[
                                    downcast[CaseT, Movable & Deinitable]
                                ]()
                                return rebind_var[T](
                                    _init_union_from_case_tuple[E, ci](
                                        rebind_var[CaseM](tup^)
                                    )
                                )
                        else:
                            comptime if elem_ts.length == 1:
                                comptime P = downcast[
                                    elem_ts[0], Movable & Deinitable
                                ]
                                var p = self.take[P]()
                                var tup = (p^,)
                                return rebind_var[T](
                                    _init_union_from_case_tuple[E, ci](
                                        rebind_var[CaseM](tup^)
                                    )
                                )
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    String(t"Unknown union tag '{tag_val}'."),
                )
            else:
                # Untagged union: try each case in declaration order
                comptime for ci in range(cases.length):
                    comptime CaseT = cases[ci]
                    comptime assert conforms_to(CaseT, Movable)
                    comptime CaseM = downcast[CaseT, Movable]
                    comptime elem_ts = TypeList[
                        Trait=AnyType,
                        downcast[CaseT, __TupleLike].__element_types,
                    ]()
                    comptime if elem_ts.length == 0:
                        if self.kind() == KindTag.string:
                            comptime cname = _effective_case_name[E, ci]()
                            if self._take_string() == materialize[cname]():
                                var empty = Tuple[]()
                                return rebind_var[T](
                                    _init_union_from_case_tuple[E, ci](
                                        rebind_var[CaseM](empty^)
                                    )
                                )
                    elif elem_ts.length == 1:
                        comptime P = downcast[elem_ts[0], Movable & Deinitable]
                        try:
                            var p = self.take[P]()
                            var tup = (p^,)
                            return rebind_var[T](
                                _init_union_from_case_tuple[E, ci](
                                    rebind_var[CaseM](tup^)
                                )
                            )
                        except:
                            pass
                    else:
                        try:
                            var tup = self.take[
                                downcast[CaseT, Movable & Deinitable]
                            ]()
                            return rebind_var[T](
                                _init_union_from_case_tuple[E, ci](
                                    rebind_var[CaseM](tup^)
                                )
                            )
                        except:
                            pass
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.node_idx,
                    "JSON value did not match any union case.",
                )
        elif r.is_struct():
            return self._take_struct[T]()
        else:
            comptime assert (
                False
            ), t"Json.take: unsupported target type '{r.name()}'"

    def try_take[T: Movable & Deinitable](self) -> Result[T]:
        """Non-raising `take[T]()` returning `Result[T]`."""
        try:
            return .ok(self.take[T]())
        except err:
            return .err(err^)

    def take[
        *Ts: Movable & Deinitable
    ](self) raises JsonError -> Variant[*Ts] where Ts.length > 1:
        """Ad-hoc multi-type extraction returning `Variant[*Ts]`."""
        return self._take_variant_typelist[Ts]()

    def write_to(self, mut w: Some[Writer]):
        """Serialize this JSON view directly to compact RFC 8259 JSON."""
        comptime is_eager = Self.mode == Mode.eager
        _write_node_as_json[is_eager](
            self.doc_ptr, self.nodes_ptr, self.node_idx, w
        )

    def _write_to_hinted(self, mut w: Some[Writer], hint: Int):
        comptime is_eager = Self.mode == Mode.eager
        _write_node_as_json[is_eager](
            self.doc_ptr, self.nodes_ptr, self.node_idx, w, hint
        )

    def write_to_sink[
        S: ByteBufferSink
    ](self, mut sink: S, initial_hint: Int = 0):
        """Serialize this JSON view directly into any `ByteBufferSink` with zero heap allocs (depth <= 64).
        """
        comptime is_eager = Self.mode == Mode.eager
        _write_node_as_json_to_sink[is_eager](
            self.doc_ptr, self.nodes_ptr, self.node_idx, sink, initial_hint
        )


# --- Flat-Tape `JsonDecoder` Adapter (powers `JsonDeserializable` via `doc.take[T]()`) ---

comptime _TAPE_DEC_INLINE_STACK: Int = 64


struct _TapeDecoder[
    origin: ImmOrigin,
    mode: Mode = .strict,
](JsonDecoder, Movable):
    """`JsonDecoder` implementation over a parsed flat-tape `Json` node."""

    var doc_ptr: ImmPointer[Byte, Self.origin]
    var nodes_ptr: ImmPointer[Node, Self.origin]
    var store_ptr: ImmPointer[_Store, Self.origin]
    var curr_idx: UInt32
    var _inline_stack: Array[UInt32, _TAPE_DEC_INLINE_STACK]
    var _spill_stack: List[UInt32]
    var _stack_len: Int

    @inline(.always)
    def __init__(
        out self,
        doc_ptr: ImmPointer[Byte, Self.origin],
        nodes_ptr: ImmPointer[Node, Self.origin],
        store_ptr: ImmPointer[_Store, Self.origin],
        curr_idx: UInt32,
    ) __accesses(none Self.origin):
        self.doc_ptr = doc_ptr
        self.nodes_ptr = nodes_ptr
        self.store_ptr = store_ptr
        self.curr_idx = curr_idx
        self._inline_stack = Array[UInt32, _TAPE_DEC_INLINE_STACK](
            uninitialized=True
        )
        self._spill_stack = List[UInt32]()
        self._stack_len = 0

    @inline(.always)
    def _cur_view(self) -> Json[Self.origin, Self.mode]:
        return Json[Self.origin, Self.mode](
            self.doc_ptr, self.nodes_ptr, self.store_ptr, self.curr_idx
        )

    @inline(.always)
    def _push_parent(mut self, parent_idx: UInt32):
        if self._stack_len < _TAPE_DEC_INLINE_STACK:
            self._inline_stack[self._stack_len] = parent_idx
        else:
            self._spill_stack.append(parent_idx)
        self._stack_len += 1

    @inline(.always)
    def _pop_parent(mut self) -> UInt32:
        self._stack_len -= 1
        if self._stack_len < _TAPE_DEC_INLINE_STACK:
            return self._inline_stack[self._stack_len]
        return self._spill_stack.pop()

    @inline(.always)
    def peek_kind(mut self) raises JsonError -> KindTag:
        return self._cur_view().kind()

    @inline(.always)
    def is_null(mut self) raises JsonError -> Bool:
        return self._cur_view().is_null()

    @inline(.always)
    def read_null(mut self) raises JsonError:
        if not self._cur_view().is_null():
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.curr_idx,
                "Expected JSON null.",
            )

    @inline(.always)
    def read_bool(mut self) raises JsonError -> Bool:
        return self._cur_view().take[Bool]()

    @inline(.always)
    def read_int64(mut self) raises JsonError -> Int64:
        return self._cur_view()._take_int64()

    @inline(.always)
    def read_uint64(mut self) raises JsonError -> UInt64:
        return self._cur_view()._take_uint64()

    @inline(.always)
    def read_float64(mut self) raises JsonError -> Float64:
        return self._cur_view()._take_float64()

    @inline(.always)
    def read_string(mut self) raises JsonError -> String:
        return self._cur_view()._take_string()

    def read_string_into(
        mut self, dst: MutSpan[Byte, _]
    ) raises JsonError -> Int:
        var v = self._cur_view()
        if v.node_idx == NO_NODE or v._node().kind != NodeKind.string:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.curr_idx,
                "Expected JSON string.",
            )
        var raw = v._raw_bytes()
        var dst_cap = len(dst)
        var has_esc = False if Self.mode == Mode.eager else v._node().has_flag(
            NodeFlags.has_escape
        )
        if not has_esc:
            var n = len(raw)
            if n > dst_cap:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.curr_idx,
                    "JSON string exceeds destination buffer capacity.",
                    .range_overflow,
                )
            if n > 0:
                unsafe_memcpy(
                    dest=dst.unsafe_ptr(), src=raw.unsafe_ptr(), count=n
                )
            return n
        if len(raw) <= dst_cap:
            var err_msg: StaticString = ""
            var written = _decode_string_to_buf_impl[Self.mode == Mode.trusted](
                raw, NodeFlags.has_escape, dst.unsafe_ptr(), err_msg
            )
            if written < 0:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.curr_idx,
                    String(err_msg),
                    .syntax,
                )
            return written
        if len(raw) <= 512:
            var scratch = Array[Byte, 512](uninitialized=True)
            var err_msg: StaticString = ""
            var written = _decode_string_to_buf_impl[Self.mode == Mode.trusted](
                raw, NodeFlags.has_escape, scratch.unsafe_ptr(), err_msg
            )
            if written < 0:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.curr_idx,
                    String(err_msg),
                    .syntax,
                )
            if written > dst_cap:
                raise _format_leaf_error[Self.mode](
                    self.doc_ptr,
                    self.nodes_ptr,
                    self.curr_idx,
                    "JSON string exceeds destination buffer capacity.",
                    .range_overflow,
                )
            if written > 0:
                unsafe_memcpy(
                    dest=dst.unsafe_ptr(),
                    src=scratch.unsafe_ptr(),
                    count=written,
                )
            return written
        var decoded = v._take_string()
        var db = decoded.as_bytes()
        if len(db) > dst_cap:
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.curr_idx,
                "JSON string exceeds destination buffer capacity.",
                .range_overflow,
            )
        if len(db) > 0:
            unsafe_memcpy(
                dest=dst.unsafe_ptr(), src=db.unsafe_ptr(), count=len(db)
            )
        return len(db)

    @inline(.always)
    def skip_value(mut self) raises JsonError:
        pass

    @inline(.always)
    def enter_object(mut self) raises JsonError -> Bool:
        if (
            self.curr_idx == NO_NODE
            or self.nodes_ptr[unsafe_offset=Int(self.curr_idx)].kind
            != NodeKind.object
        ):
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.curr_idx,
                "Expected JSON object.",
            )
        var fc = self.nodes_ptr[unsafe_offset=Int(self.curr_idx)].first_child
        if fc == NO_NODE:
            return False
        self._push_parent(self.curr_idx)
        self.curr_idx = fc
        return True

    @inline(.always)
    def read_key(mut self) raises JsonError -> String:
        return self._cur_view().key()

    @inline(.always)
    def next_object_field(mut self) raises JsonError -> Bool:
        var nxt = self.nodes_ptr[unsafe_offset=Int(self.curr_idx)].next_sibling
        if nxt != NO_NODE:
            self.curr_idx = nxt
            return True
        if self._stack_len > 0:
            self.curr_idx = self._pop_parent()
        return False

    @inline(.always)
    def enter_array(mut self) raises JsonError -> Bool:
        if (
            self.curr_idx == NO_NODE
            or self.nodes_ptr[unsafe_offset=Int(self.curr_idx)].kind
            != NodeKind.array
        ):
            raise _format_leaf_error[Self.mode](
                self.doc_ptr,
                self.nodes_ptr,
                self.curr_idx,
                "Expected JSON array.",
            )
        var fc = self.nodes_ptr[unsafe_offset=Int(self.curr_idx)].first_child
        if fc == NO_NODE:
            return False
        self._push_parent(self.curr_idx)
        self.curr_idx = fc
        return True

    @inline(.always)
    def next_array_element(mut self) raises JsonError -> Bool:
        return self.next_object_field()

    @inline(.always)
    def read_value[V: Movable & Deinitable](mut self) raises JsonError -> V:
        return self._cur_view().take[V]()


# --- Typed Container Views ---


struct JsonObject[
    origin: ImmOrigin,
    mode: Mode = .strict,
](
    Iterable,
    Sized,
    TrivialRegisterPassable,
    Writable,
):
    """Typed wrapper over a JSON object node."""

    comptime Element = Json[Self.origin, Self.mode]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = JsonIter[Self.origin, Self.mode]

    var view: Json[Self.origin, Self.mode]

    @inline(.always)
    def __init__(
        out self, view: Json[Self.origin, Self.mode]
    ) __accesses(none Self.origin):
        self.view = view

    @inline(.always)
    def __getitem__(self, key: StringSpan) -> Json[Self.origin, Self.mode]:
        return self.view[key]

    @inline(.always)
    def get(self, key: StringSpan) -> Optional[Json[Self.origin, Self.mode]]:
        return self.view.get(key)

    @inline(.always)
    def __contains__(self, key: StringSpan) -> Bool:
        return key in self.view

    @inline(.always)
    def __len__(self) -> Int:
        return len(self.view)

    @inline(.always)
    def __iter__(self) -> JsonIter[Self.origin, Self.mode]:
        return self.view.__iter__()

    @inline(.always)
    def items(self) -> JsonItemIter[Self.origin, Self.mode]:
        return self.view.items()

    @inline(.always)
    def items_span(self) -> JsonSpanItemIter[Self.origin, Self.mode]:
        return self.view.items_span()

    @inline(.always)
    def eager_items(
        self,
    ) -> JsonStrItemIter[Self.origin] where Self.mode == Mode.eager:
        return self.view.eager_items()

    @inline(.always)
    def keys(self) -> JsonKeyIter[Self.origin, Self.mode]:
        return self.view.keys()

    def write_to(self, mut w: Some[Writer]):
        self.view.write_to(w)


struct JsonArray[
    origin: ImmOrigin,
    mode: Mode = .strict,
](
    Iterable,
    Sized,
    TrivialRegisterPassable,
    Writable,
):
    """Typed wrapper over a JSON array node with O(1) indexing."""

    comptime Element = Json[Self.origin, Self.mode]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = JsonIter[Self.origin, Self.mode]

    var view: Json[Self.origin, Self.mode]

    @inline(.always)
    def __init__(
        out self, view: Json[Self.origin, Self.mode]
    ) __accesses(none Self.origin):
        self.view = view

    @inline(.always)
    def __getitem__(self, index: Int) -> Json[Self.origin, Self.mode]:
        return self.view[index]

    @inline(.always)
    def get(self, index: Int) -> Optional[Json[Self.origin, Self.mode]]:
        return self.view.get(index)

    @inline(.always)
    def __len__(self) -> Int:
        return len(self.view)

    @inline(.always)
    def __iter__(self) -> JsonIter[Self.origin, Self.mode]:
        return self.view.__iter__()

    def write_to(self, mut w: Some[Writer]):
        self.view.write_to(w)
