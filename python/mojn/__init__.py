"""Fast, RFC 8259 compliant flat-tape JSON parser, lazy view, and SIMD serializer backed by Mojo."""

from __future__ import annotations

import os
import re
from collections.abc import (
    Callable,
    Iterator,
    Mapping,
    Sequence,
)
from importlib.metadata import PackageNotFoundError
from importlib.metadata import version as _pkg_version
from typing import IO, Any, Literal, overload

from . import _mojn

try:
    __version__ = _pkg_version("mojn")
except PackageNotFoundError:  # pragma: no cover - direct source tree import
    __version__ = "0.2.0"

type ParseMode = Literal["strict", "trusted"]

_LINE_COL_RE = re.compile(r"\b(\d+):(\d+)\b")

_FLAG_SORT_KEYS = 1 << 0
_FLAG_ENSURE_ASCII = 1 << 1
_FLAG_ALLOW_NAN = 1 << 2


class JSONDecodeError(ValueError):
    """Exception raised when a JSON document fails to parse or validate.

    Subclasses `ValueError` for drop-in compatibility with stdlib `json.JSONDecodeError`.
    """

    msg: str
    doc: str | None
    pos: int | None
    lineno: int | None
    colno: int | None

    def __init__(
        self,
        msg: str = "",
        doc: str | None = None,
        pos: int | None = None,
    ) -> None:
        self.msg = msg
        self.doc = doc
        self.pos = pos
        lineno: int | None = None
        colno: int | None = None
        if doc is not None and pos is not None:
            lineno = doc.count("\n", 0, pos) + 1
            last_nl = doc.rfind("\n", 0, pos)
            colno = pos - last_nl if last_nl >= 0 else pos + 1
        else:
            match = _LINE_COL_RE.search(msg)
            if match is not None:
                lineno = int(match.group(1))
                colno = int(match.group(2))
        self.lineno = lineno
        self.colno = colno
        super().__init__(msg)


_mojn._set_decode_error_type(JSONDecodeError)


# --- Lazy native view & document wrappers ---


