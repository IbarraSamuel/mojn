"""Stdlib `json` compatibility, RFC 8259 compliance, and file-loading tests."""

from __future__ import annotations

import decimal
import io
import json
from pathlib import Path

import pytest

import mojson


def test_loads_basic_types_and_stdlib_parity() -> None:
    src = r"""
    {
        "null_val": null,
        "true_val": true,
        "false_val": false,
        "zero": 0,
        "neg_int": -42,
        "pos_int": 123456789012345,
        "i64_max": 9223372036854775807,
        "i64_min": -9223372036854775808,
        "u64_max": 18446744073709551615,
        "big_pos": 99999999999999999999999999999999999999999,
        "big_neg": -99999999999999999999999999999999999999999,
        "pi": 3.141592653589793,
        "sci": -1.25e-10,
        "plain_str": "mojson",
        "escaped": "line1\nline2\t\"quoted\"\\\/ \b\f\r \u00e9 \uD83D\uDE80",
        "unicode": "café 日本語 🚀",
        "empty_obj": {},
        "empty_arr": [],
        "nested": {
            "items": [1, "two", 3.5, true, false, null, {"deep": [10, 20]}]
        }
    }
    """
    got = mojson.loads(src)
    expected = json.loads(src)
    assert got == expected
    assert isinstance(got["big_pos"], int)
    assert isinstance(got["big_neg"], int)
    assert isinstance(got["u64_max"], int)
    assert got["escaped"].endswith("\U0001F680")


def test_loads_top_level_scalars_and_arrays() -> None:
    for raw in [
        "null",
        "true",
        "false",
        "0",
        "-123",
        "3.14",
        '"hello"',
        "[1, 2, 3]",
        "{}",
        "[]",
    ]:
        assert mojson.loads(raw) == json.loads(raw)


def test_loads_bytes_and_bytearray() -> None:
    raw = '{"name": "mojson 🚀", "nums": [1, 2, 3]}'.encode("utf-8")
    expected = {"name": "mojson 🚀", "nums": [1, 2, 3]}
    assert mojson.loads(raw) == expected
    assert mojson.loads(bytearray(raw)) == expected


def test_loads_parse_float_and_parse_int() -> None:
    src = '{"price": 19.99, "count": 42, "items": [0.1, 0.2, 100]}'
    got = mojson.loads(src, parse_float=decimal.Decimal, parse_int=lambda s: int(s) * 2)
    assert got["price"] == decimal.Decimal("19.99")
    assert isinstance(got["price"], decimal.Decimal)
    assert got["count"] == 84
    assert got["items"] == [decimal.Decimal("0.1"), decimal.Decimal("0.2"), 200]

    # Exceptions in callbacks propagate cleanly
    def bad_cb(s: str) -> float:
        msg = f"boom:{s}"
        raise RuntimeError(msg)

    with pytest.raises(RuntimeError, match="boom:19.99"):
        mojson.loads(src, parse_float=bad_cb)


def test_loads_trusted_mode() -> None:
    src = '{"host": "localhost", "port": 9000, "ratio": 0.75, "tags": ["a", "b"]}'
    expected = {"host": "localhost", "port": 9000, "ratio": 0.75, "tags": ["a", "b"]}
    assert mojson.loads(src, mode="trusted") == expected
    with pytest.raises(ValueError, match="mode"):
        mojson.loads(src, mode="invalid")  # type: ignore[arg-type]


def test_loads_type_errors() -> None:
    with pytest.raises(TypeError):
        mojson.loads(123)  # type: ignore[arg-type]


def test_load_binary_and_text_streams() -> None:
    src = '{"k": "v", "a": {"b": [1, 2, 3]}}'
    expected = {"k": "v", "a": {"b": [1, 2, 3]}}
    assert mojson.load(io.BytesIO(src.encode("utf-8"))) == expected
    assert mojson.load(io.StringIO(src)) == expected

    class BadStream:
        def read(self) -> int:
            return 42

    with pytest.raises(TypeError):
        mojson.load(BadStream())  # type: ignore[arg-type]


def test_load_file_mmap(tmp_path: Path) -> None:
    p = tmp_path / "config.json"
    data = {"service": "edge", "limits": {"max_conns": 1024}, "enabled": True}
    p.write_text(json.dumps(data), encoding="utf-8")

    assert mojson.load_file(p) == data
    assert mojson.load_file(str(p), mode="trusted") == data
    assert mojson.load_file(p, parse_int=str)["limits"]["max_conns"] == "1024"

    with pytest.raises(OSError):
        mojson.load_file(tmp_path / "does_not_exist.json")


def test_decode_error_subclasses_value_error_and_rfc8259_rejections() -> None:
    assert issubclass(mojson.JSONDecodeError, ValueError)
    with pytest.raises(mojson.JSONDecodeError) as exc_info:
        mojson.loads('{\n  "a": 1,\n  "b": invalid\n}')
    err = exc_info.value
    assert isinstance(err, ValueError)
    assert err.lineno == 3

    invalid_inputs: list[str | bytes] = [
        "",
        "   ",
        "{",
        "[1, 2,]",
        '{"a": 1,}',
        "{'a': 1}",
        "01",
        "-01",
        "+1",
        ".5",
        "1.",
        "NaN",
        "Infinity",
        "-Infinity",
        '"unterminated',
        '"raw\nnewline"',
        r'"\uD800"',
        r'"\uDC00"',
        r'"\x20"',
        '{"a": 1} trailing',
        b'"\xff\xfe"',
        "[" * 600 + "]" * 600,
    ]
    for bad in invalid_inputs:
        with pytest.raises(mojson.JSONDecodeError):
            mojson.loads(bad)


def test_large_document_simd_stage1_path() -> None:
    """Exercise inputs well above the 128-byte SIMD Stage-1 threshold."""
    payload = {
        "records": [
            {
                "id": i,
                "name": f"user_{i}",
                "active": (i % 2 == 0),
                "score": i * 1.25,
                "tags": [f"t{i % 5}", "common", 'esc"quote\\slash'],
                "meta": None if i % 3 == 0 else {"rank": i},
            }
            for i in range(200)
        ]
    }
    raw = json.dumps(payload)
    assert len(raw) > 10_000
    assert mojson.loads(raw) == payload
    assert mojson.loads(raw.encode("utf-8"), mode="trusted") == payload
