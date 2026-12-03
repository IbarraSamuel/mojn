"""RFC 8259 parsing tests across `Mode.strict`, `Mode.eager`, and `Mode.trusted`."""

from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from mojn import (
    CursorParser,
    JsonError,
    JsonErrorKind,
    JsonParser,
    Kind,
    KindTag,
    Mode,
    PaddedJson,
    open_cursor,
    parse_json,
    query_pointer,
    try_open_cursor,
    try_parse_json,
    try_query_pointer,
)


def test_primitives_all_modes() raises:
    var src = '{"n":null,"t":true,"f":false,"i":-42,"big":9223372036854775807,"fl":3.25e2,"s":"hello"}'

    var d_strict = parse_json[Mode.strict](src)
    assert_true(d_strict["n"].is_null())
    assert_equal(d_strict["t"][Kind.boolean], True)
    assert_equal(d_strict["f"][Kind.boolean], False)
    assert_equal(d_strict["i"][Kind.integer], -42)
    assert_equal(d_strict["big"].take[Int64](), Int64(9223372036854775807))
    assert_equal(d_strict["fl"][Kind.float], 325.0)
    assert_equal(d_strict["s"][Kind.str], "hello")

    var d_eager = parse_json[Mode.eager](src)
    assert_true(d_eager["n"].is_null())
    assert_equal(d_eager["t"][Kind.boolean], True)
    assert_equal(d_eager["f"][Kind.boolean], False)
    assert_equal(d_eager["i"][Kind.integer], -42)
    assert_equal(d_eager["big"].take[Int64](), Int64(9223372036854775807))
    assert_equal(d_eager["fl"][Kind.float], 325.0)
    assert_equal(d_eager["s"].as_str(), "hello")

    var d_trusted = parse_json[Mode.trusted](src)
    assert_equal(d_trusted["i"][Kind.integer], -42)
    assert_equal(d_trusted["s"][Kind.str], "hello")


def test_escapes_and_surrogate_pairs() raises:
    var src = (
        '{"esc":"a\\tb\\nc\\"d\\\\e\\/f\\bg\\fh","uni":"Caf\\u00e9 \\u2014'
        ' \\uD83D\\uDE00"}'
    )

    var d_strict = parse_json[Mode.strict](src)
    assert_equal(d_strict["esc"][Kind.string], 'a\tb\nc"d\\e/f\x08g\x0ch')
    assert_equal(d_strict["uni"][Kind.string], "Café — 😀")

    var d_eager = parse_json[Mode.eager](src)
    assert_equal(d_eager["esc"].as_str(), 'a\tb\nc"d\\e/f\x08g\x0ch')
    assert_equal(d_eager["uni"].as_str(), "Café — 😀")


def test_uint64_and_int64_boundaries() raises:
    var src = '{"min":-9223372036854775808,"max":9223372036854775807,"umax":18446744073709551615}'
    var d_strict = parse_json(src)
    assert_equal(d_strict["min"].take[Int64](), Int64(-9223372036854775807) - 1)
    assert_equal(d_strict["max"].take[Int64](), Int64(9223372036854775807))
    assert_equal(d_strict["umax"].take[UInt64](), UInt64(18446744073709551615))

    var d_eager = parse_json[Mode.eager](src)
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
    assert_equal(doc["k0"][Kind.integer], 0)
    assert_equal(doc["k19"][Kind.integer], 190)
    assert_equal(doc["k5"][Kind.integer], 999)
    assert_equal(doc["k1"][Kind.integer], 777)

    var edoc = parse_json[Mode.eager](s)
    assert_equal(edoc["k5"][Kind.integer], 999)
    assert_equal(edoc["k1"][Kind.integer], 777)
    assert_equal(edoc["k19"][Kind.integer], 190)


def test_contiguous_and_slotted_arrays() raises:
    # Scalar array -> CONTIGUOUS fast path
    var scalar_src = "[0,1,2,3,4,5,6,7,8,9,10,11]"
    var sd = parse_json(scalar_src)
    assert_equal(len(sd), 12)
    assert_equal(sd[0][Kind.integer], 0)
    assert_equal(sd[11][Kind.integer], 11)
    assert_equal(sd[-1][Kind.integer], 11)

    # Nested array (>8 elements) -> SLOTTED O(1) path
    var nested_src = String("[")
    for i in range(12):
        if i > 0:
            nested_src += ","
        nested_src += String(t'{{"id":{i}}}')
    nested_src += "]"

    var nd = parse_json(nested_src)
    assert_equal(len(nd), 12)
    assert_equal(nd[0]["id"][Kind.integer], 0)
    assert_equal(nd[7]["id"][Kind.integer], 7)
    assert_equal(nd[11]["id"][Kind.integer], 11)
    assert_equal(nd[-2]["id"][Kind.integer], 10)


