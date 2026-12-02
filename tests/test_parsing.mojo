"""RFC 8259 parsing tests across `Mode.Strict`, `Mode.Eager`, and `Mode.Trusted`."""

from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from mojson import Kind, KindTag, Mode, parse_json, try_parse_json


def test_primitives_all_modes() raises:
    var src = '{"n":null,"t":true,"f":false,"i":-42,"big":9223372036854775807,"fl":3.25e2,"s":"hello"}'

    var d_strict = parse_json[Mode.Strict](src)
    assert_true(d_strict["n"].is_null())
    assert_equal(d_strict["t"][Kind.Boolean], True)
    assert_equal(d_strict["f"][Kind.Boolean], False)
    assert_equal(d_strict["i"][Kind.Integer], -42)
    assert_equal(d_strict["big"].take[Int64](), Int64(9223372036854775807))
    assert_equal(d_strict["fl"][Kind.Float], 325.0)
    assert_equal(d_strict["s"][Kind.Str], "hello")

    var d_eager = parse_json[Mode.Eager](src)
    assert_true(d_eager["n"].is_null())
    assert_equal(d_eager["t"][Kind.Boolean], True)
    assert_equal(d_eager["f"][Kind.Boolean], False)
    assert_equal(d_eager["i"][Kind.Integer], -42)
    assert_equal(d_eager["big"].take[Int64](), Int64(9223372036854775807))
    assert_equal(d_eager["fl"][Kind.Float], 325.0)
    assert_equal(d_eager["s"].as_str(), "hello")

    var d_trusted = parse_json[Mode.Trusted](src)
    assert_equal(d_trusted["i"][Kind.Integer], -42)
    assert_equal(d_trusted["s"][Kind.Str], "hello")


def test_escapes_and_surrogate_pairs() raises:
    var src = (
        '{"esc":"a\\tb\\nc\\"d\\\\e\\/f\\bg\\fh","uni":"Caf\\u00e9 \\u2014'
        ' \\uD83D\\uDE00"}'
    )

    var d_strict = parse_json[Mode.Strict](src)
    assert_equal(d_strict["esc"][Kind.String], 'a\tb\nc"d\\e/f\x08g\x0ch')
    assert_equal(d_strict["uni"][Kind.String], "Café — 😀")

    var d_eager = parse_json[Mode.Eager](src)
    assert_equal(d_eager["esc"].as_str(), 'a\tb\nc"d\\e/f\x08g\x0ch')
    assert_equal(d_eager["uni"].as_str(), "Café — 😀")


def test_uint64_and_int64_boundaries() raises:
    var src = '{"min":-9223372036854775808,"max":9223372036854775807,"umax":18446744073709551615}'
    var d_strict = parse_json(src)
    assert_equal(d_strict["min"].take[Int64](), Int64(-9223372036854775807) - 1)
    assert_equal(d_strict["max"].take[Int64](), Int64(9223372036854775807))
    assert_equal(d_strict["umax"].take[UInt64](), UInt64(18446744073709551615))

    var d_eager = parse_json[Mode.Eager](src)
    assert_equal(d_eager["min"].take[Int64](), Int64(-9223372036854775807) - 1)
    assert_equal(d_eager["umax"].take[UInt64](), UInt64(18446744073709551615))


def test_large_object_hash_promotion_and_duplicate_keys() raises:
    # Build object with 20 keys (exceeds SMALL_OBJECT_LIMIT=8) plus duplicate key
    var s = String("{")
    for i in range(20):
        if i > 0:
            s += ","
        s += String(t'"k{i}":{i * 10}')
    s += ',"k5":999,"k\\u0031":777}'

    var doc = parse_json(s)
    assert_equal(doc["k0"][Kind.Integer], 0)
    assert_equal(doc["k19"][Kind.Integer], 190)
    assert_equal(doc["k5"][Kind.Integer], 999)
    assert_equal(doc["k1"][Kind.Integer], 777)

    var edoc = parse_json[Mode.Eager](s)
    assert_equal(edoc["k5"][Kind.Integer], 999)
    assert_equal(edoc["k1"][Kind.Integer], 777)
    assert_equal(edoc["k19"][Kind.Integer], 190)


def test_contiguous_and_slotted_arrays() raises:
    # Scalar array -> CONTIGUOUS fast path
    var scalar_src = "[0,1,2,3,4,5,6,7,8,9,10,11]"
    var sd = parse_json(scalar_src)
    assert_equal(len(sd), 12)
    assert_equal(sd[0][Kind.Integer], 0)
    assert_equal(sd[11][Kind.Integer], 11)
    assert_equal(sd[-1][Kind.Integer], 11)

    # Nested array (>8 elements) -> SLOTTED O(1) path
    var nested_src = String("[")
    for i in range(12):
        if i > 0:
            nested_src += ","
        nested_src += String(t'{{"id":{i}}}')
    nested_src += "]"

    var nd = parse_json(nested_src)
    assert_equal(len(nd), 12)
    assert_equal(nd[0]["id"][Kind.Integer], 0)
    assert_equal(nd[7]["id"][Kind.Integer], 7)
    assert_equal(nd[11]["id"][Kind.Integer], 11)
    assert_equal(nd[-2]["id"][Kind.Integer], 10)


