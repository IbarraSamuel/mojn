# AGENTS.md — Working on `mojn`

Canonical instructions for coding agents contributing to the `mojn` repository.

- Looking to **use** `mojn` in a downstream Mojo `1.3.0` or Python project? Read [docs/AGENTS_USAGE.md](docs/AGENTS_USAGE.md).
- Need full API tables, examples, and architecture background? Read [docs/REFERENCE.md](docs/REFERENCE.md).

---

## Project Overview & Toolchain

- **Version**: `1.3.2` (Mojo & Python packages released in lockstep)
- **Mojo toolchain**: `mojo ==1.3.0` / `mojo-compiler ==1.3.0` via Pixi (`https://prefix.dev/max` and `https://prefix.dev/conda-forge`)
- **Python toolchain**: Python `>=3.13` (CI matrix: `3.13`, `3.14`), managed with `uv` and built via Hatchling (`hatch_build.py`)
- **Platforms**: `osx-arm64`, `linux-64`, `linux-aarch64`
- **Packaging**:
  - Mojo / Conda: `pixi-build-mojo >=0.3.0,<1` (`format = "precompiled"`, `--Werror`) in [pixi.toml](pixi.toml) and [conda.recipe/recipe.yaml](conda.recipe/recipe.yaml) (published to `https://prefix.dev/mojo-forge`)
  - Python wheel / sdist: [pyproject.toml](pyproject.toml) + [hatch_build.py](hatch_build.py) (compiles `python/mojn/_mojn.so`)

---

## Repository Map

| Path | Responsibility |
| :--- | :--- |
| `src/mojn/__init__.mojo` | Top-level public Mojo exports |
| `src/mojn/_compat/__init__.mojo` | **Isolated** private Mojo `1.3.0` compiler/stdlib hooks (only place allowed) |
| `src/mojn/error.mojo`, `src/mojn/result.mojo` | `JsonError`, `JsonErrorKind` (11 variants), linear `Result`, `ScalarResult` |
| `src/mojn/limits.mojo`, `src/mojn/mode.mojo`, `src/mojn/padded.mojo` | `ParseLimits`, `Mode`, 64-byte SIMD-padded `PaddedJson` |
| `src/mojn/parser.mojo`, `src/mojn/mmap_file.mojo` | `parse_json`, `try_parse_json`, `JsonParser`, `JsonFile`, `parse_json_file` |
| `src/mojn/meta.mojo` | Public read-only `mojn.meta` module (21 compile-time helpers) |
| `src/mojn/tape/` | Stage-1 SIMD indexer (`stage1.mojo`), UTF-8/lexer, `Node`, `KeyIndex` (WyHash + SipHash-1-3), `decode`, `fast_float`, `fmt_num`, `reader`, On-Demand `cursor.mojo` |
| `src/mojn/types/` | `Json` views (`view.mojo`), `JsonDocument`, `Kind`/`KindTag`, `json_attr`/`CaseStyle`, `OneOf`, `reflection`, `codec`, `sink`, `direct` (`from_json`), `ser` (`to_json`), `schema` (Draft 2020-12) |
| `python/interop/` | Mojo CPython extension entry point (`entry.mojo`, `core.mojo`) |
| `python/mojn/` | Python wrapper (`__init__.py`), typing stub (`_mojn.pyi`), `py.typed` |
| `tests/` | Mojo test suites, `bench_json.mojo`, `tests/support/alloc_spy.c`, `tests/python/` pytest suite |
| `conda.recipe/recipe.yaml` | Conda recipe for `prefix.dev/mojo-forge` |
| `docs/` | `REFERENCE.md` (full docs) and `AGENTS_USAGE.md` (consumer agent guide) |

---

## Build, Format & Verification Commands

### Mojo (`pixi.toml`)

```bash
pixi run precompile            # Build package/mojn.mojoc with --Werror
pixi run format                # mojo format src/mojn/ tests/ python/interop/
pixi run test-all              # Runs: tests + test-alloc-spy + test-mojoc + test-compat-audit
pixi run tests                 # Runs the 6 core suites below
pixi run test-parsing
pixi run test-views
pixi run test-serde
pixi run test-schema
pixi run test-hardening
pixi run test-sanitizers-tsan
pixi run test-alloc-spy        # Verifies thread-scoped alloc_spy == 0 on hot paths
pixi run test-compat-audit     # Ensures private Mojo hooks stay in src/mojn/_compat/
pixi run test-mojoc            # Clean consumer test against precompiled mojn.mojoc
pixi run test-asan             # ASan/LSan across all 6 Mojo test suites
pixi run test-tsan             # TSan multi-threaded stress suite
pixi run test-pixi-build       # Standalone `pixi build` + clean consumer install
pixi run bench                 # Built-in single-core throughput benchmark
```

### Python (`uv`, matching `.github/workflows/ci.yml`)

There are **no** Python tasks in `pixi.toml`; always use `uv`:

```bash
# Editable install + pytest
uv sync --no-install-project --group dev --group test
uv run --no-build-isolation --reinstall-package mojn --group dev --group test pytest

# Build sdist and portable wheel
uv build --no-build-isolation

# Isolated wheel check (as run in CI)
uvx twine check --strict dist/*.whl
```

