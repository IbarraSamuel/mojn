# Third-Party Notices & Algorithm Attributions

`mojn` is licensed under the [MIT License](LICENSE).

Several high-performance algorithms, mathematical lookup tables, and SIMD
implementation techniques in `mojn` are inspired by or adapted from the
following permissively licensed open-source projects and academic publications.
We gratefully acknowledge their authors and licenses below:

---

### 1. simdjson & simdutf (Apache-2.0)
- **Authors:** Geoff Langdale, Daniel Lemire, John Keiser, and contributors
- **Repositories:** <https://github.com/simdjson/simdjson>, <https://github.com/simdutf/simdutf>
- **Publications:**
  - Geoff Langdale & Daniel Lemire (2019), *"Parsing Gigabytes of JSON per Second"*, VLDB Journal (arXiv:1902.08318)
  - John Keiser & Daniel Lemire (2020), *"Validating UTF-8 In Less Than One Instruction Per Byte"* (arXiv:2010.03090)
  - John Keiser & Daniel Lemire (2024), *"On-Demand JSON: A Better Way to Parse Documents?"*, Software: Practice and Experience (arXiv:2312.17149)
- **Used in `mojn`:**
  - `src/mojn/tape/stage1.mojo`: 64-byte SIMD Stage-1 structural indexing, odd-backslash parity escape masking, carryless-multiply (`pmull64`/`pclmulqdq`) quote-interior masking, combined nibble LUT classification, and 8-slot bit scattering.
  - `src/mojn/tape/lexer.mojo` & `src/mojn/tape/stage1.mojo`: Vectorized Keiser-Lemire SIMD UTF-8 validation.
  - `src/mojn/tape/cursor.mojo`: On-Demand Stage-1 streaming cursor (`JsonCursor`, `CursorParser`, `CursorView`) and O(tokens) bracket-depth fast-skipping.
  - `src/mojn/padded.mojo`: 64-byte trailing SIMD padding convention (`STAGE1_PADDING`).

### 2. fast_float (Apache-2.0 / MIT / BSL-1.0)
- **Authors:** Daniel Lemire, Michael Eisel, Noble Mushtak, and contributors
- **Repository:** <https://github.com/fastfloat/fast_float>
- **Publications:**
  - Daniel Lemire (2021), *"Number Parsing at a Gigabyte per Second"*, Software: Practice and Experience (arXiv:2101.11408)
  - Noble Mushtak & Daniel Lemire (2023), *"Fast Number Parsing Without Fallback"*, Software: Practice and Experience
  - William D. Clinger (1990), *"How to Read Floating Point Numbers Accurately"*, PLDI 1990
- **Used in `mojn`:**
  - `src/mojn/tape/fast_float.mojo` & `src/mojn/tape/fast_float_tables.mojo`: Clinger's fast path, Eisel-Lemire + Mushtak-Lemire 128-bit truncated power-of-5 binary64 conversion, and SWAR 4/8-digit decimal parsing (Johnny Lee & Daniel Lemire).

### 3. Dragonbox (Apache-2.0 / BSL-1.0)
- **Author:** Junekey Jeon
- **Repository:** <https://github.com/jk-jeon/dragonbox>
- **Used in `mojn`:**
  - `src/mojn/tape/fmt_num.mojo`: Native `UInt128` Dragonbox binary64-to-decimal conversion and branchless trailing-zero removal (reusing Mojo stdlib's `cache_f64` table).

### 4. EmberJson (Apache-2.0)
- **Author:** Brian Grenier
- **Repository:** <https://github.com/bgreni/EmberJson>
- **Used in `mojn`:**
  - `src/mojn/tape/lexer.mojo` & `src/mojn/tape/stage1.mojo`: Mojo-specific ARM64 NEON / x86-64 AVX2 LLVM intrinsic feature-gating (`_has_feature["aes"]`, `_has_feature["pclmul"]`, `llvm.aarch64.neon.addp.v16i8`, `llvm.aarch64.neon.pmull64`, `llvm.usub.sat.v16i8`, `_dynamic_shuffle`) and `__is_run_in_comptime_interpreter` comptime guards.

### 5. Glaze (MIT)
- **Author:** Stephen Berry
- **Repository:** <https://github.com/stephenberry/glaze>
- **Used in `mojn`:**
  - `src/mojn/types/direct.mojo`: Compile-time pre-quoted `"key":` speculative direct-matching unrolled struct fast path, compile-time out-of-order key LUT / perfect-hash dispatch, and single-pass fused SIMD string unescaping.
  - `src/mojn/types/ser.mojo`: Compile-time pre-quoted struct field key emission and direct-to-`String` unchecked buffer serialization.

### 6. sonic-rs (Apache-2.0)
- **Authors:** ByteDance / CloudWeGo contributors
- **Repository:** <https://github.com/cloudwego/sonic-rs>
- **Used in `mojn`:**
  - `src/mojn/types/ser.mojo`: Speculative 16-byte SIMD copy-while-escaping with a 256-entry escape lookup table.

### 7. yyjson (MIT) & jeaiii / itoa
- **Authors:** YaoYuan (`yyjson`), James Anhalt (`jeaiii`), Andrei Alexandrescu (`"Three Optimization Tips for C++"`)
- **Repository:** <https://github.com/ibireme/yyjson>
- **Used in `mojn`:**
  - `src/mojn/tape/fmt_num.mojo`: Two-digit lookup table (`00..99`) integer formatting and division-free multiply-shift 8-digit splitting.
  - `src/mojn/padded.mojo`: 64-byte SIMD input padding convention.
