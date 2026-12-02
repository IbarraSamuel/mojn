"""Tests for lazy native `JsonDocument` and `JsonView` API."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

import mojson

SAMPLE = json.dumps(
    {
        "title": "mojson",
        "count": 7,
        "u64": 18446744073709551615,
        "pi": 3.5,
        "enabled": True,
        "nothing": None,
        "server": {
            "host": "0.0.0.0",
            "port": 8443,
            "ports": [80, 443, 8443],
        },
        "routes": [
            {"path": "/health", "auth": False},
            {"path": "/v1/orders", "auth": True, "tags": ["core", "prod"]},
        ],
        "a/b": {"c~d": "escaped-pointer"},
    }
)


def test_parse_lazy_document_and_views() -> None:
    doc = mojson.parse(SAMPLE)
    assert isinstance(doc, mojson.JsonDocument)
    assert doc.kind == "object"
    assert len(doc) == 9
    assert bool(doc) is True
    assert "server" in doc
    assert "missing" not in doc

    assert doc["title"] == "mojson"
    assert doc["count"] == 7
    assert doc["u64"] == 18446744073709551615
    assert doc["pi"] == 3.5
    assert doc["enabled"] is True
    assert doc["nothing"] is None

    server = doc["server"]
    assert isinstance(server, mojson.JsonView)
    assert server.kind == "object"
    assert server["host"] == "0.0.0.0"
    assert server["port"] == 8443
    assert server.get("tls", False) is False
    assert server.keys() == ["host", "port", "ports"]
    assert list(server) == ["host", "port", "ports"]
    assert server.to_dict() == {"host": "0.0.0.0", "port": 8443, "ports": [80, 443, 8443]}
    assert server == {"host": "0.0.0.0", "port": 8443, "ports": [80, 443, 8443]}

    routes = doc["routes"]
    assert isinstance(routes, mojson.JsonView)
    assert routes.kind == "array"
    assert len(routes) == 2
    assert routes[0]["path"] == "/health"
    assert routes[-1]["path"] == "/v1/orders"
    assert routes[-1]["tags"][:] == ["core", "prod"]
    assert routes[-1]["tags"][0:1] == ["core"]
    assert "core" in routes[-1]["tags"]
    assert "dev" not in routes[-1]["tags"]
    assert routes[-1]["tags"].to_list() == ["core", "prod"]
    assert [r["path"] for r in routes] == ["/health", "/v1/orders"]

    # Explicit scalar view
    title_view = doc.view("title")
    assert isinstance(title_view, mojson.JsonView)
    assert title_view.kind == "string"
    assert title_view.value == "mojson"
    assert bool(title_view) is True

    null_view = doc.view("nothing")
    assert null_view.kind == "null"
    assert null_view.value is None
    assert bool(null_view) is False

    # RFC 6901 JSON Pointer on parsed document
    assert doc.at_pointer("") == json.loads(SAMPLE)
    assert doc.at_pointer("/server/ports/2") == 8443
    assert doc.at_pointer("/routes/1/tags/0") == "core"
    assert doc.at_pointer("/a~1b/c~0d") == "escaped-pointer"
    assert isinstance(doc.view_pointer("/server/port"), mojson.JsonView)
    assert doc.view_pointer("/server/port").value == 8443

    # Full materialization & direct Mojo serialization parity
    assert doc.to_dict() == mojson.loads(SAMPLE)
    assert json.loads(doc.to_json()) == json.loads(SAMPLE)
    assert json.loads(server.to_json()) == server.to_dict()


def test_parse_wide_object_and_slotted_array() -> None:
    """Exercise KeyIndex (> 8 keys) and SLOTTED array (> 8 nested elements)."""
    wide = {f"key_{i}": i for i in range(64)}
    wide["nested_arr"] = [{"idx": i} for i in range(25)]
    doc = mojson.parse(json.dumps(wide))
    assert len(doc) == 65
    assert doc["key_0"] == 0
    assert doc["key_63"] == 63
    assert doc["nested_arr"][0]["idx"] == 0
    assert doc["nested_arr"][24]["idx"] == 24
    assert doc["nested_arr"][-1]["idx"] == 24
    assert doc.to_dict() == wide


def test_parse_root_array_and_scalars() -> None:
    arr_doc = mojson.parse("[10, 20, 30]")
    assert arr_doc.kind == "array"
    assert len(arr_doc) == 3
    assert arr_doc[1] == 20
    assert arr_doc.to_list() == [10, 20, 30]

    empty_arr = mojson.parse("[]")
    assert bool(empty_arr) is False

    scalar_doc = mojson.parse('"hello"')
    assert scalar_doc.kind == "string"
    assert scalar_doc.value == "hello"
    assert scalar_doc.to_json() == '"hello"'


def test_parse_file_lazy(tmp_path: Path) -> None:
    p = tmp_path / "app.json"
    p.write_text(SAMPLE, encoding="utf-8")
    doc = mojson.parse_file(p)
    assert doc["server"]["port"] == 8443
    assert doc["routes"][1]["auth"] is True
    with pytest.raises(OSError):
        mojson.parse_file(tmp_path / "missing.json")


def test_view_errors() -> None:
    doc = mojson.parse('{"a": [1, 2], "b": "hi"}')
    with pytest.raises(KeyError):
        _ = doc["nope"]
    with pytest.raises(IndexError):
        _ = doc["a"][10]
    with pytest.raises(TypeError):
        doc["a"].to_dict()
    with pytest.raises(TypeError):
        doc.to_list()
    with pytest.raises(KeyError):
        doc.at_pointer("/a/99")
    with pytest.raises(ValueError):
        doc.at_pointer("no_leading_slash")
    with pytest.raises(mojson.JSONDecodeError):
        mojson.parse('{"a": [unterminated')
