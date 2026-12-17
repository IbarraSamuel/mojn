"""Comprehensive v0.3 hardening & feature tests (Gates 3-8)."""

from std.collections import Array, Dict, List, Span
from std.memory import MutPointer, Pointer, unsafe_memcpy
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from mojn import (
    DEFAULT_MAX_DEPTH,
    MAX_JSON_BYTES_HARD_LIMIT,
    WEB_DEFAULT_MAX_DEPTH,
    ByteBufferSink,
    CursorParser,
    JsonDecoder,
    JsonDeserializable,
    JsonError,
    JsonErrorKind,
    JsonParser,
    JsonSerializable,
    JsonSerializer,
    KindTag,
    Mode,
    OneOf,
    ParseLimits,
    Result,
    from_json,
    json_attr,
    open_cursor,
    parse_json,
    query_pointer,
    to_json,
    to_json_pretty,
    try_from_json,
    try_open_cursor,
    try_parse_json,
    write_json,
    write_json_pretty_to_sink,
    write_json_to_sink,
)
from mojn._compat import default_hash_seed
from mojn.tape.fmt_num import MAX_FLOAT_BYTES, format_float
from mojn.tape.key_index import (
    MAX_FAST_PROBE_LEN,
    KeyIndex,
    hash_raw_bytes_seeded,
    mix_parent_hash_seeded,
)
from mojn.tape.node import KeySeg, Node, NodeFlags, NodeKind
from mojn.tape.stage1 import build_stage1_into


# --- Test Helper Types ---


struct _TestByteSink(ByteBufferSink, Movable):
    """Pure `ByteBufferSink` (intentionally does NOT implement `Writer`)."""

    var buf: List[Byte]
    var _len: Int

    def __init__(out self, capacity: Int = 64):
        var cap = max(capacity, 1)
        self.buf = List[Byte](capacity=cap)
        self.buf.resize(unsafe_uninit_length=self.buf.capacity())
        self._len = 0

    def clear(mut self):
        self._len = 0

    def as_str(self) -> StringSpan[type_of(Span(self.buf)).origin]:
        return StringSpan(unsafe_from_utf8=Span(self.buf)[0 : self._len])

    def ensure_spare(mut self, min_spare: Int):
        var need = self._len + min_spare
        if len(self.buf) < need:
            var new_cap = max(len(self.buf) * 2, need)
            self.buf.reserve(new_cap)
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


struct _TestSinkWriter(ByteBufferSink, Movable, Writer):
    """Buffer implementing BOTH `ByteBufferSink` and `Writer`."""

    var buf: List[Byte]
    var _len: Int
    var writer_fallback_calls: Int

    def __init__(out self, capacity: Int = 64):
        var cap = max(capacity, 1)
        self.buf = List[Byte](capacity=cap)
        self.buf.resize(unsafe_uninit_length=self.buf.capacity())
        self._len = 0
        self.writer_fallback_calls = 0

    def as_str(self) -> StringSpan[type_of(Span(self.buf)).origin]:
        return StringSpan(unsafe_from_utf8=Span(self.buf)[0 : self._len])

    def ensure_spare(mut self, min_spare: Int):
        var need = self._len + min_spare
        if len(self.buf) < need:
            var new_cap = max(len(self.buf) * 2, need)
            self.buf.reserve(new_cap)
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
        self.writer_fallback_calls += 1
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
struct _CustomUuid(Copyable, Equatable, JsonDeserializable, JsonSerializable):
    """Custom 36-byte UUID codec using zero-alloc `read_string_into`."""

    var bytes: Array[Byte, 36]

    @staticmethod
    def from_str(s: StringSpan) -> Self:
        var arr = Array[Byte, 36](fill=Byte(0))
        var b = s.as_bytes()
        for i in range(min(36, len(b))):
            arr[i] = b[i]
        return Self(arr^)

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_str(StringSpan(unsafe_from_utf8=Span(self.bytes)))

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        var buf = Array[Byte, 36](uninitialized=True)
        var n = dec.read_string_into(Span(buf))
        if n != 36:
            raise JsonError.type_mismatch("UUID must be exactly 36 bytes.")
        return Self(buf^)

    def __eq__(self, other: Self) -> Bool:
        for i in range(36):
            if self.bytes[i] != other.bytes[i]:
                return False
        return True


