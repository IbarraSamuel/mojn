"""Tests for reflection `take[T]()`, zero-tape `from_json[T]()`, `to_json()`, and `json_attr`."""

from std.collections import Array, Dict, List, Set
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from mojn import (
    JsonError,
    JsonErrorKind,
    OneOf,
    from_json,
    json_attr,
    parse_json,
    to_json,
    to_json_pretty,
    try_from_json,
)


@__annotation(json_attr.kebab_case)
__enum Role(Copyable, Equatable, Movable, Writable):
    case super_admin
    case store_staff


@__annotation(json_attr.camel_case, json_attr.deny_unknown_fields)
@fieldwise_init
struct BrandRecord(Copyable, Equatable, Movable, Writable):
    @__annotation(json_attr.default_init)
    var brand_id: Int64

    @__annotation(json_attr.alias("code"))
    var serial_number: Int64
    var display_name: String

    @__annotation(json_attr.default(True))
    var is_active: Bool

    @__annotation(json_attr.skip_if_none)
    var notes: Optional[String]

    @__annotation(json_attr.default(Role.store_staff))
    var role: Role


@fieldwise_init
struct Meta(Copyable, Equatable, Movable, Writable):
    var version: Int
    var region: String


@fieldwise_init
struct Envelope(Copyable, Movable):
    var id: Int64

    @__annotation(json_attr.flatten)
    var meta: Meta

    @__annotation(json_attr.flatten)
    var extra: Dict[String, Int]


@fieldwise_init
struct TcpEndpoint(Copyable, Equatable, Movable, Writable):
    var host: String
    var port: Int


@fieldwise_init
struct UnixEndpoint(Copyable, Equatable, Movable, Writable):
    var socket: String


@__annotation(json_attr.tag("kind"), json_attr.content("payload"))
__union TaggedEvent(Copyable, Movable):
    case ping()
    case connect(TcpEndpoint)


__union UntaggedTarget(Copyable, Movable):
    case tcp(TcpEndpoint)
    case unix(UnixEndpoint)


@fieldwise_init
struct PolyConfig(Movable):
    var listen: OneOf[Int, String]
    var targets: List[UntaggedTarget]


def test_struct_attrs_direct_and_tape() raises:
    var raw = '{"code":1001,"displayName":"RAY \\"BAN\\"","role":"super-admin"}'

    # Direct zero-tape fast path
    var b1 = from_json[BrandRecord](raw)
    assert_equal(b1.brand_id, Int64(0))
    assert_equal(b1.serial_number, Int64(1001))
    assert_equal(b1.display_name, 'RAY "BAN"')
    assert_equal(b1.is_active, True)
    assert_false(Bool(b1.notes))
    assert_true(b1.role == Role.super_admin)

    # Tape reflection path produces identical value
    var b2 = parse_json(raw).take[BrandRecord]()
    assert_equal(b1, b2)

    # Round-trip serialization (skip_if_none omits `notes`)
    var encoded = to_json(b1)
    assert_equal(
        encoded,
        (
            '{"brandId":0,"serialNumber":1001,"displayName":"RAY'
            ' \\"BAN\\"","isActive":true,"role":"super-admin"}'
        ),
    )
    var round_trip = from_json[BrandRecord](encoded)
    assert_equal(round_trip, b1)

    # deny_unknown_fields rejects unknown keys on both paths
    with assert_raises[JsonError]():
        _ = from_json[BrandRecord](
            '{"serialNumber":1,"displayName":"X","oops":9}'
        )
    with assert_raises[JsonError]():
        _ = parse_json('{"serialNumber":1,"displayName":"X","oops":9}').take[
            BrandRecord
        ]()


