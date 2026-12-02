"""Tests for `validate`, On-Demand `query_pointer`, and GIL-released concurrency."""

from __future__ import annotations

import concurrent.futures
import json

import pytest

import mojson


def test_validate_valid_and_invalid() -> None:
    mojson.validate('{"ok": [1, 2, true, null, "hi"]}')
    mojson.validate(b'{"bytes": 123}')
    mojson.validate(bytearray(b"[1, 2, 3]"))
    mojson.validate('{"trusted": 1}', mode="trusted")

    with pytest.raises(mojson.JSONDecodeError):
        mojson.validate('{"bad": [1, 2,]}')
    with pytest.raises(ValueError, match="mode"):
        mojson.validate("{}", mode="bogus")  # type: ignore[arg-type]
    with pytest.raises(TypeError):
        mojson.validate(123)  # type: ignore[arg-type]


def test_query_pointer_ondemand() -> None:
    payload = {
        "meta": {"version": 2, "padding": "x" * 256},
        "users": [
            {"id": 1, "name": "alice", "roles": ["admin", "dev"]},
            {"id": 2, "name": "bob", "roles": ["viewer"]},
        ],
        "special/key": {"tilde~key": [10, 20, {"found": True}]},
    }
    raw = json.dumps(payload)
    raw_bytes = raw.encode("utf-8")

    assert mojson.query_pointer(raw, "") == payload
    assert mojson.query_pointer(raw, "/meta/version") == 2
    assert mojson.query_pointer(raw, "/users/0/name") == "alice"
    assert mojson.query_pointer(raw_bytes, "/users/1/roles/0") == "viewer"
    assert mojson.query_pointer(raw, "/users/0") == payload["users"][0]
    assert mojson.query_pointer(raw, "/special~1key/tilde~0key/2/found") is True
    assert mojson.query_pointer(raw, "/users/1/id", mode="trusted") == 2

    with pytest.raises(KeyError):
        mojson.query_pointer(raw, "/users/99/name")
    with pytest.raises(KeyError):
        mojson.query_pointer(raw, "/does/not/exist")
    with pytest.raises(ValueError):
        mojson.query_pointer(raw, "missing_slash")
    with pytest.raises(ValueError):
        mojson.query_pointer(raw, "/bad~2escape")
    with pytest.raises(TypeError):
        mojson.query_pointer(raw, 123)  # type: ignore[arg-type]
    with pytest.raises(mojson.JSONDecodeError):
        mojson.query_pointer('{"broken": ', "/broken")


def test_multithreaded_gil_released_operations() -> None:
    payload = {"items": [{"id": i, "val": f"item_{i}"} for i in range(50)]}
    raw = json.dumps(payload).encode("utf-8")

    def worker(n: int) -> int:
        mojson.validate(raw)
        loaded = mojson.loads(raw)
        doc = mojson.parse(raw)
        ptr_id = mojson.query_pointer(raw, f"/items/{n % 50}/id")
        assert loaded["items"][n % 50]["id"] == ptr_id
        assert doc["items"][n % 50]["id"] == ptr_id
        return ptr_id

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(worker, range(32)))

    assert results == [i % 50 for i in range(32)]
