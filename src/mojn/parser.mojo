"""Top-level JSON parsing entry points (`parse_json`, `try_parse_json`, `JsonParser`, `parse_json_file`)."""

from std.collections import ImmSpan, List
from std.os import PathLike as StdPathLike
from std.utils import Variant

from ._compat import rebind_var
from .error import JsonError
from .limits import ParseLimits
from .mmap_file import MappedFile
from .mode import Mode
from .padded import PaddedJson
from .result import Result
from .tape.reader import parse_tape, parse_tape_with_workspace
from .types.document import JsonDocument
from .types.kind import KindTag, _Kind
from .types.sink import ByteBufferSink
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
    mode: Mode = .strict,
    *,
    index_keys: Bool = True,
](
    data: ImmSpan[Byte, _],
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) -> Result[JsonDocument[mode, data.origin]] where (mode != Mode.eager):
    """Parse JSON bytes into a lazy `JsonDocument` borrowing `data`, returning `Result`.

    Pass `index_keys=False` to skip parse-time `KeyIndex` hashing for maximum
    parse throughput when wide-object random lookups are not needed.
    Pass `limits` to enforce runtime depth/byte/node limits, and optional
    `seed` (or `limits.hash_seed`) for deterministic simulation testing.
    """
    comptime strict = mode != Mode.trusted
    var eff = limits.with_seed(seed)
    var tape_res = parse_tape[strict, False, index_keys](data, eff)
    if tape_res.is_err():
        return .err(tape_res^.unsafe_take_error())
    var nodes, key_index, _, array_slots, root_idx = (
        tape_res^.unsafe_take_value().into_parts()
    )
    var store = _Store(key_index^, array_slots^)
    return .ok(JsonDocument[mode, data.origin](data, nodes^, store^, root_idx))


def try_parse_json[
    mode: Mode,
    *,
    index_keys: Bool = True,
](
    data: ImmSpan[Byte, _],
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) -> Result[JsonDocument[Mode.eager, ImmUntrackedOrigin]] where (
    mode == Mode.eager
):
    """Parse JSON bytes strictly and materialize an owned `Mode.eager` document in one pass.
    """
    var eff = limits.with_seed(seed)
    var tape_res = parse_tape[True, True, index_keys](data, eff)
    if tape_res.is_err():
        return .err(tape_res^.unsafe_take_error())
    var nodes, key_index, arena, array_slots, root_idx = (
        tape_res^.unsafe_take_value().into_parts()
    )
    var store = _Store(key_index^, arena^, array_slots^)
    return .ok(
        JsonDocument[Mode.eager, ImmUntrackedOrigin](
            ImmSpan[Byte, ImmUntrackedOrigin](), nodes^, store^, root_idx
        )
    )


def try_parse_json[
    mode: Mode = .strict,
    *,
    index_keys: Bool = True,
](
    src: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) -> Result[JsonDocument[mode, src.origin]] where (mode != Mode.eager):
    """Parse a JSON `StringSpan` into a lazy `JsonDocument` borrowing `src`."""
    return try_parse_json[mode, index_keys=index_keys](
        src.as_bytes(), limits=limits, seed=seed
    )


def try_parse_json[
    mode: Mode,
    *,
    index_keys: Bool = True,
](
    src: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) -> Result[JsonDocument[Mode.eager, ImmUntrackedOrigin]] where (
    mode == Mode.eager
):
    """Parse a JSON `StringSpan` strictly into an owned `Mode.eager` document (works at `comptime`).
    """
    return try_parse_json[Mode.eager, index_keys=index_keys](
        src.as_bytes(), limits=limits, seed=seed
    )


@inline(.always)
def parse_json[
    mode: Mode = .strict,
    *,
    index_keys: Bool = True,
](
    data: ImmSpan[Byte, _],
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) raises JsonError -> JsonDocument[mode, data.origin] where (
    mode != Mode.eager
):
    """Parse RFC 8259 JSON bytes into a lazy `JsonDocument[mode]`."""
    return try_parse_json[mode, index_keys=index_keys](
        data, limits=limits, seed=seed
    ).take()


@inline(.always)
def parse_json[
    mode: Mode,
    *,
    index_keys: Bool = True,
](
    data: ImmSpan[Byte, _],
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) raises JsonError -> JsonDocument[Mode.eager, ImmUntrackedOrigin] where (
    mode == Mode.eager
):
    """Parse RFC 8259 JSON bytes strictly into an owned `JsonDocument[Mode.eager]`.
    """
    return try_parse_json[Mode.eager, index_keys=index_keys](
        data, limits=limits, seed=seed
    ).take()


