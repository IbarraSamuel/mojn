# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.3.2] - 2026-12-31

### Changed
- **Package Source Layout (`src/` → `src/mojn/`):** Moved all Mojo library sources from `src/` into `src/mojn/` and updated `pixi.toml`, `hatch_build.py`, `conda.recipe/recipe.yaml`, `test-compat-audit`, and contributor/reference docs accordingly. This resolves a Mojo compiler/package collision when two `.mojoc` packages are precompiled from the same source directory name (`src/`) and define `enum`/`union`/struct types with identical names (e.g., `Mode`, `Result`, `Kind`, `KindTag`, `CaseStyle`, `OneOf`). Giving `mojn` a unique `src/mojn/` directory/module root allows it to be imported safely alongside other `.mojoc` packages.
- **Version Bump:** Bumped Mojo and Python package versions from `1.3.1` to `1.3.2` across `pixi.toml`, `pyproject.toml`, `conda.recipe/recipe.yaml`, and `python/mojn/__init__.py`.

## [1.3.0] - 2026-12-24

### Changed
- **Mojo `1.3.0` (`421b1046`) Upgrade:** Switched Pixi packaging to the stable `https://conda.modular.com/max/` channel, pinned `mojo` and `mojo-compiler` to `==1.3.0` across `pixi.toml`, `test-pixi-build`, and `pixi.lock`, and switched Python/uv packaging (`pyproject.toml`, `uv.lock`) and GitHub Actions CI/release workflows to stable PyPI `mojo`/`mojo-compiler==1.3.0` wheels.
- **Stabilized `enum`/`union` & Mojo `1.3.0` Compatibility:** Migrated all library, test, and documentation declarations to stabilized `enum`/`union` syntax, updated `KGENString` enum case-name conversion and test interior-origin helpers (`--Werror` clean), and updated `src/_compat/` (`EnumLike` from `std.builtin._enum`, `MutUnsafeUntrackedOrigin` and `kgen_pointer=` in `_hash_seed_slot`).
- **Refreshed Benchmarks & Docs:** Updated `README.md` and `comparisson.md` with fresh quiet-host Apple M1 single-core benchmark measurements on stable Mojo `1.3.0` (`421b1046`).

### Fixed
- **Thread-Scoped `test_alloc_spy` Assertions:** Asserted thread-local `spy.thread_count() == 0` across steady-state single-threaded zero-allocation tests (and both `spy.count() >= 1` and `spy.thread_count() >= 1` in the sanity check) to avoid intermittent CI flakes from off-thread Mojo runtime startup allocations.

## [0.3.1] - 2026-12-11

### Added
- **OpenAPI 3.1 / JSON Schema Draft 2020-12 Emitter** (`write_json_schema[T, S: ByteBufferSink]`, `json_schema[T]`, `DEFAULT_SCHEMA_MAX_DEPTH = 32`): emits valid JSON Schema Draft 2020-12 directly through `ByteBufferSink` (`alloc_spy == 0` on pre-sized sinks), honoring all `@__annotation(json_attr.*)` modifiers (`CaseStyle`, `rename`, `alias` via `x-aliases`, `skip`, `skip_if_none`, `skip_if_empty`, `default`, `default_init`, `deny_unknown_fields`, `flatten`), `Optional[T]`, `List`/`Set`/`Array`/`Dict`/`Tuple`, fieldless `__enum`, tagged/internally-tagged/adjacently-tagged/untagged `__union` (`oneOf` + OpenAPI 3.1 `discriminator`), `OneOf[*Ts]`, visited-type cycle detection (`$defs`/`$ref` with configurable `ref_prefix`), and hard `max_depth` enforcement (`JsonErrorKind.max_depth`).
- **Custom Codec Schema Hook (`trait JsonSchemaOverride`) & `write_raw_to_sink`**: lets custom codec types (such as base64 byte wrappers, fixed-capacity inline strings, or raw JSON containers) emit exact JSON Schema Draft 2020-12 leaf schemas cleanly across `.mojoc` package boundaries.
- **Public Read-Only `mojn.meta` Module**: exports zero-private-API compile-time metadata query helpers (`type_rename_all`, `struct_deny_unknown`, `union_tag`, `union_content`, `field_explicit_rename`, `effective_field_name`, `enum_case_count`, `effective_case_name`, `field_is_skipped`, `field_is_flattened`, `field_skip_if_none`, `field_skip_if_empty`, `field_has_default_value`, `field_has_default_init`, `field_has_default`, `field_is_required`, `field_alias_count`, `field_alias_at`, `is_fieldless_enum`, `is_json_union`, `is_one_of`).

