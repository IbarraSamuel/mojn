"""Top-level JSON parsing entry points (`parse_json`, `try_parse_json`, `parse_json_file`)."""

from std.collections import Span
from std.os import PathLike as StdPathLike
from std.utils import Variant

from .mmap_file import MappedFile
from .mode import Mode
from .result import Result
from .tape.reader import parse_tape
from .types.document import JsonDocument
from .types.kind import KindTag, _Kind
from .types.store import _Store
from .types.view import (
    Json,
    JsonItemIter,
    JsonIter,
    JsonKeyIter,
    JsonSpanItemIter,
    JsonStrItemIter,
    KindPayload,
)


def try_parse_json[
    mode: Mode = Mode.Strict,
](data: Span[Byte, _]) -> Result[JsonDocument[mode, data.origin]] where (
    mode != Mode.Eager
):
    """Parse JSON bytes into a lazy `JsonDocument` borrowing `data`, returning `Result`.
    """
    comptime strict = mode != Mode.Trusted
    var tape_res = parse_tape[strict](data)
    if tape_res.is_err():
        return .Err(tape_res^.unsafe_take_error())
    var nodes, key_index, _, array_slots, root_idx = (
        tape_res^.unsafe_take_value().into_parts()
    )
    var store = _Store(key_index^, array_slots^)
    return .Ok(JsonDocument[mode, data.origin](data, nodes^, store^, root_idx))


def try_parse_json[
    mode: Mode,
](data: Span[Byte, _]) -> Result[
    JsonDocument[Mode.Eager, ImmUntrackedOrigin]
] where (mode == Mode.Eager):
    """Parse JSON bytes strictly and materialize an owned `Mode.Eager` document in one pass.
    """
    var tape_res = parse_tape[True, True](data)
    if tape_res.is_err():
        return .Err(tape_res^.unsafe_take_error())
    var nodes, key_index, arena, array_slots, root_idx = (
        tape_res^.unsafe_take_value().into_parts()
    )
    var store = _Store(key_index^, arena^, array_slots^)
    return .Ok(
        JsonDocument[Mode.Eager, ImmUntrackedOrigin](
            Span[Byte, ImmUntrackedOrigin](), nodes^, store^, root_idx
        )
    )


def try_parse_json[
    mode: Mode = Mode.Strict,
](src: StringSpan) -> Result[JsonDocument[mode, src.origin]] where (
    mode != Mode.Eager
):
    """Parse a JSON `StringSpan` into a lazy `JsonDocument` borrowing `src`."""
    return try_parse_json[mode](src.as_bytes())


def try_parse_json[
    mode: Mode,
](src: StringSpan) -> Result[
    JsonDocument[Mode.Eager, ImmUntrackedOrigin]
] where (mode == Mode.Eager):
    """Parse a JSON `StringSpan` strictly into an owned `Mode.Eager` document (works at `comptime`).
    """
    return try_parse_json[Mode.Eager](src.as_bytes())


@inline(.always)
def parse_json[
    mode: Mode = Mode.Strict,
](data: Span[Byte, _]) raises -> JsonDocument[mode, data.origin] where (
    mode != Mode.Eager
):
    """Parse RFC 8259 JSON bytes into a lazy `JsonDocument[mode]`."""
    return try_parse_json[mode](data).take()


@inline(.always)
def parse_json[
    mode: Mode,
](data: Span[Byte, _]) raises -> JsonDocument[
    Mode.Eager, ImmUntrackedOrigin
] where (mode == Mode.Eager):
    """Parse RFC 8259 JSON bytes strictly into an owned `JsonDocument[Mode.Eager]`.
    """
    return try_parse_json[Mode.Eager](data).take()


@inline(.always)
def parse_json[
    mode: Mode = Mode.Strict,
](src: StringSpan) raises -> JsonDocument[mode, src.origin] where (
    mode != Mode.Eager
):
    """Parse an RFC 8259 JSON string into a lazy `JsonDocument[mode]`."""
    return try_parse_json[mode](src.as_bytes()).take()


