# mojn

Fast, RFC 8259 compliant flat-tape JSON parser, zero-copy views, and compile-time reflection serde library for Mojo.

- **RFC 8259 & RFC 3629 UTF-8 compliant** with 64-byte SIMD Stage-1 indexing, fused Keiser-Lemire UTF-8 validation (with automatic scalar fallback on non-AVX2 targets), seeded WyHash + cold-path SipHash-1-3 HashDoS defense, `ParseLimits` runtime bounds, and cold-path `line:col` diagnostics
- **Zero-copy views, On-Demand cursor & RFC 6901 JSON Pointer** (`open_cursor`, `CursorParser`, `query_pointer`, non-trapping `as_*`/`try_as_*` accessors, plus reusable `JsonParser` and 64B-padded `PaddedJson`)
- **Zero-boilerplate bidirectional serde, JSON Schema 2020-12 & custom codecs** via Mojo compile-time reflection, `@__annotation(json_attr....)`, `ByteBufferSink` (`__extension String`), `JsonSerializable`/`JsonDeserializable`, `json_schema[T]`/`write_json_schema[T]`, `JsonSchemaOverride`, and public read-only `mojn.meta` reflection helpers
- **Zero-tape direct streaming deserializer** (`from_json[T]`) straight into `MaybeUninit[T]` with borrowed `StringSpan` fields, O(1)-stack iterative `skip_value`, and compile-time key matching
- **Memory-mapped files & `comptime` parsing** out of the box (blocking POSIX file I/O documented for CLI/batch workloads)

---

## Table of Contents

