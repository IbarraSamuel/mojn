@AGENTS.md

## Quick Summary (if `@AGENTS.md` is not expanded)

- **Stack**: Mojo `1.3.0` (`pixi.toml`), Python `>=3.13` (`uv` + Hatchling in `pyproject.toml`), version `1.3.2`.
- **Canonical guide**: Read [AGENTS.md](AGENTS.md) before making changes.
- **Consumer guide**: Read [docs/AGENTS_USAGE.md](docs/AGENTS_USAGE.md) when writing downstream code using `mojn`.
- **Full reference**: See [docs/REFERENCE.md](docs/REFERENCE.md).

### Essential Checks

```bash
pixi run format        # Format src/mojn/, tests/, python/interop/
pixi run test-all      # Mojo tests + alloc_spy + .mojoc consumer + _compat audit
pixi run test-asan     # ASan/LSan suite
pixi run test-tsan     # TSan suite
uv run --no-build-isolation --reinstall-package mojn --group dev --group test pytest
```

### Critical Rules

1. Compile cleanly with `--Werror` and keep all private Mojo hooks strictly inside `src/mojn/_compat/` (`pixi run test-compat-audit`).
2. Preserve thread-scoped `alloc_spy == 0` on hot paths (`pixi run test-alloc-spy`).
3. Use Mojo `1.3.0` idioms (`def`, stabilized `enum`/`union`, `snake_case` cases, `StringSpan`, linear `Result`, typed `raises JsonError`).
4. Keep versions synchronized across `pixi.toml`, `pyproject.toml`, `conda.recipe/recipe.yaml`, and `python/mojn/__init__.py`.