class JsonView:
    """Lazy view over a node inside a native Mojo `JsonDocument`.

    Object nodes behave like read-only `Mapping`s (`doc["k"]`, `"k" in doc`, `len(doc)`,
    `.keys()`, `.items()`, `.values()`, `.get()`). Array nodes behave like read-only
    `Sequence`s (`arr[i]`, `arr[-1]`, `arr[1:3]`, `len(arr)`, iteration).

    Indexing into a container returns a nested `JsonView` for objects/arrays and a native
    Python value (`str`, `int`, `float`, `bool`, `None`) for scalars.
    """

    __slots__ = ("_doc", "_node_idx")

    _doc: _mojn.NativeDocument
    _node_idx: int

    def __init__(self, doc: _mojn.NativeDocument, node_idx: int) -> None:
        self._doc = doc
        self._node_idx = node_idx

    @property
    def kind(self) -> str:
        """JSON value kind (`object`, `array`, `string`, `integer`, `float`, `boolean`, `null`)."""
        return self._doc.node_kind(self._node_idx)

    @property
    def value(self) -> Any:
        """Materialize this node (scalar or container subtree) into native Python objects."""
        return self._doc.node_to_py(self._node_idx)

    def to_py(self) -> Any:
        """Materialize this node (scalar or container subtree) into native Python objects."""
        return self._doc.node_to_py(self._node_idx)

    def to_dict(self) -> dict[str, Any]:
        """Materialize an object view into a plain Python `dict`."""
        if self.kind != "object":
            msg = f"Expected JSON object, got {self.kind!r}"
            raise TypeError(msg)
        return self._doc.node_to_py(self._node_idx)

    def to_list(self) -> list[Any]:
        """Materialize an array view into a plain Python `list`."""
        if self.kind != "array":
            msg = f"Expected JSON array, got {self.kind!r}"
            raise TypeError(msg)
        return self._doc.node_to_py(self._node_idx)

    def to_json(self) -> str:
        """Serialize this node subtree directly to compact RFC 8259 JSON in Mojo."""
        return self._doc.node_to_json(self._node_idx)

    def _wrap_child(self, child_idx: int) -> Any:
        child_kind = self._doc.node_kind(child_idx)
        if child_kind in ("object", "array"):
            return JsonView(self._doc, child_idx)
        return self._doc.node_to_py(child_idx)

    def view(self, key_or_index: str | int) -> JsonView:
        """Return a `JsonView` for a child node even if it is a scalar."""
        if isinstance(key_or_index, str):
            child_idx = self._doc.object_get_idx(self._node_idx, key_or_index)
            if child_idx < 0:
                raise KeyError(key_or_index)
            return JsonView(self._doc, child_idx)
        if isinstance(key_or_index, int) and not isinstance(key_or_index, bool):
            child_idx = self._doc.array_get_idx(self._node_idx, key_or_index)
            return JsonView(self._doc, child_idx)
        msg = f"Invalid JSON index type: {type(key_or_index).__name__}"
        raise TypeError(msg)

    def at_pointer(self, pointer: str) -> Any:
        """Navigate from this node using an RFC 6901 JSON Pointer (e.g. `"/server/ports/0"`)."""
        if not isinstance(pointer, str):
            msg = f"JSON Pointer must be str, got {type(pointer).__name__}"
            raise TypeError(msg)
        child_idx = self._doc.pointer_idx(self._node_idx, pointer)
        if child_idx < 0:
            raise KeyError(pointer)
        return self._wrap_child(child_idx)

    def view_pointer(self, pointer: str) -> JsonView:
        """Navigate using an RFC 6901 JSON Pointer and always return a `JsonView`."""
        if not isinstance(pointer, str):
            msg = f"JSON Pointer must be str, got {type(pointer).__name__}"
            raise TypeError(msg)
        child_idx = self._doc.pointer_idx(self._node_idx, pointer)
        if child_idx < 0:
            raise KeyError(pointer)
        return JsonView(self._doc, child_idx)

    @overload
    def __getitem__(self, key: str) -> Any: ...
    @overload
    def __getitem__(self, key: int) -> Any: ...
    @overload
    def __getitem__(self, key: slice) -> list[Any]: ...

    def __getitem__(self, key: str | int | slice) -> Any:
        if isinstance(key, str):
            child_idx = self._doc.object_get_idx(self._node_idx, key)
            if child_idx < 0:
                raise KeyError(key)
            return self._wrap_child(child_idx)
        if isinstance(key, slice):
            n = len(self)
            return [
                self._wrap_child(self._doc.array_get_idx(self._node_idx, i))
                for i in range(*key.indices(n))
            ]
        if isinstance(key, int) and not isinstance(key, bool):
            child_idx = self._doc.array_get_idx(self._node_idx, key)
            return self._wrap_child(child_idx)
        msg = f"Invalid JSON index type: {type(key).__name__}"
        raise TypeError(msg)

    def get(self, key: str, default: Any = None) -> Any:
        """Look up `key` in an object view, returning `default` if absent."""
        child_idx = self._doc.object_get_idx(self._node_idx, key)
        if child_idx < 0:
            return default
        return self._wrap_child(child_idx)

    def __contains__(self, item: object) -> bool:
        k = self.kind
        if k == "object":
            if not isinstance(item, str):
                return False
            return self._doc.object_get_idx(self._node_idx, item) >= 0
        if k == "array":
            return any(elem == item for elem in self)
        msg = f"argument of type 'JsonView({k})' is not iterable"
        raise TypeError(msg)

    def __len__(self) -> int:
        return self._doc.node_len(self._node_idx)

    def __bool__(self) -> bool:
        k = self.kind
        if k in ("object", "array"):
            return self._doc.node_len(self._node_idx) > 0
        return bool(self._doc.node_to_py(self._node_idx))

    def __iter__(self) -> Iterator[Any]:
        k = self.kind
        if k == "object":
            return iter(self._doc.object_keys(self._node_idx))
        if k == "array":
            n = self._doc.node_len(self._node_idx)
            return (
                self._wrap_child(self._doc.array_get_idx(self._node_idx, i))
                for i in range(n)
            )
        msg = f"'JsonView({k})' object is not iterable"
        raise TypeError(msg)

    def keys(self) -> list[str]:
        """Return object keys in document order."""
        return self._doc.object_keys(self._node_idx)

    def values(self) -> list[Any]:
        """Return object values in document order (nested containers stay lazy `JsonView`s)."""
        return [
            self._wrap_child(self._doc.object_get_idx(self._node_idx, k))
            for k in self._doc.object_keys(self._node_idx)
        ]

    def items(self) -> list[tuple[str, Any]]:
        """Return `(key, value)` pairs in document order (nested containers stay lazy `JsonView`s)."""
        return [
            (k, self._wrap_child(self._doc.object_get_idx(self._node_idx, k)))
            for k in self._doc.object_keys(self._node_idx)
        ]

    def __eq__(self, other: object) -> bool:
        if isinstance(other, JsonView):
            return self.to_py() == other.to_py()
        if isinstance(other, (Mapping, Sequence)) and not isinstance(
            other, (str, bytes, bytearray)
        ):
            return self.to_py() == other
        return self.to_py() == other

    def __repr__(self) -> str:
        k = self.kind
        if k in ("object", "array"):
            return f"JsonView(kind={k!r}, len={len(self)})"
        return f"JsonView(kind={k!r}, value={self.to_py()!r})"