- [Features](#features)
- [Installation](#installation)
- [Quickstart](#quickstart)
- [Examples](#examples)
  - [Parsing Modes & Ownership](#parsing-modes--ownership)
  - [Dynamic Views, Fast Casts & Iterators](#dynamic-views-fast-casts--iterators)
  - [Memory-Mapped File Parsing](#memory-mapped-file-parsing)
  - [Compile-Time (`comptime`) JSON Parsing](#compile-time-comptime-json-parsing)
  - [Non-Raising Error Handling (`Result`)](#non-raising-error-handling-result)
  - [Struct Serde & Schema Annotations](#struct-serde--schema-annotations)
  - [Enums, Unions, `OneOf` & Ad-Hoc `Variant`](#enums-unions-oneof--ad-hoc-variant)
  - [Containers, Pretty Printing & Streaming Writers](#containers-pretty-printing--streaming-writers)
  - [JSON Schema 2020-12, `JsonSchemaOverride` & `mojn.meta`](#json-schema-2020-12-jsonschemaoverride--mojnmeta)
- [API Reference Summary](#api-reference-summary)
  - [Parsing Modes](#parsing-modes)
  - [Supported Serde Types](#supported-serde-types)
  - [Schema Annotations (`json_attr`)](#schema-annotations-json_attr)
  - [JSON Schema Emitter & `mojn.meta` Helpers](#json-schema-emitter--mojnmeta-helpers)
- [Python Package](#python-package)
- [Benchmarks](#benchmarks)
- [Development & Testing](#development--testing)
- [Credits & Acknowledgments](#credits--acknowledgments)
- [License](#license)

---

## Features

### Flat-Tape Parser & Modes (`Mode`)
- **`Mode.strict` (default)**: Single-pass iterative flat-tape parser with full RFC 8259 validation — 16-byte SIMD ASCII fast-path RFC 3629 UTF-8 validation, strict number grammar, escape & UTF-16 surrogate pair decoding/validation, 512-level nesting depth limit, and cold-path 1-based `line:col` parse errors. Borrows the input buffer (`Span[Byte]` or `StringSpan`) with zero copies.
- **`Mode.eager`**: Strict RFC 8259 validation followed by single-pass materialization into an owned contiguous byte arena with inline 64-bit decoded scalars (`Int64`, `UInt64`, `Float64`). The resulting `JsonDocument[Mode.eager]` has **no lifetime dependency on the source buffer** and guarantees O(1) zero-copy `as_str()`, `key_str()`, `eager_items()`, and direct scalar loads.
- **`Mode.trusted`**: Lazy zero-copy flat-tape parser that skips parse-time validation for maximum throughput (~1 GB/s) on trusted JSON payloads.

### Ergonomic Zero-Copy Views & Fast Paths
- **Compact 32-byte `Json` views**: `TrivialRegisterPassable` value handles with chained navigation (`doc["server"]["ports"][0]`), negative array indexing (`doc["items"][-1]`), and safe missing-chain propagation (`doc["missing"]["nested"][0].is_missing()`).
- **Safe inspection & lookup**: `doc.get("k") -> Optional[Json]`, `doc.get(i) -> Optional[Json]`, `"k" in doc`, `len(doc)`, `val.kind() -> KindTag`, `val.is_kind(Kind.object)`, `val.is_null()`, `val.is_missing()`, `Bool(val)`.
- **Zero-overhead unchecked casts (`Kind`)**: `val[Kind.null]`, `val[Kind.boolean]`, `val[Kind.integer]`, `val[Kind.float]`, `val[Kind.string]`, `val[Kind.str]` (`StringSpan`), `val[Kind.array]` (`JsonArray`), and `val[Kind.object]` (`JsonObject`).
- **Adaptive object key lookup**: Objects with ≤ 8 keys use an inline scan with a cached first-byte `key_tag` (zero hash table allocation). Larger objects automatically promote into an open-addressing `KeyIndex` for O(1) lookups, handling escaped keys and last-write-wins duplicate keys.
- **O(1) array indexing**: Scalar arrays use a `CONTIGUOUS` fast path (direct index arithmetic); nested arrays with > 8 elements build a flat `SLOTTED` index table.
- **Zero-copy strings & streaming**: `string_span()` (zero-copy when unescaped in lazy modes, always `Some` in `Mode.eager`), `as_str()` (guaranteed O(1) in `Mode.eager`), and `write_string_to(writer)` for zero-allocation unescaping directly into any `Writer`.
- **Zero-allocation iterators**: `for elem in arr`, `obj.keys()`, `obj.items()`, `obj.items_span()`, and `obj.eager_items()`.
- **Direct view serialization**: `Json`, `JsonDocument`, `JsonFile`, `JsonObject`, and `JsonArray` all implement `Writable`, so `String(doc)` or `print(val)` emits compact RFC 8259 JSON directly.

### Files & Compile-Time Parsing
- **Zero-copy memory-mapped files**: `parse_json_file(path)` memory-maps JSON files via `mmap` and returns an owning `JsonFile[mode]`. In `Mode.eager`, the file is unmapped immediately after materialization.
- **Compile-time (`comptime`) parsing**: Parse embedded JSON literals at compile time with `try_parse_json[Mode.eager]` and `materialize[...]().take()`.

### Bidirectional Compile-Time Reflection Serde
- **Zero-tape direct streaming deserializer**: `from_json[T](src)` / `try_from_json[T](src)` streams JSON directly into `MaybeUninit[T]` without allocating an intermediate tape or hash index (with automatic partial-initialization cleanup on error).
- **Tape-based deserialization**: `doc.take[T]()` / `doc.try_take[T]()` extracts whole documents or subtrees into typed Mojo values after dynamic inspection.
- **SIMD-accelerated serialization**: `to_json(v)`, `to_json_pretty(v, indent=2)`, `try_to_json(v)`, `write_json(v, writer)`, `write_json_pretty(v, writer, indent=2)`, and `write_json_string(bytes, writer)` using 16-byte SIMD string scanning and escaping.
- **Rich type coverage**: Primitives (all signed/unsigned integer widths, floats, `Bool`, `String`, `StaticString`, `StringSpan`, `NoneType`), containers (`Optional`, `List`, `Array`, `Tuple`, `Set`, `Dict[String, V]`), fieldless `__enum`, untagged/internally tagged/adjacently tagged `__union`, reflectable `OneOf[*Ts]`, ad-hoc `Variant` extraction (`val.take[Int, String]()`), and arbitrary user `struct`s with zero boilerplate.
- **Zero-cost schema annotations (`@__annotation(json_attr....)`)**: `camel_case`, `snake_case`, `kebab_case`, `pascal_case`, `screaming_snake_case`, `screaming_kebab_case`, `rename_all`, `rename`, `alias`, `default`, `default_init`, `skip`, `skip_if_none`, `skip_if_empty`, `deny_unknown_fields`, `flatten`, `tag`, and `content`.
- **OpenAPI 3.1 / JSON Schema Draft 2020-12 emitter (`v0.3.1`)**: `json_schema[T]` and `write_json_schema[T, S: ByteBufferSink]` emit wire-accurate JSON Schema honoring all `json_attr.*` modifiers, fieldless `__enum`, tagged/untagged `__union` (`oneOf` + OpenAPI 3.1 `discriminator`), `OneOf[*Ts]`, recursive cycle detection (`$defs`/`$ref` with configurable `ref_prefix`), upfront `max_depth` enforcement (`DEFAULT_SCHEMA_MAX_DEPTH = 32`, writing 0 bytes on `JsonErrorKind.max_depth`), custom `JsonSchemaOverride` leaf schemas (`write_raw_to_sink`), and zero steady-state heap allocations on pre-sized `ByteBufferSink`s.
- **Public read-only `mojn.meta` (`v0.3.1`)**: 21 zero-private-API compile-time metadata helpers for downstream schema registries and web frameworks (`type_rename_all`, `struct_deny_unknown`, `union_tag`, `union_content`, `effective_field_name`, `effective_case_name`, `field_is_required`, `is_fieldless_enum`, `is_json_union`, `is_one_of`, etc.).

### Flexible Error Handling
- Raising APIs (`parse_json`, `parse_json_file`, `from_json`, `take`) for ergonomic scripts and services.
- Non-raising linear `Result[T, E]` APIs (`try_parse_json`, `try_from_json`, `try_take`, `try_to_json`) with `.is_ok()`, `.is_err()`, `.take()`, `.take_error()`, `.as_optional()`, `.or_else(default)`, `.unwrap_value()`, and `.unwrap_error()`.

---

## Installation

### Requirements

- [Pixi](https://pixi.sh) package manager
- Mojo `1.3.0.dev2026120805` (pinned via the `https://conda.modular.com/max-nightly/` channel; nightly updates are explicit)
- Supported platforms: `osx-arm64` (Apple Silicon), `linux-64`, and `linux-aarch64`

### Option 1: Pixi Git Dependency (Recommended)

`mojn` provides a clean Mojo-only `pixi.toml` using `pixi-build-mojo` (`>=0.2.10,<1`, `--Werror`) with zero Python runtime dependencies and can be added directly from GitHub in your project's `pixi.toml`:

```toml
[workspace]
channels = ["https://conda.modular.com/max-nightly/", "conda-forge"]
platforms = ["osx-arm64", "linux-64", "linux-aarch64"]
preview = ["pixi-build"]

[dependencies]
mojo = "==1.3.0.dev2026120805"
mojn = { git = "https://github.com/IbarraSamuel/mojn.git", branch = "main" }
```

Then install and run:

```bash
pixi install
pixi run mojo run your_app.mojo
```

### Option 2: Local Path Dependency

For local development alongside a checkout of `mojn`:

```toml
[dependencies]
mojn = { path = "../mojn" }
```

### Option 3: Precompile `.mojoc` Manually

Clone the repository, precompile the package, and pass `-I` to `mojo`:

```bash
git clone https://github.com/IbarraSamuel/mojn.git
cd mojn
pixi run precompile
# Produces package/mojn.mojoc

mojo run -I /path/to/mojn/package your_app.mojo
```

---

## Quickstart

```mojo
from mojn import Kind, from_json, json_attr, parse_json, to_json


@__annotation(json_attr.camel_case)
@fieldwise_init
struct User(Copyable, Movable):
    var user_id: Int64
    var display_name: String
    @__annotation(json_attr.skip_if_none)
    var email: Optional[String]


def main() raises:
    # 1. Dynamic zero-copy view
    var doc = parse_json('{"userId":1,"displayName":"Alice","roles":["admin"]}')
    print(doc["displayName"][Kind.str], doc["roles"][0][Kind.str])

    # 2. Fast zero-tape struct deserialization
    var user = from_json[User]('{"userId":1,"displayName":"Alice"}')

    # 3. SIMD-accelerated serialization (omits `email` since it is None)
    print(to_json(user))  # {"userId":1,"displayName":"Alice"}
```

---

## Examples

### Parsing Modes & Ownership

Choose `Mode.strict` (default) for validated zero-copy views, `Mode.trusted` for maximum throughput on trusted input, or `Mode.eager` when the parsed document must outlive the source buffer or when you want O(1) unescaped string views and pre-decoded 64-bit numbers.

```mojo
from mojn import JsonDocument, Kind, Mode, parse_json


def load_owned(var raw: String) raises -> JsonDocument[Mode.eager]:
    var doc = parse_json[Mode.eager](raw)
    _ = raw^  # Source buffer is dropped; `doc` owns its materialized arena
    return doc^


def main() raises:
    var raw = '{"msg":"hello\\nworld","count":42}'

    # Strict lazy zero-copy (default)
    var strict_doc = parse_json(raw)
    print(strict_doc["msg"][Kind.string])  # Decodes escapes on demand

    # Trusted lazy zero-copy (skips validation for peak throughput)
    var trusted_doc = parse_json[Mode.trusted](raw)
    print(trusted_doc["count"][Kind.integer])

    # Eager owned document (outlives source buffer, guaranteed O(1) as_str())
    var eager_doc = load_owned(String(raw))
    print(eager_doc["msg"].as_str())  # "hello\nworld" (zero-copy StringSpan)
    print(String(eager_doc))          # Re-serializes to compact JSON
```

### Dynamic Views, Fast Casts & Iterators

Missing keys and out-of-bounds indices propagate safely as `KindTag.missing` instead of raising, so deep optional lookups never require nested `try` blocks.

```mojo
from mojn import Kind, KindTag, Mode, parse_json


def main() raises:
    var src = '{"server":{"host":"127.0.0.1","ports":[80,443]},"msg":"hi\\nthere"}'
    var doc = parse_json[Mode.eager](src)

    # Chained lookup + negative array indexing
    print(doc["server"]["host"][Kind.str])      # 127.0.0.1
    print(doc["server"]["ports"][-1][Kind.integer])  # 443

    # Missing-chain propagation
    var missing = doc["does"]["not"]["exist"][0]
    print(missing.is_missing(), missing.kind() == KindTag.missing)  # True True

    # Safe `get` and membership test
    if "server" in doc:
        if case .some(ports) = doc["server"].get("ports"):
            print("Port count:", len(ports))

    # Typed container views & zero-allocation iteration
    var arr = doc["server"]["ports"][Kind.array]
    for port in arr:
        print(port[Kind.integer])

    var obj = doc["server"][Kind.object]
    for key, val in obj.eager_items():  # Zero-alloc (StringSpan, Json) in Mode.eager
        print(key, "=", val)

    # Stream unescaped strings directly into any Writer without heap allocation
    var buf = String()
    doc["msg"].write_string_to(buf)
    print(buf)
```

### Memory-Mapped File Parsing

Parse JSON files directly from disk with zero intermediate file read copies:

```mojo
from mojn import Kind, Mode, parse_json_file


def main() raises:
    # Lazy zero-copy mmap (mapping stays alive inside `JsonFile` until drop)
    var f_strict = parse_json_file("config.json")
    print(f_strict["name"][Kind.str])

    # Eager mmap (materializes into owned arena and immediately unmaps the file)
    var f_eager = parse_json_file[Mode.eager]("config.json")
    print(f_eager["name"].as_str())
```

### Compile-Time (`comptime`) JSON Parsing

Parse embedded configuration or schema JSON at compile time using `try_parse_json[Mode.eager]`:

```mojo
from mojn import Kind, Mode, try_parse_json


def main() raises:
    comptime EMBEDDED = '{"service":"mojn","workers":8}'
    comptime PARSED = try_parse_json[Mode.eager](EMBEDDED)

    var doc = materialize[PARSED]().take()
    print(doc["service"].as_str(), doc["workers"][Kind.integer])
```

### Non-Raising Error Handling (`Result`)

All raising APIs raise a typed `JsonError` (with `kind: JsonErrorKind`, `message`, `line`, and `column`), and all `try_*` functions return a linear `Result[T, JsonError]` that must be explicitly consumed (`.take()`, `.take_error()`, `.as_optional()`, `.or_else(...)`):

```mojo
from mojn import try_from_json, try_parse_json


@fieldwise_init
struct Point(Copyable, Movable):
    var x: Int
    var y: Int


def main() raises:
    # Parse errors include 1-based line:col locations
    var bad_parse = try_parse_json('{\n  "ok": 1,\n  "bad": tru\n}')
    if bad_parse.is_err():
        print(bad_parse^.take_error())  # JSON parse error at 3:10: ...
    else:
        bad_parse^.forget()

    # Fallback default on deserialization failure
    var pt = try_from_json[Point]('{"x": 1}').or_else(Point(0, 0))
    print(pt.x, pt.y)  # 0 0
```

### Struct Serde & Schema Annotations

Attach zero-cost compile-time metadata with `@__annotation(json_attr....)` to customize field casing, defaults, aliases, unknown-field validation, conditional skipping, and flattening:

```mojo
from std.collections import Dict

from mojn import from_json, json_attr, parse_json, to_json


@__annotation(json_attr.camel_case, json_attr.deny_unknown_fields)
@fieldwise_init
struct BrandRecord(Copyable, Movable):
    @__annotation(json_attr.default_init)
    var brand_id: Int64

    @__annotation(json_attr.alias("code"))
    var serial_number: Int64

    var display_name: String

    @__annotation(json_attr.default(True))
    var is_active: Bool

    @__annotation(json_attr.skip_if_none)
    var notes: Optional[String]

    @__annotation(json_attr.skip_if_empty)
    var tags: List[String]

    @__annotation(json_attr.skip, json_attr.default(0))
    var internal_cache: Int


@fieldwise_init
struct Meta(Copyable, Movable):
    var version: Int
    var region: String


@fieldwise_init
struct Envelope(Copyable, Movable):
    var id: Int64

    @__annotation(json_attr.flatten)
    var meta: Meta

    @__annotation(json_attr.flatten)
    var extra: Dict[String, Int]


def main() raises:
    var raw = '{"code":1001,"displayName":"Optic","tags":[]}'

    # Zero-tape direct deserialization
    var rec = from_json[BrandRecord](raw)
    # Tape-based extraction produces the exact same struct
    var rec2 = parse_json(raw).take[BrandRecord]()

    # `notes` (None), `tags` (empty), and `internal_cache` (skip) are omitted
    print(to_json(rec))
    # {"brandId":0,"serialNumber":1001,"displayName":"Optic","isActive":true}

    # Flattened nested struct + catch-all Dict for extra keys
    var env = from_json[Envelope](
        '{"id":42,"version":2,"region":"us-east","retries":3,"timeout":500}'
    )
    print(env.meta.region, env.extra["retries"])  # us-east 3
```

### Enums, Unions, `OneOf` & Ad-Hoc `Variant`

`mojn` supports fieldless `__enum`, untagged/internally tagged/adjacently tagged `__union`, `OneOf[*Ts]` struct fields, and ad-hoc `Variant` extraction from `Json` views:

```mojo
from mojn import OneOf, from_json, json_attr, parse_json, to_json


@__annotation(json_attr.kebab_case)
__enum Role(Copyable, Equatable, Movable, Writable):
    case super_admin
    case store_staff


@fieldwise_init
struct TcpEndpoint(Copyable, Movable):
    var host: String
    var port: Int


@fieldwise_init
struct UnixEndpoint(Copyable, Movable):
    var socket: String


# Adjacently tagged union: {"kind":"ping"} or {"kind":"connect","payload":{...}}
@__annotation(json_attr.tag("kind"), json_attr.content("payload"))
__union TaggedEvent(Copyable, Movable):
    case ping()
    case connect(TcpEndpoint)


# Internally tagged union: {"type":"tcp","host":"...","port":80}
@__annotation(json_attr.tag("type"))
__union InternalEndpoint(Copyable, Movable):
    case tcp(TcpEndpoint)
    case unix(UnixEndpoint)


# Untagged union: matches first compatible variant
__union UntaggedTarget(Copyable, Movable):
    case tcp(TcpEndpoint)
    case unix(UnixEndpoint)


@fieldwise_init
struct PolyConfig(Movable):
    var role: Role
    var listen: OneOf[Int, String]
    var targets: List[UntaggedTarget]


def main() raises:
    var cfg = from_json[PolyConfig](
        '{"role":"super-admin","listen":8080,"targets":[{"host":"10.0.0.1","port":9000},{"socket":"/tmp/app.sock"}]}'
    )
    if cfg.listen.isa[Int]():
        print("Listening on port", cfg.listen[Int])

    var ev = from_json[TaggedEvent](
        '{"kind":"connect","payload":{"host":"localhost","port":5432}}'
    )
    print(to_json(ev))

    var ie = from_json[InternalEndpoint]('{"type":"unix","socket":"/run/s.sock"}')
    print(to_json(ie))

    # Ad-hoc multi-type extraction into std.utils.Variant
    var doc = parse_json('{"v":"hello"}')
    var v = doc["v"].take[Int, String]()
    if v.isa[String]():
        print(v[String])
```

### Containers, Pretty Printing & Streaming Writers

```mojo
from std.collections import Array, Dict, Set

from mojn import from_json, to_json, to_json_pretty, write_json, write_json_pretty


def main() raises:
    var arr = from_json[Array[Int, 3]]("[10, 20, 30]")
    var tup = from_json[Tuple[String, Int, Bool]]('["ok", 7, true]')
    var ids = from_json[Set[Int]]("[1, 2, 2, 3]")
    var scores = from_json[Dict[String, Int]]('{"alice":95,"bob":87}')

    print(to_json(arr))                    # [10,20,30]
    print(to_json(tup))                    # ["ok",7,true]
    print(len(ids))                        # 3
    print(to_json_pretty(scores, indent=2))

    # Stream directly into any `Writer`
    var out = String()
    write_json(scores, out)
    write_json_pretty(arr, out, indent=4)
```

### JSON Schema 2020-12, `JsonSchemaOverride` & `mojn.meta`

Emit OpenAPI 3.1 / JSON Schema Draft 2020-12 directly from any Mojo type with `json_schema[T]` or zero-allocation `write_json_schema[T, S: ByteBufferSink]`, override leaf schemas on custom codecs with `JsonSchemaOverride` + `write_raw_to_sink`, and inspect `json_attr.*` metadata cleanly via `mojn.meta`:

```mojo
from mojn import (
    ByteBufferSink,
    DEFAULT_SCHEMA_MAX_DEPTH,
    JsonError,
    JsonSchemaOverride,
    OneOf,
    json_attr,
    json_schema,
    write_json_schema,
    write_raw_to_sink,
)
from mojn.meta import (
    effective_field_name,
    field_is_required,
    struct_deny_unknown,
)


struct Base64Blob(Copyable, JsonSchemaOverride, Movable):
    var raw: String

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(sink, '{"type":"string","contentEncoding":"base64"}')


@__annotation(json_attr.camel_case, json_attr.deny_unknown_fields)
@fieldwise_init
struct OrderPayload(Copyable, Movable):
    @__annotation(json_attr.rename("order_code"), json_attr.alias("code"))
    var serial_code: String
    var blob_data: Base64Blob
    var target: OneOf[Int64, String]

    @__annotation(json_attr.default(True))
    var is_active: Bool


def main() raises:
    # 1. Convenience String schema (with optional `$schema` URI or OpenAPI `ref_prefix`)
    var schema = json_schema[OrderPayload](include_schema_uri=True)
    print(schema)

    # 2. Zero-alloc streaming into any `ByteBufferSink` (`String` conforms via `__extension`)
    var buf = String(capacity_bytes=512)
    write_json_schema[OrderPayload](
        buf,
        max_depth=DEFAULT_SCHEMA_MAX_DEPTH,
        ref_prefix="#/components/schemas/OrderPayload/$defs/",
    )

    # 3. Public read-only compile-time metadata via `mojn.meta` (zero private hooks)
    print(
        struct_deny_unknown[OrderPayload](),       # True
        effective_field_name[OrderPayload, 0](),   # order_code
        effective_field_name[OrderPayload, 1](),   # blobData
        field_is_required[OrderPayload, 3](),      # False (has default)
    )
```

---

## API Reference Summary

### Parsing Modes

| Mode | Validation | Source Lifetime | Zero-Copy `StringSpan` | Scalar Storage | Best For |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `Mode.strict` *(default)* | Full RFC 8259 + UTF-8 | Borrows input buffer | Unescaped strings (`string_span()` / `Kind.str`) | Decoded lazily | General-purpose zero-copy parsing |
| `Mode.eager` | Full RFC 8259 + UTF-8 | **Owned** (outlives source) | **All strings** (`as_str()` / `eager_items()`) | Inline 64-bit (`Int64`/`UInt64`/`Float64`) | Cached documents, `comptime`, repeated lookups |
| `Mode.trusted` | Skipped at parse time | Borrows input buffer | Unescaped strings (`string_span()` / `Kind.str`) | Decoded lazily | Peak throughput on trusted/internal JSON |

### Supported Serde Types

| Category | Supported Mojo Types |
| :--- | :--- |
| **Primitives** | `Bool`, `Int`, `Int64`, `Int32`, `Int16`, `Int8`, `UInt`, `UInt64`, `UInt32`, `UInt16`, `UInt8`, `Float64`, `Float32`, `String`, `StaticString` *(ser)*, `StringSpan` *(ser & `take`)*, `NoneType` |
| **Containers** | `Optional[T]`, `List[T]`, `Array[T, N]`, `Tuple[...]`, `Set[T]`, `Dict[String, V]` |
| **Sum / Polymorphic** | Fieldless `__enum`, `__union` (untagged, internally tagged, adjacently tagged), `OneOf[*Ts]`, ad-hoc `val.take[A, B, ...]()` → `Variant[A, B, ...]` |
| **User Structs** | Any `struct` via compile-time reflection (no custom traits or boilerplate needed) |

### Schema Annotations (`json_attr`)

| Annotation | Applies To | Description |
| :--- | :--- | :--- |
| `json_attr.camel_case`, `snake_case`, `kebab_case`, `pascal_case`, `screaming_snake_case`, `screaming_kebab_case` | `struct`, `__enum`, `__union` | Rename all struct fields or enum/union case names at compile time |
| `json_attr.rename_all(CaseStyle.xxx)` | `struct`, `__enum`, `__union` | Explicit case style conversion |
| `json_attr.rename("name")` | Field | Override the JSON key name for a single field |
| `json_attr.alias("alt")` | Field | Accept an alternate JSON key during deserialization (repeatable) |
| `json_attr.default(val)` | Field | Use `val` when the field is absent in JSON (supports strings, bools, numeric conversions, enums, copyable values) |
| `json_attr.default_init` | Field | Default-initialize a `Defaultable` field when absent in JSON |
| `json_attr.skip` | Field | Omit during serialization; initialize via default/default_init on deserialization |
| `json_attr.skip_if_none` | Field (`Optional[T]`) | Omit field during serialization when `None` |
| `json_attr.skip_if_empty` | Field (`String`, `Optional`, `List`, `Dict`, `Set`) | Omit field during serialization when empty or `None` |
| `json_attr.deny_unknown_fields` | `struct` | Reject JSON objects containing unexpected keys |
| `json_attr.flatten` | Field (`struct` or `Dict[String, V]`) | Inline nested struct fields or capture unknown keys into a `Dict` |
| `json_attr.tag("key")` | `__union` | Use internally tagged representation (`{"key": "case", ...}`) |
| `json_attr.content("key")` | `__union` (with `tag`) | Use adjacently tagged representation (`{"tag": "case", "key": payload}`) |

### JSON Schema Emitter & `mojn.meta` Helpers

**Top-level `mojn` schema exports (`v0.3.1`):**

| Symbol | Signature / Purpose |
| :--- | :--- |
| `DEFAULT_SCHEMA_MAX_DEPTH` | `comptime DEFAULT_SCHEMA_MAX_DEPTH: Int = 32` |
| `write_json_schema` | `write_json_schema[T: AnyType, S: ByteBufferSink](mut sink: S, max_depth: Int = DEFAULT_SCHEMA_MAX_DEPTH, ref_prefix: StringSpan = "#/$defs/", include_schema_uri: Bool = False) raises JsonError` — upfront cycle & depth scan (writes 0 bytes on `JsonErrorKind.max_depth`; `alloc_spy == 0` on pre-sized sinks) |
| `json_schema` | `json_schema[T: AnyType](max_depth: Int = DEFAULT_SCHEMA_MAX_DEPTH, ref_prefix: StringSpan = "#/$defs/", include_schema_uri: Bool = False) raises JsonError -> String` |
| `trait JsonSchemaOverride` | `@staticmethod def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError` — custom leaf schema hook for codecs |
| `write_raw_to_sink` | `write_raw_to_sink[S: ByteBufferSink](mut sink: S, raw: StringSpan)` — zero-alloc raw UTF-8 byte writer for `JsonSchemaOverride` implementations |

**Public read-only `mojn.meta` module (21 compile-time helpers, zero private hooks):**

| Category | Helpers |
| :--- | :--- |
| **Type & Union Metadata** | `type_rename_all[T]()`, `struct_deny_unknown[T]()`, `union_tag[E]()`, `union_content[E]()` |
| **Type Classification** | `is_fieldless_enum[T]()`, `is_json_union[T]()`, `is_one_of[T]()` |
| **Enum & Union Cases** | `enum_case_count[E]()`, `effective_case_name[E, idx]()` |
| **Field Names & Aliases** | `field_explicit_rename[T, idx]()`, `effective_field_name[T, idx]()`, `field_alias_count[T, idx]()`, `field_alias_at[T, idx, target_alias]()` |
| **Field Modifiers & Defaults** | `field_is_skipped[T, idx]()`, `field_is_flattened[T, idx]()`, `field_skip_if_none[T, idx]()`, `field_skip_if_empty[T, idx]()`, `field_has_default_value[T, idx]()`, `field_has_default_init[T, idx]()`, `field_has_default[T, idx]()`, `field_is_required[T, idx]()` |

---

## Benchmarks

Single-core throughput measured on **Apple M1** with **Mojo 1.3.0 nightly** (`mojo build -O3`, see [comparisson.md](comparisson.md) for the full cross-language benchmark suite vs. `yyjson`, `simdjson`, `Glaze`, `sonic-rs`, `EmberJson`, `serde_json`, and Python):

| Benchmark | Throughput |
| :--- | ---: |
| `to_json(List[BenchItem])` (direct-to-`String` SIMD reflection serializer) | **2,750 – 2,850 MB/s** |
| `to_json(List[WideItem])` (16-field struct serializer) | **2,530 – 2,740 MB/s** |
| `doc.to_json()` (`twitter.json`, iterative DOM write) | **3,260 – 3,300 MB/s** (`Strict`) / **2,460 – 2,510 MB/s** (`Eager`) |
| `from_json[List[BenchItem]]` (zero-tape direct reflection, in-order / reversed) | **1,260 – 1,280 MB/s** / **1,135 – 1,165 MB/s** |
| `from_json[List[WideItemBorrowed]]` (zero-copy `StringSpan` struct fields) | **1,590 – 1,605 MB/s** |
| `query_pointer` / `CursorParser` (`twitter.json` RFC 6901 pointer) | **3,200 – 3,290 MB/s** (`Strict`) / **3,920 – 4,050 MB/s** (`Trusted`) |
| `open_cursor` / `CursorParser` (`twitter.json` sparse query) | **2,860 – 2,915 MB/s** (`Strict`) / **3,480 – 3,820 MB/s** (`Trusted`) |
| `JsonParser.parse_padded[index_keys=False]` (`citm_catalog.json`) | **2,530 – 2,580 MB/s** (`Strict`) / **2,325 – 2,370 MB/s** (`Eager`) |
| `JsonParser.parse_padded[index_keys=False]` (`twitter.json`) | **1,980 – 2,100 MB/s** (`Strict`) / **2,620 – 2,660 MB/s** (`Trusted`) |
| `dom_read` (`wide_struct`, `Mode.eager` + `KeyIndex`) | **23,600 – 24,300 MB/s** |

Run the built-in benchmark suite on your own hardware:

```bash
pixi run bench
```

### Why It's Fast

- **64-byte SIMD Stage-1 indexer + fused Keiser-Lemire UTF-8**: Classifies structural tokens, quotes, escapes (`pmull64`/`pclmulqdq`), control chars, and UTF-8 in a single 64-byte NEON/AVX2 pass.
- **On-Demand `JsonCursor` & RFC 6901 `query_pointer`**: Navigates Stage-1 token indices directly with O(tokens) bracket-depth fast-skipping and zero tape allocation (`CursorParser` reuses Stage-1 buffers for zero steady-state allocations).
- **32-byte flat-tape `Node`s + opt-in `index_keys`**: Contiguous cache-friendly layout with adaptive O(1) `KeyIndex` lookups (`index_keys=True`, default) or maximum-throughput unindexed parsing (`index_keys=False`) and reusable `JsonParser` / 64B-padded `PaddedJson`.
- **Glaze-style zero-tape `from_json[T]`**: Compile-time unrolled speculative `"key":` word-compare fast path, compile-time first-byte LUT / `UInt16` perfect-hash out-of-order dispatch, single-pass fused SIMD string unescaping, Eisel-Lemire fast floats, and zero-copy borrowed `StringSpan` struct fields.
- **Direct-to-`String` SIMD `to_json`**: Writes straight into the destination `String` buffer with compile-time pre-quoted keys, speculative 16-byte SIMD copy-while-escaping with a 256-entry escape LUT, division-free 8-digit integer formatting, and native `UInt128` Dragonbox floats.

---

## Development & Testing

```bash
# Run all test suites (parsing, views, serde)
pixi run tests

# Run individual test suites
pixi run test-parsing
pixi run test-views
pixi run test-serde
pixi run test-schema

# Run throughput benchmarks
pixi run bench

# Precompile package/mojn.mojoc
pixi run precompile

# Format Mojo sources and tests
pixi run format

# Build the Python CPython extension (`python/mojn/_mojn.so`)
pixi run build-python

# Run the Python pytest suite (builds via Hatchling & uv)
pixi run test-python
```

---

## Python Package

`mojn` is also packaged as a root Python library backed by a native Mojo CPython extension (`python/mojn/_mojn.so`), built automatically via Hatchling (`hatch_build.py`).

### Installation

While `mojn` pins Mojo nightly (`1.3.0.dev2026120805`), installing the Python package pulls **`mojo-compiler`** from Modular's nightly wheel index:

```bash
# Install from PyPI with pip
python -m pip install mojn --extra-index-url https://whl.modular.com/nightly/simple/ --pre

# Or install with uv
uv pip install mojn --extra-index-url https://whl.modular.com/nightly/simple/ --index-strategy unsafe-best-match --prerelease=allow

# Local development & pytest with uv
uv sync --no-install-project --group dev --group test
uv run --no-build-isolation --reinstall-package mojn --group dev --group test pytest

# Build sdist and portable platform-tagged wheel locally
uv build --no-build-isolation
```

### Python Quickstart

```python
import decimal
import mojn

# 1. Drop-in `json`-compatible API (accepts str, bytes, bytearray; GIL-released SIMD parsing)
data = mojn.loads('{"title": "mojn", "price": 19.99}', parse_float=decimal.Decimal)
cfg = mojn.load_file("config.json")  # zero-copy mmap in Mojo

# 2. Lazy native document & views (O(1) lookups without materializing the full dict)
doc = mojn.parse_file("config.json")
port = doc["server"]["port"]                   # native int
first_route = doc.at_pointer("/routes/0/path") # RFC 6901 JSON Pointer
server_dict = doc["server"].to_dict()
compact_json = doc.to_json()

# 3. Zero-tape On-Demand RFC 6901 JSON Pointer query (Stage-1 fast skip, GIL released)
user = mojn.query_pointer(b'{"users": [{"name": "alice"}, {"name": "bob"}]}', "/users/1/name")

# 4. High-throughput SIMD serialization (`str`, UTF-8 `bytes`, or stream)
text = mojn.dumps({"server": {"host": "127.0.0.1", "port": 8080}}, indent=2, sort_keys=True)
raw_bytes = mojn.dumps_bytes({"ok": True})

# 5. Fast RFC 8259 validation (100% Mojo, GIL released)
mojn.validate(raw_bytes)
```

---

## Credits & Acknowledgments

`mojn` builds on published algorithms and techniques pioneered by the high-performance JSON and parsing community:

- **[simdjson](https://github.com/simdjson/simdjson) & [simdutf](https://github.com/simdutf/simdutf)** *(Geoff Langdale, Daniel Lemire, John Keiser — Apache-2.0)*: 64-byte SIMD Stage-1 structural indexing, odd-backslash parity escape masking, carryless-multiply (`pmull64`/`pclmulqdq`) quote-interior masking, vectorized Keiser-Lemire UTF-8 validation, On-Demand cursor architecture, and 64-byte SIMD padding.
- **[fast_float](https://github.com/fastfloat/fast_float)** *(Daniel Lemire, Michael Eisel, Noble Mushtak — Apache-2.0 / MIT / BSL-1.0)* & **William D. Clinger** *(PLDI 1990)*: Clinger fast path, Eisel-Lemire + Mushtak-Lemire 128-bit truncated power-of-5 binary64 parsing, and SWAR 4/8-digit decimal parsing *(Johnny Lee & Daniel Lemire)*.
- **[Dragonbox](https://github.com/jk-jeon/dragonbox)** *(Junekey Jeon — Apache-2.0 / BSL-1.0)*: Shortest round-trip binary64-to-decimal float conversion and branchless trailing-zero removal.
- **[EmberJson](https://github.com/bgreni/EmberJson)** *(Brian Grenier — Apache-2.0)*: Mojo ARM64 NEON / x86-64 AVX2 LLVM intrinsic feature-gating and `__is_run_in_comptime_interpreter` guard patterns.
- **[Glaze](https://github.com/stephenberry/glaze)** *(Stephen Berry — MIT)*: Compile-time pre-quoted `"key":` direct-matching struct deserialization, compile-time out-of-order key dispatch, single-pass fused SIMD string unescaping, and direct-to-`String` unchecked serialization.
- **[sonic-rs](https://github.com/cloudwego/sonic-rs)** *(ByteDance / CloudWeGo — Apache-2.0)*: Speculative 16-byte SIMD copy-while-escaping with a 256-entry escape LUT.
- **[yyjson](https://github.com/ibireme/yyjson)** *(YaoYuan — MIT)*, **James Anhalt** *(`jeaiii`)*, & **Andrei Alexandrescu**: Two-digit lookup table (`00..99`) integer formatting, division-free multiply-shift 8-digit splitting, and 64-byte SIMD input padding.

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for detailed file-by-file attributions and license notices.

---

## License

MIT License — see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for details.