def test_strict_rejection_cases() raises:
    with assert_raises[JsonError]():
        _ = parse_json("")
    with assert_raises[JsonError]():
        _ = parse_json('{"a": 01}')  # leading zero
    with assert_raises[JsonError]():
        _ = parse_json('{"a": 1,}')  # trailing comma
    with assert_raises[JsonError]():
        _ = parse_json("[1, 2,]")  # trailing comma
    with assert_raises[JsonError]():
        _ = parse_json('{"a": 1.} ')  # missing fraction digits
    with assert_raises[JsonError]():
        _ = parse_json('{"a": 1e}')  # missing exponent digits
    with assert_raises[JsonError]():
        _ = parse_json('{"a": "line\nbreak"}')  # raw control char
    with assert_raises[JsonError]():
        _ = parse_json('{"a": "\\uD800"}')  # unpaired high surrogate
    with assert_raises[JsonError]():
        _ = parse_json('{"a": "\\uDC00"}')  # unpaired low surrogate
    with assert_raises[JsonError]():
        _ = parse_json('{"a": 1} trailing')  # trailing token

    # Verify structured line:col diagnostic and JsonErrorKind
    var res = try_parse_json('{\n  "ok": 1,\n  "bad": tru\n}')
    var err = res^.take_error()
    assert_equal(err.kind, JsonErrorKind.syntax)
    assert_equal(err.line, 3)
    assert_equal(err.column, 10)
    assert_true("3:10" in String(err))


def test_simd_utf8_and_eisel_lemire_floats() raises:
    # Multi-byte UTF-8 across >64-byte SIMD boundaries (2-, 3-, 4-byte codepoints)
    var utf8_src = (
        '{"jp":"日本語テスト文字列と絵文字🚀🔥✨","ar":"مرحبا بالعالم",'
        '"acc":"café naïve résumé über","pad":"'
        + "abcdefghijklmnopqrstuvwxyz0123456789"
        + '"}'
    )
    var doc_s = parse_json[Mode.strict](utf8_src)
    var doc_e = parse_json[Mode.eager](utf8_src)
    assert_equal(doc_s["jp"][Kind.str], "日本語テスト文字列と絵文字🚀🔥✨")
    assert_equal(doc_e["jp"].as_str(), "日本語テスト文字列と絵文字🚀🔥✨")
    assert_equal(doc_e["acc"].as_str(), "café naïve résumé über")

    # Invalid UTF-8 sequences rejected by Keiser-Lemire SIMD validator
    var bad_overlong: List[Byte] = [
        Byte(ord('"')),
        Byte(0xC0),
        Byte(0xAF),
        Byte(ord('"')),
    ]
    with assert_raises[JsonError]():
        _ = parse_json[Mode.strict](Span(bad_overlong))

    var bad_surrogate: List[Byte] = [
        Byte(ord('"')),
        Byte(0xED),
        Byte(0xA0),
        Byte(0x80),
        Byte(ord('"')),
    ]
    with assert_raises[JsonError]():
        _ = parse_json[Mode.strict](Span(bad_surrogate))

    var bad_trunc: List[Byte] = [
        Byte(ord('"')),
        Byte(0xE2),
        Byte(0x82),
        Byte(ord('"')),
    ]
    with assert_raises[JsonError]():
        _ = parse_json[Mode.strict](Span(bad_trunc))

    # Eisel-Lemire + Clinger + >19-digit fallback + subnormals + single-pass Eager
    var fjson = (
        '{"c1":-65.613616999999977,"c2":43.420273000000009,'
        '"sub":5e-324,"tiny":2.2250738585072014e-308,'
        '"big":1.7976931348623157e308,'
        '"long":0.12345678901234567890123456789,'
        '"neg0":-0.0,"zero":0.0,"clinger":129.95}'
    )
    var fd_s = parse_json[Mode.strict](fjson)
    var fd_e = parse_json[Mode.eager](fjson)
    assert_equal(fd_s["c1"][Kind.float], -65.613616999999977)
    assert_equal(fd_e["c1"][Kind.float], -65.613616999999977)
    assert_equal(fd_e["c2"][Kind.float], 43.420273000000009)
    assert_equal(fd_e["sub"][Kind.float], 5e-324)
    assert_equal(fd_e["tiny"][Kind.float], 2.2250738585072014e-308)
    assert_equal(fd_e["big"][Kind.float], 1.7976931348623157e308)
    assert_equal(fd_e["long"][Kind.float], 0.1234567890123456789)
    assert_equal(fd_e["clinger"][Kind.float], 129.95)


