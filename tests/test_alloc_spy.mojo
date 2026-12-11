"""Strict `alloc_spy == 0` steady-state verification for `mojn` hot paths (Gate 9).

Run via `pixi run test-alloc-spy` with `MOJN_REQUIRE_ALLOC_SPY=1` and
`DYLD_INSERT_LIBRARIES` (macOS) / `LD_PRELOAD` (Linux). Uses ZERO blanket
allocation exemptions.
"""

from std.collections import Array, List, Span
from std.memory import MutPointer, unsafe_memcpy
from std.testing import TestSuite, assert_equal, assert_true

from mojn import (
    ByteBufferSink,
    CursorParser,
    JsonDecoder,
    JsonDeserializable,
    JsonError,
    JsonSchemaOverride,
    JsonSerializable,
    JsonSerializer,
    Mode,
    OneOf,
    ParseLimits,
    from_json,
    json_attr,
    parse_json,
    write_json,
    write_json_schema,
    write_json_to_sink,
    write_raw_to_sink,
)
from support.alloc_spy_guard import AllocSpy


struct _ReusableSink(ByteBufferSink, Movable, Writer):
    """Pre-allocated reusable byte buffer modeling `perno.bytes.BytesMut`."""

    var buf: List[Byte]
    var _len: Int

    def __init__(out self, capacity: Int):
        var cap = max(capacity, 1)
        self.buf = List[Byte](capacity=cap)
        self.buf.resize(unsafe_uninit_length=self.buf.capacity())
        self._len = 0

    def clear(mut self):
        self._len = 0

    def byte_len(self) -> Int:
        return self._len

    def ensure_spare(mut self, min_spare: Int):
        var need = self._len + min_spare
        if len(self.buf) < need:
            self.buf.reserve(max(len(self.buf) * 2, need))
            self.buf.resize(unsafe_uninit_length=self.buf.capacity())

    def unsafe_spare_ptr(mut self) -> MutPointer[Byte, MutUntrackedOrigin]:
        return (
            self.buf.unsafe_ptr()
            .unsafe_offset(self._len)
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )

    def spare_cap(self) -> Int:
        return len(self.buf) - self._len

    def unsafe_advance(mut self, n: Int):
        self._len += n

    def write_string(mut self, string: StringSpan):
        var b = string.as_bytes()
        self.ensure_spare(len(b))
        if len(b) > 0:
            unsafe_memcpy(
                dest=self.buf.unsafe_ptr().unsafe_offset(self._len),
                src=b.unsafe_ptr(),
                count=len(b),
            )
            self._len += len(b)


@fieldwise_init
struct _ZeroAllocUuid(
    Copyable, JsonDeserializable, JsonSchemaOverride, JsonSerializable
):
    var raw: Array[Byte, 36]

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_str(StringSpan(unsafe_from_utf8=Span(self.raw)))

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        var buf = Array[Byte, 36](uninitialized=True)
        var n = dec.read_string_into(Span(buf))
        if n != 36:
            raise JsonError.type_mismatch("UUID must be 36 bytes.")
        return Self(buf^)

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(sink, '{"type":"string","format":"uuid"}')


@fieldwise_init
struct _ZeroAllocTree(Movable):
    var label: String
    var children: List[_ZeroAllocTree]


@fieldwise_init
struct _ZeroAllocResponse(Copyable):
    var id: Int64
    var ok: Bool
    var score: Float64
    var name: String  # <= 23 bytes -> inline SSO (0 heap allocs!)
    var uuid: _ZeroAllocUuid
    var counts: Array[Int, 4]


@fieldwise_init
struct _ZeroAllocRequest[origin: ImmOrigin](Copyable):
    var id: Int64
    var ok: Bool
    var score: Float64
    var name: String  # SSO <= 23B
    var route: StringSpan[Self.origin]
    var uuid: _ZeroAllocUuid
    var counts: Array[Int, 4]


def test_alloc_spy_sanity_detects_real_alloc() raises:
    var spy = AllocSpy()
    assert_true(spy.active)
    spy.reset()
    var probe = List[Byte](capacity=256)
    probe.append(Byte(1))
    var count = spy.count()
    _ = probe^
    assert_true(count >= 1)


def test_alloc_spy_zero_write_json_to_sink() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    var uuid_arr = Array[Byte, 36](fill=Byte(ord("a")))
    var resp = _ZeroAllocResponse(
        id=123456789,
        ok=True,
        score=98.625,
        name=String("alice"),
        uuid=_ZeroAllocUuid(uuid_arr^),
        counts=[1, 2, 3, 4],
    )
    var sink = _ReusableSink(4096)

    # Warmup
    write_json(resp, sink)
    sink.clear()
    write_json_to_sink(resp, sink)
    sink.clear()

    # Measured steady-state loop: 0 heap allocations!
    spy.reset()
    var total_bytes = 0
    for _ in range(100):
        sink.clear()
        write_json(resp, sink)
        total_bytes += sink.byte_len()
        sink.clear()
        write_json_to_sink(resp, sink)
        total_bytes += sink.byte_len()
    var allocs = spy.count()
    var thread_allocs = spy.thread_count()
    _ = sink^
    _ = resp^
    if allocs != 0 or thread_allocs != 0:
        spy.dump_recent()
    assert_true(total_bytes > 0)
    assert_equal(allocs, UInt64(0))
    assert_equal(thread_allocs, UInt64(0))