## [0.3.0] - 2026-12-09

### Added
- Web hardening & `ParseLimits.web()` (`max_depth`, `max_bytes`, `max_nodes`, `max_string_bytes`, `hash_seed` with lock-free zero-TLS OS CSPRNG `default_hash_seed`).
- Pure-stdlib `ByteBufferSink` + localized `__extension String(ByteBufferSink)` and `write_json_to_sink` / `write_json_pretty_to_sink` (`alloc_spy == 0` steady state).
- Custom codec traits (`JsonSerializer`, `JsonSerializable`, `JsonDecoder`, `JsonDeserializable`), isolated `src/_compat/` compiler shim layer, `pixi-build-mojo` packaging, and 3-platform CI (`osx-arm64`, `linux-64`, `linux-aarch64`) with ASan/LSan, TSan, and `alloc_spy` gates.

## [0.2.0] - 2026-12-03

### Added
- Structured `JsonError` and `JsonErrorKind` (`syntax`, `invalid_utf8`, `max_depth`, `type_mismatch`, `range_overflow`, `missing_field`, `unknown_field`, `invalid_pointer`, `pointer_not_found`, `io`) raised across all public parsing, cursor, file, and serde APIs, with cold `@inline(.never)` constructors and `Result[T, E = JsonError]`.
- Move-only (`Movable & Deinitable`) container reflection support for `List[T]` and `Array[T, N]` via `IterableOwned`.
- `__accesses(none ...)` exclusivity refinements across views, iterators, documents, and cursors, plus custom linear-type diagnostics (`not Deinitable else ...`) on `Result`.

### Changed
- **Breaking:** Migrated public enum/union cases and constants to Mojo 1.3 `snake_case`: `Mode` (`eager`, `strict`, `trusted`), `KindTag` & `Kind` (`null`, `boolean`, `integer`, `float`, `string`, `array`, `object`, `missing`, `str`), `Result` (`ok`, `err`), and `NodeKind` / `NodeFlags`.
- Adopted Mojo 1.3 constructs (`ImmSpan`/`ImmPointer`/`MutPointer`, `comptime match`, `List(unsafe_uninit_length=...)`, direct `t"..."` diagnostics, contextual `.member` references, typed `assert_raises[JsonError]()`).
- Pinned Mojo and `mojo-compiler` explicitly to `==1.3.0.dev2026120205` across Pixi, Python/uv packaging, lockfiles, and CI/release workflows, and updated `hatch_build.py` to prefer the active environment's `mojo` binary.

## [0.1.0] - 2026-12-02

### Added
- RFC 8259 & RFC 3629 UTF-8 compliant 64-byte SIMD flat-tape JSON parser (`Mode.Strict`, `Mode.Eager`, `Mode.Trusted`).
- Zero-copy `Json` views, On-Demand `JsonCursor` / `CursorParser`, RFC 6901 `query_pointer`, memory-mapped file parsing (`parse_json_file`), and compile-time (`comptime`) parsing.
- Zero-boilerplate bidirectional compile-time reflection serde (`from_json`, `to_json`, `to_json_pretty`) with `@__annotation(json_attr....)` schema annotations.
- Python CPython extension package (`mojn`) with `json`-compatible `loads`/`load`/`dumps`/`dump`, `dumps_bytes`, `load_file`, `validate`, `query_pointer`, lazy `JsonDocument`/`JsonView`, and typing stubs (`py.typed`, `_mojn.pyi`).
- Portable Hatchling wheel build hook and GitHub Actions CI/CD pipelines for PyPI Trusted Publishing and GitHub Releases.

[Unreleased]: https://github.com/IbarraSamuel/mojn/compare/v0.3.1...HEAD
[0.3.1]: https://github.com/IbarraSamuel/mojn/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/IbarraSamuel/mojn/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/IbarraSamuel/mojn/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/IbarraSamuel/mojn/releases/tag/v0.1.0
