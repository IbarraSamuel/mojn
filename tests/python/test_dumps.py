"""Tests for high-throughput SIMD JSON serialization (`dumps`, `dumps_bytes`, `dump`)."""

from __future__ import annotations

import decimal
import enum
import io
import json
import math
from collections import OrderedDict
from types import MappingProxyType

import pytest

import mojson


class Color(enum.IntEnum):
    RED = 1
    BLUE = 2


class Status(enum.StrEnum):
    OK = "ok"
    ERR = "err"


def test_dumps_roundtrip_comprehensive() -> None:
    payload = {
        "null": None,
        "true": True,
        "false": False,
        "zero": 0,
        "neg": -999,
        "i64_max": (1 << 63) - 1,
        "i64_min": -(1 << 63),
        "u64_max": (1 << 64) - 1,
        "huge_pos": 1 << 200,
        "huge_neg": -(1 << 200),
        "float": 3.141592653589793,
        "sci": 1e-12,
        "neg_zero": -0.0,
        "str": 'hello "world"\n\t\\/\b\f\r\x00\x1f',
        "unicode": "café 日本語 🚀",
        "empty_list": [],
        "empty_dict": {},
        "tuple": (1, 2, 3),
        "enum_int": Color.BLUE,
        "enum_str": Status.OK,
        "proxy": MappingProxyType({"k": "v"}),
        "ordered": OrderedDict([("b", 2), ("a", 1)]),
        "nested": [{"x": [1, 2, {"y": True}]}],
    }

    text = mojson.dumps(payload)
    raw_bytes = mojson.dumps_bytes(payload)
    assert raw_bytes == text.encode("utf-8")

    reparsed_mojson = mojson.loads(text)
    reparsed_stdlib = json.loads(text)
    assert reparsed_mojson == reparsed_stdlib
    assert reparsed_mojson["huge_pos"] == 1 << 200
    assert reparsed_mojson["huge_neg"] == -(1 << 200)
    assert reparsed_mojson["tuple"] == [1, 2, 3]
    assert reparsed_mojson["enum_int"] == 2
    assert reparsed_mojson["enum_str"] == "ok"
    assert reparsed_mojson["proxy"] == {"k": "v"}
    assert reparsed_mojson["str"] == payload["str"]
    assert reparsed_mojson["unicode"] == payload["unicode"]


def test_dumps_indent_and_sort_keys() -> None:
    small = {"z": 1, "a": {"d": 4, "b": 2}, "m": [1, 2]}
    out = mojson.dumps(small, indent=2, sort_keys=True)
    assert out == json.dumps(small, indent=2, sort_keys=True)

    # Large dict (> 32 keys) exercises quicksort path
    large = {f"k{i:03d}": i for i in reversed(range(100))}
    sorted_compact = mojson.dumps(large, sort_keys=True)
    assert list(json.loads(sorted_compact).keys()) == sorted(large.keys())


def test_dumps_ensure_ascii() -> None:
    payload = {"text": "café 日本語 🚀", "ctrl": "\x01\n\t\"\\"}
    out = mojson.dumps(payload, ensure_ascii=True)
    assert out.isascii()
    assert json.loads(out) == payload
    assert mojson.loads(out) == payload


def test_dumps_allow_nan() -> None:
    for val in (float("nan"), float("inf"), float("-inf")):
        with pytest.raises(ValueError, match="not JSON compliant"):
            mojson.dumps({"x": val})

    out = mojson.dumps(
        {"a": float("nan"), "b": float("inf"), "c": float("-inf")},
        allow_nan=True,
    )
    parsed = json.loads(out)
    assert math.isnan(parsed["a"])
    assert parsed["b"] == float("inf")
    assert parsed["c"] == float("-inf")


def test_dumps_default_callback() -> None:
    payload = {"amount": decimal.Decimal("12.50"), "tags": {"a"}}
    out = mojson.dumps(
        payload,
        default=lambda o: str(o) if isinstance(o, decimal.Decimal) else list(o),
    )
    assert json.loads(out) == {"amount": "12.50", "tags": ["a"]}


def test_dumps_json_view_direct() -> None:
    doc = mojson.parse('{"a": [1, 2, 3], "b": "hi"}')
    assert json.loads(mojson.dumps(doc)) == {"a": [1, 2, 3], "b": "hi"}
    assert json.loads(mojson.dumps_bytes(doc["a"])) == [1, 2, 3]
    pretty = mojson.dumps(doc, indent=2, sort_keys=True)
    assert pretty == json.dumps({"a": [1, 2, 3], "b": "hi"}, indent=2, sort_keys=True)


def test_dump_text_and_binary_streams() -> None:
    data = {"app": {"name": "demo", "workers": 4}}
    sbuf = io.StringIO()
    mojson.dump(data, sbuf)
    assert mojson.loads(sbuf.getvalue()) == data

    bbuf = io.BytesIO()
    mojson.dump(data, bbuf, indent=2)
    assert mojson.loads(bbuf.getvalue()) == data


def test_dumps_error_cases() -> None:
    with pytest.raises(TypeError):
        mojson.dumps({1: "bad"})
    with pytest.raises(TypeError):
        mojson.dumps(object())

    cyclic_dict: dict[str, object] = {}
    cyclic_dict["self"] = cyclic_dict
    with pytest.raises(ValueError, match="depth"):
        mojson.dumps(cyclic_dict)

    cyclic_list: list[object] = []
    cyclic_list.append(cyclic_list)
    with pytest.raises(ValueError, match="depth"):
        mojson.dumps(cyclic_list)
