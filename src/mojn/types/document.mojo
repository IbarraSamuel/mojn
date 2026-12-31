"""Owning `JsonDocument` handle."""

from std.collections import ImmSpan, List
from std.memory import ImmPointer, Pointer
from std.utils import Variant

from ..error import JsonError
from ..mode import Mode
from ..result import Result
from ..tape.node import NO_NODE, Node, NodeKind
from .kind import KindTag, _Kind
from .sink import ByteBufferSink
from .store import _Store
from .view import (
    Json,
    JsonArray,
    JsonItemIter,
    JsonIter,
    JsonKeyIter,
    JsonObject,
    JsonSpanItemIter,
    JsonStrItemIter,
    KindPayload,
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

    def write_to_sink[S: ByteBufferSink](self, mut sink: S):
        """Serialize this document directly into any `ByteBufferSink`."""
        self.root().write_to_sink(sink, 0)

    @inline(.always)
    def as_bool(ref self) -> Optional[Bool]:
        return self.root().as_bool()

    @inline(.always)
    def as_int64(ref self) -> Optional[Int64]:
        return self.root().as_int64()

    @inline(.always)
    def as_uint64(ref self) -> Optional[UInt64]:
        return self.root().as_uint64()

    @inline(.always)
    def as_float64(ref self) -> Optional[Float64]:
        return self.root().as_float64()

    @inline(.always)
    def as_string(ref self) -> Optional[String]:
        return self.root().as_string()

    @inline(.always)
    def as_array(
        ref self,
    ) -> Optional[JsonArray[ImmOrigin(origin_of(self)), Self.mode]]:
        return self.root().as_array()

    @inline(.always)
    def as_object(
        ref self,
    ) -> Optional[JsonObject[ImmOrigin(origin_of(self)), Self.mode]]:
        return self.root().as_object()

    def to_json(self) -> String:
        """Serialize this document directly into a pre-sized compact JSON `String`.
        """
        var out = String(capacity_bytes=max(256, len(self.nodes) * 16))
        self.write_to(out)
        return out^
