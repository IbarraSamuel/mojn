# Using `mojn` — Agent Cheatsheet (`1.3.0`)

Compact, copy-pasteable guide for coding agents **consuming `mojn`** in downstream Mojo `1.3.0` or Python `>=3.13` projects. For full human docs and benchmarks, see [REFERENCE.md](REFERENCE.md).

---

## 1. Setup & Imports

### `pixi.toml` (Mojo `1.3.0`)

```toml
[workspace]
channels = ["https://prefix.dev/max", "https://prefix.dev/mojo-forge", "https://prefix.dev/conda-forge"]
platforms = ["osx-arm64", "linux-64", "linux-aarch64"]

[dependencies]
mojo = "==1.3.0"
mojn = ">=1.3.0"
```

### Imports

```mojo
# Core parsing, modes, limits, errors, linear Result
from mojn import (
    DEFAULT_MAX_DEPTH,
    MAX_JSON_BYTES_HARD_LIMIT,
    WEB_DEFAULT_MAX_DEPTH,
    JsonDocument,
    JsonError,
    JsonErrorKind,
    JsonFile,
    JsonParser,
    Mode,
    PaddedJson,
    ParseLimits,
    Result,
    parse_json,
    parse_json_file,
    try_parse_json,
)

# On-Demand cursor & RFC 6901 JSON Pointer
from mojn import (
    CursorParser,
    CursorView,
    JsonCursor,
    open_cursor,
    query_pointer,
    try_open_cursor,
    try_query_pointer,
)

# Views & kinds
from mojn import (
    Json,
    JsonArray,
    JsonObject,
    Kind,
    KindTag,
)

# Serde, annotations, OneOf, codecs, sinks
from mojn import (
    ByteBufferSink,
    CaseStyle,
    JsonDecoder,
    JsonDeserializable,
    JsonSerializable,
    JsonSerializer,
    OneOf,
    from_json,
    json_attr,
    to_json,
    to_json_pretty,
    try_from_json,
    try_to_json,
    write_json,
    write_json_pretty,
    write_json_pretty_to_sink,
    write_json_string,
    write_json_to_sink,
    write_raw_to_sink,
)

# JSON Schema Draft 2020-12 / OpenAPI 3.1
from mojn import (
    DEFAULT_SCHEMA_MAX_DEPTH,
    JsonSchemaOverride,
    json_schema,
    write_json_schema,
)

# Public read-only compile-time metadata (21 helpers, zero private hooks)
from mojn.meta import (
    effective_case_name,
    effective_field_name,
    enum_case_count,
    field_alias_at,
    field_alias_count,
    field_explicit_rename,
    field_has_default,
    field_has_default_init,
    field_has_default_value,
    field_is_flattened,
    field_is_required,
    field_is_skipped,
    field_skip_if_empty,
    field_skip_if_none,
    is_fieldless_enum,
    is_json_union,
    is_one_of,
    struct_deny_unknown,
    type_rename_all,
    union_content,
    union_tag,
)
```

---

## 2. API Selection Matrix

| Task | Use | Why / Caveat |
| :--- | :--- | :--- |
| Parse raw JSON directly into a typed struct | `from_json[T](src)` / `try_from_json[T](src)` | Zero-tape streaming directly into `MaybeUninit[T]`; fastest struct decode |
| Extract 1–3 fields / JSON Pointer from large JSON | `CursorParser[Mode.strict]()` + `query_pointer` / `query_pointer_padded` | Zero tape allocation; skips untouched subtrees; scalar checks in skipped subtrees are deferred |
| Untrusted dynamic JSON from network | `parse_json(src, limits=ParseLimits.web())` + `as_*()` / `try_as_*()` | Bounds depth (`64`), bytes (`2 MiB`), optional `max_nodes`; non-trapping access |
| Return or cache a parsed DOM after dropping source | `parse_json[Mode.eager](src)` | Owns arena + inline 64-bit scalars; no source lifetime dependency |
| Repeated tape parses in a loop | `JsonParser()` + `PaddedJson(src)` (`index_keys=False` if no wide random lookup) | Reuses Stage-1 buffers; avoids tail-buffer stack copies |
| Zero-alloc serialization | `write_json_to_sink(val, sink)` | Writes directly into any `ByteBufferSink` (`String` conforms via `__extension`) |
| OpenAPI 3.1 / JSON Schema 2020-12 | `write_json_schema[T](sink, ...)` / `json_schema[T](...)` | Upfront depth/cycle scan; writes 0 bytes on `JsonErrorKind.max_depth`; `alloc_spy == 0` when pre-sized |
| CLI / batch JSON file from disk | `parse_json_file[Mode.eager](path)` | Zero-copy `mmap`; **blocking POSIX I/O** — do not call on async reactor / P-core threads |
| Embedded constant JSON literal | `try_parse_json[Mode.eager](LITERAL)` + `materialize[...]` | Parsed at `comptime` |
| Python drop-in / lazy view | `mojn.loads`, `mojn.parse_file`, `mojn.query_pointer`, `mojn.dumps` | GIL released for parsing, validation, and pointer queries |