@inline(.always)
def parse_json[
    mode: Mode = .strict,
    *,
    index_keys: Bool = True,
](
    src: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) raises JsonError -> JsonDocument[mode, src.origin] where (mode != Mode.eager):
    """Parse an RFC 8259 JSON string into a lazy `JsonDocument[mode]`."""
    return try_parse_json[mode, index_keys=index_keys](
        src.as_bytes(), limits=limits, seed=seed
    ).take()


@inline(.always)
def parse_json[
    mode: Mode,
    *,
    index_keys: Bool = True,
](
    src: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) raises JsonError -> JsonDocument[Mode.eager, ImmUntrackedOrigin] where (
    mode == Mode.eager
):
    """Parse an RFC 8259 JSON string strictly into an owned `JsonDocument[Mode.eager]`.
    """
    return try_parse_json[Mode.eager, index_keys=index_keys](
        src.as_bytes(), limits=limits, seed=seed
    ).take()


struct JsonParser(Movable):
    """Reusable flat-tape JSON parser keeping Stage-1 structural buffers allocated across calls.

    Eliminates per-call `mmap`/`munmap` overhead for Stage-1 token buffers on
    repeated parses, and supports both `index_keys=False` (opt-in unindexed fast
    parse) and 64-byte-padded `PaddedJson` inputs.
    """

    var _positions: List[UInt32]
    var _backslashes: List[UInt32]

    def __init__(out self, capacity: Int = 0):
        self._positions = List[UInt32](capacity=capacity)
        self._backslashes = List[UInt32]()

    def parse[
        mode: Mode = .strict,
        *,
        index_keys: Bool = True,
    ](
        mut self,
        data: ImmSpan[Byte, _],
        *,
        limits: ParseLimits = ParseLimits(),
        seed: UInt64 = 0,
    ) raises JsonError -> JsonDocument[mode, data.origin] where (
        mode != Mode.eager
    ):
        comptime strict = mode != Mode.trusted
        var eff = limits.with_seed(seed)
        var tape = parse_tape_with_workspace[strict, False, index_keys, False](
            data, self._positions, self._backslashes, eff
        ).take()
        var nodes, key_index, _, array_slots, root_idx = tape^.into_parts()
        var store = _Store(key_index^, array_slots^)
        return JsonDocument[mode, data.origin](data, nodes^, store^, root_idx)

    def parse[
        mode: Mode,
        *,
        index_keys: Bool = True,
    ](
        mut self,
        data: ImmSpan[Byte, _],
        *,
        limits: ParseLimits = ParseLimits(),
        seed: UInt64 = 0,
    ) raises JsonError -> JsonDocument[Mode.eager, ImmUntrackedOrigin] where (
        mode == Mode.eager
    ):
        var eff = limits.with_seed(seed)
        var tape = parse_tape_with_workspace[True, True, index_keys, False](
            data, self._positions, self._backslashes, eff
        ).take()
        var nodes, key_index, arena, array_slots, root_idx = tape^.into_parts()
        var store = _Store(key_index^, arena^, array_slots^)
        return JsonDocument[Mode.eager, ImmUntrackedOrigin](
            ImmSpan[Byte, ImmUntrackedOrigin](), nodes^, store^, root_idx
        )

    def parse[
        mode: Mode = .strict,
        *,
        index_keys: Bool = True,
    ](
        mut self,
        src: StringSpan,
        *,
        limits: ParseLimits = ParseLimits(),
        seed: UInt64 = 0,
    ) raises JsonError -> JsonDocument[mode, src.origin] where (
        mode != Mode.eager
    ):
        return self.parse[mode, index_keys=index_keys](
            src.as_bytes(), limits=limits, seed=seed
        )

    def parse[
        mode: Mode,
        *,
        index_keys: Bool = True,
    ](
        mut self,
        src: StringSpan,
        *,
        limits: ParseLimits = ParseLimits(),
        seed: UInt64 = 0,
    ) raises JsonError -> JsonDocument[Mode.eager, ImmUntrackedOrigin] where (
        mode == Mode.eager
    ):
        return self.parse[Mode.eager, index_keys=index_keys](
            src.as_bytes(), limits=limits, seed=seed
        )

    def parse_padded[
        mode: Mode = .strict,
        *,
        index_keys: Bool = True,
    ](
        mut self,
        ref padded: PaddedJson,
        *,
        limits: ParseLimits = ParseLimits(),
        seed: UInt64 = 0,
    ) raises JsonError -> JsonDocument[
        mode, ImmOrigin(origin_of(padded))
    ] where (
        mode != Mode.eager
    ):
        comptime strict = mode != Mode.trusted
        var data = padded.as_bytes()
        var eff = limits.with_seed(seed)
        var tape = parse_tape_with_workspace[strict, False, index_keys, True](
            data, self._positions, self._backslashes, eff
        ).take()
        var nodes, key_index, _, array_slots, root_idx = tape^.into_parts()
        var store = _Store(key_index^, array_slots^)
        return JsonDocument[mode, ImmOrigin(origin_of(padded))](
            data, nodes^, store^, root_idx
        )

    def parse_padded[
        mode: Mode,
        *,
        index_keys: Bool = True,
    ](
        mut self,
        ref padded: PaddedJson,
        *,
        limits: ParseLimits = ParseLimits(),
        seed: UInt64 = 0,
    ) raises JsonError -> JsonDocument[Mode.eager, ImmUntrackedOrigin] where (
        mode == Mode.eager
    ):
        var data = padded.as_bytes()
        var eff = limits.with_seed(seed)
        var tape = parse_tape_with_workspace[True, True, index_keys, True](
            data, self._positions, self._backslashes, eff
        ).take()
        var nodes, key_index, arena, array_slots, root_idx = tape^.into_parts()
        var store = _Store(key_index^, arena^, array_slots^)
        return JsonDocument[Mode.eager, ImmUntrackedOrigin](
            ImmSpan[Byte, ImmUntrackedOrigin](), nodes^, store^, root_idx
        )


