"""Standalone cross-`.mojoc` consumer smoke test (Gate 1 & Gate 6)."""

from std.collections import Array, List, Span
from std.memory import MutPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from mojn import (
    ByteBufferSink,
    CaseStyle,
    CursorParser,
    JsonDecoder,
    JsonDeserializable,
    JsonError,
    JsonSchemaOverride,
    JsonSerializable,
    JsonSerializer,
    Mode,
    ParseLimits,
    from_json,
    json_attr,
    json_schema,
    parse_json,
    to_json,
    write_json,
    write_json_schema,
    write_json_to_sink,
    write_raw_to_sink,
)
from mojn.meta import (
    effective_field_name,
    field_is_required,
    struct_deny_unknown,
    type_rename_all,
)


struct _ConsumerSink(ByteBufferSink, Movable):
    var buf: List[Byte]
    var _len: Int

    def __init__(out self, capacity: Int = 128):
        var cap = max(capacity, 1)
        self.buf = List[Byte](capacity=cap)
        self.buf.resize(unsafe_uninit_length=self.buf.capacity())
        self._len = 0

    def as_str(self) -> StringSpan[type_of(Span(self.buf)).origin]:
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
    Copyable,
    Equatable,
    JsonDeserializable,
    JsonSchemaOverride,
    JsonSerializable,
):
    var value: Int64

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_i64(self.value * 2)

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        return Self(dec.read_int64() // 2)

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(
            sink, '{"type":"integer","format":"int64","multipleOf":2}'
        )

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value


@fieldwise_init
struct _ConsumerInlineStr[N: Int](
    Copyable, Equatable, JsonSchemaOverride, JsonSerializable
):
    var text: String

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_str(self.text)

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(sink, '{"type":"string","maxLength":')
        write_json_to_sink(Self.N, sink)
        write_raw_to_sink(sink, "}")

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text


@__annotation(json_attr.camel_case, json_attr.deny_unknown_fields)
@fieldwise_init
struct _ConsumerSchemaDto(Copyable):
    var user_name: _ConsumerInlineStr[32]
    var api_token: _ConsumerToken
    var note: Optional[String]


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

    # Verify JSON Schema 2020-12, JsonSchemaOverride (incl. parameterized), and mojn.meta across `.mojoc`!
    var schema_str = json_schema[_ConsumerSchemaDto]()
    var schema_sink = _ConsumerSink(256)
    write_json_schema[_ConsumerSchemaDto](schema_sink)
    assert_equal(String(schema_sink.as_str()), schema_str)
    var sdoc = parse_json[Mode.strict](schema_str)
    assert_equal(
        sdoc["properties"]["userName"]["maxLength"].as_int64().value(),
        Int64(32),
    )
    assert_equal(
        sdoc["properties"]["apiToken"]["multipleOf"].as_int64().value(),
        Int64(2),
    )
    assert_false(sdoc["additionalProperties"].as_bool().value())
    assert_equal(len(sdoc["required"]), 2)
    assert_equal(type_rename_all[_ConsumerSchemaDto]().value(), CaseStyle.camel)
    assert_true(struct_deny_unknown[_ConsumerSchemaDto]())
    assert_equal(effective_field_name[_ConsumerSchemaDto, 0](), "userName")
    assert_true(field_is_required[_ConsumerSchemaDto, 0]())
    assert_false(field_is_required[_ConsumerSchemaDto, 2]())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
