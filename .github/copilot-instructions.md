# Copilot Instructions for `mojn`

Read [AGENTS.md](../AGENTS.md) for the canonical repository guide, architecture map, and engineering invariants. For downstream Mojo `1.3.0` / Python usage patterns, see [docs/AGENTS_USAGE.md](../docs/AGENTS_USAGE.md).

## Key Guardrails

1. **`--Werror` & Formatting**: Run `pixi run format` and ensure all Mojo builds/tests pass with `--Werror`.
2. **`src/mojn/_compat/` Isolation**: Never import `std.builtin.*` / `std.sys._*` or reference private hooks (`_libc_errno`, `_get_raw_fd`, `_has_feature`, `_dynamic_shuffle`, `_to_decimal`, `_dragonbox_cache`) outside `src/mojn/_compat/`.
3. **Zero Steady-State Allocations**: Keep hot paths (`write_json_to_sink`, `write_json_schema`, `CursorParser`) at thread-scoped `alloc_spy == 0`.
4. **Safety & Cross-`.mojoc` Tests**: Maintain clean `MaybeUninit` unwinding, lock-free BSS hash seeding (`default_hash_seed()`), and `.mojoc` consumer compatibility under `--Werror`.
5. **Mojo `1.3.0` Idioms**: Use `def` (not `fn`), stabilized `enum`/`union`, `snake_case` cases (`Mode.strict`, `Kind.str`), `StringSpan`, linear `Result`, and typed `raises JsonError`.
6. **Version Sync**: Keep `pixi.toml` (`workspace.version`, `package.version`), `pyproject.toml` (`project.version`), `conda.recipe/recipe.yaml` (`context.version`), and `python/mojn/__init__.py` (`__version__` fallback) identical.

## Verification Commands

```bash
pixi run format
pixi run test-all
uv run --no-build-isolation --reinstall-package mojn --group dev --group test pytest
```
