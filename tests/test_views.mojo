"""Tests for `Json` views, `Kind` casts, zero-copy spans, iterators, `comptime`, and mmap."""

from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_true,
)

from mojson import (
    JsonDocument,
    Kind,
    KindTag,
    Mode,
    parse_json,
    parse_json_file,
    try_parse_json,
)


def _load_eager_owned(var raw: String) raises -> JsonDocument[Mode.Eager]:
    var doc = parse_json[Mode.Eager](raw)
    _ = raw^
    return doc^


def test_navigation_and_missing_chains() raises:
    var src = '{"server":{"host":"127.0.0.1","ports":[80,443]},"ok":true}'
    var doc = parse_json(src)

    assert_true("server" in doc)
    assert_false("missing" in doc)
    assert_equal(doc["server"]["host"][Kind.Str], "127.0.0.1")
    assert_equal(doc["server"]["ports"][1][Kind.Integer], 443)
    assert_equal(doc["server"]["ports"].kind(), KindTag.Array)
    assert_true(doc["server"].is_kind(Kind.Object))

    # Missing chain propagation
    assert_true(doc["missing"]["nested"][0]["deep"].is_missing())
    assert_false(Bool(doc["missing"]["nested"]))
    assert_equal(doc["missing"].kind(), KindTag.Missing)

    # Safe `get`
    if case .Some(p) = doc["server"].get("ports"):
        assert_equal(len(p), 2)
    else:
        assert_true(False)
    assert_false(Bool(doc["server"].get("nope")))


def test_typed_views_and_iterators() raises:
    var src = '{"a":1,"b":2,"c":3,"arr":[10,20,30]}'
    var doc = parse_json[Mode.Eager](src)

    var obj = doc[Kind.Object]
    var arr = doc["arr"][Kind.Array]
    assert_equal(len(obj), 4)
    assert_equal(len(arr), 3)

    var arr_sum = 0
    for elem in arr:
        arr_sum += elem[Kind.Integer]
    assert_equal(arr_sum, 60)

    # Zero-allocation Mode.Eager item iteration
    var key_count = 0
    for k, v in obj.eager_items():
        key_count += 1
        if k == "b":
            assert_equal(v[Kind.Integer], 2)
    assert_equal(key_count, 4)

    # Streaming string directly to a Writer
    var esc_doc = parse_json('{"msg":"hi\\nthere"}')
    var buf = String()
    esc_doc["msg"].write_string_to(buf)
    assert_equal(buf, "hi\nthere")


def test_eager_outlives_source_buffer() raises:
    var owned = _load_eager_owned(
        String('{"greeting":"hello\\nworld","items":[1,2,3]}')
    )
    assert_equal(owned["greeting"].as_str(), "hello\nworld")
    assert_equal(owned["items"][2][Kind.Integer], 3)
    assert_equal(String(owned), '{"greeting":"hello\\nworld","items":[1,2,3]}')


def test_comptime_parsing() raises:
    comptime EMBEDDED = '{"service":"mojson","workers":8}'
    comptime PARSED = try_parse_json[Mode.Eager](EMBEDDED)
    var doc = materialize[PARSED]().take()
    assert_equal(doc["service"].as_str(), "mojson")
    assert_equal(doc["workers"][Kind.Integer], 8)


def test_mmap_parse_json_file() raises:
    var tmp_path = "/tmp/mojson_test_mmap.json"
    with open(tmp_path, "w") as f:
        f.write('{"name":"optic","counts":[5,10,15]}')

    var f_strict = parse_json_file(tmp_path)
    assert_equal(f_strict["name"][Kind.Str], "optic")
    assert_equal(f_strict["counts"][2][Kind.Integer], 15)

    var f_eager = parse_json_file[Mode.Eager](tmp_path)
    assert_equal(f_eager["name"].as_str(), "optic")
    assert_equal(f_eager["counts"][1][Kind.Integer], 10)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