@inline(.always)
def parse_json[
    mode: Mode,
](src: StringSpan) raises -> JsonDocument[
    Mode.Eager, ImmUntrackedOrigin
] where (mode == Mode.Eager):
    """Parse an RFC 8259 JSON string strictly into an owned `JsonDocument[Mode.Eager]`.
    """
    return try_parse_json[Mode.Eager](src.as_bytes()).take()


struct JsonFile[mode: Mode = Mode.Strict](Boolable, Movable, Sized, Writable):
    """Owning handle pairing a memory-mapped JSON file with its parsed `JsonDocument`.

    `doc` is declared before `_file` so the tape drops before the mapping unmaps.
    In `Mode.Eager`, the file is unmapped immediately after materialization.
    """

    var doc: JsonDocument[Self.mode, ImmUntrackedOrigin]
    var _file: Optional[MappedFile]

    def __init__(
        out self,
        var doc: JsonDocument[Self.mode, ImmUntrackedOrigin],
        var file: Optional[MappedFile],
    ):
        self.doc = doc^
        self._file = file^

    @inline(.always)
    def root(ref self) -> Json[ImmOrigin(origin_of(self)), Self.mode]:
        var r = self.doc.root()
        return Json[ImmOrigin(origin_of(self)), Self.mode](
            r.doc_ptr.unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            r.nodes_ptr.unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            r.store_ptr.unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            r.node_idx,
        )

    @inline(.always)
    def kind(ref self) -> KindTag:
        return self.root().kind()

    @inline(.always)
    def __bool__(self) -> Bool:
        return Bool(self.doc)

    @inline(.always)
    def __len__(self) -> Int:
        return len(self.doc)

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
        Self.mode == Mode.Eager
    ):
        return self.root().eager_items()

    @inline(.always)
    def keys(ref self) -> JsonKeyIter[ImmOrigin(origin_of(self)), Self.mode]:
        return self.root().keys()

    @inline(.always)
    def take[T: Movable & Deinitable](ref self) raises -> T:
        return self.root().take[T]()

    @inline(.always)
    def try_take[T: Movable & Deinitable](ref self) -> Result[T]:
        return self.root().try_take[T]()

    @inline(.always)
    def take[
        *Ts: Movable & Deinitable
    ](ref self) raises -> Variant[*Ts] where Ts.length > 1:
        return self.root().take[*Ts]()

    def write_to(self, mut w: Some[Writer]):
        self.root().write_to(w)


def parse_json_file[
    mode: Mode = Mode.Strict, PathLike: StdPathLike = String
](path: PathLike) raises -> JsonFile[mode]:
    """Memory-map and parse a JSON file with zero copy (`Mode.Eager` unmaps immediately).
    """
    var mf = MappedFile(path)
    var raw = Span[Byte, ImmUntrackedOrigin](
        unsafe_ptr=mf.bytes()
        .unsafe_ptr()
        .unsafe_origin_cast[ImmUntrackedOrigin](),
        length=len(mf),
    )
    comptime if case .Eager = mode:
        var res = parse_tape[True, True](raw)
        if res.is_err():
            raise res^.unsafe_take_error()
        var nodes, key_index, arena, array_slots, root_idx = (
            res^.unsafe_take_value().into_parts()
        )
        var store = _Store(key_index^, arena^, array_slots^)
        var doc = JsonDocument[Mode.Eager, ImmUntrackedOrigin](
            Span[Byte, ImmUntrackedOrigin](), nodes^, store^, root_idx
        )
        mf.close()
        return JsonFile[mode](
            rebind_var[JsonDocument[mode, ImmUntrackedOrigin]](doc^),
            Optional[MappedFile](None),
        )
    else:
        comptime strict = mode != Mode.Trusted
        var res = parse_tape[strict](raw)
        if res.is_err():
            raise res^.unsafe_take_error()
        var nodes, key_index, _, array_slots, root_idx = (
            res^.unsafe_take_value().into_parts()
        )
        var store = _Store(key_index^, array_slots^)
        var doc = JsonDocument[mode, ImmUntrackedOrigin](
            raw, nodes^, store^, root_idx
        )
        return JsonFile[mode](doc^, Optional[MappedFile](mf^))
