# mojson

Fast, RFC 8259 compliant flat-tape JSON parser, zero-copy views, and compile-time reflection serde library for Mojo.

## Features

- **Three Parsing Modes (`Mode`)**:
  - `Mode.Strict` (default): Lazy zero-copy flat-tape parser with full RFC 8259 validation (UTF-8, escapes, UTF-16 surrogate pairs, strict numbers, depth limit, `line:col` errors).
  - `Mode.Eager`: Strict validation + materialized owned arena & inline 64-bit scalars so `JsonDocument[Mode.Eager]` outlives the source buffer with O(1) zero-copy `as_str()`, `eager_items()`, and scalar loads.
  - `Mode.Trusted`: Lazy zero-copy parser skipping parse-time validation for maximum throughput on trusted JSON inputs.
- **Ergonomic Views + Fast Paths**:
  - Safe navigation with missing-chain propagation: `doc["server"]["ports"][0]`, `doc["a"]["b"].is_missing()`, `doc.get("k")`, `"k" in doc`.
  - Zero-overhead unchecked casts: `val[Kind.Integer]`, `val[Kind.Float]`, `val[Kind.Boolean]`, `val[Kind.Str]` (`StringSpan`), `val[Kind.String]`, `val[Kind.Object]`, `val[Kind.Array]`.
  - Adaptive object lookup: inline scan with first-byte tag for objects with <= 8 keys (zero hash table allocation), automatically promoting to an open-addressing `KeyIndex` for O(1) lookups on larger objects.
  - O(1) array indexing via contiguous fast path or flat slot table.
  - Zero-copy memory-mapped file parsing (`parse_json_file`) and `comptime` parsing via `try_parse_json`.
- **Bidirectional Reflection Serde + Zero-Tape Fast Path**:
  - `doc.take[T]()` / `doc.try_take[T]()`: deserialize from a parsed tape into structs, fixed-width ints/floats, `Optional`, `List`, `Array`, `Tuple`, `Set`, `Dict`, `OneOf`, ad-hoc `Variant`, fieldless `__enum`, and untagged/internally/adjacently tagged `__union`.
  - `from_json[T](src)` / `try_from_json[T](src)`: **zero-tape direct streaming deserializer** straight into `MaybeUninit[T]` for maximum throughput when deserializing directly into known Mojo types.
  - `to_json(v)`, `to_json_pretty(v)`, `write_json(v, writer)`: SIMD-accelerated compact and pretty serialization.
  - Zero-cost `@__annotation(json_attr....)`: `camel_case`, `kebab_case`, `snake_case`, `pascal_case`, `rename_all`, `rename`, `alias`, `default`, `default_init`, `skip`, `skip_if_empty`, `skip_if_none`, `deny_unknown_fields`, `flatten`, `tag`, `content`.

## Quickstart

```mojo
from mojson import Kind, Mode, from_json, json_attr, parse_json, to_json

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
    print(doc["displayName"][Kind.Str], doc["roles"][0][Kind.Str])

    # 2. Fast zero-tape struct deserialization
    var user = from_json[User]('{"userId":1,"displayName":"Alice"}')

    # 3. SIMD serialization
    print(to_json(user))
```

## Running Tests & Benchmarks

```bash
pixi run tests
pixi run bench
```