def test_alloc_spy_zero_dom_write_to_sink() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    var payload = (
        '{"users":[{"id":1,"name":"alice","tags":["a","b","c"]},'
        '{"id":2,"name":"bob","meta":{"active":true,"score":4.5}}]}'
    )
    var doc = parse_json[Mode.strict](payload)
    var sink = _ReusableSink(4096)

    # Warmup
    doc.write_to_sink(sink)
    sink.clear()

    # Measured steady-state DOM -> ByteBufferSink serialization: 0 heap allocs!
    spy.reset()
    var total_bytes = 0
    for _ in range(100):
        sink.clear()
        doc.write_to_sink(sink)
        total_bytes += sink.byte_len()
    var allocs = spy.count()
    var thread_allocs = spy.thread_count()
    _ = sink^
    _ = doc^
    if allocs != 0 or thread_allocs != 0:
        spy.dump_recent()
    assert_equal(total_bytes, 100 * len(payload.as_bytes()))
    assert_equal(allocs, UInt64(0))
    assert_equal(thread_allocs, UInt64(0))


def test_alloc_spy_zero_from_json_and_deep_skip() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    # Includes deeply nested unknown JSON (depth 30) to prove iterative skip_value
    # allocates 0 bytes on heap, plus StringSpan + SSO String + custom 36B UUID!
    var raw = String(
        '{"id":42,"ok":true,"score":3.14159,"name":"short_sso",'
        '"route":"/api/v1/items/99",'
        '"uuid":"550e8400-e29b-41d4-a716-446655440000",'
        '"unknown_nested":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[{"x":1}]]]]]]]]]]]]]]]]]]]]]]]]]]]]],'
        '"counts":[10,20,30,40]}'
    )
    var raw_bytes = raw.as_bytes()
    var limits = ParseLimits.web()

    # Warmup
    var warm = from_json[_ZeroAllocRequest[origin_of(raw)]](
        raw_bytes, limits=limits
    )
    assert_equal(warm.id, 42)
    assert_equal(warm.route, "/api/v1/items/99")

    # Measured steady-state loop: 0 heap allocations!
    spy.reset()
    var sum_ids: Int64 = 0
    for _ in range(100):
        var req = from_json[_ZeroAllocRequest[origin_of(raw)]](
            raw_bytes, limits=limits
        )
        sum_ids += req.id + Int64(req.counts[3])
    var allocs = spy.count()
    var thread_allocs = spy.thread_count()
    _ = raw^
    if allocs != 0 or thread_allocs != 0:
        spy.dump_recent()
    assert_equal(sum_ids, Int64(100 * 82))
    assert_equal(allocs, UInt64(0))
    assert_equal(thread_allocs, UInt64(0))


def test_alloc_spy_zero_reused_cursor_parser() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    var payload = String(
        '{"header":{"version":3,"trace":"abc-123"},'
        '"skipped":{"a":[[1,2,3],{"b":[4,5,6]}]},'
        '"items":[{"id":10,"label":"first"},{"id":20,"label":"second"}]}'
    )
    var payload_bytes = payload.as_bytes()
    var parser = CursorParser[Mode.strict](capacity=256)
    var limits = ParseLimits.web()

    # Warmup Stage-1 workspace buffers
    var warm = parser.query_pointer(
        payload_bytes, "/items/1/label", limits=limits
    )
    assert_equal(warm.read_string_span(), "second")

    # Measured steady-state loop: 0 heap allocations!
    spy.reset()
    var total_len = 0
    for _ in range(100):
        var cur = parser.query_pointer(
            payload_bytes, "/items/1/label", limits=limits
        )
        total_len += cur.read_string_span().byte_length()
        var cur2 = parser.open(payload_bytes, limits=limits)
        assert_true(cur2.find_field("items"))
        assert_true(cur2.at_index(0))
        assert_true(cur2.find_field("id"))
        total_len += Int(cur2.read_int64())
    var allocs = spy.count()
    var thread_allocs = spy.thread_count()
    _ = parser^
    _ = payload^
    if allocs != 0 or thread_allocs != 0:
        spy.dump_recent()
    assert_equal(total_len, 100 * (6 + 10))
    assert_equal(allocs, UInt64(0))
    assert_equal(thread_allocs, UInt64(0))


def test_alloc_spy_zero_write_json_schema() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    var sink = _ReusableSink(4096)

    # Warmup (acyclic + custom JsonSchemaOverride + cyclic tree)
    write_json_schema[_ZeroAllocResponse](sink)
    sink.clear()
    write_json_schema[_ZeroAllocTree](sink)
    sink.clear()

    # Measured steady-state loop: 0 heap allocations for BOTH acyclic & cyclic schemas!
    spy.reset()
    var total_bytes = 0
    for _ in range(50):
        sink.clear()
        write_json_schema[_ZeroAllocResponse](sink)
        total_bytes += sink.byte_len()
        sink.clear()
        write_json_schema[_ZeroAllocTree](sink)
        total_bytes += sink.byte_len()
    var allocs = spy.count()
    var thread_allocs = spy.thread_count()
    _ = sink^
    if allocs != 0 or thread_allocs != 0:
        spy.dump_recent()
    assert_true(total_bytes > 0)
    assert_equal(allocs, UInt64(0))
    assert_equal(thread_allocs, UInt64(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
