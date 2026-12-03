# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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

[Unreleased]: https://github.com/IbarraSamuel/mojn/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/IbarraSamuel/mojn/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/IbarraSamuel/mojn/releases/tag/v0.1.0