class JsonDocument(JsonView):
    """Owning lazy RFC 8259 JSON document backed by Mojo's materialized `Mode.eager` arena."""

    __slots__ = ()

    def __init__(self, doc: _mojn.NativeDocument) -> None:
        super().__init__(doc, doc.root_idx())

    def __repr__(self) -> str:
        k = self.kind
        if k in ("object", "array"):
            return f"JsonDocument(kind={k!r}, len={len(self)})"
        return f"JsonDocument(kind={k!r}, value={self.to_py()!r})"


# --- Stdlib `json`-compatible & fast file/validation/pointer APIs ---


def loads(
    s: str | bytes | bytearray,
    /,
    *,
    parse_float: Callable[[str], Any] | None = None,
    parse_int: Callable[[str], Any] | None = None,
    mode: ParseMode = "strict",
) -> Any:
    """Parse an RFC 8259 JSON string or UTF-8 bytes into native Python objects.

    Drop-in compatible with `json.loads` while also supporting `parse_float`,
    `parse_int`, GIL-released SIMD parsing, and `mode="trusted"` for trusted inputs.
    """
    pf = None if (parse_float is None or parse_float is float) else parse_float
    pi = None if (parse_int is None or parse_int is int) else parse_int
    return _mojn.loads(s, pf, pi, mode)


def load(
    fp: IO[bytes] | IO[str],
    /,
    *,
    parse_float: Callable[[str], Any] | None = None,
    parse_int: Callable[[str], Any] | None = None,
    mode: ParseMode = "strict",
) -> Any:
    """Parse an RFC 8259 JSON document from a readable binary or text file object."""
    raw = fp.read()
    if not isinstance(raw, (str, bytes, bytearray)):
        msg = "File object .read() must return bytes or str"
        raise TypeError(msg)
    return loads(raw, parse_float=parse_float, parse_int=parse_int, mode=mode)


def load_file(
    path: str | os.PathLike[str],
    /,
    *,
    parse_float: Callable[[str], Any] | None = None,
    parse_int: Callable[[str], Any] | None = None,
    mode: ParseMode = "strict",
) -> Any:
    """Memory-map and parse a JSON file directly in Mojo into native Python objects."""
    pf = None if (parse_float is None or parse_float is float) else parse_float
    pi = None if (parse_int is None or parse_int is int) else parse_int
    return _mojn.load_file(os.fspath(path), pf, pi, mode)


def parse(s: str | bytes | bytearray, /) -> JsonDocument:
    """Parse RFC 8259 JSON input into a lazy native `JsonDocument` with O(1) lookups."""
    return JsonDocument(_mojn.parse(s))