@fieldwise_init
struct _CustomPair(Copyable, Equatable, JsonDeserializable, JsonSerializable):
    """Custom codec serializing as a 2-element JSON array `[a, b]`."""

    var a: Int64
    var b: String

    def write_json(self, mut out: Some[JsonSerializer]):
        out.begin_array()
        out.write_i64(self.a)
        out.write_comma()
        out.write_str(self.b)
        out.end_array()

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        if not dec.enter_array():
            raise JsonError.type_mismatch("Expected 2-element array.")
        var a = dec.read_int64()
        if not dec.next_array_element():
            raise JsonError.type_mismatch("Expected second element.")
        var b = dec.read_string()
        if dec.next_array_element():
            raise JsonError.type_mismatch("Too many elements in pair.")
        return Self(a, b^)

    def __eq__(self, other: Self) -> Bool:
        return self.a == other.a and self.b == other.b


@fieldwise_init
struct _CustomObjCodec(
    Copyable, Equatable, JsonDeserializable, JsonSerializable
):
    """Custom object codec testing `enter_object`, `read_key`, `next_object_field`, `read_value`.
    """

    var tag: String
    var nums: List[Int]

    def write_json(self, mut out: Some[JsonSerializer]):
        out.begin_object()
        out.write_key("t")
        out.write_str(self.tag)
        out.write_comma()
        out.write_key("n")
        out.write_value(self.nums)
        out.end_object()

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        var tag = String()
        var nums = List[Int]()
        if dec.enter_object():
            while True:
                var k = dec.read_key()
                if k == "t":
                    tag = dec.read_string()
                elif k == "n":
                    nums = dec.read_value[List[Int]]()
                else:
                    dec.skip_value()
                if not dec.next_object_field():
                    break
        return Self(tag^, nums^)

    def __eq__(self, other: Self) -> Bool:
        return self.tag == other.tag and self.nums == other.nums


@fieldwise_init
struct _Envelope(Copyable, Equatable):
    var id: _CustomUuid
    var pair: _CustomPair
    var obj: _CustomObjCodec

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.pair == other.pair
            and self.obj == other.obj
        )


@fieldwise_init
struct _SmallModel(Copyable, Equatable):
    var a: Int
    var b: String

    def __eq__(self, other: Self) -> Bool:
        return self.a == other.a and self.b == other.b


@fieldwise_init
struct _WideStruct20(Copyable, Equatable):
    """Struct with > 16 fields exercising unified non-unrolled general loop."""

    var f0: Int
    var f1: Int
    var f2: Int
    var f3: Int
    var f4: Int
    var f5: Int
    var f6: Int
    var f7: Int
    var f8: Int
    var f9: Int
    var f10: Int
    var f11: Int
    var f12: Int
    var f13: Int
    var f14: Int
    var f15: Int
    var f16: Int
    var f17: Int
    var f18: Int
    var f19: Int

    def __eq__(self, other: Self) -> Bool:
        return (
            self.f0 == other.f0
            and self.f5 == other.f5
            and self.f10 == other.f10
            and self.f15 == other.f15
            and self.f19 == other.f19
        )


@fieldwise_init
struct _FlatParent(Copyable):
    var name: String

    @__annotation(json_attr.flatten)
    var extra: Dict[String, Int]


@fieldwise_init
struct _UnionHolder(Movable):
    var item: OneOf[Int, String, _SmallModel]


def _expect_err_kind[
    T: Movable & Deinitable
](var r: Result[T]) raises -> JsonErrorKind:
    if r.is_ok():
        _ = r^.unsafe_take_value()
        raise Error("Expected Result.err, got Result.ok")
    return r^.unsafe_take_error().kind


