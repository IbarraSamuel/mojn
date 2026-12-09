"""Standalone cross-`.mojoc` consumer smoke test (Gate 1 & Gate 6)."""

from std.collections import Array, List, Span
from std.memory import MutPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from mojn import (
    ByteBufferSink,
    CursorParser,
    JsonDecoder,
    JsonDeserializable,
    JsonError,
    JsonSerializable,
    JsonSerializer,
    Mode,
    ParseLimits,
    from_json,
    parse_json,
    to_json,
    write_json,
    write_json_to_sink,
)


struct _ConsumerSink(ByteBufferSink, Movable):
    var buf: List[Byte]
    var _len: Int

    def __init__(out self, capacity: Int = 128):
        var cap = max(capacity, 1)
        self.buf = List[Byte](capacity=cap)
        self.buf.resize(unsafe_uninit_length=self.buf.capacity())
        self._len = 0

    def as_str(ref self) -> StringSpan[origin_of(self.buf)]:
        return StringSpan(unsafe_from_utf8=Span(self.buf)[0 : self._len])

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


@fieldwise_init
struct _ConsumerToken(
    Copyable, Equatable, JsonDeserializable, JsonSerializable
):
    var value: Int64

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_i64(self.value * 2)

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        return Self(dec.read_int64() // 2)

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value


@fieldwise_init
struct _ConsumerPayload(Copyable, Equatable):
    var name: String
    var token: _ConsumerToken

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.token == other.token


def _assert_sink[S: ByteBufferSink]():
    pass


def test_mojoc_consumer_end_to_end() raises:
    # Verify localized `__extension String(ByteBufferSink)` survives `.mojoc` boundary!
    _assert_sink[String]()
    _assert_sink[_ConsumerSink]()

    var p = _ConsumerPayload("perno", _ConsumerToken(21))
    var s = String()
    write_json(p, s)
    assert_equal(s, '{"name":"perno","token":42}')

    var sink = _ConsumerSink(64)
    write_json_to_sink(p, sink)
    assert_equal(String(sink.as_str()), s)

    var back = from_json[_ConsumerPayload](s, limits=ParseLimits.web())
    assert_true(back == p)

    var doc = parse_json(s, limits=ParseLimits.web())
    assert_equal(doc["token"].as_int64().value(), Int64(42))
    assert_false(Bool(doc["missing"].as_int64()))
    assert_true(doc.take[_ConsumerPayload]() == p)

    var cp = CursorParser[Mode.strict]()
    var cur = cp.query_pointer(s, "/name", limits=ParseLimits.web())
    assert_equal(cur.read_string_span(), "perno")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