def test_stage1_boundary_and_cursor_pointer() raises:
    # --- 1. Stage-1 64-byte chunk boundary escape & validation stress tests (>= 128B) ---
    # Construct payloads where `\"`, `\\"`, and `\\\"` straddle byte 63/64.
    var pad55 = (  # 55 bytes
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    )
    # '{"a":"' (6 bytes) + 55 'a's = 61 bytes; next chars sit at indices 61, 62, 63, 64!
    # Case A: odd escape `\"` at 63..64 (escaped quote stays inside string)
    var s_odd1 = (
        '{"a":"' + pad55 + 'aa\\"still_inside","pad":"' + pad55 + pad55 + '"}'
    )
    assert_true(s_odd1.byte_length() >= 128)
    var d_odd1 = parse_json[Mode.strict](s_odd1)
    assert_equal(d_odd1["a"][Kind.string], pad55 + 'aa"still_inside')
    var d_odd1_e = parse_json[Mode.eager](s_odd1)
    assert_equal(d_odd1_e["a"].as_str(), pad55 + 'aa"still_inside')

    # Case B: even escape `\\"` at 62..64 (escaped backslash followed by REAL closing quote at 64!)
    var s_even2 = (
        '{"a":"' + pad55 + 'a\\\\","b":42,"pad":"' + pad55 + pad55 + '"}'
    )
    assert_true(s_even2.byte_length() >= 128)
    var d_even2 = parse_json[Mode.strict](s_even2)
    assert_equal(d_even2["a"][Kind.string], pad55 + "a\\")
    assert_equal(d_even2["b"][Kind.integer], 42)

    # Case C: odd 3-backslash escape `\\\"` at 61..64 (escaped backslash + escaped quote at 64)
    var s_odd3 = (
        '{"a":"' + pad55 + '\\\\\\"tail","b":99,"pad":"' + pad55 + pad55 + '"}'
    )
    assert_true(s_odd3.byte_length() >= 128)
    var d_odd3 = parse_json[Mode.strict](s_odd3)
    assert_equal(d_odd3["a"][Kind.string], pad55 + '\\"tail')
    assert_equal(d_odd3["b"][Kind.integer], 99)

    # Unescaped control character inside string past byte 64 rejected in Strict mode
    var bad_ctrl = '{"a":"' + pad55 + pad55 + "\x01" + pad55 + '"}'
    with assert_raises[JsonError]():
        _ = parse_json[Mode.strict](bad_ctrl)

    # Unclosed string >= 128B rejected
    var bad_unclosed = '{"a":"' + pad55 + pad55 + pad55
    with assert_raises[JsonError]():
        _ = parse_json[Mode.strict](bad_unclosed)

    # Trailing garbage >= 128B rejected in Strict mode
    var bad_trailing = '{"a":"' + pad55 + pad55 + pad55 + '"} 123'
    with assert_raises[JsonError]():
        _ = parse_json[Mode.strict](bad_trailing)

    # Non-ASCII UTF-8 validation triggered via Stage-1 `has_non_ascii` on >= 128B inputs
    var long_utf8 = '{"msg":"' + pad55 + pad55 + '🚀日本語café"}'
    assert_true(long_utf8.byte_length() >= 128)
    var d_utf8 = parse_json[Mode.strict](long_utf8)
    assert_equal(d_utf8["msg"][Kind.str], pad55 + pad55 + "🚀日本語café")

    var bad_utf8_long = List[Byte](capacity=160)
    var prefix = '{"x":"' + pad55 + pad55
    for b in prefix.as_bytes():
        bad_utf8_long.append(b)
    bad_utf8_long.append(Byte(0xC0))
    bad_utf8_long.append(Byte(0xAF))
    bad_utf8_long.append(Byte(ord('"')))
    bad_utf8_long.append(Byte(ord("}")))
    with assert_raises[JsonError]():
        _ = parse_json[Mode.strict](Span(bad_utf8_long))

    # --- 2. On-Demand JsonCursor & RFC 6901 JSON Pointer tests ---
    var doc_src = (
        '{"skip_me":{"nested":[1,2,{"braces":"} ] { ["}],'
        '"flag":false,"nil":null},'
        '"items":['
        '{"id":10,"name":"alpha","score":1.5,"ok":true,"extra":{"z":1}},'
        '{"id":20,"name":"beta\\nline","score":-2.25,"ok":false,"extra":[1,2]}'
        "],"
        '"special":{"a/b":{"c~d":777,"u64":18446744073709551615}}}'
    )

    # Streaming cursor walk with fast-skip and early `skip_rest_of_object`
    var cur = open_cursor[Mode.strict](doc_src)
    assert_true(cur.is_object())
    assert_true(cur.find_field("items"))
    assert_true(cur.is_array())
    var id_sum: Int64 = 0
    var score_sum: Float64 = 0.0
    var first_name = String()
    var second_name = String()
    var idx = 0
    if cur.enter_array():
        while True:
            if cur.enter_object():
                var got = 0
                while True:
                    var k = cur.read_key_span()
                    if k == "id":
                        id_sum += cur.read_int64()
                        got += 1
                    elif k == "name":
                        if idx == 0:
                            first_name = String(cur.read_string_span())
                        else:
                            second_name = cur.read_string()
                        got += 1
                    elif k == "score":
                        score_sum += cur.read_float64()
                        got += 1
                    else:
                        cur.skip_value()
                    if got == 3:
                        cur.skip_rest_of_object()
                        break
                    if not cur.next_object_field():
                        break
            idx += 1
            if not cur.next_array_element():
                break
    assert_equal(idx, 2)
    assert_equal(id_sum, Int64(30))
    assert_equal(score_sum, -0.75)
    assert_equal(first_name, "alpha")
    assert_equal(second_name, "beta\nline")

    # save/restore + raw_span + null/bool/uint64 readers
    var c2 = open_cursor[Mode.strict](doc_src)
    var mark = c2.save()
    assert_true(c2.at_pointer("/skip_me/flag"))
    assert_equal(c2.read_bool(), False)
    c2.restore(mark)
    assert_true(c2.at_pointer("/skip_me/nil"))
    assert_true(c2.is_null())
    c2.read_null()
    c2.restore(mark)
    assert_true(c2.at_pointer("/items/0/extra"))
    assert_equal(String(StringSpan(unsafe_from_utf8=c2.raw_span())), '{"z":1}')

    # Escaped string rejects zero-copy `read_string_span`
    var c_esc = query_pointer(doc_src, "/items/1/name")
    with assert_raises[JsonError]():
        _ = c_esc.read_string_span()
    assert_equal(c_esc.read_string(), "beta\nline")

    # RFC 6901 JSON Pointer `~1` ('/') and `~0` ('~') unescaping + UInt64 max
    var p1 = query_pointer(doc_src, "/special/a~1b/c~0d")
    assert_equal(p1.read_int64(), Int64(777))
    var p2 = query_pointer[Mode.trusted](doc_src, "/special/a~1b/u64")
    assert_equal(p2.read_uint64(), UInt64(18446744073709551615))

    # Empty pointer "" targets root
    var p_root = query_pointer(doc_src, "")
    assert_true(p_root.is_object())

    # Missing paths, invalid leading-zero array index, and bad syntax
    var r_oob = try_query_pointer(doc_src, "/items/99")
    var oob_err = r_oob.is_err()
    r_oob^.forget()
    assert_true(oob_err)
    var r_lz = try_query_pointer(doc_src, "/items/01")
    var lz_err = r_lz.is_err()
    r_lz^.forget()
    assert_true(lz_err)
    var r_bad = try_query_pointer(doc_src, "no_leading_slash")
    var bad_err = r_bad.is_err()
    r_bad^.forget()
    assert_true(bad_err)
    var r_empty = try_open_cursor("")
    var empty_err = r_empty.is_err()
    r_empty^.forget()
    assert_true(empty_err)