struct JsonFile[mode: Mode = Mode.strict](Boolable, Movable, Sized, Writable):
    """Owning handle pairing a memory-mapped JSON file with its parsed `JsonDocument`.

    `doc` is declared before `_file` so the tape drops before the mapping unmaps.
    In `Mode.eager`, the file is unmapped immediately after materialization.

    WARNING: Performs synchronous, blocking POSIX file I/O (`open`/`mmap`/`munmap`).
    Intended for CLI and batch workloads; do NOT call directly on async reactor /
    P-core worker threads.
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
        self.root().write_to(w)

    def write_to_sink[S: ByteBufferSink](self, mut sink: S):
        self.root().write_to_sink(sink)


def parse_json_file[
    mode: Mode = .strict, PathLike: StdPathLike = String
](
    path: PathLike,
    *,
    limits: ParseLimits = ParseLimits(),
    seed: UInt64 = 0,
) raises JsonError -> JsonFile[mode]:
    """Memory-map and parse a JSON file with zero copy (`Mode.eager` unmaps immediately).

    WARNING: Performs synchronous, blocking POSIX file I/O (`open`/`mmap`/`munmap`).
    Do NOT call directly on async reactor / P-core worker threads.
    """
    var mf = MappedFile(path)
    var eff = limits.with_seed(seed)
    # SAFETY: In lazy modes `mf` is moved into `JsonFile._file` and declared
    # after `doc`, so the mapping stays valid for the lifetime of `doc`.
    var raw = ImmSpan[Byte, ImmUntrackedOrigin](
        unsafe_ptr=mf.bytes()
        .unsafe_ptr()
        .unsafe_origin_cast[ImmUntrackedOrigin](),
        length=len(mf),
    )
    comptime if case .eager = mode:
        var res = parse_tape[True, True](raw, eff)
        if res.is_err():
            raise res^.unsafe_take_error()
        var nodes, key_index, arena, array_slots, root_idx = (
            res^.unsafe_take_value().into_parts()
        )
        var store = _Store(key_index^, arena^, array_slots^)
        var doc = JsonDocument[Mode.eager, ImmUntrackedOrigin](
            ImmSpan[Byte, ImmUntrackedOrigin](), nodes^, store^, root_idx
        )
        mf.close()
        return JsonFile[mode](
            rebind_var[JsonDocument[mode, ImmUntrackedOrigin]](doc^),
            Optional[MappedFile](None),
        )
    else:
        comptime strict = mode != Mode.trusted
        var res = parse_tape[strict](raw, eff)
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