def test_containers_array_tuple_set_dict() raises:
    var arr = from_json[Array[Int, 3]]("[10, 20, 30]")
    assert_equal(arr[0], 10)
    assert_equal(arr[2], 30)
    assert_equal(to_json(arr), "[10,20,30]")

    var tup = from_json[Tuple[String, Int, Bool]]('["ok", 7, true]')
    assert_equal(tup[0], "ok")
    assert_equal(tup[1], 7)
    assert_equal(tup[2], True)
    assert_equal(to_json(tup), '["ok",7,true]')

    var s = from_json[Set[Int]]("[1, 2, 2, 3]")
    assert_equal(len(s), 3)
    assert_true(2 in s)

    var d = from_json[Dict[String, Int]]('{"a":1,"b":2}')
    assert_equal(d["a"], 1)
    assert_equal(d["b"], 2)

    # Tape take on containers too
    var doc = parse_json('{"a":10,"b":20}')
    var d2 = doc.take[Dict[String, Int]]()
    assert_equal(d2["a"], 10)
    assert_equal(d2["b"], 20)


def test_flatten_struct_and_dict() raises:
    var raw = (
        '{"id":42,"version":2,"region":"us-east","retries":3,"timeout":500}'
    )
    var env = from_json[Envelope](raw)
    assert_equal(env.id, Int64(42))
    assert_equal(env.meta.version, 2)
    assert_equal(env.meta.region, "us-east")
    assert_equal(env.extra["retries"], 3)
    assert_equal(env.extra["timeout"], 500)

    var ser = to_json(env)
    var env2 = parse_json(ser).take[Envelope]()
    assert_equal(env2.meta, env.meta)
    assert_equal(env2.extra["retries"], 3)


def test_unions_oneof_and_adhoc_variant() raises:
    var raw = '{"listen":8080,"targets":[{"host":"10.0.0.1","port":9000},{"socket":"/tmp/app.sock"}]}'
    var cfg = from_json[PolyConfig](raw)
    assert_true(cfg.listen.isa[Int]())
    assert_equal(cfg.listen[Int], 8080)
    assert_equal(len(cfg.targets), 2)
    if case .tcp(ref t) = cfg.targets[0]:
        assert_equal(t.host, "10.0.0.1")
        assert_equal(t.port, 9000)
    else:
        assert_true(False)
    if case .unix(ref u) = cfg.targets[1]:
        assert_equal(u.socket, "/tmp/app.sock")
    else:
        assert_true(False)

    # Adjacently tagged union
    var ev1 = from_json[TaggedEvent]('{"kind":"ping"}')
    assert_equal(to_json(ev1), '{"kind":"ping"}')
    var ev2 = from_json[TaggedEvent](
        '{"kind":"connect","payload":{"host":"localhost","port":5432}}'
    )
    assert_equal(
        to_json(ev2),
        '{"kind":"connect","payload":{"host":"localhost","port":5432}}',
    )

    # Ad-hoc Variant extraction
    var doc = parse_json('{"v":"hello"}')
    var v = doc["v"].take[Int, String]()
    assert_true(v.isa[String]())
    assert_equal(v[String], "hello")


def test_pretty_printing_and_try_from_json() raises:
    var ep = TcpEndpoint(String("127.0.0.1"), 3430)
    var pretty = to_json_pretty(ep, indent=2)
    assert_true('\n  "host": "127.0.0.1"' in pretty)
    var back = from_json[TcpEndpoint](pretty)
    assert_equal(back, ep)

    var bad = try_from_json[TcpEndpoint]('{"host":"only"}')
    var bad_err = bad^.take_error()
    assert_equal(bad_err.kind, JsonErrorKind.missing_field)
    assert_true("port" in String(bad_err))


@fieldwise_init
struct NumericEdges(Copyable, Equatable, Movable, Writable):
    var i_min: Int64
    var i_max: Int64
    var u_max: UInt64
    var f_zero: Float64
    var f_frac: Float64
    var f_int: Float64
    var f_small: Float64
    var f_sci_lo: Float64
    var f_sci_hi: Float64
    var flag: Bool