def _expect_err[T: Movable & Deinitable](var r: Result[T]) raises -> JsonError:
    if r.is_ok():
        _ = r^.unsafe_take_value()
        raise Error("Expected Result.err, got Result.ok")
    return r^.unsafe_take_error()


def _assert_sink[S: ByteBufferSink]():
    pass


# --- Gate 3: UTF-8 Scalar Fallback & Seeded HashDoS Defense ---


def test_stage1_non_avx2_scalar_utf8_fallback() raises:
    var positions = List[UInt32]()
    var backslashes = List[UInt32]()

    # >= 128B valid pure ASCII
    var ascii_json = String('{"msg":"')
    for _ in range(200):
        ascii_json += "a"
    ascii_json += '"}'
    var ab = ascii_json.as_bytes()
    var m1 = build_stage1_into[validate_utf8=True, force_scalar_utf8=True](
        ab.unsafe_ptr(), len(ab), positions, backslashes
    )
    assert_true(m1.utf8_valid)
    assert_false(m1.has_non_ascii)

    # >= 128B valid multi-byte UTF-8 (2B, 3B, 4B sequences)
    var utf8_json = String('{"msg":"')
    for _ in range(40):
        utf8_json += "café日本語🚀"
    utf8_json += '"}'
    var ub = utf8_json.as_bytes()
    var m2 = build_stage1_into[validate_utf8=True, force_scalar_utf8=True](
        ub.unsafe_ptr(), len(ub), positions, backslashes
    )
    assert_true(m2.utf8_valid)
    assert_true(m2.has_non_ascii)

    # >= 128B invalid UTF-8: lone continuation byte 0x80 at offset 100
    var bad1 = List[Byte](ascii_json.as_bytes())
    bad1[100] = Byte(0x80)
    var m3 = build_stage1_into[validate_utf8=True, force_scalar_utf8=True](
        bad1.unsafe_ptr(), len(bad1), positions, backslashes
    )
    assert_false(m3.utf8_valid)

    # >= 128B invalid UTF-8: UTF-8 encoded surrogate U+D800 (ED A0 80) in tail
    var bad2 = List[Byte](ascii_json.as_bytes())
    bad2[len(bad2) - 5] = Byte(0xED)
    bad2[len(bad2) - 4] = Byte(0xA0)
    bad2[len(bad2) - 3] = Byte(0x80)
    var m4 = build_stage1_into[validate_utf8=True, force_scalar_utf8=True](
        bad2.unsafe_ptr(), len(bad2), positions, backslashes
    )
    assert_false(m4.utf8_valid)

    # >= 128B invalid UTF-8: overlong 2-byte sequence (C0 AF)
    var bad3 = List[Byte](ascii_json.as_bytes())
    bad3[10] = Byte(0xC0)
    bad3[11] = Byte(0xAF)
    var m5 = build_stage1_into[validate_utf8=True, force_scalar_utf8=True](
        bad3.unsafe_ptr(), len(bad3), positions, backslashes
    )
    assert_false(m5.utf8_valid)