def test_strict_rejection_cases() raises:
    with assert_raises():
        _ = parse_json("")
    with assert_raises():
        _ = parse_json('{"a": 01}')  # leading zero
    with assert_raises():
        _ = parse_json('{"a": 1,}')  # trailing comma
    with assert_raises():
        _ = parse_json("[1, 2,]")  # trailing comma
    with assert_raises():
        _ = parse_json('{"a": 1.} ')  # missing fraction digits
    with assert_raises():
        _ = parse_json('{"a": 1e}')  # missing exponent digits
    with assert_raises():
        _ = parse_json('{"a": "line\nbreak"}')  # raw control char
    with assert_raises():
        _ = parse_json('{"a": "\\uD800"}')  # unpaired high surrogate
    with assert_raises():
        _ = parse_json('{"a": "\\uDC00"}')  # unpaired low surrogate
    with assert_raises():
        _ = parse_json('{"a": 1} trailing')  # trailing token

    # Verify line:col diagnostic in error message
    var res = try_parse_json('{\n  "ok": 1,\n  "bad": tru\n}')
    var err_str = String(res^.take_error())
    assert_true("3:10" in err_str)


def test_simd_utf8_and_eisel_lemire_floats() raises:
    # Multi-byte UTF-8 across >64-byte SIMD boundaries (2-, 3-, 4-byte codepoints)
    var utf8_src = (
        '{"jp":"日本語テスト文字列と絵文字🚀🔥✨","ar":"مرحبا بالعالم",'
        '"acc":"café naïve résumé über","pad":"'
        + "abcdefghijklmnopqrstuvwxyz0123456789"
        + '"}'
    )
    var doc_s = parse_json[Mode.Strict](utf8_src)
    var doc_e = parse_json[Mode.Eager](utf8_src)
    assert_equal(doc_s["jp"][Kind.Str], "日本語テスト文字列と絵文字🚀🔥✨")
    assert_equal(doc_e["jp"].as_str(), "日本語テスト文字列と絵文字🚀🔥✨")
    assert_equal(doc_e["acc"].as_str(), "café naïve résumé über")

    # Invalid UTF-8 sequences rejected by Keiser-Lemire SIMD validator
    var bad_overlong: List[Byte] = [
        Byte(ord('"')),
        Byte(0xC0),
        Byte(0xAF),
        Byte(ord('"')),
    ]
    with assert_raises():
        _ = parse_json[Mode.Strict](Span(bad_overlong))

    var bad_surrogate: List[Byte] = [
        Byte(ord('"')),
        Byte(0xED),
        Byte(0xA0),
        Byte(0x80),
        Byte(ord('"')),
    ]
    with assert_raises():
        _ = parse_json[Mode.Strict](Span(bad_surrogate))

    var bad_trunc: List[Byte] = [
        Byte(ord('"')),
        Byte(0xE2),
        Byte(0x82),
        Byte(ord('"')),
    ]
    with assert_raises():
        _ = parse_json[Mode.Strict](Span(bad_trunc))

    # Eisel-Lemire + Clinger + >19-digit fallback + subnormals + single-pass Eager
    var fjson = (
        '{"c1":-65.613616999999977,"c2":43.420273000000009,'
        '"sub":5e-324,"tiny":2.2250738585072014e-308,'
        '"big":1.7976931348623157e308,'
        '"long":0.12345678901234567890123456789,'
        '"neg0":-0.0,"zero":0.0,"clinger":129.95}'
    )
    var fd_s = parse_json[Mode.Strict](fjson)
    var fd_e = parse_json[Mode.Eager](fjson)
    assert_equal(fd_s["c1"][Kind.Float], -65.613616999999977)
    assert_equal(fd_e["c1"][Kind.Float], -65.613616999999977)
    assert_equal(fd_e["c2"][Kind.Float], 43.420273000000009)
    assert_equal(fd_e["sub"][Kind.Float], 5e-324)
    assert_equal(fd_e["tiny"][Kind.Float], 2.2250738585072014e-308)
    assert_equal(fd_e["big"][Kind.Float], 1.7976931348623157e308)
    assert_equal(fd_e["long"][Kind.Float], 0.1234567890123456789)
    assert_equal(fd_e["clinger"][Kind.Float], 129.95)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
