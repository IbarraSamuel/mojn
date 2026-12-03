"""Owning `JsonDocument` handle and single-pass `Mode.eager` materializer."""

from std.collections import ImmSpan, List, Span
from std.memory import ImmPointer, Pointer, unsafe_memcpy
from std.utils import Variant

from ..error import JsonError
from ..mode import Mode
from ..result import Result
from ..tape.decode import (
    decode_float64_unchecked,
    decode_int64,
    decode_string_to_buf_unchecked,
    decode_uint64,
)
from ..tape.key_index import KEY_ESCAPE_BIT
from ..tape.node import NO_NODE, Node, NodeFlags, NodeKind
from ..tape.reader import _ParsedTape
from .kind import KindTag, _Kind
from .store import _Store
from .view import (
    Json,
    JsonItemIter,
    JsonIter,
    JsonKeyIter,
    JsonSpanItemIter,
    JsonStrItemIter,
    KindPayload,
)


def _materialize_eager(
    data: ImmSpan[Byte, _], var tape: _ParsedTape
) -> JsonDocument[Mode.eager, ImmUntrackedOrigin]:
    """Single-pass materialization into owned arena & inline 64-bit scalar nodes.

    After this returns, the resulting `JsonDocument[Mode.eager]` has zero
    lifetime dependency on `data` and every string, key, integer, float, and
    array element is accessible in O(1).
    """
    var nodes, key_index, _, array_slots, root_idx = tape^.into_parts()

    var n_nodes = len(nodes)
    var n_ptr = nodes.unsafe_ptr()
    var src_ptr = data.unsafe_ptr()

    # Pass 1: upper-bound arena size for all keys + string values.
    var total_bytes = 0
    for i in range(n_nodes):
        ref node = n_ptr[unsafe_offset=i]
        total_bytes += Int(node.key_len)
        if node.kind == NodeKind.string:
            total_bytes += Int(node.len)

    # SAFETY: `arena` is written monotonically up to `arena_pos` and truncated
    # to `arena_pos` before being stored in `_Store`.
    var arena = List[Byte](unsafe_uninit_length=max(1, total_bytes))
    var arena_ptr = arena.unsafe_ptr()
    var arena_pos = 0

    # Pass 2: materialize keys, string values, and pack 64-bit numbers inline.
    for i in range(n_nodes):
        ref node = n_ptr[unsafe_offset=i]
        if node.key_len > 0:
            var k_raw = Span(
                unsafe_ptr=src_ptr.unsafe_offset(Int(node.key_start)),
                length=Int(node.key_len),
            )
            var dst_start = arena_pos
            var written = decode_string_to_buf_unchecked(
                k_raw, node.key_flags, arena_ptr.unsafe_offset(arena_pos)
            )
            node.key_start = UInt32(dst_start)
            node.key_len = UInt32(written)
            node.key_flags &= ~NodeFlags.has_escape
            node.key_tag = (
                arena_ptr[unsafe_offset=dst_start] if written > 0 else 0
            )
            arena_pos += written

        match node.kind:
            case .string:
                var s_raw = Span(
                    unsafe_ptr=src_ptr.unsafe_offset(Int(node.start)),
                    length=Int(node.len),
                )
                var dst_start = arena_pos
                var written = decode_string_to_buf_unchecked(
                    s_raw, node.flags, arena_ptr.unsafe_offset(arena_pos)
                )
                node.start = UInt32(dst_start)
                node.len = UInt32(written)
                node.flags &= ~NodeFlags.has_escape
                arena_pos += written
            case .integer:
                var raw = Span(
                    unsafe_ptr=src_ptr.unsafe_offset(Int(node.start)),
                    length=Int(node.len),
                )
                var ri = decode_int64(raw)
                if ri.is_ok():
                    node.pack_u64(UInt64(ri.unsafe_take_value()))
                else:
                    var ru = decode_uint64(raw)
                    if ru.is_ok():
                        node.pack_u64(ru.unsafe_take_value())
                        node.flags |= NodeFlags.is_unsigned
                    else:
                        # Very large integer outside 64-bit range -> promote to Float64
                        var fv = decode_float64_unchecked(raw)
                        var bits = Pointer(to=fv).unsafe_bitcast[UInt64]()[]
                        node.kind = NodeKind.float
                        node.pack_u64(bits)
            case .float:
                var raw = Span(
                    unsafe_ptr=src_ptr.unsafe_offset(Int(node.start)),
                    length=Int(node.len),
                )
                var fv = decode_float64_unchecked(raw)
                var bits = Pointer(to=fv).unsafe_bitcast[UInt64]()[]
                node.pack_u64(bits)
            case _:
                pass

    arena.resize(unsafe_uninit_length=arena_pos)

    # Clear escape bits in KeyIndex slots now that all keys are decoded in `arena`.
    var s_ptr = key_index.slots.unsafe_ptr()
    for i in range(len(key_index.slots)):
        var slot = s_ptr[unsafe_offset=i]
        if not slot.is_empty() and (slot.key_len_flags & KEY_ESCAPE_BIT) != 0:
            var new_len = n_ptr[unsafe_offset=Int(slot.node_idx)].key_len
            s_ptr[unsafe_offset=i].key_len_flags = new_len

    var store = _Store(key_index^, arena^, array_slots^)
    return JsonDocument[Mode.eager, ImmUntrackedOrigin](
        ImmSpan[Byte, ImmUntrackedOrigin](), nodes^, store^, root_idx
    )