def test_hashdos_seed_and_siphash_upgrade() raises:
    # Default CSPRNG seed is non-zero and stable across calls.
    var s0 = default_hash_seed()
    var s1 = default_hash_seed()
    assert_true(s0 != 0)
    assert_equal(s0, s1)

    # Find 80 distinct keys that intentionally collide in bucket 0 under a
    # fixed WyHash seed (table cap 256 -> mask 0xFF) to prove automatic
    # upgrade to cryptographic SipHash-1-3!
    var fixed_seed: UInt64 = 0x1234_5678_9ABC_DEF0
    var parent_idx = UInt32(0)
    var colliding_keys = List[String]()
    var cand = 0
    while len(colliding_keys) < 80:
        var k = String("k") + String(cand)
        var kb = k.as_bytes()
        var kh = hash_raw_bytes_seeded(kb.unsafe_ptr(), len(kb), fixed_seed)
        var combined = mix_parent_hash_seeded(kh, parent_idx, fixed_seed)
        if (combined & UInt32(0xFF)) == UInt32(0):
            colliding_keys.append(k^)
        cand += 1

    # Build a JSON object containing those 80 colliding keys plus 20 normal keys
    # so table capacity reaches 256 (mask 0xFF) and linear probes > 64 trigger upgrade.
    var json_str = String("{")
    for i in range(len(colliding_keys)):
        if i > 0:
            json_str += ","
        json_str += '"' + colliding_keys[i] + '":' + String(i)
    for j in range(20):
        json_str += ',"norm_' + String(j) + '":' + String(1000 + j)
    json_str += "}"

    var doc = parse_json(json_str, seed=fixed_seed)
    assert_true(doc.store.key_index.use_siphash)
    # Every single colliding key must still resolve accurately under SipHash-1-3!
    for i in range(len(colliding_keys)):
        assert_equal(doc[colliding_keys[i]].take[Int](), i)
    for j in range(20):
        assert_equal(doc["norm_" + String(j)].take[Int](), 1000 + j)

    # Verify flatten & OneOf propagate limits and seed cleanly.
    var flat_json = '{"name":"ok","x":1,"y":2,"z":3}'
    var fp = from_json[_FlatParent](
        flat_json, limits=ParseLimits.web(hash_seed=fixed_seed)
    )
    assert_equal(fp.name, "ok")
    assert_equal(fp.extra["x"], 1)
    assert_equal(fp.extra["z"], 3)

    var uh = from_json[_UnionHolder](
        '{"item":{"a":7,"b":"hi"}}',
        limits=ParseLimits.web(max_depth=8, hash_seed=fixed_seed),
    )
    assert_true(uh.item.isa[_SmallModel]())
    assert_equal(uh.item[_SmallModel].a, 7)


# --- Gate 4: Fiber Stack Bounds, Dynamic Stage-1 Growth & ParseLimits ---


def test_parse_limits_depth_bytes_nodes_and_stage1_growth() raises:
    assert_equal(ParseLimits().effective_max_depth(), DEFAULT_MAX_DEPTH)
    assert_equal(ParseLimits.web().effective_max_depth(), WEB_DEFAULT_MAX_DEPTH)
    assert_equal(ParseLimits().effective_max_bytes(), MAX_JSON_BYTES_HARD_LIMIT)

    # 1. max_bytes enforcement across parse_json, from_json, open_cursor, CursorParser.
    var lim_bytes = ParseLimits(max_bytes=16)
    assert_true(
        _expect_err_kind(
            try_parse_json('{"a":123456789012345}', limits=lim_bytes)
        )
        == JsonErrorKind.limit_exceeded
    )
    assert_true(
        _expect_err_kind(
            try_from_json[_SmallModel](
                '{"a":1,"b":"0123456789abcdef"}', limits=lim_bytes
            )
        )
        == JsonErrorKind.limit_exceeded
    )
    assert_true(
        _expect_err_kind(
            try_open_cursor('{"a":123456789012345}', limits=lim_bytes)
        )
        == JsonErrorKind.limit_exceeded
    )

    # 2. max_nodes enforcement (including Stage-1 early rejection on dense `[[[[...`).
    var brackets = String()
    for _ in range(400):
        brackets += "["
    for _ in range(400):
        brackets += "]"
    var lim_nodes = ParseLimits(max_nodes=10)
    assert_true(
        _expect_err_kind(try_parse_json(brackets, limits=lim_nodes))
        == JsonErrorKind.limit_exceeded
    )

    # 3. Dynamic Stage-1 positions growth on dense valid JSON (> n // 4 tokens!).
    # `[0,1,2,3,...]` has ~0.5 tokens/byte (> 0.25 initial reserve), triggering `_grow_positions_buf`.
    var dense = String("[")
    for i in range(400):
        if i > 0:
            dense += ","
        dense += String(i % 10)
    dense += "]"
    var ddoc = parse_json(dense)
    assert_equal(len(ddoc), 400)
    assert_equal(ddoc[0].take[Int](), 0)
    assert_equal(ddoc[399].take[Int](), 9)

    # 4. Iterative `skip_value` in `from_json` handles deep unknown JSON (depth 200)
    #    in O(1) stack space, and rejects depth > max_depth!
    var deep_unknown = String('{"a":42,"skip":')
    for _ in range(200):
        deep_unknown += "["
    deep_unknown += "1"
    for _ in range(200):
        deep_unknown += "]"
    deep_unknown += ',"b":"ok"}'

    var sm = from_json[_SmallModel](
        deep_unknown, limits=ParseLimits(max_depth=256)
    )
    assert_equal(sm.a, 42)
    assert_equal(sm.b, "ok")

    assert_true(
        _expect_err_kind(
            try_from_json[_SmallModel](
                deep_unknown, limits=ParseLimits.web(max_depth=64)
            )
        )
        == JsonErrorKind.max_depth
    )

    # 5. Depth enforcement on parse_json (both <128B scalar path and >=128B Stage-1 path).
    var nested_small = String("[[[[[[[[1]]]]]]]]")  # depth 8
    assert_true(
        _expect_err_kind(
            try_parse_json(nested_small, limits=ParseLimits(max_depth=4))
        )
        == JsonErrorKind.max_depth
    )

    var nested_large = String()
    for _ in range(70):
        nested_large += "["
    nested_large += "1"
    for _ in range(70):
        nested_large += "]"
    assert_true(
        _expect_err_kind(try_parse_json(nested_large, limits=ParseLimits.web()))
        == JsonErrorKind.max_depth
    )