---

## Non-Negotiable Engineering Invariants

1. **`--Werror` and Formatting**: All Mojo compilation and precompilation must pass with `--Werror`. Run `pixi run format` before finishing edits to `src/mojn/`, `tests/`, or `python/interop/`.
2. **`src/mojn/_compat/` Isolation (`pixi run test-compat-audit`)**:
   - Outside `src/mojn/_compat/`, do **not** import `std.builtin.*` or `std.sys._*`.
   - Outside `src/mojn/_compat/`, do **not** reference `_libc_errno`, `_get_raw_fd`, `_has_feature`, `_dynamic_shuffle`, `_to_decimal`, or `_dragonbox_cache`.
   - If a new private Mojo compiler/stdlib hook is unavoidable, isolate it behind a wrapper inside `src/mojn/_compat/__init__.mojo`.
3. **Zero Steady-State Heap Allocations (`pixi run test-alloc-spy`)**:
   - Hot paths (`write_json_to_sink`, `write_json_schema` on pre-sized sinks, `CursorParser`, etc.) must pass with thread-scoped `spy.thread_count() == 0` under `MOJN_REQUIRE_ALLOC_SPY=1`.
   - Keep `alloc_spy` tests thread-scoped (`thread_count()`) so unrelated runtime startup allocations on other threads do not flake CI.
4. **Memory & Thread Safety (`test-asan`, `test-tsan`)**:
   - Any `MaybeUninit[T]` deserialization path must destroy partially initialized fields on error.
   - Do **not** add TLS or mutable global state for hash seeding; use the lock-free atomic BSS `_hash_seed_slot()` via `default_hash_seed()` in `src/mojn/_compat/__init__.mojo`.
5. **Cross-`.mojoc` Package Compatibility (`test-mojoc`, `test-pixi-build`)**:
   - Public traits (`ByteBufferSink`, `JsonSchemaOverride`, `JsonSerializable`, `JsonDeserializable`), localized `__extension String(ByteBufferSink)`, and `mojn.meta` helpers must compile and run under `--Werror` from an isolated consumer importing precompiled `mojn.mojoc`.
   - Never leak Python, Hatchling, or test dependencies into `pixi.toml` or `conda.recipe/recipe.yaml` runtime requirements.
6. **Mojo `1.3.0` Idioms**:
   - Use `def` (not `fn`), stabilized `enum`/`union` syntax in public code/docs/tests, and `snake_case` case names (`Mode.strict`, `Kind.str`, `KindTag.missing`, `CaseStyle.camel`, `Result.ok`, `Result.err`).
   - Use `StringSpan`, `ImmSpan`, `MutSpan`, `ImmPointer`, `MutPointer`, `comptime`, `comptime match`, and typed `raises JsonError`.
   - Keep `Result[T, E = JsonError]` linear (`not Deinitable`).
   - Use `@inline(.always)` on hot-path helpers, `@inline(.never)` on cold error constructors, and guard SIMD/OS intrinsics with `__is_run_in_comptime_interpreter`.
7. **Security & Hardening Rules**:
   - Propagate `ParseLimits` (`max_depth`, `max_bytes`, `max_nodes`, `hash_seed` — there are no other fields) across parsing, cursor, and `from_json` entry points.
   - Enforce `MAX_JSON_BYTES_HARD_LIMIT` (`0x7FFF_FFFF`) for `UInt32` tape offset safety.
   - Preserve WyHash + cold-path SipHash-1-3 HashDoS defense in `src/mojn/tape/key_index.mojo`.
   - Keep `skip_value` and DOM serialization O(1)-stack iterative (no unbounded recursion on attacker-controlled nesting).
   - Keep blocking POSIX I/O warnings on `parse_json_file` / `JsonFile` (`open`/`mmap`/`munmap`).
8. **Python Interop & Wheel Portability**:
   - Keep `python/interop/core.mojo`, `python/mojn/__init__.py` (including `__all__`), and `python/mojn/_mojn.pyi` in sync when changing Python APIs.
   - Preserve `hatch_build.py` portable target baselines (`apple-m1`, `x86-64-v3` + `+pclmul`, Linux aarch64 `generic` + `+neon,+aes`), RPATH sanitization, and Linux `GLIBC <= 2.34` check in `.github/workflows/release.yml`.
9. **Version Bump Synchronization**:
   - `.github/workflows/release.yml` (`verify-version`) requires these 4 manifests to match each other and any `v*` tag:
     - `pixi.toml` → `workspace.version`
     - `pixi.toml` → `package.version`
     - `pyproject.toml` → `project.version`
     - `conda.recipe/recipe.yaml` → `context.version`
   - Also keep the fallback `__version__` string in `python/mojn/__init__.py` in sync.
10. **Documentation Sync**:
    - Keep `README.md` concise and human-readable; put full API tables, examples, and architecture details in [docs/REFERENCE.md](docs/REFERENCE.md).
    - Update [docs/AGENTS_USAGE.md](docs/AGENTS_USAGE.md) and [CHANGELOG.md](CHANGELOG.md) whenever public APIs, annotations, `ParseLimits`, or `pixi.toml` tasks change.