def test_numeric_formatting_and_direct_edge_cases() raises:
    var orig = NumericEdges(
        i_min=Int64(-9223372036854775807) - 1,
        i_max=Int64(9223372036854775807),
        u_max=UInt64(18446744073709551615),
        f_zero=0.0,
        f_frac=129.95,
        f_int=325.0,
        f_small=0.0001,
        f_sci_lo=1.25e-5,
        f_sci_hi=1.23e100,
        flag=False,
    )
    var encoded = to_json(orig)
    assert_true("-9223372036854775808" in encoded)
    assert_true("9223372036854775807" in encoded)
    assert_true("18446744073709551615" in encoded)
    assert_true("129.95" in encoded)
    assert_true("325.0" in encoded)
    assert_true("0.0001" in encoded)
    assert_true("1.25e-05" in encoded)
    assert_true("1.23e+100" in encoded)

    # Round-trip in-order
    var rt = from_json[NumericEdges](encoded)
    assert_equal(rt, orig)

    # Out-of-order + duplicate key (last-write-wins) in direct from_json
    var ooo = from_json[TcpEndpoint](
        '{"port":80,"host":"old","host":"new","port":443}'
    )
    assert_equal(ooo.host, "new")
    assert_equal(ooo.port, 443)

    # Non-finite floats serialize to RFC 8259 null
    var nan_v = Float64(0.0) / Float64(0.0)
    var inf_v = Float64(1.0) / Float64(0.0)
    assert_equal(to_json(nan_v), "null")
    assert_equal(to_json(inf_v), "null")
    assert_equal(to_json(-inf_v), "null")

    # Zero-copy StringSpan serialization
    var raw = String('hello "world"')
    var sp = StringSpan(raw)
    assert_equal(to_json(sp), '"hello \\"world\\""')

    # Strict single-pass integer grammar rejections in direct from_json
    with assert_raises[JsonError]():
        _ = from_json[Int64]("01")
    with assert_raises[JsonError]():
        _ = from_json[Int64]("1.0")
    with assert_raises[JsonError]():
        _ = from_json[Int64]("1e2")
    with assert_raises[JsonError]():
        _ = from_json[Int64]("9223372036854775808")
    with assert_raises[JsonError]():
        _ = from_json[UInt64]("18446744073709551616")


@fieldwise_init
struct BorrowedRec[origin: ImmOrigin](Copyable, Movable):
    var id: Int64
    var name: StringSpan[Self.origin]
    var tag: StringSpan[Self.origin]
    var active: Bool


@fieldwise_init
struct OptTailRec(Copyable, Equatable, Movable, Writable):
    var id: Int64
    var label: String
    var note: Optional[String]

    @__annotation(json_attr.default(42))
    var score: Int64


@__annotation(json_attr.deny_unknown_fields)
@fieldwise_init
struct StrictPair(Copyable, Equatable, Movable, Writable):
    var a: Int64
    var b: String