# --- Gate 5: Cursor Bracket Matching & Depth Hardening ---


def test_cursor_bracket_mismatch_and_depth_limits() raises:
    # Mismatched `{[}]` in skipped subtree MUST raise syntax error on both JsonCursor & CursorView!
    var bad_cases = List[String]()
    bad_cases.append('{"skip":{[}],"target":1}')
    bad_cases.append('{"skip":[{]},"target":1}')
    bad_cases.append('{"skip":{"a":[1,2}} ,"target":1}')

    var cp = CursorParser[Mode.strict]()
    for i in range(len(bad_cases)):
        var got_err_cur = False
        try:
            var cur = open_cursor(bad_cases[i])
            _ = cur.find_field("target")
        except err:
            got_err_cur = err.kind == JsonErrorKind.syntax
        assert_true(got_err_cur)

        var got_err_view = False
        try:
            var view = cp.open(bad_cases[i])
            _ = view.find_field("target")
        except err:
            got_err_view = err.kind == JsonErrorKind.syntax
        assert_true(got_err_view)

    # `skip_rest_of_object` seeing `]` and `skip_rest_of_array` seeing `}` MUST fail!
    var bad_rest_obj = False
    var cur_o = open_cursor('{"a":1,"b":2]')
    assert_true(cur_o.find_field("a"))
    assert_equal(cur_o.read_int64(), 1)
    try:
        cur_o.skip_rest_of_object()
    except err:
        bad_rest_obj = err.kind == JsonErrorKind.syntax
    assert_true(bad_rest_obj)

    var bad_rest_arr = False
    var cur_a = open_cursor("[1,2,3}")
    assert_true(cur_a.at_index(0))
    assert_equal(cur_a.read_int64(), 1)
    try:
        cur_a.skip_rest_of_array()
    except err:
        bad_rest_arr = err.kind == JsonErrorKind.syntax
    assert_true(bad_rest_arr)

    # Cursor `skip_value` respects `limits.max_depth`.
    var deep_skip = String('{"skip":')
    for _ in range(20):
        deep_skip += "["
    deep_skip += "1"
    for _ in range(20):
        deep_skip += "]"
    deep_skip += ',"target":99}'

    var got_depth_err = False
    try:
        var cur = open_cursor(deep_skip, limits=ParseLimits(max_depth=8))
        _ = cur.find_field("target")
    except err:
        got_depth_err = err.kind == JsonErrorKind.max_depth
    assert_true(got_depth_err)

    var ok_view = cp.open(deep_skip, limits=ParseLimits(max_depth=32))
    assert_true(ok_view.find_field("target"))
    assert_equal(ok_view.read_int64(), 99)