def parse_file(path: str | os.PathLike[str], /) -> JsonDocument:
    """Memory-map and parse a JSON file into a lazy native `JsonDocument`."""
    return JsonDocument(_mojn.parse_file(os.fspath(path)))


def validate(
    s: str | bytes | bytearray, /, *, mode: ParseMode = "strict"
) -> None:
    """Validate RFC 8259 JSON input in Mojo with the GIL released; raises `JSONDecodeError` on error."""
    _mojn.validate(s, mode)


def query_pointer(
    s: str | bytes | bytearray,
    pointer: str,
    /,
    *,
    mode: ParseMode = "strict",
) -> Any:
    """Query an RFC 6901 JSON Pointer directly via Mojo's zero-tape Stage-1 cursor.

    Skips non-matching branches without building a full tape or allocating Python objects
    for skipped fields. Raises `KeyError` if the path does not exist, `ValueError` on
    invalid pointer syntax, and `JSONDecodeError` on invalid JSON.
    """
    return _mojn.query_pointer(s, pointer, mode)


def _pack_dumps_flags(
    *, sort_keys: bool, ensure_ascii: bool, allow_nan: bool
) -> int:
    flags = 0
    if sort_keys:
        flags |= _FLAG_SORT_KEYS
    if ensure_ascii:
        flags |= _FLAG_ENSURE_ASCII
    if allow_nan:
        flags |= _FLAG_ALLOW_NAN
    return flags


def dumps(
    obj: Any,
    /,
    *,
    indent: int | None = None,
    sort_keys: bool = False,
    ensure_ascii: bool = False,
    allow_nan: bool = False,
    default: Callable[[Any], Any] | None = None,
) -> str:
    """Serialize a Python object into an RFC 8259 JSON `str` using Mojo's SIMD serializer."""
    if isinstance(obj, JsonView) and indent is None and not sort_keys and not ensure_ascii:
        return obj.to_json()
    if isinstance(obj, JsonView):
        obj = obj.to_py()
    flags = _pack_dumps_flags(
        sort_keys=sort_keys, ensure_ascii=ensure_ascii, allow_nan=allow_nan
    )
    return _mojn.dumps(obj, indent, flags, default)


def dumps_bytes(
    obj: Any,
    /,
    *,
    indent: int | None = None,
    sort_keys: bool = False,
    ensure_ascii: bool = False,
    allow_nan: bool = False,
    default: Callable[[Any], Any] | None = None,
) -> bytes:
    """Serialize a Python object directly into UTF-8 JSON `bytes`."""
    if isinstance(obj, JsonView):
        if indent is None and not sort_keys and not ensure_ascii:
            return obj.to_json().encode("utf-8")
        obj = obj.to_py()
    flags = _pack_dumps_flags(
        sort_keys=sort_keys, ensure_ascii=ensure_ascii, allow_nan=allow_nan
    )
    return _mojn.dumps_bytes(obj, indent, flags, default)


def dump(
    obj: Any,
    fp: IO[bytes] | IO[str],
    /,
    *,
    indent: int | None = None,
    sort_keys: bool = False,
    ensure_ascii: bool = False,
    allow_nan: bool = False,
    default: Callable[[Any], Any] | None = None,
) -> None:
    """Serialize a Python object as JSON and write it to `fp` (text or binary stream)."""
    text = dumps(
        obj,
        indent=indent,
        sort_keys=sort_keys,
        ensure_ascii=ensure_ascii,
        allow_nan=allow_nan,
        default=default,
    )
    try:
        fp.write(text)  # type: ignore[arg-type]
    except TypeError:
        fp.write(text.encode("utf-8"))  # type: ignore[arg-type]


__all__ = [
    "JSONDecodeError",
    "JsonDocument",
    "JsonView",
    "ParseMode",
    "__version__",
    "dump",
    "dumps",
    "dumps_bytes",
    "load",
    "load_file",
    "loads",
    "parse",
    "parse_file",
    "query_pointer",
    "validate",
]