struct JsonDocument[
    mode: Mode,
    origin: ImmOrigin = ImmUntrackedOrigin,
](Boolable, Movable, Sized, Writable):
    """Owning handle for a parsed JSON document.

    In lazy modes (`Mode.strict`, `Mode.trusted`), borrows the source byte span
    (`origin`). In `Mode.eager`, owns its materialized arena and inline scalar
    values with no source lifetime dependency.
    """

    var data: ImmSpan[Byte, Self.origin]
    var nodes: List[Node]
    var store: _Store
    var root_idx: UInt32

    def __init__(
        out self,
        data: ImmSpan[Byte, Self.origin],
        var nodes: List[Node],
        var store: _Store,
        root_idx: UInt32 = 0,
    ) __accesses(none Self.origin):
        self.data = data
        self.nodes = nodes^
        self.store = store^
        self.root_idx = root_idx

    @inline(.always)
    def root(ref self) -> Json[ImmOrigin(origin_of(self)), Self.mode]:
        """Return the root `Json` value view."""
        var doc_p: ImmPointer[Byte, ImmOrigin(origin_of(self))]
        comptime if case .eager = Self.mode:
            doc_p = (
                self.store.arena.unsafe_ptr()
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[ImmOrigin(origin_of(self))]()
            )
        else:
            doc_p = self.data.unsafe_ptr().unsafe_origin_cast[
                ImmOrigin(origin_of(self))
            ]()
        return Json[ImmOrigin(origin_of(self)), Self.mode](
            doc_p,
            self.nodes.unsafe_ptr()
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            Pointer(to=self.store)
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            self.root_idx,
        )

    @inline(.always)
    def kind(ref self) -> KindTag:
        return self.root().kind()

    @inline(.always)
    def __bool__(self) -> Bool:
        return self.root_idx != NO_NODE and len(self.nodes) > 0

    @inline(.always)
    def __getitem__(
        ref self, key: StringSpan
    ) -> Json[ImmOrigin(origin_of(self)), Self.mode]:
        return self.root()[key]

    @inline(.always)
    def __getitem__(
        ref self, index: Int
    ) -> Json[ImmOrigin(origin_of(self)), Self.mode]:
        return self.root()[index]

    @inline(.always)
    def __getitem__[
        id: Int
    ](ref self, k: _Kind[id]) -> KindPayload[
        id, ImmOrigin(origin_of(self)), Self.mode
    ]:
        return self.root()[k]

    @inline(.always)
    def get(
        ref self, key: StringSpan
    ) -> Optional[Json[ImmOrigin(origin_of(self)), Self.mode]]:
        return self.root().get(key)

    @inline(.always)
    def get(
        ref self, index: Int
    ) -> Optional[Json[ImmOrigin(origin_of(self)), Self.mode]]:
        return self.root().get(index)

    @inline(.always)
    def __contains__(ref self, key: StringSpan) -> Bool:
        return key in self.root()

    @inline(.always)
    def __len__(self) -> Int:
        ref n = self.nodes.unsafe_ptr()[unsafe_offset=Int(self.root_idx)]
        if n.kind == NodeKind.object or n.kind == NodeKind.array:
            return Int(n.len)
        return 0

    @inline(.always)
    def __iter__(ref self) -> JsonIter[ImmOrigin(origin_of(self)), Self.mode]:
        return self.root().__iter__()

    @inline(.always)
    def items(ref self) -> JsonItemIter[ImmOrigin(origin_of(self)), Self.mode]:
        return self.root().items()

    @inline(.always)
    def items_span(
        ref self,
    ) -> JsonSpanItemIter[ImmOrigin(origin_of(self)), Self.mode]:
        return self.root().items_span()

    @inline(.always)
    def eager_items(
        ref self,
    ) -> JsonStrItemIter[ImmOrigin(origin_of(self))] where (
        Self.mode == Mode.eager
    ):
        return self.root().eager_items()

    @inline(.always)
    def keys(ref self) -> JsonKeyIter[ImmOrigin(origin_of(self)), Self.mode]:
        return self.root().keys()

    @inline(.always)
    def take[T: Movable & Deinitable](ref self) raises JsonError -> T:
        return self.root().take[T]()

    @inline(.always)
    def try_take[T: Movable & Deinitable](ref self) -> Result[T]:
        return self.root().try_take[T]()

    @inline(.always)
    def take[
        *Ts: Movable & Deinitable
    ](ref self) raises JsonError -> Variant[*Ts] where Ts.length > 1:
        return self.root().take[*Ts]()

    def write_to(self, mut w: Some[Writer]):
        self.root()._write_to_hinted(w, max(256, len(self.nodes) * 16))

    def to_json(self) -> String:
        """Serialize this document directly into a pre-sized compact JSON `String`.
        """
        var out = String(capacity_bytes=max(256, len(self.nodes) * 16))
        self.write_to(out)
        return out^
