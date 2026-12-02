# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-02

### Added
- RFC 8259 & RFC 3629 UTF-8 compliant 64-byte SIMD flat-tape JSON parser (`Mode.Strict`, `Mode.Eager`, `Mode.Trusted`).
- Zero-copy `Json` views, On-Demand `JsonCursor` / `CursorParser`, RFC 6901 `query_pointer`, memory-mapped file parsing (`parse_json_file`), and compile-time (`comptime`) parsing.
- Zero-boilerplate bidirectional compile-time reflection serde (`from_json`, `to_json`, `to_json_pretty`) with `@__annotation(json_attr....)` schema annotations.
- Python CPython extension package (`mojn`) with `json`-compatible `loads`/`load`/`dumps`/`dump`, `dumps_bytes`, `load_file`, `validate`, `query_pointer`, lazy `JsonDocument`/`JsonView`, and typing stubs (`py.typed`, `_mojn.pyi`).
- Portable Hatchling wheel build hook and GitHub Actions CI/CD pipelines for PyPI Trusted Publishing and GitHub Releases.

[Unreleased]: https://github.com/IbarraSamuel/mojn/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/IbarraSamuel/mojn/releases/tag/v0.1.0