# --- Gate 6: `ByteBufferSink` & `__extension String(ByteBufferSink)` ---


def test_byte_buffer_sink_and_string_extension() raises:
    _assert_sink[String]()
    _assert_sink[_TestByteSink]()
    _assert_sink[_TestSinkWriter]()

    var m = _SmallModel(123, 'hello "sink"\nworld')

    # 1. Pure ByteBufferSink (not a Writer) via write_json_to_sink.
    var sink = _TestByteSink(16)
    write_json_to_sink(m, sink)
    assert_equal(
        String(sink.as_str()), '{"a":123,"b":"hello \\"sink\\"\\nworld"}'
    )

    # 2. Pretty print to pure ByteBufferSink.
    sink.clear()
    write_json_pretty_to_sink(m, sink, indent=2)
    assert_equal(String(sink.as_str()), to_json_pretty(m, indent=2))

    # 3. Type implementing BOTH ByteBufferSink and Writer takes zero-copy sink path
    #    (never calls `Writer.write_string`).
    var sw = _TestSinkWriter(16)
    write_json(m, sw)
    assert_equal(sw.writer_fallback_calls, 0)
    assert_equal(
        String(sw.as_str()), '{"a":123,"b":"hello \\"sink\\"\\nworld"}'
    )

    # 4. DOM serialization into ByteBufferSink (`JsonDocument.write_to_sink`).
    var doc = parse_json('{"k":[1,2,{"nested":true}]}')
    sink.clear()
    doc.write_to_sink(sink)
    assert_equal(String(sink.as_str()), '{"k":[1,2,{"nested":true}]}')

    # 5. Appending into existing SSO & static & heap String via `__extension String(ByteBufferSink)`.
    var s_sso = String("prefix:")
    write_json(m, s_sso)
    assert_equal(s_sso, 'prefix:{"a":123,"b":"hello \\"sink\\"\\nworld"}')

    var s_static = String("a very long static literal that is not inline SSO:")
    write_json(m, s_static)
    assert_true(s_static.startswith("a very long static literal"))
    assert_true(s_static.endswith('{"a":123,"b":"hello \\"sink\\"\\nworld"}'))


# --- Gate 7: Custom Codec Traits (`JsonSerializable` & `JsonDeserializable`) ---


def test_custom_codecs_direct_and_tape() raises:
    var nums = List[Int]()
    nums.append(10)
    nums.append(20)
    nums.append(30)
    var env = _Envelope(
        _CustomUuid.from_str("550e8400-e29b-41d4-a716-446655440000"),
        _CustomPair(99, "tag"),
        _CustomObjCodec("alpha", nums^),
    )

    var wire = to_json(env)
    assert_equal(
        wire,
        (
            '{"id":"550e8400-e29b-41d4-a716-446655440000",'
            '"pair":[99,"tag"],"obj":{"t":"alpha","n":[10,20,30]}}'
        ),
    )

    # Round-trip via direct `from_json[T]` (`_DirectReader` as `JsonDecoder`).
    var decoded_direct = from_json[_Envelope](wire)
    assert_true(decoded_direct == env)

    # Round-trip via flat-tape `parse_json(...).take[T]()` (`_TapeDecoder` as `JsonDecoder`).
    var doc_strict = parse_json[Mode.strict](wire)
    var decoded_tape = doc_strict.take[_Envelope]()
    assert_true(decoded_tape == env)

    var doc_eager = parse_json[Mode.eager](wire)
    var decoded_eager = doc_eager.take[_Envelope]()
    assert_true(decoded_eager == env)

    # Escaped UUID string decoded via `read_string_into` (overflow + escape path).
    var esc_uuid_json = '"\\u003550e8400-e29b-41d4-a716-446655440000"'
    var u1 = from_json[_CustomUuid](esc_uuid_json)
    assert_true(u1 == env.id)
    var u2 = parse_json(esc_uuid_json).take[_CustomUuid]()
    assert_true(u2 == env.id)


