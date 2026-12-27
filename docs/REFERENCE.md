# mojn Reference

Complete technical reference, examples, API tables, benchmarks, and development instructions for `mojn` (`1.3.0`). For a concise overview and quickstart, see [README.md](../README.md).

- For coding agents working **in** this repository: [AGENTS.md](../AGENTS.md)
- For coding agents **using** `mojn` in downstream Mojo `1.3.0` or Python projects: [AGENTS_USAGE.md](AGENTS_USAGE.md)
- For cross-language benchmark methodology and analysis: [comparisson.md](../comparisson.md)

---

## Table of Contents

- [Installation](#installation)
  - [Requirements](#requirements)
  - [Mojo via Pixi (`prefix.dev/mojo-forge`)](#mojo-via-pixi-prefixdevmojo-forge)
  - [Mojo via Pixi Git Dependency](#mojo-via-pixi-git-dependency)
  - [Mojo via Local Path Dependency](#mojo-via-local-path-dependency)
  - [Manual `.mojoc` Precompilation](#manual-mojoc-precompilation)
  - [Python Package](#python-package-install)
- [Architecture & Features](#architecture--features)
  - [Flat-Tape Parser & Modes](#flat-tape-parser--modes)
  - [Zero-Copy Views, `KeyIndex` & Fast Paths](#zero-copy-views-keyindex--fast-paths)
  - [Reusable Parsers, `PaddedJson` & On-Demand Cursor](#reusable-parsers-paddedjson--on-demand-cursor)
  - [Web Hardening & `ParseLimits`](#web-hardening--parselimits)
  - [Memory-Mapped Files & `comptime` Parsing](#memory-mapped-files--comptime-parsing)
  - [Bidirectional Reflection Serde & Custom Codecs](#bidirectional-reflection-serde--custom-codecs)
  - [JSON Schema 2020-12 Emitter & `mojn.meta`](#json-schema-2020-12-emitter--mojnmeta)
  - [Error Handling (`JsonError` & Linear `Result`)](#error-handling-jsonerror--linear-result)
- [Mojo Examples](#mojo-examples)
  - [Parsing Modes & Ownership](#parsing-modes--ownership)
  - [Dynamic Views, Non-Trapping Accessors, Fast Casts & Iterators](#dynamic-views-non-trapping-accessors-fast-casts--iterators)
  - [Reusable `JsonParser`, `PaddedJson`, `CursorParser` & RFC 6901 JSON Pointer](#reusable-jsonparser-paddedjson-cursorparser--rfc-6901-json-pointer)
  - [Web Hardening (`ParseLimits`)](#web-hardening-parselimits)
  - [Memory-Mapped File Parsing](#memory-mapped-file-parsing)
  - [Compile-Time (`comptime`) JSON Parsing](#compile-time-comptime-json-parsing)
  - [Non-Raising Error Handling (`Result`)](#non-raising-error-handling-result)
  - [Struct Serde, Borrowed `StringSpan` & Schema Annotations](#struct-serde-borrowed-stringspan--schema-annotations)
  - [Enums, Unions, `OneOf` & Ad-Hoc `Variant`](#enums-unions-oneof--ad-hoc-variant)
  - [Custom Codecs & `ByteBufferSink`](#custom-codecs--bytebuffersink)
  - [Containers, Pretty Printing & Streaming Writers](#containers-pretty-printing--streaming-writers)
  - [JSON Schema 2020-12, `JsonSchemaOverride` & `mojn.meta`](#json-schema-2020-12-jsonschemaoverride--mojnmeta)
- [Mojo API Reference](#mojo-api-reference)
  - [Parsing Modes (`Mode`)](#parsing-modes-mode)
  - [`ParseLimits` & Constants](#parselimits--constants)
  - [`JsonError` & `JsonErrorKind`](#jsonerror--jsonerrorkind)
  - [`Json` View Accessors & Casts](#json-view-accessors--casts)
  - [Supported Serde Types](#supported-serde-types)
  - [Schema Annotations (`json_attr` & `CaseStyle`)](#schema-annotations-json_attr--casestyle)
  - [Custom Codec & Sink Traits](#custom-codec--sink-traits)
  - [JSON Schema Emitter & `mojn.meta` Helpers](#json-schema-emitter--mojnmeta-helpers)
- [Python Package](#python-package)
  - [Python Quickstart](#python-quickstart)
  - [Python API Summary](#python-api-summary)
- [Benchmarks](#benchmarks)
  - [Why It's Fast](#why-its-fast)
- [Development & Testing](#development--testing)
- [Credits & Acknowledgments](#credits--acknowledgments)
- [License](#license)

---

## Installation

### Requirements

- **Mojo library**: [Pixi](https://pixi.sh) and Mojo `1.3.0` (`mojo-compiler ==1.3.0`) on `osx-arm64` (Apple Silicon), `linux-64`, or `linux-aarch64`.
- **Python package**: Python `>=3.13` (tested on `3.13` and `3.14`), `mojo-compiler==1.3.0` (installed automatically from PyPI).

### Mojo via Pixi (`prefix.dev/mojo-forge`)

Prebuilt `.conda` packages containing `lib/mojo/mojn.mojoc` are published to `https://prefix.dev/mojo-forge` with zero Python runtime dependencies:

```toml
[workspace]
channels = ["https://conda.modular.com/max/", "https://prefix.dev/mojo-forge", "conda-forge"]
platforms = ["osx-arm64", "linux-64", "linux-aarch64"]

[dependencies]
mojo = "==1.3.0"
mojn = ">=1.3.0"
```

```bash
pixi install
pixi run mojo run your_app.mojo
```

### Mojo via Pixi Git Dependency

`mojn` builds cleanly as a Mojo-only package using `pixi-build-mojo` (`>=0.3.0,<1`, `format = "precompiled"`, `--Werror`) with zero Python runtime dependencies:

```toml
[workspace]
channels = ["https://conda.modular.com/max/", "conda-forge"]
platforms = ["osx-arm64", "linux-64", "linux-aarch64"]
preview = ["pixi-build"]

[dependencies]
mojo = "==1.3.0"
mojn = { git = "https://github.com/IbarraSamuel/mojn.git", branch = "main" }
```

### Mojo via Local Path Dependency

For local development alongside a checkout of `mojn`:

```toml
[workspace]
preview = ["pixi-build"]

[dependencies]
mojo = "==1.3.0"
mojn = { path = "../mojn" }
```

### Manual `.mojoc` Precompilation

Clone the repository, precompile `package/mojn.mojoc`, and pass `-I` to `mojo`:

```bash
git clone https://github.com/IbarraSamuel/mojn.git
cd mojn
pixi run precompile
# Produces package/mojn.mojoc

mojo run -I /path/to/mojn/package your_app.mojo
```

### Python Package Install

`mojn` pins `mojo-compiler==1.3.0` directly from PyPI:

```bash
# Install from PyPI with pip
python -m pip install mojn

# Or install with uv
uv pip install mojn

# Local development & pytest with uv
uv sync --no-install-project --group dev --group test
uv run --no-build-isolation --reinstall-package mojn --group dev --group test pytest

# Build sdist and portable platform-tagged wheel locally
uv build --no-build-isolation
```

---

## Architecture & Features

### Flat-Tape Parser & Modes

- **`Mode.strict` (default)**: Single-pass iterative flat-tape parser with full RFC 8259 validation — 64-byte SIMD Stage-1 structural indexing, fused Keiser-Lemire RFC 3629 UTF-8 validation (with automatic scalar fallback on non-AVX2 targets), strict number grammar, escape and UTF-16 surrogate pair decoding/validation, 512-level default nesting depth limit (`DEFAULT_MAX_DEPTH`), and cold-path 1-based `line:col` diagnostics. Borrows the input buffer (`ImmSpan[Byte]` or `StringSpan`) with zero copies.
- **`Mode.eager`**: Strict RFC 8259 validation followed by single-pass materialization into an owned contiguous byte arena with inline 64-bit decoded scalars (`Int64`, `UInt64`, `Float64`). The resulting `JsonDocument[Mode.eager]` has **no lifetime dependency on the source buffer** and guarantees O(1) zero-copy `as_str()`, `key_span()`, `eager_items()`, and direct scalar loads.
- **`Mode.trusted`**: Lazy zero-copy flat-tape parser that skips parse-time validation for maximum throughput on trusted JSON payloads.

### Zero-Copy Views, `KeyIndex` & Fast Paths

- **Compact 32-byte `Json` views**: `TrivialRegisterPassable` value handles with chained navigation (`doc["server"]["ports"][0]`), negative array indexing (`doc["items"][-1]`), and safe missing-chain propagation (`doc["missing"]["nested"][0].is_missing()`).
- **Safe inspection & lookup**: `doc.get("k") -> Optional[Json]`, `doc.get(i) -> Optional[Json]`, `"k" in doc`, `len(doc)`, `val.kind() -> KindTag`, `val.is_kind(Kind.object)`, `val.is_null()`, `val.is_missing()`, `Bool(val)`.
- **Non-trapping checked accessors**: `as_bool()`, `as_int64()`, `as_uint64()`, `as_float64()`, `as_string()`, `as_array()`, `as_object()` return `Optional[...]`, and `try_as_bool()`, `try_as_int64()`, `try_as_uint64()`, `try_as_float64()`, `try_as_string()`, `try_as_str()` return `Result[...]`.
- **Zero-overhead unchecked casts (`Kind`)**: `val[Kind.null]`, `val[Kind.boolean]`, `val[Kind.integer]`, `val[Kind.float]`, `val[Kind.string]`, `val[Kind.str]` (`StringSpan`), `val[Kind.array]` (`JsonArray`), and `val[Kind.object]` (`JsonObject`). These assume the caller already verified `kind()` and should not be used unchecked on untrusted input.
- **Adaptive object key lookup (`KeyIndex`)**: Objects with `<= 8` keys (`SMALL_OBJECT_LIMIT`) use an inline scan with a cached first-byte `key_tag` (zero hash table allocation). Larger objects promote into an open-addressing `KeyIndex` using seeded WyHash with cold-path SipHash-1-3 HashDoS fallback for O(1) lookups, handling escaped keys and last-write-wins duplicate keys. Pass `index_keys=False` to skip parse-time `KeyIndex` construction when wide-object random lookups are not needed.
- **O(1) array indexing**: Scalar arrays use a `contiguous` fast path (direct index arithmetic); nested arrays with `> 8` elements build a flat `slotted` index table.
- **Zero-copy strings & streaming**: `string_span()` (zero-copy when unescaped in lazy modes, always `Some` in `Mode.eager`), `as_str()` (guaranteed O(1) in `Mode.eager`, aborts on mismatch/missing), and `write_string_to(writer)` for zero-allocation unescaping directly into any `Writer`.
- **Zero-allocation iterators**: `for elem in arr`, `obj.keys()`, `obj.items()`, `obj.items_span()`, and `obj.eager_items()`.
- **Direct view serialization**: `Json`, `JsonDocument`, `JsonFile`, `JsonObject`, and `JsonArray` implement `Writable`, and `Json` / `JsonDocument` / `JsonFile` also expose `write_to_sink[S: ByteBufferSink]`.

### Reusable Parsers, `PaddedJson` & On-Demand Cursor

- **Reusable `JsonParser`**: Keeps Stage-1 structural token and backslash buffers allocated across repeated parses (`parser.parse(...)` and `parser.parse_padded(...)`).
- **64-byte SIMD-padded `PaddedJson`**: Owns a buffer with `STAGE1_PADDING` (64) trailing zero bytes so Stage-1 SIMD indexing reads full 64-byte chunks without staging a stack tail buffer.
- **On-Demand `JsonCursor`, `CursorView` & `CursorParser`**: Navigates Stage-1 token indices directly with O(tokens) bracket-depth fast-skipping and zero tape allocation. `CursorParser` reuses Stage-1 buffers for zero steady-state heap allocations.
- **RFC 6901 JSON Pointer**: `query_pointer`, `try_query_pointer`, `CursorParser.query_pointer`, and `CursorParser.query_pointer_padded` jump directly to a target path while skipping untouched subtrees. Note that On-Demand `skip_value` validates container bracket matching and `limits.max_depth`, while scalar validation inside skipped subtrees is deferred.

### Web Hardening & `ParseLimits`

- `ParseLimits` configures runtime bounds: `max_depth` (default `512`), `max_bytes` (clamped to `MAX_JSON_BYTES_HARD_LIMIT = 0x7FFF_FFFF`), `max_nodes` (`0` = unlimited, enforced early in Stage-1 indexing and Stage-2 tape construction), and `hash_seed` (`0` = lock-free, zero-TLS, OS CSPRNG seed via `arc4random_buf` on macOS / `getrandom` on Linux).
- `ParseLimits.web()` returns web-hardened defaults (`max_depth=64`, `max_bytes=2 * 1024 * 1024`, `max_nodes=0`, `hash_seed=0`) suitable for untrusted network payloads on smaller stacks/fibers.

### Memory-Mapped Files & `comptime` Parsing

- **Zero-copy memory-mapped files**: `parse_json_file(path)` memory-maps JSON files via `mmap` and returns an owning `JsonFile[mode]`. In `Mode.eager`, the file is unmapped immediately after materialization.
  > **Warning:** `parse_json_file` performs synchronous, blocking POSIX file I/O (`open`/`mmap`/`munmap`). It is intended for CLI and batch workloads; do **not** call it directly on async reactor or P-core worker threads.
- **Compile-time (`comptime`) parsing**: Parse embedded JSON literals at compile time with `try_parse_json[Mode.eager]` and `materialize[...]().take()`.

### Bidirectional Reflection Serde & Custom Codecs

- **Zero-tape direct streaming deserializer**: `from_json[T](src)` / `try_from_json[T](src)` streams JSON directly into `MaybeUninit[T]` without allocating an intermediate tape or hash index (with automatic partial-initialization cleanup on error).
- **Borrowed zero-copy `StringSpan` fields**: Structs parameterized on `origin: ImmOrigin` can declare `StringSpan[Self.origin]` fields for zero-copy deserialization of unescaped strings in `from_json`.
- **Tape-based deserialization**: `doc.take[T]()` / `doc.try_take[T]()` extracts whole documents or subtrees into typed Mojo values after dynamic inspection.
- **SIMD-accelerated serialization**: `to_json(v)`, `to_json_pretty(v, indent=2)`, `try_to_json(v)`, `write_json(v, writer)`, `write_json_pretty(v, writer, indent=2)`, `write_json_to_sink(v, sink)`, `write_json_pretty_to_sink(v, sink)`, and `write_json_string(bytes, writer)` using 16-byte SIMD string scanning and escaping.
- **Zero-copy `ByteBufferSink`**: `String` conforms via localized `__extension String(ByteBufferSink)`, allowing `write_json` and `write_json_to_sink` to write straight into the destination buffer with zero intermediate copies or flushes.
- **Custom codec traits**: Implement `JsonSerializable` (`write_json(self, mut out: Some[JsonSerializer])`) and `JsonDeserializable` (`from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self`) to override default reflection with zero dynamic dispatch. `JsonDecoder.read_string_into(dst)` decodes directly into caller-provided buffers with zero heap allocation.
- **Zero-cost schema annotations (`@__annotation(json_attr....)`)**: `camel_case`, `snake_case`, `kebab_case`, `pascal_case`, `screaming_snake_case`, `screaming_kebab_case`, `rename_all`, `rename`, `alias`, `default`, `default_init`, `skip`, `skip_if_none`, `skip_if_empty`, `deny_unknown_fields`, `flatten`, `tag`, and `content`.

### JSON Schema 2020-12 Emitter & `mojn.meta`

- **OpenAPI 3.1 / JSON Schema Draft 2020-12 emitter**: `json_schema[T]` and `write_json_schema[T, S: ByteBufferSink]` emit wire-accurate JSON Schema honoring all `json_attr.*` modifiers (`alias` emitted via `x-aliases`), `Optional[T]`, containers, fieldless `enum`, tagged/internally-tagged/adjacently-tagged/untagged `union` (`oneOf` + OpenAPI 3.1 `discriminator`), `OneOf[*Ts]`, recursive cycle detection (`$defs`/`$ref` with configurable `ref_prefix`), and upfront `max_depth` enforcement (`DEFAULT_SCHEMA_MAX_DEPTH = 32`, writing 0 bytes on `JsonErrorKind.max_depth`).
- **Custom leaf schemas**: Implement `JsonSchemaOverride` with `write_raw_to_sink` so custom codec types emit exact schema fragments across `.mojoc` package boundaries.
- **Zero steady-state heap allocations**: `write_json_schema` achieves `alloc_spy == 0` on pre-sized `ByteBufferSink`s.
- **Public read-only `mojn.meta` module**: 21 zero-private-API compile-time metadata helpers for downstream schema registries and web frameworks.

### Error Handling (`JsonError` & Linear `Result`)

- Raising APIs (`parse_json`, `parse_json_file`, `open_cursor`, `query_pointer`, `from_json`, `take`, `json_schema`, `write_json_schema`) raise a typed `JsonError` carrying `kind: JsonErrorKind`, `message: String`, and 1-based `line` / `column` coordinates (`0` when unspecified).
- Non-raising APIs (`try_parse_json`, `try_open_cursor`, `try_query_pointer`, `try_from_json`, `try_take`, `try_to_json`, `try_as_*`) return a linear `Result[T, JsonError]` (`not Deinitable`). Callers must explicitly consume every `Result` via `.take()`, `.take_error()`, `.unwrap_value()`, `.unwrap_error()`, `.as_optional()`, `.or_else(default)`, `.forget()`, or pattern matching.

---

## Mojo Examples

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

### Dynamic Views, Non-Trapping Accessors, Fast Casts & Iterators

Missing keys and out-of-bounds indices propagate safely as `KindTag.missing` instead of raising, so deep optional lookups never require nested `try` blocks.

```mojo
from mojn import Kind, KindTag, Mode, parse_json


def main() raises:
    var src = '{"server":{"host":"127.0.0.1","ports":[80,443]},"msg":"hi\\nthere"}'
    var doc = parse_json[Mode.eager](src)

    # Non-trapping accessors (recommended on untrusted input)
    if case .some(port) = doc["server"]["ports"][-1].as_int64():
        print("Last port:", port)  # 443
    var host_res = doc["server"]["host"].try_as_str()
    print(host_res.take())  # 127.0.0.1

    # Chained lookup + unchecked Kind casts (only after checking kind/schema)
    print(doc["server"]["host"][Kind.str])           # 127.0.0.1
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

### Reusable `JsonParser`, `PaddedJson`, `CursorParser` & RFC 6901 JSON Pointer

Use `JsonParser` to reuse Stage-1 buffers across repeated tape parses, `PaddedJson` to eliminate stack tail-buffer copies on 64-byte SIMD boundaries, and `CursorParser` / `query_pointer` for zero-tape sparse queries:

```mojo
from mojn import (
    CursorParser,
    JsonParser,
    Mode,
    PaddedJson,
    ParseLimits,
    query_pointer,
)


def main() raises:
    var raw = '{"users":[{"name":"alice"},{"name":"bob"}]}'

    # 1. One-shot zero-tape RFC 6901 JSON Pointer query
    var first = query_pointer(raw, "/users/0/name")
    print(first.read_string_span())  # alice

    # 2. Reusable CursorParser + 64B-padded input (zero steady-state allocs)
    var padded = PaddedJson(raw)
    var cp = CursorParser[Mode.strict]()
    var cur = cp.query_pointer_padded(
        padded, "/users/1/name", limits=ParseLimits.web()
    )
    print(cur.read_string_span())  # bob

    # 3. Reusable JsonParser with unindexed fast parse (`index_keys=False`)
    var parser = JsonParser()
    var doc = parser.parse_padded[Mode.strict, index_keys=False](padded)
    print(len(doc["users"]))  # 2
```

### Web Hardening (`ParseLimits`)

Pass `ParseLimits.web()` (or custom bounds) to `parse_json`, `try_parse_json`, `from_json`, `open_cursor`, `CursorParser`, and `query_pointer` when handling untrusted network payloads:

```mojo
from mojn import JsonErrorKind, ParseLimits, try_parse_json


def main() raises:
    var limits = ParseLimits.web(
        max_depth=32,
        max_bytes=1024 * 1024,
        max_nodes=10_000,
    )
    var res = try_parse_json('{"ok":true}', limits=limits)
    if res.is_err():
        var err = res^.take_error()
        if err.kind == JsonErrorKind.limit_exceeded:
            print("Payload rejected:", err.message)
        elif err.kind == JsonErrorKind.max_depth:
            print("Nesting too deep:", err.message)
        else:
            print("Parse error:", err)
    else:
        var doc = res^.take()
        print(doc["ok"].as_bool().value())  # True
```

### Memory-Mapped File Parsing

Parse JSON files directly from disk with zero intermediate file read copies (blocking POSIX I/O — use for CLI/batch workloads, not async reactor threads):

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

All raising APIs raise a typed `JsonError` (with `kind: JsonErrorKind`, `message`, `line`, and `column`), and all `try_*` functions return a linear `Result[T, JsonError]` that must be explicitly consumed (`.take()`, `.take_error()`, `.as_optional()`, `.or_else(...)`, `.forget()`):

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

### Struct Serde, Borrowed `StringSpan` & Schema Annotations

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


@fieldwise_init
struct BorrowedRec[origin: ImmOrigin](Copyable, Movable):
    var id: Int64
    var name: StringSpan[Self.origin]
    var tag: StringSpan[Self.origin]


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

    # Zero-copy borrowed `StringSpan` struct fields (raises on escaped strings)
    var src = '[{"id":1,"name":"widget-alpha","tag":"core"}]'
    var sp = StringSpan(src)
    var borrowed = from_json[List[BorrowedRec[sp.origin]]](sp)
    print(borrowed[0].name, borrowed[0].tag)  # widget-alpha core
```

### Enums, Unions, `OneOf` & Ad-Hoc `Variant`

`mojn` supports fieldless `enum`, untagged/internally tagged/adjacently tagged `union`, `OneOf[*Ts]` struct fields, and ad-hoc `Variant` extraction from `Json` views:

```mojo
from mojn import OneOf, from_json, json_attr, parse_json, to_json


@__annotation(json_attr.kebab_case)
enum Role(Copyable, Equatable, Movable, Writable):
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
union TaggedEvent(Copyable, Movable):
    case ping()
    case connect(TcpEndpoint)


# Internally tagged union: {"type":"tcp","host":"...","port":80}
@__annotation(json_attr.tag("type"))
union InternalEndpoint(Copyable, Movable):
    case tcp(TcpEndpoint)
    case unix(UnixEndpoint)


# Untagged union: matches first compatible variant
union UntaggedTarget(Copyable, Movable):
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

### Custom Codecs & `ByteBufferSink`

Implement `JsonSerializable` and `JsonDeserializable` to customize wire representation with zero dynamic dispatch. Use `read_string_into` for zero-heap-allocation string decoding and `write_json_to_sink` to serialize directly into any `ByteBufferSink` (`String` conforms via `__extension`):

```mojo
from std.collections import Array, Span

from mojn import (
    JsonDecoder,
    JsonDeserializable,
    JsonError,
    JsonSerializable,
    JsonSerializer,
    from_json,
    write_json_to_sink,
)


@fieldwise_init
struct FixedUuid(Copyable, JsonDeserializable, JsonSerializable):
    var bytes: Array[Byte, 36]

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_str(StringSpan(unsafe_from_utf8=Span(self.bytes)))

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        var buf = Array[Byte, 36](uninitialized=True)
        var n = dec.read_string_into(Span(buf))
        if n != 36:
            raise JsonError.type_mismatch("UUID must be exactly 36 bytes.")
        return Self(buf^)


def main() raises:
    var id = from_json[FixedUuid]('"550e8400-e29b-41d4-a716-446655440000"')
    var out = String(capacity_bytes=64)
    write_json_to_sink(id, out)
    print(out)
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

    # Stream directly into any `Writer` (takes zero-copy sink path for `String`)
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

## Mojo API Reference

### Parsing Modes (`Mode`)

| Mode | Validation | Source Lifetime | Zero-Copy `StringSpan` | Scalar Storage | Best For |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `Mode.strict` *(default)* | Full RFC 8259 + UTF-8 | Borrows input buffer | Unescaped strings (`string_span()` / `Kind.str`) | Decoded lazily | General-purpose zero-copy parsing |
| `Mode.eager` | Full RFC 8259 + UTF-8 | **Owned** (outlives source) | **All strings** (`as_str()` / `eager_items()`) | Inline 64-bit (`Int64`/`UInt64`/`Float64`) | Cached documents, `comptime`, repeated lookups |
| `Mode.trusted` | Skipped at parse time | Borrows input buffer | Unescaped strings (`string_span()` / `Kind.str`) | Decoded lazily | Peak throughput on trusted/internal JSON |

### `ParseLimits` & Constants

| Constant / Field | Default | Description |
| :--- | :--- | :--- |
| `DEFAULT_MAX_DEPTH` | `512` | Default container nesting depth limit |
| `WEB_DEFAULT_MAX_DEPTH` | `64` | Default depth limit used by `ParseLimits.web()` |
| `MAX_JSON_BYTES_HARD_LIMIT` | `0x7FFF_FFFF` (2 GiB − 1) | Hard upper bound for `UInt32` tape offsets |
| `ParseLimits.max_depth` | `512` (`64` in `.web()`) | Maximum JSON container nesting depth |
| `ParseLimits.max_bytes` | `MAX_JSON_BYTES_HARD_LIMIT` (`2 MiB` in `.web()`) | Maximum input byte length |
| `ParseLimits.max_nodes` | `0` (unlimited) | Maximum JSON values/nodes (enforced early in Stage-1 and Stage-2) |
| `ParseLimits.hash_seed` | `0` (OS CSPRNG) | Optional deterministic seed for `KeyIndex` simulation tests |

Helper methods on `ParseLimits`: `ParseLimits.web(...)`, `with_seed(seed)`, `with_remaining_depth(used_depth)`, `effective_max_depth()`, `effective_max_bytes()`, `effective_stage1_max_tokens()`, `resolved_seed()`.

### `JsonError` & `JsonErrorKind`

`JsonError` carries `kind: JsonErrorKind`, `message: String`, `line: Int` (1-based or `0`), and `column: Int` (1-based or `0`).

All 11 `JsonErrorKind` variants:

| Variant | When Raised |
| :--- | :--- |
| `syntax` | Malformed JSON syntax, unterminated string, trailing data, invalid escapes/numbers |
| `invalid_utf8` | Invalid RFC 3629 UTF-8 byte sequence |
| `max_depth` | JSON nesting or schema nesting exceeds `max_depth` |
| `type_mismatch` | JSON value kind does not match expected target type |
| `range_overflow` | Integer overflows target width or decoded string exceeds `read_string_into` buffer |
| `missing_field` | Required struct field is missing in JSON |
| `unknown_field` | Unexpected key encountered on a `deny_unknown_fields` struct |
| `invalid_pointer` | Malformed RFC 6901 JSON Pointer syntax |
| `pointer_not_found` | Valid JSON Pointer path does not exist in document |
| `limit_exceeded` | Input exceeds `max_bytes` or `max_nodes` |
| `io` | File open/`stat`/`mmap` failure in `parse_json_file` |

### `Json` View Accessors & Casts

| Family | Methods / Syntax | Behavior on Mismatch or Missing |
| :--- | :--- | :--- |
| **Safe `Optional` accessors** | `as_bool()`, `as_int64()`, `as_uint64()`, `as_float64()`, `as_string()`, `as_array()`, `as_object()`, `string_span()` | Returns `None` (never raises or aborts) |
| **Safe `Result` accessors** | `try_as_bool()`, `try_as_int64()`, `try_as_uint64()`, `try_as_float64()`, `try_as_string()`, `try_as_str()` | Returns `.err(JsonError)` (never raises or aborts) |
| **Mode-restricted zero-copy** | `as_str()` (`Mode.eager` only) | Calls `abort()` if missing or not a string |
| **Unchecked `Kind` casts** | `val[Kind.null]`, `val[Kind.boolean]`, `val[Kind.integer]`, `val[Kind.float]`, `val[Kind.string]`, `val[Kind.str]`, `val[Kind.array]`, `val[Kind.object]` | Assumes caller verified `kind()`; do not call unchecked on untrusted input |
| **Keys & streaming** | `key()`, `key_span()`, `write_string_to(writer)`, `write_to(writer)`, `write_to_sink(sink)` | `write_string_to` raises `JsonError` on non-string |

### Supported Serde Types

| Category | Supported Mojo Types |
| :--- | :--- |
| **Primitives** | `Bool`, `Int`, `Int64`, `Int32`, `Int16`, `Int8`, `UInt`, `UInt64`, `UInt32`, `UInt16`, `UInt8`, `Float64`, `Float32`, `String`, `StaticString` *(ser)*, `StringSpan` *(ser, `take`, and borrowed `from_json` fields on unescaped strings)*, `NoneType` |
| **Containers** | `Optional[T]`, `List[T]`, `Array[T, N]`, `Tuple[...]`, `Set[T]`, `Dict[String, V]` |
| **Sum / Polymorphic** | Fieldless `enum`, `union` (untagged, internally tagged, adjacently tagged), `OneOf[*Ts]`, ad-hoc `val.take[A, B, ...]()` → `Variant[A, B, ...]` |
| **User Structs** | Any `struct` via compile-time reflection (no custom traits or boilerplate needed), or custom `JsonSerializable` / `JsonDeserializable` codecs |

### Schema Annotations (`json_attr` & `CaseStyle`)

`CaseStyle` values: `CaseStyle.snake`, `CaseStyle.kebab`, `CaseStyle.camel`, `CaseStyle.pascal`, `CaseStyle.screaming_snake`, `CaseStyle.screaming_kebab`.

| Annotation | Applies To | Description |
| :--- | :--- | :--- |
| `json_attr.camel_case`, `snake_case`, `kebab_case`, `pascal_case`, `screaming_snake_case`, `screaming_kebab_case` | `struct`, `enum`, `union` | Rename all struct fields or enum/union case names at compile time |
| `json_attr.rename_all(CaseStyle.xxx)` | `struct`, `enum`, `union` | Explicit case style conversion |
| `json_attr.rename("name")` | Field | Override the JSON key name for a single field |
| `json_attr.alias("alt")` | Field | Accept an alternate JSON key during deserialization (repeatable; emitted as `x-aliases` in JSON Schema) |
| `json_attr.default(val)` | Field | Use `val` when the field is absent in JSON (supports strings, bools, numeric conversions, enums, copyable values) |
| `json_attr.default_init` | Field | Default-initialize a `Defaultable` field when absent in JSON |
| `json_attr.skip` | Field | Omit during serialization; initialize via `default`/`default_init` on deserialization |
| `json_attr.skip_if_none` | Field (`Optional[T]`) | Omit field during serialization when `None` |
| `json_attr.skip_if_empty` | Field (`String`, `Optional`, `List`, `Dict`, `Set`) | Omit field during serialization when empty or `None` |
| `json_attr.deny_unknown_fields` | `struct` | Reject JSON objects containing unexpected keys |
| `json_attr.flatten` | Field (`struct` or `Dict[String, V]`) | Inline nested struct fields or capture unknown keys into a `Dict` |
| `json_attr.tag("key")` | `union` | Use internally tagged representation (`{"key": "case", ...}`) |
| `json_attr.content("key")` | `union` (with `tag`) | Use adjacently tagged representation (`{"tag": "case", "key": payload}`) |

### Custom Codec & Sink Traits

| Trait / Helper | Purpose |
| :--- | :--- |
| `ByteBufferSink` | Zero-copy growable buffer (`ensure_spare`, `unsafe_spare_ptr`, `spare_cap`, `unsafe_advance`). `String` conforms via localized `__extension`. |
| `write_raw_to_sink[S: ByteBufferSink](mut sink: S, raw: StringSpan)` | Zero-allocation raw UTF-8 byte copy into any `ByteBufferSink` |
| `JsonSerializer` | Structured writer passed to `JsonSerializable.write_json` (`write_null`, `write_bool`, `write_i64`, `write_u64`, `write_f64`, `write_f32`, `write_str`, `write_raw_json`, `begin_object`, `end_object`, `write_key`, `begin_array`, `end_array`, `write_comma`, `write_value`) |
| `JsonSerializable` | Custom serialization hook (`def write_json(self, mut out: Some[JsonSerializer])`) |
| `JsonDecoder` | Structured reader passed to `JsonDeserializable.from_json_decoder` (`peek_kind`, `is_null`, `read_null`, `read_bool`, `read_int64`, `read_uint64`, `read_float64`, `read_string`, `read_string_into`, `skip_value`, `enter_object`, `read_key`, `next_object_field`, `enter_array`, `next_array_element`, `read_value`) |
| `JsonDeserializable` | Custom deserialization hook (`@staticmethod def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self`) |

### JSON Schema Emitter & `mojn.meta` Helpers

**Top-level `mojn` schema exports:**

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

## Python Package

`mojn` is also packaged as a Python library backed by a native Mojo CPython extension (`python/mojn/_mojn.so`), built automatically via Hatchling (`hatch_build.py`) with typing stubs (`python/mojn/py.typed`, `python/mojn/_mojn.pyi`).

### Python Quickstart

```python
import decimal
import mojn

# 1. Drop-in `json`-compatible API (accepts str, bytes, bytearray; GIL-released SIMD parsing)
data = mojn.loads('{"title": "mojn", "price": 19.99}', parse_float=decimal.Decimal)
cfg = mojn.load_file("config.json")  # zero-copy mmap in Mojo

# 2. Lazy native document & views (O(1) lookups without materializing the full dict)
doc = mojn.parse_file("config.json")
port = doc["server"]["port"]                    # native int
first_route = doc.at_pointer("/routes/0/path")  # RFC 6901 JSON Pointer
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

### Python API Summary

| Symbol | Notes |
| :--- | :--- |
| `loads(s, /, *, parse_float=None, parse_int=None, mode="strict")` | Parses `str`/`bytes`/`bytearray` into native Python objects; GIL released |
| `load(fp, /, *, parse_float=None, parse_int=None, mode="strict")` | Reads and parses a readable text or binary file object |
| `load_file(path, /, *, parse_float=None, parse_int=None, mode="strict")` | Memory-maps and parses a file directly in Mojo |
| `parse(s, /)` → `JsonDocument` | Parses into a lazy native `JsonDocument` backed by `Mode.eager` |
| `parse_file(path, /)` → `JsonDocument` | Memory-maps and parses a file into a lazy native `JsonDocument` |
| `validate(s, /, *, mode="strict")` | Validates RFC 8259 JSON with GIL released; raises `JSONDecodeError` on error |
| `query_pointer(s, pointer, /, *, mode="strict")` | Zero-tape RFC 6901 pointer lookup; raises `KeyError` (not found), `ValueError` (bad pointer), or `JSONDecodeError` (invalid JSON) |
| `dumps(obj, /, *, indent=None, sort_keys=False, ensure_ascii=False, allow_nan=False, default=None)` | Serializes to `str` using Mojo's SIMD serializer (`JsonView` fast path when unindented/unsorted/UTF-8) |
| `dumps_bytes(obj, /, *, ...)` | Serializes directly to UTF-8 `bytes` |
| `dump(obj, fp, /, *, ...)` | Writes JSON to a text or binary stream |
| `JsonDocument`, `JsonView` | Read-only lazy wrappers (`at_pointer`, `view_pointer`, `view`, `to_dict`, `to_list`, `to_py`, `to_json`, `kind`, `keys`, `values`, `items`, `get`, slicing) |
| `JSONDecodeError` | Subclasses `ValueError` with `msg`, `doc`, `pos`, `lineno`, `colno` |
| `ParseMode`, `__version__` | `Literal["strict", "trusted"]` and package version string |

---

## Benchmarks

Single-core throughput measured on **Apple M1** (macOS ARM64) with **Mojo 1.3.0** (`421b1046`, `mojo build --Werror -O3`, 3 quiet-host runs on December 18, 2026; see [comparisson.md](../comparisson.md) for the full methodology and cross-language comparison vs. `yyjson`, `simdjson`, `Glaze`, `sonic-rs`, `EmberJson`, `serde_json`, and Python):

| Benchmark | Throughput |
| :--- | ---: |
| `to_json(List[BenchItem])` (direct-to-`String` SIMD reflection serializer) | **2,876 – 2,922 MB/s** |
| `to_json(List[WideItem])` (16-field struct serializer) | **2,620 – 2,952 MB/s** |
| `doc.to_json()` (`twitter.json`, iterative DOM write) | **3,191 – 3,273 MB/s** (`Mode.strict`) / **2,488 – 2,535 MB/s** (`Mode.eager`) |
| `from_json[List[BenchItem]]` (zero-tape direct reflection, in-order / reversed) | **1,248 – 1,314 MB/s** / **1,244 – 1,283 MB/s** |
| `from_json[List[WideItemBorrowed]]` (zero-copy `StringSpan` struct fields) | **1,648 – 1,697 MB/s** |
| `query_pointer` / `CursorParser` (`twitter.json` RFC 6901 pointer) | **2,834 – 2,842 MB/s** (`Mode.strict`) / **3,470 – 3,495 MB/s** (`Mode.trusted`) |
| `open_cursor` / `CursorParser` (`twitter.json` sparse query) | **2,775 – 2,796 MB/s** (`Mode.strict`) / **3,285 – 3,445 MB/s** (`Mode.trusted`) |
| `JsonParser.parse_padded[index_keys=False]` (`citm_catalog.json`) | **2,504 – 2,553 MB/s** (`Mode.strict`) / **2,769 – 2,820 MB/s** (`Mode.trusted`) / **2,278 – 2,325 MB/s** (`Mode.eager`) |
| `JsonParser.parse_padded[index_keys=False]` (`twitter.json`) | **2,090 – 2,094 MB/s** (`Mode.strict`) / **2,789 – 2,809 MB/s** (`Mode.trusted`) |
| `dom_read` (`wide_struct`, `Mode.eager` + WyHash `KeyIndex`) | **15,134 – 15,789 MB/s** |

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

All Mojo tasks are defined in [pixi.toml](../pixi.toml):

```bash
# Run core suites + alloc_spy + mojoc consumer + _compat audit (CI gate)
pixi run test-all

# Run the 6 Mojo unit test suites (parsing, views, serde, schema, hardening, tsan)
pixi run tests

# Individual Mojo suites
pixi run test-parsing
pixi run test-views
pixi run test-serde
pixi run test-schema
pixi run test-hardening
pixi run test-sanitizers-tsan

# Specialized verification gates
pixi run test-alloc-spy      # Enforces alloc_spy == 0 (thread-scoped) on hot paths
pixi run test-compat-audit   # Verifies private Mojo hooks stay inside src/_compat/
pixi run test-mojoc          # Standalone consumer test against package/mojn.mojoc
pixi run test-asan           # AddressSanitizer / LeakSanitizer across Mojo suites
pixi run test-tsan           # ThreadSanitizer multi-threaded suite
pixi run test-pixi-build     # Standalone `pixi build` + clean consumer install

# Build, benchmark, and format
pixi run precompile          # Produces package/mojn.mojoc (--Werror)
pixi run bench               # Single-core throughput benchmarks
pixi run format              # Formats src/, tests/, python/interop/
```

Python builds and tests use `uv` (matching [.github/workflows/ci.yml](../.github/workflows/ci.yml)):

```bash
# Sync dev/test deps and run pytest against an editable build
uv sync --no-install-project --group dev --group test
uv run --no-build-isolation --reinstall-package mojn --group dev --group test pytest

# Build portable wheel and sdist locally
uv build --no-build-isolation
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

See [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) for detailed file-by-file attributions and license notices.

---

## License

MIT License — see [LICENSE](../LICENSE) and [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) for details.