def test_direct_unrolled_fast_path_and_borrowed_string_span() raises:
    # 1. Zero-copy borrowed StringSpan struct fields via `from_json`
    var src = (
        '[{"id":1,"name":"widget-alpha","tag":"core","active":true},'
        '{"id":2,"name":"widget-beta","tag":"edge","active":false}]'
    )
    var sp_src = StringSpan(src)
    var recs = from_json[List[BorrowedRec[sp_src.origin]]](sp_src)
    assert_equal(len(recs), 2)
    assert_equal(recs[0].id, Int64(1))
    assert_equal(recs[0].name, "widget-alpha")
    assert_equal(recs[0].tag, "core")
    assert_equal(recs[0].active, True)
    assert_equal(recs[1].id, Int64(2))
    assert_equal(recs[1].name, "widget-beta")
    assert_equal(recs[1].tag, "edge")
    assert_equal(recs[1].active, False)
    # Verify true zero-copy: borrowed StringSpan points directly into `src`!
    var base_addr = Int(sp_src.unsafe_ptr())
    var name_addr = Int(recs[0].name.unsafe_ptr())
    assert_true(
        name_addr >= base_addr and name_addr < base_addr + sp_src.byte_length()
    )

    # Escaped string cannot be borrowed as zero-copy StringSpan
    var esc_src = String(
        '{"id":1,"name":"line1\\nline2","tag":"x","active":true}'
    )
    var esc_sp = StringSpan(esc_src)
    with assert_raises[JsonError]():
        _ = from_json[BorrowedRec[esc_sp.origin]](esc_sp)

    # 2. Unrolled fast-path bail-out edge cases
    # Pretty whitespace + spaces around ':'
    var ws_rec = from_json[OptTailRec](
        '{ "id" : 7 , "label" : "ok" , "note" : "hi" , "score" : 99 }'
    )
    assert_equal(ws_rec, OptTailRec(7, "ok", Optional[String]("hi"), 99))

    # In-order prefix + missing trailing Optional & default field
    var short_rec = from_json[OptTailRec]('{"id":5,"label":"partial"}')
    assert_equal(
        short_rec, OptTailRec(5, "partial", Optional[String](None), 42)
    )

    # In-order prefix + out-of-order suffix (bails out mid-struct at fi=2)
    var mid_ooo = from_json[OptTailRec](
        '{"id":9,"label":"mix","score":100,"note":"late"}'
    )
    assert_equal(mid_ooo, OptTailRec(9, "mix", Optional[String]("late"), 100))

    # In-order all fields + trailing extra unknown field
    var with_extra = from_json[OptTailRec](
        '{"id":3,"label":"x","note":null,"score":1,"unknown":[1,{"k":2}]}'
    )
    assert_equal(with_extra, OptTailRec(3, "x", Optional[String](None), 1))

    # deny_unknown_fields rejects trailing extra field after full unrolled match
    with assert_raises[JsonError]():
        _ = from_json[StrictPair]('{"a":1,"b":"ok","extra":true}')

    # Mid-fast-path type error cleanly destroys already-initialized String fields
    with assert_raises[JsonError]():
        _ = from_json[OptTailRec]('{"id":1,"label":"owned_string","note":123}')

    # Long escaped string (> 512B) exercises stack-to-heap spill in fused unescaper
    var long_body = String()
    for _ in range(40):
        long_body += 'line\\t\\"quoted\\"\\n'
    var long_json = '{"a":7,"b":"' + long_body + '"}'
    var parsed_long = from_json[StrictPair](long_json)
    assert_equal(parsed_long.a, Int64(7))
    assert_equal(parsed_long.b.byte_length(), 40 * 14)
    # Round-trip through direct-to-String serializer (including > 512B escapes)
    var re_ser = to_json(parsed_long)
    var parsed_long2 = from_json[StrictPair](re_ser)
    assert_equal(parsed_long2, parsed_long)


@fieldwise_init
struct SharedPrefixWide(Copyable, Equatable, Movable, Writable):
    var f0_a: Int64
    var f1_b: Int64
    var f2_c: Int64
    var f3_d: Int64
    var f4_e: String
    var f5_f: Bool


@fieldwise_init
struct MoveOnlyRecord(Movable):
    var id: Int64
    var label: String


def test_shared_prefix_ooo_u16_phash() raises:
    # All 6 fields share first byte 'f' -> exercises `_build_u16_phash` out-of-order dispatch!
    var ooo = (
        '{"f5_f":true,"f4_e":"hello\\nworld","f3_d":30,'
        '"f2_c":20,"f1_b":10,"f0_a":5}'
    )
    var rec = from_json[SharedPrefixWide](ooo)
    assert_equal(rec, SharedPrefixWide(5, 10, 20, 30, "hello\nworld", True))


def test_move_only_containers_serde() raises:
    var raw = '[{"id":1,"label":"alpha"},{"id":2,"label":"beta"}]'

    var direct_list = from_json[List[MoveOnlyRecord]](raw)
    assert_equal(len(direct_list), 2)
    assert_equal(direct_list[0].id, Int64(1))
    assert_equal(direct_list[0].label, "alpha")
    assert_equal(direct_list[1].id, Int64(2))
    assert_equal(direct_list[1].label, "beta")
    assert_equal(to_json(direct_list), raw)

    var tape_list = parse_json(raw).take[List[MoveOnlyRecord]]()
    assert_equal(len(tape_list), 2)
    assert_equal(tape_list[1].label, "beta")

    var direct_arr = from_json[Array[MoveOnlyRecord, 2]](raw)
    assert_equal(direct_arr[0].id, Int64(1))
    assert_equal(direct_arr[1].label, "beta")
    assert_equal(to_json(direct_arr), raw)

    var tape_arr = parse_json(raw).take[Array[MoveOnlyRecord, 2]]()
    assert_equal(tape_arr[0].label, "alpha")
    assert_equal(tape_arr[1].id, Int64(2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