---

## 3. Canonical Mojo `1.3.0` Patterns

### Untrusted Dynamic Parsing + Non-Trapping Accessors

```mojo
from mojn import ParseLimits, parse_json


def read_port(raw: StringSpan) raises -> Int64:
    var doc = parse_json(raw, limits=ParseLimits.web())
    if case .some(port) = doc["server"]["port"].as_int64():
        return port
    return 8080
```

### Struct Serde, `json_attr`, and Borrowed `StringSpan`

```mojo
from mojn import from_json, json_attr, to_json


@__annotation(json_attr.camel_case, json_attr.deny_unknown_fields)
@fieldwise_init
struct UserDto(Copyable, Movable):
    var user_id: Int64
    @__annotation(json_attr.alias("name"))
    var display_name: String
    @__annotation(json_attr.default(True))
    var is_active: Bool
    @__annotation(json_attr.skip_if_none)
    var email: Optional[String]
    @__annotation(json_attr.skip, json_attr.default(0))
    var local_only: Int


@fieldwise_init
struct BorrowedItem[origin: ImmOrigin](Copyable, Movable):
    var id: Int64
    var label: StringSpan[Self.origin]  # Zero-copy; raises if JSON string has escapes


def roundtrip() raises -> String:
    var u = from_json[UserDto]('{"userId":7,"name":"Ada"}')
    var src = '{"id":1,"label":"alpha"}'
    var sp = StringSpan(src)
    var b = from_json[BorrowedItem[sp.origin]](sp)
    _ = b.label
    return to_json(u)
```

### Fieldless `enum`, Tagged/Untagged `union`, and `OneOf`

```mojo
from mojn import OneOf, from_json, json_attr


@__annotation(json_attr.kebab_case)
enum Role(Copyable, Equatable, Movable, Writable):
    case super_admin
    case read_only


@fieldwise_init
struct Ping(Copyable, Movable):
    var seq: Int


# Adjacently tagged: {"kind":"ok"} or {"kind":"ping","data":{"seq":1}}
@__annotation(json_attr.tag("kind"), json_attr.content("data"))
union Event(Copyable, Movable):
    case ok()
    case ping(Ping)


# Internally tagged: {"type":"ping","seq":1}
@__annotation(json_attr.tag("type"))
union InternalMsg(Copyable, Movable):
    case ping(Ping)


# Untagged: matches first compatible variant
union Either(Copyable, Movable):
    case ping(Ping)


@fieldwise_init
struct Config(Movable):
    var role: Role
    var listen: OneOf[Int, String]  # Use OneOf, NOT std.utils.Variant, in structs
```

### Custom Codec + `JsonSchemaOverride`

```mojo
from std.collections import Array, Span

from mojn import (
    ByteBufferSink,
    JsonDecoder,
    JsonDeserializable,
    JsonError,
    JsonSchemaOverride,
    JsonSerializable,
    JsonSerializer,
    write_raw_to_sink,
)


@fieldwise_init
struct FixedUuid(
    Copyable, JsonDeserializable, JsonSchemaOverride, JsonSerializable
):
    var bytes: Array[Byte, 36]

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_str(StringSpan(unsafe_from_utf8=Span(self.bytes)))

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        var buf = Array[Byte, 36](uninitialized=True)
        var n = dec.read_string_into(Span(buf))
        if n != 36:
            raise JsonError.type_mismatch("UUID must be 36 bytes.")
        return Self(buf^)

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(sink, '{"type":"string","format":"uuid"}')
```

### Reusable `CursorParser` + `PaddedJson`

```mojo
from mojn import CursorParser, Mode, PaddedJson, ParseLimits


def extract_name(raw: StringSpan) raises -> String:
    var padded = PaddedJson(raw)
    var cp = CursorParser[Mode.strict]()
    var cur = cp.query_pointer_padded(
        padded, "/users/0/name", limits=ParseLimits.web()
    )
    return String(cur.read_string_span())
```

### Linear `Result` & `comptime` Parsing