def test_reusable_parsers_padded_and_unindexed_mode() raises:
    # Wide object (> 8 keys) + non-ASCII UTF-8 + > 128 bytes to exercise Stage-1
    var wide_json = (
        '{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,'
        '"k8":8,"k9":9,"k10":"日本語🚀","k11":"escaped\\nvalue",'
        '"k12":-65.613616999999977,"k13":true,"k14":null,"k15":[10,20,30]}'
    )
    var small_json = '{"x":42,"y":"ok"}'

    # 1. Opt-in `index_keys=False` across Strict, Eager, and Trusted modes
    var d_s_unidx = parse_json[Mode.strict, index_keys=False](wide_json)
    var d_e_unidx = parse_json[Mode.eager, index_keys=False](wide_json)
    var d_t_unidx = parse_json[Mode.trusted, index_keys=False](wide_json)
    assert_equal(d_s_unidx["k9"][Kind.integer], 9)
    assert_equal(d_s_unidx["k10"][Kind.str], "日本語🚀")
    assert_equal(d_e_unidx["k11"].as_str(), "escaped\nvalue")
    assert_equal(d_e_unidx["k12"][Kind.float], -65.613616999999977)
    assert_equal(d_t_unidx["k15"][2][Kind.integer], 30)

    # 2. Direct `JsonDocument.to_json()` round-trip (Strict & Eager)
    var rt_s = d_s_unidx.to_json()
    var rt_e = d_e_unidx.to_json()
    assert_equal(parse_json(rt_s)["k10"][Kind.str], "日本語🚀")
    assert_equal(parse_json(rt_e)["k11"][Kind.string], "escaped\nvalue")
    assert_equal(parse_json(rt_e)["k12"][Kind.float], -65.613616999999977)

    # 3. Reusable `JsonParser` + `PaddedJson` across multiple documents
    var jp = JsonParser()
    var pad_wide = PaddedJson(wide_json)
    var pad_small = PaddedJson(small_json)

    var d1 = jp.parse[Mode.strict, index_keys=False](wide_json)
    assert_equal(d1["k10"][Kind.str], "日本語🚀")
    var d2 = jp.parse_padded[Mode.eager, index_keys=False](pad_wide)
    assert_equal(d2["k12"][Kind.float], -65.613616999999977)
    var d3 = jp.parse_padded[Mode.strict](pad_small)
    assert_equal(d3["x"][Kind.integer], 42)
    var d4 = jp.parse[Mode.trusted, index_keys=False](wide_json)
    assert_equal(d4["k15"][1][Kind.integer], 20)

    # 4. Reusable `CursorParser` + `CursorView` + `PaddedJson` (zero steady-state alloc)
    var cp_s = CursorParser[Mode.strict]()
    var c1 = cp_s.query_pointer(wide_json, "/k15/2")
    assert_equal(c1.read_int64(), Int64(30))
    var c2 = cp_s.query_pointer_padded(pad_wide, "/k10")
    assert_equal(c2.read_string_span(), "日本語🚀")
    var c3 = cp_s.open_padded(pad_small)
    assert_true(c3.find_field("y"))
    assert_equal(c3.read_string_span(), "ok")

    var cp_t = CursorParser[Mode.trusted]()
    var c4 = cp_t.query_pointer_padded(pad_wide, "/k12")
    assert_equal(c4.read_float64(), -65.613616999999977)

    # Fused Stage-1 UTF-8 rejects invalid UTF-8 in PaddedJson under Strict mode
    var bad_bytes = List[Byte](capacity=160)
    var pfx = '{"s":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    for b in pfx.as_bytes():
        bad_bytes.append(b)
    for _ in range(70):
        bad_bytes.append(Byte(ord("b")))
    bad_bytes.append(Byte(0xE2))
    bad_bytes.append(Byte(0x82))
    bad_bytes.append(Byte(ord('"')))
    bad_bytes.append(Byte(ord("}")))
    var pad_bad = PaddedJson(Span(bad_bytes))
    with assert_raises[JsonError]():
        _ = cp_s.open_padded(pad_bad)
    with assert_raises[JsonError]():
        _ = jp.parse_padded[Mode.strict](pad_bad)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