# --- Gate 8: Non-Trapping View Accessors, Float Buffer Contract, Diagnostics, Wide Struct ---


def test_non_trapping_accessors_diagnostics_and_wide_struct() raises:
    # 1. Non-trapping `as_*` and `try_as_*` on valid, mismatched, and missing nodes.
    var doc = parse_json(
        '{"b":true,"i":-42,"u":18446744073709551615,"f":3.5,'
        '"s":"plain","es":"a\\nb","arr":[1,2],"obj":{"x":1}}'
    )
    assert_equal(doc["b"].as_bool().value(), True)
    assert_false(Bool(doc["i"].as_bool()))
    assert_false(Bool(doc["missing"].as_bool()))

    assert_equal(doc["i"].as_int64().value(), -42)
    assert_false(Bool(doc["u"].as_int64()))  # overflow -> None (no abort!)
    assert_equal(doc["u"].as_uint64().value(), UInt64(18446744073709551615))
    assert_false(Bool(doc["i"].as_uint64()))  # negative -> None (no abort!)

    assert_equal(doc["f"].as_float64().value(), 3.5)
    assert_equal(doc["i"].as_float64().value(), -42.0)
    assert_false(Bool(doc["s"].as_float64()))

    assert_equal(doc["s"].as_string().value(), "plain")
    assert_equal(doc["es"].as_string().value(), "a\nb")
    assert_false(Bool(doc["i"].as_string()))

    assert_true(Bool(doc["arr"].as_array()))
    assert_false(Bool(doc["obj"].as_array()))
    assert_true(Bool(doc["obj"].as_object()))
    assert_false(Bool(doc["arr"].as_object()))

    assert_equal(doc["s"].try_as_str().take(), "plain")
    _ = _expect_err(doc["es"].try_as_str())  # escaped lazy -> Err (no abort!)
    _ = _expect_err(doc["missing"].try_as_int64())

    # 2. `format_float` worst-case 17-digit negative numbers fit safely in MAX_FLOAT_BYTES (40).
    assert_true(MAX_FLOAT_BYTES >= 40)
    var fbuf = Array[Byte, MAX_FLOAT_BYTES](fill=Byte(0))
    var n1 = format_float[.float64](
        Float64(-1.7976931348623157e308), fbuf.unsafe_ptr()
    )
    assert_true(n1 > 0 and n1 <= MAX_FLOAT_BYTES)
    var n2 = format_float[.float64](
        Float64(-2.2250738585072014e-308), fbuf.unsafe_ptr()
    )
    assert_true(n2 > 0 and n2 <= MAX_FLOAT_BYTES)

    # 3. Stage-1 `has_string_ctrl` reports actual line/column (NOT 1:1!).
    var ctrl_json = String(
        '{\n  "pad1": "01234567890123456789012345678901234567890123456789",\n'
        '  "pad2": "01234567890123456789012345678901234567890123456789",\n'
        '  "pad3": "0123456789",\n'
        '  "bad": "ok'
    )
    var ctrl_bytes = List[Byte](ctrl_json.as_bytes())
    ctrl_bytes.append(Byte(0x01))  # unescaped control byte on line 5!
    ctrl_bytes.append(Byte(ord('"')))
    ctrl_bytes.append(Byte(ord("}")))
    var ctrl_err = _expect_err(try_parse_json(Span(ctrl_bytes)))
    assert_equal(ctrl_err.line, 5)
    assert_true(ctrl_err.column > 1)

    # 4. `from_json` reports real `line:col` on cold error path.
    var bad_direct = '{\n  "a": 1,\n  "b":\n  123\n}'
    var dir_err = _expect_err(try_from_json[_SmallModel](bad_direct))
    assert_equal(dir_err.line, 4)
    assert_true(dir_err.column > 1)

    # 5. Wide struct (> 16 fields) round-trip (unified non-unrolled general loop).
    var wide = _WideStruct20(
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19
    )
    var wide_json = to_json(wide)
    var wide_back = from_json[_WideStruct20](wide_json)
    assert_true(wide_back == wide)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