```mojo
from mojn import Mode, try_parse_json


def comptime_example() raises:
    comptime RAW = '{"workers":8}'
    comptime PARSED = try_parse_json[Mode.eager](RAW)
    var doc = materialize[PARSED]().take()
    if case .some(w) = doc["workers"].as_int64():
        print(w)

    var r = try_parse_json('{"bad": tru}')
    if r.is_err():
        print(r^.take_error())
    else:
        r^.forget()  # Always consume linear Result
```

### Compile-Time Metadata Inspection (`mojn.meta`)

```mojo
from mojn.meta import effective_field_name, field_is_required, struct_deny_unknown


def inspect_type[T: AnyType]() -> Bool:
    return struct_deny_unknown[T]()
```

---

## 4. Common Agent Pitfalls (Wrong vs. Right)

| # | Pitfall (Wrong) | Fix (Right) |
| :--- | :--- | :--- |
| 1 | Legacy syntax: `fn`, `__enum`, `__union`, `StringSlice`, PascalCase `Mode.Strict` / `Kind.String` | Mojo `1.3.0`: `def`, `enum`, `union`, `StringSpan`, `snake_case` (`Mode.strict`, `Kind.str`, `Kind.string`, `KindTag.missing`, `CaseStyle.camel`) |
| 2 | Letting `Result[T, JsonError]` go out of scope unconsumed | Consume explicitly with `.take()`, `.take_error()`, `.unwrap_value()`, `.unwrap_error()`, `.as_optional()`, `.or_else(...)`, or `.forget()` |
| 3 | Calling `val[Kind.str]` or `val.as_str()` on untrusted input | They abort on mismatch/missing (and `as_str()` is `Mode.eager`-only). Use `as_int64()` / `string_span()` / `try_as_*()` |
| 4 | Putting `std.utils.Variant[Int, String]` in a struct field | Reflection cannot inspect `Variant` parameters. Use `OneOf[Int, String]` in structs; use `val.take[Int, String]()` only for ad-hoc view extraction |
| 5 | Using `StringSpan[Self.origin]` fields with `from_json` on escaped JSON strings | Zero-copy borrowing fails with `JsonError` when a string contains `\n`, `\"`, `\uXXXX`, etc. Use `String` if escapes are possible |
| 6 | Adding `@__annotation(json_attr.skip)` without a default on a deserialized struct | Pair with `json_attr.default(val)` or `json_attr.default_init` so deserialization can initialize the field |
| 7 | Calling `parse_json_file` on async reactor or P-core worker threads | It performs blocking POSIX `open`/`mmap`/`munmap`; restrict to CLI/batch or offload |
| 8 | Returning `JsonDocument[Mode.strict]` after dropping its source `String` | `Mode.strict` and `Mode.trusted` borrow the source buffer. Use `Mode.eager` for owned documents |
| 9 | Assuming `write_json_schema` writes partial output when `max_depth` is hit | It runs an upfront cycle/depth scan and writes **0 bytes** on `JsonErrorKind.max_depth` |
| 10 | Assuming `ParseLimits` has extra fields beyond its 4 real ones | Only `max_depth`, `max_bytes`, `max_nodes`, and `hash_seed` exist (`src/mojn/limits.mojo`) |

---

## 5. Python Quick Reference & Gotchas

All exports in `python/mojn/__init__.py` (`__all__`): `JSONDecodeError`, `JsonDocument`, `JsonView`, `ParseMode`, `__version__`, `dump`, `dumps`, `dumps_bytes`, `load`, `load_file`, `loads`, `parse`, `parse_file`, `query_pointer`, `validate`.

- **Exception mapping**:
  - `mojn.JSONDecodeError` subclasses `ValueError` and provides `msg`, `doc`, `pos`, `lineno`, `colno`.
  - `mojn.query_pointer(data, ptr)` raises `KeyError` when the path is missing, `ValueError` on invalid pointer syntax, and `JSONDecodeError` on malformed JSON.
- **Serialization default**: `allow_nan=False` by default (strict RFC 8259). Pass `allow_nan=True` only if non-standard `NaN`/`Infinity` output is required.
- **`JsonView` return types**: Indexing into an object/array returns a lazy `JsonView` for nested containers and native Python values (`str`, `int`, `float`, `bool`, `None`) for scalars. Use `.view(...)` or `.view_pointer(...)` to always receive a `JsonView`.
- **`dumps` fast path**: Unindented, unsorted, UTF-8 `mojn.dumps(view)` / `mojn.dumps_bytes(view)` serializes straight from Mojo without materializing Python dicts/lists.
- **Valid `mode` values in Python**: `ParseMode = Literal["strict", "trusted"]` (Python `parse()` / `parse_file()` always back `JsonDocument` with `Mode.eager` internally).
