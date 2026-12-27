# mojn

Fast, RFC 8259 compliant JSON parser, zero-copy views, and compile-time reflection serde library for **Mojo** and **Python**.

- **Fast & standards-compliant**: 64-byte SIMD parsing with full RFC 8259 and UTF-8 validation, plus configurable `ParseLimits` for untrusted inputs.
- **Zero-boilerplate struct serde**: Deserialize directly into Mojo structs with `from_json[T]` and serialize with `to_json(val)` using compile-time reflection, annotations, enums/unions, and custom codecs.
- **Flexible ways to read JSON**: Choose lazy zero-copy views, owned eager documents, an On-Demand cursor with RFC 6901 JSON Pointer, memory-mapped files, or `comptime` parsing.
- **Built-in JSON Schema & metadata**: Emit OpenAPI 3.1 / JSON Schema Draft 2020-12 directly from Mojo types and inspect annotations through `mojn.meta`.
- **Drop-in Python package**: `pip install mojn` for a `json`-compatible API, lazy native documents, and GIL-released SIMD parsing and serialization.

---

## Installation

### Mojo (Pixi)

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

Need a Git dependency, local path dependency, or manual `.mojoc` build? See [docs/REFERENCE.md#installation](docs/REFERENCE.md#installation).

### Python

Requires Python `>=3.13` (`mojo-compiler==1.3.0` is installed automatically from PyPI):

```bash
pip install mojn
# or
uv pip install mojn
```

---

## Quickstart

### Mojo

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

    # 2. Zero-tape struct deserialization
    var user = from_json[User]('{"userId":1,"displayName":"Alice"}')

    # 3. SIMD-accelerated serialization (omits `email` since it is None)
    print(to_json(user))  # {"userId":1,"displayName":"Alice"}
```

### Python

```python
import mojn

# Drop-in json-compatible parsing (str, bytes, bytearray; GIL released)
data = mojn.loads('{"title": "mojn", "version": "1.3.0"}')

# Lazy native document (O(1) lookups without materializing the full dict)
doc = mojn.parse_file("config.json")
port = doc["server"]["port"]
first_route = doc.at_pointer("/routes/0/path")

# Zero-tape RFC 6901 JSON Pointer query
user = mojn.query_pointer(b'{"users": [{"name": "alice"}, {"name": "bob"}]}', "/users/1/name")

# SIMD serialization
text = mojn.dumps({"ok": True, "port": port}, indent=2)
```

---

## What's Included

| Area | Summary | Details |
| :--- | :--- | :--- |
| **Parsing Modes & Limits** | `Mode.strict` (default), `Mode.eager` (owned arena), `Mode.trusted`, and `ParseLimits.web()` for untrusted inputs | [Reference](docs/REFERENCE.md#parsing-modes-mode) |
| **Views & On-Demand Cursor** | Chained `Json` views, non-trapping `as_*`/`try_as_*`, reusable `JsonParser`, `PaddedJson`, `CursorParser`, and RFC 6901 `query_pointer` | [Reference](docs/REFERENCE.md#reusable-jsonparser-paddedjson-cursorparser--rfc-6901-json-pointer) |
| **Serde & Annotations** | `from_json`/`to_json`, borrowed `StringSpan` fields, `json_attr.*`, enums, tagged/untagged unions, `OneOf`, and custom codecs | [Reference](docs/REFERENCE.md#struct-serde-borrowed-stringspan--schema-annotations) |
| **JSON Schema & `mojn.meta`** | Draft 2020-12 / OpenAPI 3.1 emitter, `JsonSchemaOverride`, and 21 read-only compile-time metadata helpers | [Reference](docs/REFERENCE.md#json-schema-2020-12-jsonschemaoverride--mojnmeta) |
| **Files, `comptime` & `Result`** | Zero-copy `mmap` (`parse_json_file` for CLI/batch), `comptime` parsing, typed `JsonError`, and linear `Result` | [Reference](docs/REFERENCE.md#memory-mapped-file-parsing) |
| **Python Package** | `loads`, `load`, `load_file`, `parse`, `parse_file`, `validate`, `query_pointer`, `dumps`, `dumps_bytes`, `dump` | [Reference](docs/REFERENCE.md#python-package) |

---

## Performance Snapshot

Single-core throughput measured on **Apple M1** with **Mojo 1.3.0** (`421b1046`, `-O3`):

| Benchmark | Throughput |
| :--- | ---: |
| `to_json(List[BenchItem])` | **2,876 – 2,922 MB/s** |
| `from_json[List[BenchItem]]` | **1,248 – 1,314 MB/s** *(1,648 – 1,697 MB/s borrowed `StringSpan`)* |
| `JsonParser.parse_padded[index_keys=False]` (`citm_catalog.json`) | **2,504 – 2,553 MB/s** (`strict`) / **2,769 – 2,820 MB/s** (`trusted`) |
| `query_pointer` / `CursorParser` (`twitter.json`) | **2,834 – 2,842 MB/s** (`strict`) / **3,470 – 3,495 MB/s** (`trusted`) |
| `dom_read` (`wide_struct`, `Mode.eager`) | **15,134 – 15,789 MB/s** |

See [docs/REFERENCE.md#benchmarks](docs/REFERENCE.md#benchmarks) for the full table and architecture breakdown, and [comparisson.md](comparisson.md) for cross-language comparisons.

---

## Documentation

- [docs/REFERENCE.md](docs/REFERENCE.md) — Full API reference, installation options, Mojo & Python examples, benchmarks, and testing guide.
- [comparisson.md](comparisson.md) — Detailed performance analysis vs. `yyjson`, `simdjson`, `Glaze`, `sonic-rs`, `EmberJson`, `serde_json`, and Python.
- [CHANGELOG.md](CHANGELOG.md) — Release notes and breaking changes.
- [AGENTS.md](AGENTS.md) — Repository guide and engineering invariants for coding agents contributing to `mojn`.
- [CLAUDE.md](CLAUDE.md) — Entry point for Claude Code (imports `AGENTS.md`).
- [docs/AGENTS_USAGE.md](docs/AGENTS_USAGE.md) — Compact Mojo `1.3.0` and Python usage guide for agents consuming `mojn`.

---

## Development

```bash
pixi run test-all      # Mojo tests, alloc_spy, .mojoc consumer, and _compat audit
pixi run bench         # Throughput benchmarks
pixi run format        # Format Mojo sources and tests
uv run --no-build-isolation --reinstall-package mojn --group dev --group test pytest
```

For sanitizers (`test-asan`, `test-tsan`), `test-pixi-build`, and wheel building, see [docs/REFERENCE.md#development--testing](docs/REFERENCE.md#development--testing).

---

## Credits & License

`mojn` builds on techniques from [simdjson](https://github.com/simdjson/simdjson) / [simdutf](https://github.com/simdutf/simdutf), [fast_float](https://github.com/fastfloat/fast_float), [Dragonbox](https://github.com/jk-jeon/dragonbox), [EmberJson](https://github.com/bgreni/EmberJson), [Glaze](https://github.com/stephenberry/glaze), [sonic-rs](https://github.com/cloudwego/sonic-rs), and [yyjson](https://github.com/ibireme/yyjson). See [docs/REFERENCE.md#credits--acknowledgments](docs/REFERENCE.md#credits--acknowledgments) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full attributions.

Licensed under the MIT License — see [LICENSE](LICENSE).
