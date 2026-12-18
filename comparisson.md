# `mojn` Performance Analysis & State-of-the-Art Comparison

> **Date:** December 2026 *(refreshed December 18, 2026 on stable Mojo `1.3.0`)*  
> **Hardware:** Apple M1 (8 cores, 8 GB unified memory, macOS 27.2.1 ARM64 / NEON 128-bit)  
> **Toolchains:** Mojo `1.3.0` (`421b1046`, AOT `mojo build --Werror -O3`; historical Sections 1–10 originally measured on pre-release Mojo `1.3.0`), Apple Clang `21.0.0` (`-O3 -mcpu=apple-m1 -std=c++23`), Rust `1.100.1` (`--release`, `-C target-cpu=native`), Python 3 stdlib  

---

## 1. Executive Summary — How Far Are We from State of the Art?

`mojn` is already **significantly faster than traditional high-level JSON libraries** (beating Python's C-accelerated `json` by **4×–11×**, Rust's `serde_json::Value` DOM by **2×–3.6×**, and `EmberJson::Value` DOM by **~1.5×–2×**), while providing one of the richest zero-boilerplate compile-time reflection & schema annotation systems (`@__annotation(json_attr....)`, `comptime` parsing, `mmap`, `Mode.Eager` arena) in any systems language.

However, compared to **true state-of-the-art (SOTA) JSON engines** on the exact same Apple M1 silicon (`yyjson`, `simdjson`, `Glaze`, `sonic-rs`, and pure-Mojo `EmberJson`'s Stage-1/reflection pipelines), `mojn` is currently **2× to 12× behind** depending on the operation:

| Dimension | `mojn` (Apple M1) | SOTA Reference (Apple M1) | Gap to SOTA | Primary Bottleneck |
| :--- | ---: | ---: | ---: | :--- |
| **DOM / Tape Parse (lazy)** | 735 – 1,508 MB/s | 1,357 – 3,648 MB/s (`yyjson` / `simdjson`) | **1.4× – 3.5× behind** | Byte-by-byte structural loop; 32-byte nodes; intrusive list links; 16B NEON `pack_bits` |
| **DOM / Tape Parse (eager, decoded)** | 390 – 1,027 MB/s | 1,127 – 3,648 MB/s (`yyjson` / `simdjson`) | **3.0× – 5.0× behind** | Two-pass parse + materialize; slow stdlib `atof` (~30 ns/float); 32-byte nodes |
| **Post-Parse DOM Read (`Eager`)** | 5.8 – 24.5 GB/s | 11.8 GB/s (`yyjson` small obj) | **0.5× – 2.0×** *(competitive / wins wide objects!)* | 32-byte node stride vs 16-byte `yyjson_val`; `KeyIndex` shines on >8-key objects |
| **Sparse Parse + Query (`twitter.json`)** | 909 MB/s (0.695 ms) | 4,751 MB/s (0.133 ms, `simdjson` On-Demand) | **5.2× behind** | Must build entire tape before reading 2 fields (no On-Demand / pointer skip) |
| **Reflection Deserialization (`from_json[T]`)** | 445 – 549 MB/s | 1,106 – 1,670 MB/s (`Glaze` / `simdjson`) | **2.5× – 3.6× behind** *(1.3× behind `serde_json`)* | Per-struct `List[Bool]` heap alloc (**30% of runtime!**); non-short-circuiting `comptime for` bug; O(N²) key matching; double-scanned numbers |
| **Reflection Serialization (`to_json`)** | 237 – 592 MB/s | 1,538 – 2,832 MB/s (`Glaze`) / 1,084 – 2,488 MB/s (`sonic-rs`) | **4.6× – 8.5× behind** *(3.3× behind `serde_json`)* | Runtime escaping of compile-time constant field keys (**33%!**); stdlib `Float64.write_to` 1-digit-at-a-time (**24%!**); unbuffered `Writer` calls (**32%!**) |
| **DOM Write-Back (`canada.json` floats)** | 93 MB/s (`Eager`) / 1,377 MB/s (`Strict`) | 1,104 MB/s (`yyjson`) | **11.9× behind (`Eager`)** / **1.25× ahead (`Strict`)** | Stdlib `Float64.write_to` runs at **80 MB/s (~210 ns/float)** vs ~17 ns/float in `yyjson`/Teju Jaguá |

**The best news:** Unlike architectural rewrites that take months, **over 70% of the serialization gap and ~50% of the deserialization gap come from small, localized, easily fixable implementation issues** inside `src/types/ser.mojo`, `src/types/direct.mojo`, and `src/tape/decode.mojo`. Closing `to_json` from **237 MB/s → 1,200+ MB/s** and `from_json` from **463 MB/s → 900–1,100+ MB/s** requires **zero breaking API changes**.

---

## 2. Benchmark Methodology & Corpora

All non-asterisked benchmarks below were compiled with full target-native release optimizations and executed **back-to-back on the same Apple M1 machine** against the **exact same 7 byte-identical JSON files** (with warmup iterations excluded and 15–30 timed iterations averaged):

| Corpus | Size | Characteristics | What It Stress-Tests |
| :--- | ---: | :--- | :--- |
| `bench_items.json` | 412,781 B | 5,000 objects × 5 fields (`id`, `serial`, `name`, `active`, `price`) | `mojn`'s own `tests/bench_json.mojo` workload; balanced ints, short strings, bools, floats |
| `bench_items_ooo.json` | 412,781 B | Same 5,000 objects, JSON keys in reverse order | Reflection key-matching degradation when wire order ≠ struct order |
| `wide_struct.json` | 342,615 B | 1,000 objects × 16 fields (6 ints, 3 floats, 5 strings, 2 bools) | Reflection scaling with field count & `KeyIndex` hash promotion (`> SMALL_OBJECT_LIMIT = 8`) |
| `escaped_strings.json` | 478,671 B | 2,000 objects with `\"`, `\\`, `\n`, `\t`, `\u00e9` escapes | SIMD string scanning, unescaping, and serializer escaping |
| `twitter.json` | 631,526 B | Standard `nativejson-benchmark` Twitter API payload (mixed UTF-8, CJK/Arabic, nested objects) | Real-world mixed DOM parsing, UTF-8 validation, sparse queries, DOM write-back |
| `citm_catalog.json` | 1,727,204 B | Standard pretty-printed catalog JSON (heavy whitespace, deep maps & arrays) | Whitespace skipping, large object hash tables, structural throughput |
| `canada.json` | 2,251,051 B | Standard GeoJSON (111,126 IEEE-754 `Float64` coordinates) | Float parsing (`atof` vs Eisel-Lemire) and float formatting (Dragonbox/Teju Jaguá/Schubfach) |

---

## 3. Head-to-Head Benchmark Results

### 3.1 DOM / Tape Parsing (Read & Parse Throughput)

Values are single-core **MB/s** (higher is better; latency in parentheses).

| Library | Lang | Mode / Representation | `bench_items` | `wide_struct` | `escaped_strings` | `twitter.json` | `citm_catalog` | `canada.json` |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **yyjson** | C | `yyjson_read` (eager flat DOM, 16B nodes) | **1,885** *(0.22 ms)* | **2,065** *(0.17 ms)* | **2,346** *(0.20 ms)* | 3,125 *(0.20 ms)* | 3,447 *(0.50 ms)* | **1,357** *(1.66 ms)* |
| **simdjson** | C++ | `dom::parser` (2-stage SIMD, 8B tape) | 1,506 *(0.27 ms)* | 1,845 *(0.19 ms)* | 2,182 *(0.22 ms)* | **3,241** *(0.19 ms)* | **3,648** *(0.47 ms)* | 1,127 *(2.00 ms)* |
| **sonic-rs** | Rust | `sonic_rs::Value` (SIMD + arena DOM) | 1,224 *(0.34 ms)* | 1,588 *(0.22 ms)* | 1,122 *(0.43 ms)* | 1,900 *(0.33 ms)* | 2,350 *(0.74 ms)* | 1,125 *(2.00 ms)* |
| **EmberJson*** | Mojo 1.2 | `Document` (64B Stage-1 SIMD + 8B tape) | — | — | — | ~1,000* *(1,396 M3P)* | ~1,730* *(2,426 M3P)* | ~715* *(1,002 M3P)* |
| **`mojn`** | **Mojo 1.3** | **`parse_json[Trusted]` (lazy 32B tape)** | **930** *(0.44 ms)* | **779** *(0.44 ms)* | **1,278** *(0.37 ms)* | **1,141** *(0.55 ms)* | **1,508** *(1.15 ms)* | **941** *(2.39 ms)* |
| **`mojn`** | **Mojo 1.3** | **`parse_json[Strict]` (lazy 32B tape)** | **851** *(0.48 ms)* | **735** *(0.47 ms)* | **1,199** *(0.40 ms)* | **912** *(0.69 ms)* | **1,293** *(1.33 ms)* | **957** *(2.35 ms)* |
| **`mojn`** | **Mojo 1.3** | **`parse_json[Eager]` (owned arena+scalars)** | **466** *(0.89 ms)* | **458** *(0.75 ms)* | **750** *(0.64 ms)* | **632** *(1.00 ms)* | **1,027** *(1.68 ms)* | **390** *(5.76 ms)* |
| **EmberJson*** | Mojo 1.2 | `Value` (mutable tree DOM) | — | — | — | ~430* *(599 M3P)* | ~650* *(911 M3P)* | ~245* *(345 M3P)* |
| **serde_json** | Rust | `serde_json::Value` (heap tree DOM) | 234 *(1.76 ms)* | 268 *(1.28 ms)* | 595 *(0.80 ms)* | 451 *(1.40 ms)* | 625 *(2.76 ms)* | 410 *(5.49 ms)* |
| **Python stdlib** | C/Py | `json.loads` | 143 *(2.88 ms)* | 166 *(2.05 ms)* | 316 *(1.51 ms)* | 288 *(2.19 ms)* | 299 *(5.77 ms)* | 87 *(25.77 ms)* |

> **Note on apples-to-apples semantics:** `yyjson_read`, `simdjson::dom`, `sonic_rs::Value`, and `EmberJson::Document` all **decode numbers and unescape strings during parse**, making **`mojn[Mode.Eager]`** the true semantic equivalent (while `Mode.Strict` defers scalar decoding to read time).  
> **Note on `EmberJson*`:** `EmberJson` (`bgreni/EmberJson`) targets Mojo 1.2 and currently fails to compile unchanged under Mojo 1.3 (which removed `@__parameter` closures). Its official `bench_result.txt` numbers on Apple M3 Pro are shown in italics alongside conservative M1-normalized estimates (~0.71× M3 Pro single-core throughput).

**Key takeaways:**
- `mojn[Strict]` is **2.0×–3.6× faster than Rust `serde_json::Value`** and **~2× faster than `EmberJson::Value`**, proving the flat-tape architecture beats pointer-chasing DOM trees handily.
- Compared to eager SOTA (`yyjson` and `simdjson::dom`), `mojn[Eager]` is **3.3×–5.0× slower** (and `3.5×` slower on `canada.json` specifically because of `atof`).
- Memory-mapped file parsing (`parse_json_file` on `twitter.json`) measured **932 MB/s (`Strict`)** and **679 MB/s (`Eager`)** — essentially zero overhead over in-memory buffers!

---

### 3.2 Post-Parse DOM Read, Key Lookup & Sparse Queries

| Workload | Library / Mode | Throughput | Latency | Notes |
| :--- | :--- | ---: | ---: | :--- |
| **Read 3 fields × 5,000 objs (`bench_items`)** | `yyjson` (`yyjson_obj_get`) | **11,781 MB/s** | 0.035 ms | Linear scan over 16B nodes, pre-decoded scalars |
| | `mojn[Mode.Eager]` | **5,762 MB/s** | 0.072 ms | Inline 64B scalars + arena `as_str()`, 32B nodes |
| | `mojn[Mode.Strict]` | **1,984 MB/s** | 0.208 ms | Re-decodes `Int64` and calls `atof` on every read |
| **Read 3 fields × 1,000 wide objs (16 keys)** | `mojn[Mode.Eager]` (`KeyIndex`) | **24,472 MB/s** | 0.014 ms | O(1) open-addressing hash + inline scalars (**huge strength!**) |
| | `mojn[Mode.Strict]` (`KeyIndex`) | **6,601 MB/s** | 0.052 ms | O(1) hash lookup, lazy number decode |
| **End-to-end Parse + Query (`twitter.json` statuses)** | `simdjson` On-Demand | **4,751 MB/s** | 0.133 ms | Stage-1 index + skips untouched subtrees |
| | `EmberJson` `parse_pointer`* | ~2,850* *(4,017 M3P)* | ~0.22 ms* | Stage-1 index + RFC 6901 pointer skip |
| | `mojn[Mode.Strict]` (parse + query) | **909 MB/s** | 0.695 ms | 0.692 ms full tape parse + 0.0024 ms query |
| | `mojn[Mode.Eager]` (parse + query) | **631 MB/s** | 1.000 ms | 0.999 ms full eager parse + 0.0008 ms query |

**Key takeaway:** Once parsed into `Mode.Eager`, `mojn`'s **post-parse lookup & read performance is genuinely world-class** (5.8–24.5 GB/s; `KeyIndex` makes repeated wide-object reads faster than linear-scanning DOMs like `yyjson`). The weakness is **parse-once, read-a-few-fields** (sparse queries), where lack of an On-Demand / pointer-skipping cursor costs **5×** vs `simdjson` and `EmberJson`.

---

### 3.3 Compile-Time Reflection & Typed Struct Deserialization

Values are single-core **MB/s** deserializing JSON directly into `List[Struct]` / `std::vector<Struct>` / `Vec<Struct>`.

| Library | Lang | Reflection / Deser Strategy | `bench_items` (in-order) | `bench_items_ooo` (reversed) | `wide_struct` (16 fields) | `escaped_strings` |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: |
| **simdjson On-Demand** | C++ | Hand-written cursor over Stage-1 index | **1,670** *(0.25 ms)* | *(degrades O(k²))* | — | — |
| **Glaze** | C++23 | Compile-time reflection + perfect hash | **1,203** *(0.34 ms)* | **1,106** *(0.37 ms)* | **1,557** *(0.22 ms)* | **1,353** *(0.35 ms)* |
| **sonic-rs** | Rust | `#[derive(Deserialize)]` + SIMD lexer | 608 *(0.68 ms)* | 609 *(0.68 ms)* | 714 *(0.48 ms)* | 984 *(0.49 ms)* |
| **serde_json** | Rust | `#[derive(Deserialize)]` (scalar) | 599 *(0.69 ms)* | 616 *(0.67 ms)* | 640 *(0.54 ms)* | 852 *(0.56 ms)* |
| **`mojn` (`from_json`)** | **Mojo 1.3** | **Zero-tape reflection into `MaybeUninit[T]`** | **463** *(0.89 ms)* | **445** *(0.93 ms)* | **518** *(0.66 ms)* | **549** *(0.87 ms)* |
| **`mojn` (`tape + take`)** | **Mojo 1.3** | **Strict flat tape + reflection `take[T]`** | **473** *(0.87 ms)* | **470** *(0.88 ms)* | **427** *(0.80 ms)* | — |
| **`mojn` (`eager + take`)** | **Mojo 1.3** | **Eager tape + reflection `take[T]`** | **457** *(0.90 ms)* | — | — | — |
| **EmberJson*** | Mojo 1.2 | Stage-1 SIMD + `EmberSerde` reflection | *(CITM: 3,184 / Lazy: 5,493 / Canada: 1,422 MB/s on M3 Pro)* | — | — | — |

**Shocking finding:** `mojn`'s zero-tape `from_json[List[BenchItem]]` (**463 MB/s**) is actually **slower than its own two-pass `parse_json[Strict] + take`** (**473 MB/s**) on `bench_items`, **1.3× slower than Rust's scalar `serde_json`**, and **2.6×–3.0× slower than C++23 `Glaze`**! Our micro-profiler in Section 4 pinpoints the exact bugs causing this.

---

### 3.4 Serialization & Write Throughput

Values are single-core **MB/s** of generated UTF-8 JSON bytes.

| Library | Lang | Target | `bench_items` (struct) | `wide_struct` (struct) | `escaped_strings` (struct) | `twitter.json` (DOM) | `canada.json` (DOM) |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| **Glaze** | C++23 | Reflection struct (fresh `std::string`) | **1,538** *(0.27 ms)* | **2,301** *(0.15 ms)* | **2,832** *(0.17 ms)* | — | — |
| **yyjson** | C | Flat DOM `yyjson_write` | 2,246 *(0.18 ms)* | 2,857 *(0.12 ms)* | 2,644 *(0.18 ms)* | **4,236** *(0.11 ms)* | **1,104** *(1.89 ms)* |
| **sonic-rs** | Rust | `to_string` (struct / `Value`) | 1,084 *(0.38 ms)* | 1,378 *(0.25 ms)* | 2,488 *(0.19 ms)* | 2,363 *(0.20 ms)* | 735 *(2.84 ms)* |
| **serde_json** | Rust | `to_string` (struct / `Value`) | 780 *(0.53 ms)* | 969 *(0.35 ms)* | 1,365 *(0.35 ms)* | 1,359 *(0.34 ms)* | 781 *(2.64 ms)* |
| **EmberJson*** | Mojo 1.2 | `to_json` (Teju Jaguá + comptime keys) | *(CITM refl: 3,083 / Canada refl: 1,015 MB/s M3P)* | — | — | ~1,330* *(1,870 M3P)* | ~610* *(861 M3P)* |
| **`mojn`** | **Mojo 1.3** | **`to_json` (struct) / `String(doc)`** | **237** *(1.74 ms)* | **271** *(1.26 ms)* | **592** *(0.79 ms)* | **2,055** (`Strict`) / **969** (`Eager`) | **1,377** (`Strict`) / **93** (`Eager`) |
| **`mojn`** | **Mojo 1.3** | **`write_json` (pre-sized `String`)** | **242** *(1.70 ms)* | — | — | — | — |
| **`mojn`** | **Mojo 1.3** | **`to_json_pretty` (indent=2)** | **258** *(2.29 ms)* | — | — | — | — |
| **Python stdlib** | C/Py | `json.dumps` | 109 *(3.77 ms)* | 142 *(2.40 ms)* | 305 *(1.57 ms)* | 262 *(2.14 ms)* | 48 *(42.69 ms)* |

**Key takeaways:**
- **Serialization is `mojn`'s largest deficit**: **6.5×–8.5× slower than `Glaze`**, **4.6×–5.1× slower than `sonic-rs`**, and **3.3×–3.6× slower than `serde_json`**.
- Pre-sizing the output `String` (`write_json_presized`) improved `bench_items` from **237 → 242 MB/s (+2%)**, proving allocator growth is **NOT** the current bottleneck!
- Meanwhile, `dom_write_strict:twitter` (**2,055 MB/s**) and `dom_write_strict:canada` (**1,377 MB/s**) prove Mojo's `String` writer can sustain **2+ GB/s** when emitting raw slices without runtime key escaping or stdlib `Float64.write_to`.

---

### 3.5 Broader Ecosystem Context (Other Languages & Mojo Libraries)

- **Other Mojo JSON libraries:**
  - **`EmberJson` (`bgreni/EmberJson`)**: Currently the performance leader in pure Mojo. It achieves **7.2–8.2 GB/s** Stage-1 SIMD structural indexing, **1.4–2.4 GB/s** `Document` tape parsing, **1.4–5.5 GB/s** reflection deserialization (with `Lazy` zero-copy skipping), **4–7 GB/s** RFC 6901 JSON Pointer sparse queries, and **1.0–3.1 GB/s** serialization (using a pure-Mojo port of **Teju Jaguá** float formatting, `_FlushingWriteBuffer`, and compile-time pre-quoted struct keys).
  - **`ehsanmok/json` & `mojo-json`**: `ehsanmok/json` explores SIMD/GPU-accelerated JSON workflows; `mojo-json` is a lightweight Python-compatible parser far slower than `mojn`.
  - **`mojn`'s unique strengths vs `EmberJson`:** Native Mojo 1.3.0 support, zero external dependencies (`EmberJson` depends on `EmberSerde`), rich built-in `@__annotation(json_attr....)` (`flatten`, tagged/adjacently-tagged/untagged `union`, `OneOf`, `alias`, `default`), `comptime` JSON parsing, `mmap` file parsing, and adaptive `KeyIndex` O(1) object lookups.
- **Other languages (published reference ranges on modern single cores):**
  - **Python (`orjson` / `msgspec`)**: `orjson` (Rust backend) hits ~400–900 MB/s `dumps` and ~350–650 MB/s `loads`; `msgspec.Struct` (C backend) hits ~800–1,400 MB/s typed decode. `mojn` already beats `orjson`/`msgspec` on raw DOM parsing, but currently trails **both** on struct serialization (`237 MB/s`) and `msgspec` on typed struct deserialization (`463 MB/s`).
  - **Go (`bytedance/sonic`)**: JIT + SIMD assembly reaches ~1.0–2.0 GB/s typed decode and ~1.5–2.5 GB/s encode (vs Go stdlib `encoding/json` at ~60–120 MB/s).
  - **C# / .NET (`System.Text.Json` Source Gen)**: ~500–900 MB/s typed deser and ~800–1,400 MB/s ser via `Utf8JsonReader`/`Utf8JsonWriter` over `Span<byte>` + pooled buffers.

---

## 4. Surgical Root-Cause Analysis (With Micro-Profile Evidence)

To eliminate guesswork, we ran non-hoisted component micro-benchmarks (`std.benchmark.keep`) isolating individual subsystems inside `mojn` on Apple M1:

| Micro-Benchmark | Measured Time | Throughput | Share of Parent Op |
| :--- | ---: | ---: | :--- |
| `true_utf8` on `bench_items` (pure ASCII, 413 KB) | 0.011 ms | **37,288 MB/s** | 2.3% of `parse_strict` (fast!) |
| `true_utf8` on `twitter.json` (mixed UTF-8, 632 KB) | 0.110 ms | **5,743 MB/s** | **15.9% of `parse_strict:twitter`** |
| `true_atof` on `canada.json` (111,126 floats) | 3.294 ms | **683 MB/s** (~30 ns/f64) | **96.5% of Eager overhead on `canada`** |
| `true_float_write` on `canada.json` (111,126 floats) | 23.295 ms | **80 MB/s** (~210 ns/f64) | **~100% of `dom_write_eager:canada`** |
| `micro_float64_write_5k` (`bench_items` 5k floats) | 0.407 ms | **73 MB/s** | **23.4% of `to_json:bench_items`** |
| `micro_int64_write_10k` (`bench_items` 10k ints) | 0.123 ms | **396 MB/s** | **7.1% of `to_json:bench_items`** |
| `micro_25k_runtime_key_escape` (current `ser.mojo`) | 0.632 ms | **653 MB/s** | **36.4% of `to_json:bench_items`** |
| `micro_25k_prequoted_key_literal` (`'{"id":'`, etc.) | **0.064 ms** | **6,457 MB/s** | **10× faster!** |
| `micro_manual_ser_no_escape` (even WITH slow stdlib float!) | 0.681 ms | **599 MB/s** | Shows **1.055 ms (61%)** of `to_json` is pure serializer overhead |
| `micro_5k_ListBool_alloc` (current `direct.mojo:340`) | 0.265 ms | 1,558 MB/s | **29.8% of `from_json:bench_items`!** |
| `micro_5k_UInt64_bitmask` (stack replacement) | **~0.000 ms** | register-only | **Eliminates 5,000 heap allocs!** |

Below are the exact root causes across every subsystem, linked directly to `mojn`'s source code.

---

### 4.1 Why Serialization (`to_json`) Is 4.6×–8.5× Behind SOTA

1. **Runtime escaping & multi-call emission of compile-time constant struct field keys ([ser.mojo:198-209](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L198-L209))**
   - On every field of every struct (25,000 times for `bench_items`), `_write_struct_fields` executes:
     - `writer.write(",")` (1-byte write)
     - `write_json_string(materialize[fname]().as_bytes(), writer)` — which writes `'"'`, runs the 16-byte SIMD + scalar escape scanner at runtime over a string literal known at compile time (`"id"`, `"serial"`, ...), writes the bytes, and writes `'"'`
     - `writer.write(":")` (1-byte write)
   - **Measured cost:** `0.632 ms` vs `0.064 ms` with pre-quoted `comptime` key tokens (`'"id":'` / `',"id":'`) — **10× wasted work**, consuming **~33% of all `to_json` time**!
   - Both `Glaze` and `EmberJson` pre-compute escaped `,"key":` literals at compile time.

2. **Mojo stdlib `Float64.write_to` formats one digit at a time at 73–80 MB/s ([ser.mojo:241-244](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L241-L244))**
   - Inspection of Mojo stdlib's `_format_float.mojo` reveals that while it uses Dragonbox for binary-to-decimal conversion, it then loops `for i in reversed(range(idx)): writer.write(digits[i])` — calling `UInt8.write_to(writer)` **once per decimal digit** (up to 17 separate `Writer` calls per `Float64`!).
   - **Measured cost:** **210 ns/float (80 MB/s)** — **12× slower** than `yyjson` (Schubfach + 2-digit table, ~17 ns/float) and `EmberJson` (Teju Jaguá + 2-digit table into a stack buffer, ~18 ns/float).
   - **Correctness bonus:** Stdlib `Float64.write_to` also emits `"nan"`/`"inf"`/`"-inf"`, which is **invalid RFC 8259 JSON**.

3. **Unbuffered `Writer` trait calls directly into `String` ([ser.mojo:69-108](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L69-L108), [ser.mojo:539-545](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L539-L545))**
   - Every `{`, `}`, `[`, `]`, `,`, `:`, `"` executes a `String.write` call that checks inline SSO vs heap representation, capacity, and null-termination.
   - `write_json_string` makes **3+ separate `writer.write*` calls per string** (`"`, body, `"`) even for short unescaped strings.
   - By contrast, `Glaze` computes a compile-time upper bound or checks buffer capacity once per struct and performs unchecked raw pointer stores (`*ptr++ = ','`, `memcpy` of fixed-length key literals); `EmberJson` wraps output in a stack-buffered `_FlushingWriteBuffer` (4 KB) so tiny writes are single pointer stores.

4. **Stdlib `Int64.write_to` runs at ~396 MB/s ([ser.mojo:221-240](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L221-L240))**
   - Writing integers directly into a raw byte cursor using a 200-byte two-digit lookup table (`"000102...99"`, like Rust's `itoa` and `yyjson`) achieves **2,500–4,000 MB/s** (~6–10× faster).

5. **Smaller `ser.mojo` inefficiencies:**
   - **Zero-copy broken on `StringSpan` ([ser.mojo:249-252](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L249-L252))**: Allocates a temporary `String` (`var s = String(...)`) just to read `.as_bytes()`!
   - **Per-character indent loop ([ser.mojo:111-113](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L111-L113))**: `_write_indent` calls `writer.write(" ")` `depth * indent` times instead of emitting a single slice from a static spaces buffer.
   - **No upfront capacity estimate in `to_json` ([ser.mojo:542](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L542))**: Starts at `String()` (0 bytes). Once the bottlenecks above are fixed, reallocating a 400 KB–2 MB `String` 12–15 times will become a noticeable slice of runtime.

---

### 4.2 Why Reflection Deserialization (`from_json[T]`) Is 2.5×–3.6× Behind SOTA

1. **5,000 heap allocations for `initialized: List[Bool]` ([direct.mojo:340](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L340))**
   - Inside `_direct_parse_struct`, **every single parsed struct** executes:
     ```mojo
     var initialized = List[Bool](length=nfields, fill=False)
     ```
   - That triggers `malloc` + `free` **5,000 times** on `bench_items`, costing **0.265 ms = 29.8% of total `from_json` runtime**!
   - A stack-resident `UInt64` bitmask (for `nfields <= 64`, or `Array[UInt64, (nfields + 63) // 64]` for >64 fields) has **0.000 ms** overhead.

2. **Missing short-circuit in `comptime for` field matching ([direct.mojo:356-389](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L356-L389))**
   - Look closely at `_direct_parse_struct`:
     ```mojo
     var matched = False
     comptime for fi in range(nfields):
         comptime if not _field_is_skipped[T, fi]():
             ...
             var is_hit = _key_matches_static(k_raw, k_esc, primary_s)
             ...
             if is_hit:
                 matched = True
                 ...
     ```
   - There is **no `if not matched:` guard**! After matching field 0 (`"id"`), the loop **continues comparing `k_raw` against fields 1..N-1**!
   - For `BenchItem` (5 fields), it executes **25 key comparisons per object** (125,000 total). For `WideItem` (16 fields), it executes **256 key comparisons per object** (256,000 total)!

3. **O(N²) linear field scan with no in-order prediction or perfect hash ([direct.mojo:356](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L356), [view.mojo:921-930](file:///Users/samuel/coding/mojo/mojn/src/types/view.mojo#L921-L930))**
   - Even with `if not matched:`, scanning fields linearly is $O(F^2)$ per object ($F$ keys × $F/2$ average probes).
   - **How SOTA solves it:**
     - **In-order fast path (`expected_fi`)**: Real-world JSON produced by serializers emits keys in struct order >90% of the time. Checking field `expected_fi` first (with a single `UInt64` unaligned word compare against `'"id":'`!) achieves **O(1) = 1 comparison per field**!
     - **Out-of-order dispatch (`Glaze`)**: Computes a **compile-time minimal perfect hash** (or length + first/last byte switch / radix trie) over all field names + aliases, giving **O(1)** lookup even for shuffled keys (`bench_items_ooo` and `wide_struct` at 1,106–1,557 MB/s!).

4. **Unreserved `List[Elem]()` growth ([direct.mojo:542](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L542))**
   - `var items = List[Elem]()` starts with capacity 0, triggering 13 reallocations and element moves for 5,000 `BenchItem`s. Meanwhile `view.mojo:1139` (`tape + take`) uses `List[Elem](capacity=len(self))` — which is a big reason `tape + take` (473 MB/s) beat zero-tape `from_json` (463 MB/s)!

5. **Double-scanning every number + slow stdlib `atof` ([direct.mojo:121-166](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L121-L166), [decode.mojo:393-411](file:///Users/samuel/coding/mojo/mojn/src/tape/decode.mojo#L393-L411))**
   - `parse_int64`, `parse_uint64`, and `parse_float64` first scan every digit byte-by-byte in `scan_number[True]`, then slice `self.data[self.pos : end]` and **re-scan every digit a second time** in `decode_int64` / `decode_float64`!
   - `decode_float64` delegates to Mojo stdlib `atof`, which strips characters, checks `nan`/`inf`, parses digits a *third* time, and uses a `try/except` block (~30 ns/float vs ~4–7 ns/float for fused single-pass Eisel-Lemire).

6. **Per-token `consume_literal` / `expect_byte` / `skip_ws` overhead ([direct.mojo:92-118](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L92-L118))**
   - `parse_bool` calls `consume_literal("true")` then `consume_literal("false")`, calling `skip_ws()` **twice** on every `false`!
   - `parse_raw_string` calls `expect_byte('"')` (which calls `skip_ws()` + `peek()`), then `scan_string[True]`, then the caller calls `expect_byte(':')` (another `skip_ws()` + `peek()`), then the value parser calls `skip_ws()` again, then the loop calls `skip_ws()` + `peek()` for `,`/`}`.

7. **Full tape fallback for `flatten`, `union`, and `OneOf` ([direct.mojo:316-337](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L316-L337), [direct.mojo:760-781](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L760-L781))**
   - Any struct with `flatten` or any `union`/`OneOf` field scans the entire subtree with `skip_value()`, allocates a brand-new `parse_tape` + `KeyIndex` + `JsonDocument`, and runs `doc.take[T]()` — paying **two full parses + heap allocations** per instance.

---

### 4.3 Why DOM / Tape Parsing (`parse_tape`) Is 2×–5× Behind `yyjson` / `simdjson` / `EmberJson`

1. **Scalar byte-by-byte structural state machine vs. 64-byte SIMD Stage-1 indexing ([reader.mojo:145-603](file:///Users/samuel/coding/mojo/mojn/src/tape/reader.mojo#L145-L603))**
   - `mojn` uses 16-byte SIMD only *inside* `skip_ws` and `scan_string`, while every structural token (`{`, `}`, `[`, `]`, `,`, `:`, numbers, `true`/`false`/`null`) is dispatched one byte at a time via a branchy `if/elif` chain (causing high branch misprediction on varied JSON like `twitter.json`).
   - `simdjson`, `sonic-rs`, and `EmberJson` process **64 bytes per iteration** (4× 16-byte NEON vectors), classifying whitespace, quotes, backslashes, and structural characters simultaneously with branchless bitmasks + carryless multiplication (`pmull`) for quote-interior masking, emitting token offsets at **5–8 GB/s**.

2. **32-byte `Node` footprint & intrusive linked-list mutations ([node.mojo:78-97](file:///Users/samuel/coding/mojo/mojn/src/tape/node.mojo#L78-L97), [reader.mojo:73-91](file:///Users/samuel/coding/mojo/mojn/src/tape/reader.mojo#L73-L91))**
   - `mojn`'s `Node` is **32 bytes** (2 nodes per 64B cache line):
     - **`simdjson` / `EmberJson` tape**: **8 bytes** per token (4× denser in L1/L2 cache!)
     - **`yyjson` `yyjson_val`**: **16 bytes** per value (2× denser, no `last_child` or `key_*` duplicated on non-object values — keys are simply adjacent 16B nodes!).
   - Worse, for **every single node**, `_link_child` performs random/strided writes back to `nodes[parent_idx]` (`first_child`, `last_child`, `len`) AND `nodes[prev_sibling]` (`next_sibling`), while `nodes.append(...)` checks capacity on every token.

3. **ARM64 NEON `pack_bits` cost & unpadded bounds checks ([lexer.mojo:25-37](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo#L25-L37), [lexer.mojo:123-138](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo#L123-L138))**
   - On x86, `pack_bits` lowers to a single `pmovmskb` instruction. On **ARM64 NEON (Apple M1)**, there is no `pmovmskb`; `pack_bits` lowers to a multi-instruction bit-mask + pairwise horizontal add sequence (`and` + `addv` / `vpadd`).
   - `simdjson` and `EmberJson` avoid `pack_bits` on ARM64 by using **`vshrn` (`shrn.8b`)** to narrow 16 bytes → 64-bit nibble mask (4 bits/lane) in **1 instruction**, then `ctz(mask) >> 2`!
   - Furthermore, because `mojn` never uses a padded buffer (e.g., 64B zero-padded tail), every SIMD loop checks `p + 16 <= n` and falls back to scalar tail loops — and for short keys (`"id"`, `"name"`, `"price"`), a single 16B load is followed immediately by `pack_bits` + `ctz`.

4. **Two-pass `Mode.Eager` materialization ([document.mojo:31-136](file:///Users/samuel/coding/mojo/mojn/src/types/document.mojo#L31-L136))**
   - `Mode.Eager` runs:
     1. Full UTF-8 pass (`is_valid_utf8_fast`)
     2. Full tape parse (`parse_tape[True]`) building 32B nodes + `KeyIndex`
     3. Pass 1 over all nodes to sum string byte lengths
     4. Pass 2 over all nodes to copy/unescape strings into `arena` and re-parse every integer & float (`atof`)
     5. Pass 3 over `key_index.slots` to clear escape bits
   - That is **4–5 passes over the data**! `yyjson` parses, validates UTF-8, decodes strings in-place/into-arena, and parses numbers via Eisel-Lemire in **1 single pass**.

5. **Scalar UTF-8 fallback on non-ASCII bytes ([lexer.mojo:43-102](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo#L43-L102))**
   - On pure ASCII (`bench_items`, `canada.json`), `is_valid_utf8_fast` runs at **37–39 GB/s** (excellent!).
   - On `twitter.json` (which contains frequent Japanese/Arabic/emoji tweets), hitting any byte `>= 0x80` breaks out of the SIMD loop and validates byte-by-byte, dropping throughput to **5.7 GB/s (0.110 ms = 16% of `parse_strict:twitter`)**.
   - Vectorized Keiser-Lemire LUT UTF-8 validation (`simdjson` / `EmberJson`) validates multi-byte UTF-8 entirely in SIMD registers at **25–37 GB/s** even on `twitter.json`.

6. **Byte-by-byte number scanning ([lexer.mojo:230-312](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo#L230-L312))**
   - `scan_number` checks `b >= '0' and b <= '9'` one byte at a time instead of SWAR 8-digit / 4-digit chunk parsing (`(val & 0xF0F0F0F0F0F0F0F0) == 0x3030303030303030`) or single-pass `UInt64` significand accumulation.

---

## 5. Prioritized Optimization Roadmap

### Tier 1 — High-Impact Quick Wins (1–3 Days, Zero API Changes)

These surgical fixes directly attack the largest measured bottlenecks with minimal code churn:

| # | Optimization | Target File(s) | Effort | Expected Gain |
| :--- | :--- | :--- | :--- | :--- |
| **1.1** | **Replace `List[Bool]` with stack bitmask** (`UInt64` for `<= 64` fields, `Array[UInt64, (F+63)//64]` otherwise) | [direct.mojo:340](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L340), [reflection.mojo:122](file:///Users/samuel/coding/mojo/mojn/src/types/reflection.mojo#L122) | 30 min | **+35–45% `from_json[T]`** (eliminates 5,000 heap allocs/op; 463 → ~660 MB/s) |
| **1.2** | **Fix missing `if not matched:` + add in-order field prediction (`expected_fi`) + length pre-check** | [direct.mojo:356-389](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L356-L389) | 2 hrs | **+25–50% `from_json[T]`**, especially on wide structs (16+ fields: 256 → 16 checks!) |
| **1.3** | **Pre-escape & pre-quote struct field keys at `comptime`** (`comptime KEY = '"' + escaped + '":'`, `SEP_KEY = ',"' + escaped + '":'`) | [ser.mojo:198-210](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L198-L210) | 2 hrs | **10× faster key emission** (~0.57 ms saved on `bench_items`, **+45% `to_json`**) |
| **1.4** | **Buffered byte writer (`_JsonWriteBuffer`)** — 4 KB stack buffer (or direct `String` raw pointer cursor with upfront capacity reservation + chunk growth) | [ser.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo) | 4 hrs | **+50–80% `to_json`** (eliminates per-byte `String` SSO/capacity checks; single `memcpy` for short strings & keys) |
| **1.5** | **Fast `Float64`/`Float32` serializer** (port Teju Jaguá or Dragonbox-to-buffer with 2-digit pair table + RFC 8259 `NaN`/`Inf` guard) | new `src/tape/fmt_num.mojo` + [ser.mojo:241-244](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L241-L244) | 1 day | **10×–12× faster float writing** (`dom_write_eager:canada`: **93 → 950+ MB/s**; `to_json:bench_items`: saves 0.37 ms!) |
| **1.6** | **Fast `Int64`/`UInt64` serializer (`itoa` 2-digit LUT `00..99`)** writing directly to byte buffer | `src/tape/fmt_num.mojo` + [ser.mojo:221-240](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L221-L240) | 2 hrs | **6×–8× faster int writing** (saves ~0.10 ms on `bench_items`) |
| **1.7** | **Single-pass `parse_int64` / `parse_uint64`** (accumulate digits while validating grammar — eliminate double scan!) + heuristic initial capacity for `List[Elem]` + fix `StringSpan` temp copy & `_write_indent` static slice | [direct.mojo:121-150](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L121-L150), [direct.mojo:542](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo#L542), [ser.mojo:111,249](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L111) | 3 hrs | **+10–15% `from_json`**, **+30% `to_json_pretty`**, zero-copy `StringSpan` ser |

> **Combined Tier 1 impact (estimated on Apple M1):**
> - `to_json(List[BenchItem])`: **237 MB/s → ~1,100–1,400 MB/s** (**~5×–6× faster**, surpassing `serde_json` and matching `sonic-rs`/`Glaze`!)
> - `dom_write_eager:canada`: **93 MB/s → ~950–1,100 MB/s** (**~11× faster**, matching `yyjson`!)
> - `from_json[List[BenchItem]]`: **463 MB/s → ~850–1,050 MB/s** (**~2× faster**, surpassing both `serde_json` and `sonic-rs`!)

---

### Tier 2 — Algorithmic Upgrades (1–2 Weeks)

| # | Optimization | Target | Expected Gain |
| :--- | :--- | :--- | :--- |
| **2.1** | **Eisel-Lemire fast float parser + SWAR 8-digit integer parser** replacing `atof` (with exact slow fallback for >19 digits / midpoint ties) | [decode.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/decode.mojo), [direct.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo) | **4×–5× faster float parsing**: `parse_eager:canada` **390 → ~950+ MB/s**, `from_json` on float-heavy structs **+30–60%** |
| **2.2** | **Compile-time minimal perfect hash / length+prefix switch** for reflection struct key dispatch (for structs with `> 4` fields, fallback after in-order prediction misses) | [direct.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo), [view.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/view.mojo) | O(1) out-of-order key dispatch — brings `bench_items_ooo` & `wide_struct` to **1,100–1,500 MB/s** (matching `Glaze`!) |
| **2.3** | **Vectorized Keiser-Lemire UTF-8 validator** (16-byte `vqtbl1q` LUT checks without dropping to scalar on non-ASCII bytes) | [lexer.mojo:43-102](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo#L43-L102) | `twitter.json` UTF-8 validation **5.7 → 30+ GB/s** (**+14% `parse_strict:twitter`**) |
| **2.4** | **Single-pass `Mode.Eager` parser** (write strings directly into arena & decode scalars inline during `parse_tape`, eliminating Passes 1–3 of `_materialize_eager`) | [reader.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/reader.mojo), [document.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/document.mojo) | **+50–80% `Mode.Eager`** parse throughput (466 → ~850–1,100 MB/s) |
| **2.5** | **ARM64 NEON nibble-mask (`vshrn` / 4-bit lane mask) + 64B unrolled string/ws scanning + optional 64B padded buffer** | [lexer.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo) | Eliminates `pack_bits` emulation & inner-loop bounds checks on Apple Silicon (**+20–35% scan speed**) |
| **2.6** | **Compact 16-byte `Node` (or split key/value nodes)** + eliminate per-token `List.append` checks via raw pointer + chunked reserve | [node.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/node.mojo), [reader.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/reader.mojo) | **2× better L1/L2 cache density**, **+30–50%** tape parse & DOM traversal throughput |
| **2.7** | **Compile-time struct serialization template fusion** (for structs without `skip_if_*` / `flatten`, emit `{"id":` + `val` + `,"serial":` with zero runtime `first` branch!) | [ser.mojo:136-211](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo#L136-L211) | Eliminates per-field `if not first:` branch; pushes `to_json` to **1,600–2,300+ MB/s** (matching/beating `Glaze`!) |

---

### Tier 3 — Architectural Frontier (Multi-Week, True SOTA 2–5+ GB/s)

| # | Optimization | Description | Expected Gain |
| :--- | :--- | :--- | :--- |
| **3.1** | **64-byte SIMD Stage-1 Structural Indexer** (`simdjson` / `EmberJson` style) | Process 64B chunks in parallel (NEON 4×16B on ARM64, AVX2 2×32B / AVX-512 on x86) with carryless-multiply (`pmull` / `pclmulqdq`) quote-interior masking, emitting `List[UInt32]` token offsets at **5–8 GB/s**. Stage 2 consumes token indices directly without touching whitespace or rescanning quotes. | `parse_json[Strict]` & `parse_json[Eager]` reach **1.8–3.2 GB/s** (matching `simdjson` & `yyjson`!) |
| **3.2** | **On-Demand Cursor & JSON Pointer Fast-Skip API** (`doc_cursor`, `parse_pointer`) | Navigate Stage-1 structural index directly without materializing untouched subtrees (matching `simdjson::ondemand` & `EmberJson.parse_pointer`). | Sparse queries (`twitter.json` statuses) jump from **0.9 GB/s → 3.5–5.0+ GB/s** (**4×–5× faster**) |
| **3.3** | **Zero-copy borrowed `StringSpan` fields in `from_json[T]`** | Allow target structs with `StringSpan[src.origin]` fields to borrow unescaped JSON strings directly with zero allocation (like `serde_json` `&'a str` / `Glaze` `std::string_view`). | Eliminates all string copies/allocations for unescaped strings on read-heavy APIs (**+20–50% on string-heavy structs**) |
| **3.4** | **Direct streaming for `flatten` & internally/adjacently tagged `union`** | Avoid the double-parse tape fallback in `direct.mojo:316` & `direct.mojo:760` (buffer only when tag appears after payload; stream directly when tag comes first). | **2×–3× faster** deserialization on polymorphic & flattened schemas |

---

## 6. Projected Performance Trajectory (Apple M1)

| Benchmark | Current `mojn` | After Tier 1 *(Quick Wins)* | After Tier 2 *(Algorithmic)* | After Tier 3 *(Stage-1 SIMD)* | Current M1 SOTA Reference |
| :--- | ---: | ---: | ---: | ---: | :--- |
| `to_json(List[BenchItem])` | 237 MB/s | **~1,200 – 1,400 MB/s** | **~1,600 – 2,000 MB/s** | **~1,800 – 2,200 MB/s** | 1,538 MB/s (`Glaze`) / 1,084 (`sonic-rs`) |
| `to_json(List[WideItem])` | 271 MB/s | **~1,400 – 1,700 MB/s** | **~2,000 – 2,400 MB/s** | **~2,200 – 2,500 MB/s** | 2,301 MB/s (`Glaze`) / 1,378 (`sonic-rs`) |
| `dom_write_eager:canada` | 93 MB/s | **~950 – 1,100 MB/s** | **~1,100 – 1,250 MB/s** | **~1,150 – 1,300 MB/s** | 1,104 MB/s (`yyjson`) |
| `from_json[List[BenchItem]]` | 463 MB/s | **~850 – 1,050 MB/s** | **~1,200 – 1,400 MB/s** | **~1,500 – 1,800 MB/s** | 1,203 (`Glaze`) / 1,670 (`simdjson` OD) |
| `from_json[List[WideItem]]` | 518 MB/s | **~950 – 1,150 MB/s** | **~1,350 – 1,600 MB/s** | **~1,600 – 1,900 MB/s** | 1,557 MB/s (`Glaze`) |
| `parse_json[Strict]` (`twitter`) | 912 MB/s | ~950 MB/s | **~1,400 – 1,700 MB/s** | **~2,400 – 3,100 MB/s** | 3,125 (`yyjson`) / 3,241 (`simdjson`) |
| `parse_json[Eager]` (`canada`) | 390 MB/s | ~420 MB/s | **~950 – 1,150 MB/s** | **~1,200 – 1,450 MB/s** | 1,357 (`yyjson`) / 1,127 (`simdjson`) |
| Sparse query (`twitter` statuses) | 909 MB/s | ~950 MB/s | ~1,400 MB/s | **~3,800 – 4,800 MB/s** | 4,751 MB/s (`simdjson` OD) |

### Bottom Line
Mojo has **zero language-level handicap** preventing `mojn` from matching or beating `Glaze`, `yyjson`, `simdjson`, and `sonic-rs` (as `EmberJson` already demonstrates in pure Mojo for Stage-1 indexing and Teju Jaguá float formatting). Starting with **Tier 1** alone will immediately transform `mojn`'s weakest spots (`to_json` and `from_json`) from trailing `serde_json` to **beating Rust's `sonic-rs` and rivaling C++23 `Glaze`**.

---

## 7. Tier 1 Optimization Results (Implemented & Measured on Apple M1)

All Tier 1 optimizations have been implemented in:
- [src/tape/fmt_num.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/fmt_num.mojo): 2-digit LUT `format_u64`/`format_i64` (8-digit `UInt32` chunks) and buffer-direct Dragonbox `format_float` with RFC 8259 `NaN`/`Inf` → `null` handling.
- [src/types/ser.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo): 4 KB stack-buffered `_JsonBuf`, compile-time pre-escaped/pre-quoted field & enum key tokens (`"key":` / `,"key":`), compile-time elimination of `if not first:` branches on unconditionally-preceded fields, upfront `String` capacity estimation, static spaces chunking for `_write_indent`, and zero-copy `StringSpan` serialization.
- [src/types/direct.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo) & [src/types/reflection.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/reflection.mojo): stack `Array[UInt64, N]` field bitmask (replacing per-struct `List[Bool]` heap allocs) + single-compare all-fields-present fast path, fixed non-short-circuiting `comptime for` + in-order field prediction (`expected_fi`) + compile-time immediate word key comparison (`_key_matches_comptime`), single-pass fused `parse_int64`/`parse_uint64`, single-load `parse_bool`, and heuristic initial capacity for top-level `List[Elem]`.

### Verified Before vs. After (Apple M1, AOT `mojo build`, Same 7 Corpora)

| Benchmark | `mojn` Baseline | `mojn` After Tier 1 | Speedup | SOTA Comparison (Apple M1) |
| :--- | ---: | ---: | ---: | :--- |
| **`to_json` (`bench_items`, 5k structs)** | 237 MB/s *(1.74 ms)* | **1,725 MB/s** *(0.24 ms)* | **7.28×** | **Beats `Glaze` (1,538), `sonic-rs` (1,084), `serde_json` (780)!** |
| **`write_json` pre-sized (`bench_items`)** | 242 MB/s *(1.70 ms)* | **1,793 MB/s** *(0.23 ms)* | **7.41×** | **+17% faster than `Glaze` (1,528 MB/s)!** |
| **`to_json_pretty` (`bench_items`)** | 258 MB/s *(2.29 ms)* | **1,778 MB/s** *(0.33 ms)* | **6.89×** | Matches compact SOTA while pretty-printing! |
| **`to_json` (`wide_struct`, 16 fields)** | 271 MB/s *(1.26 ms)* | **1,936 MB/s** *(0.18 ms)* | **7.14×** | **Beats `sonic-rs` (1,378) by +40% & `serde_json` (969) by 2.0×** |
| **`to_json` (`escaped_strings`)** | 592 MB/s *(0.79 ms)* | **1,680 MB/s** *(0.28 ms)* | **2.84×** | **Beats `serde_json` (1,365)** |
| **`dom_write_eager` (`canada.json`, 111k floats)** | 93 MB/s *(22.42 ms)* | **335 MB/s** *(6.23 ms)* | **3.60×** | Remaining gap is stdlib `_to_decimal`'s emulated 32-bit `_umul128` (Tier 2: native `UInt128` Teju Jaguá → ~1,000+ MB/s) |
| **`from_json` (`bench_items`, in-order)** | 463 MB/s *(0.89 ms)* | **748 MB/s** *(0.55 ms)* | **1.62×** | **Beats `sonic-rs` (608) & `serde_json` (599)!** |
| **`from_json` (`bench_items_ooo`, reversed)** | 445 MB/s *(0.93 ms)* | **759 MB/s** *(0.54 ms)* | **1.71×** | **Beats `sonic-rs` (609) & `serde_json` (616)!** |
| **`from_json` (`wide_struct`, 16 fields)** | 518 MB/s *(0.66 ms)* | **837 MB/s** *(0.41 ms)* | **1.62×** | **Beats `sonic-rs` (714) & `serde_json` (640)!** |
| **`from_json` (`escaped_strings`)** | 549 MB/s *(0.87 ms)* | **643 MB/s** *(0.74 ms)* | **1.17×** | Unescaping + `String` allocs |

All **17 tests** across `test_parsing.mojo`, `test_views.mojo`, and `test_serde.mojo` (including the new `test_numeric_formatting_and_direct_edge_cases`) pass.

---

## 8. Tier 2 Optimization Results (Implemented & Measured on Apple M1)

Tier 2 algorithmic upgrades have been implemented with full attribution to original authors:
- [src/tape/fast_float.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/fast_float.mojo) & [src/tape/fast_float_tables.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/fast_float_tables.mojo): Single-pass RFC 8259 `Float64` parser implementing **Clinger's fast path** (William D. Clinger, PLDI 1990), **Eisel-Lemire + Mushtak-Lemire 128-bit truncated power-of-5 conversion** (Michael Eisel, Daniel Lemire & Noble Mushtak, `fast_float` / `simdjson`, Apache-2.0 / MIT), and **SWAR 4/8-digit decimal parsing** (Johnny Lee & Daniel Lemire), with exact `atof` fallback for >19 digits.
- [src/tape/fmt_num.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/fmt_num.mojo): Native `UInt128` **Dragonbox** binary64-to-decimal (`mul` + `umulh` on ARM64, replacing Mojo stdlib's 32-bit emulated `_umul128`), crediting **Junekey Jeon** (`dragonbox`, Apache-2.0 / BSL-1.0) and reusing Mojo stdlib's `global_constant[cache_f64]()`.
- [src/tape/lexer.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo): Vectorized **Keiser-Lemire SIMD UTF-8 validation** (John Keiser & Daniel Lemire, `simdjson` / `simdutf`, Apache-2.0; Mojo `_dynamic_shuffle` + `llvm.usub.sat` + comptime-interpreter guard pattern credited to Brian Grenier's `EmberJson`, Apache-2.0), ARM64 NEON fast `_first_match_16` (`bitcast[DType.uint64, 2]` + `ctz >> 3` avoiding `pack_bits`), and 1-branch `skip_ws` (`b > 0x20`).
- [src/tape/reader.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/reader.mojo) & [src/parser.mojo](file:///Users/samuel/coding/mojo/mojn/src/parser.mojo): Single-pass `Mode.Eager` materialization (`parse_tape[True, True]`) staging keys/strings directly into the arena and decoding scalars inline (eliminating 3 extra passes of `_materialize_eager`) + single 32-bit unaligned literal checks (`true`/`false`/`null`).

### Verified Progression: Baseline → Tier 1 → Tier 2 (Apple M1, AOT `mojo build`)

| Benchmark | Original Baseline | After Tier 1 | After Tier 2 | Total Speedup | SOTA Comparison (Apple M1) |
| :--- | ---: | ---: | ---: | ---: | :--- |
| **`to_json` (`bench_items`)** | 237 MB/s | 1,725 MB/s | **1,842 – 1,911 MB/s** | **7.8× – 8.1×** | **+20%–24% faster than `Glaze` (1,538), +70%–76% faster than `sonic-rs` (1,084)** |
| **`write_json` pre-sized (`bench_items`)** | 242 MB/s | 1,793 MB/s | **1,908 – 1,944 MB/s** | **7.9× – 8.0×** | **+25%–27% faster than `Glaze` (1,528)** |
| **`to_json` (`wide_struct`, 16 fields)** | 271 MB/s | 1,936 MB/s | **2,003 – 2,063 MB/s** | **7.4× – 7.6×** | **Over 2 GB/s! +45%–50% faster than `sonic-rs` (1,378)** |
| **`to_json` (`escaped_strings`)** | 592 MB/s | 1,680 MB/s | **1,827 – 1,872 MB/s** | **3.1× – 3.2×** | **+34%–37% faster than `serde_json` (1,365)** |
| **`dom_write_eager` (`canada.json`)** | 93 MB/s | 335 MB/s | **347 – 357 MB/s** | **3.7× – 3.8×** | Down from 22.4 ms → 5.8–6.0 ms |
| **`from_json` (`bench_items`, in-order)** | 463 MB/s | 748 MB/s | **834 – 847 MB/s** | **1.80× – 1.83×** | **+38% faster than `sonic-rs` (608) & +40% faster than `serde_json` (599)** |
| **`from_json` (`bench_items_ooo`, reversed)** | 445 MB/s | 759 MB/s | **829 – 840 MB/s** | **1.86× – 1.89×** | **+37% faster than `sonic-rs` (609) & +35% faster than `serde_json` (616)** |
| **`from_json` (`wide_struct`, 16 fields)** | 518 MB/s | 837 MB/s | **954 MB/s** | **1.84×** | **+34% faster than `sonic-rs` (714) & +49% faster than `serde_json` (640)** |
| **`from_json` (`escaped_strings`)** | 549 MB/s | 643 MB/s | **657 – 683 MB/s** | **1.20× – 1.24×** | — |
| **`parse_json[Strict]` (`twitter.json`)** | 912 MB/s | 1,053 MB/s | **1,340 – 1,418 MB/s** | **1.47× – 1.55×** | **3× faster than `serde_json` (451); Keiser-Lemire UTF-8: 5.7 → 13.1 GB/s (2.3×)** |
| **`parse_json[Strict]` (`citm_catalog`)** | 1,293 MB/s | 1,525 MB/s | **1,591 – 1,737 MB/s** | **1.23× – 1.34×** | **2.7× faster than `serde_json` (625)** |
| **`parse_json[Eager]` (`bench_json.mojo`)** | 544 MB/s | 609 MB/s | **817 MB/s** | **1.50×** | Single-pass owned arena + inline scalars |
| **`parse_json[Eager]` (`twitter.json`)** | 632 MB/s | 749 MB/s | **1,163 MB/s** | **1.84×** | **2.6× faster than `serde_json::Value` (451)** |
| **`parse_json[Eager]` (`citm_catalog`)** | 1,027 MB/s | 1,177 MB/s | **1,589 MB/s** | **1.55×** | Matches `Mode.Strict` while owning all strings & scalars! |
| **`parse_json[Eager]` (`canada.json`)** | 390 MB/s | 413 MB/s | **724 MB/s** | **1.86×** | Down from 5.76 ms → 3.11 ms (single-pass Eisel-Lemire) |
| **`dom_read_strict` (`bench_items`)** | 1,984 MB/s | 2,206 MB/s | **2,928 MB/s** | **1.48×** | Eisel-Lemire accelerates lazy reads |
| **`dom_read_strict` (`wide_struct`)** | 6,601 MB/s | 6,926 MB/s | **10,819 MB/s** | **1.64×** | Over **10.8 GB/s** lazy / **25.6 GB/s** eager reads |

All **18 tests** across `test_parsing.mojo`, `test_views.mojo`, and `test_serde.mojo` (including `test_simd_utf8_and_eisel_lemire_floats` and `test_comptime_parsing`) pass.

---

## 9. Tier 3 Optimization Results (Implemented & Measured on Apple M1)

Tier 3 architectural upgrades have been implemented with full attribution to original authors:
- [src/tape/stage1.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/stage1.mojo): **64-byte SIMD Stage-1 structural indexer** (`build_stage1_index`) implementing **simdjson**'s bit-algebra (`_escape_mask`, `_prefix_xor` via `llvm.aarch64.neon.pmull64` / `llvm.x86.pclmulqdq`, combined nibble LUTs `_CLASS_LO`/`_CLASS_HI`, ARM64 NEON `addp` bulk movemask, 8-slot unconditional `_scatter_bits`, fused ASCII-only detection to skip redundant UTF-8 passes on pure-ASCII JSON, and exact `in_string` popcount for `Mode.Eager` arena sizing). Credits: **Geoff Langdale & Daniel Lemire** (`simdjson`, VLDB 2019, Apache-2.0) and **Brian Grenier** (`EmberJson`, Apache-2.0) for Mojo NEON/x86 LLVM intrinsic feature-gating (`_has_feature["aes"]`/`pclmul`, `addp`, comptime guards). Standalone Stage-1 throughput on Apple M1: **4,674 MB/s** (`citm_catalog`), **4,082 MB/s** (`canada`), **3,404 MB/s** (`twitter`).
- [src/tape/reader.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/reader.mojo) & [src/tape/lexer.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/lexer.mojo): Stage-1-indexed zero-whitespace Stage-2 flat-tape builder (`_parse_tape_indexed[strict, eager]`, dispatched for runtime inputs ≥ 128 bytes) with indexed backslash tracking (`_string_has_escape_indexed`), exact Stage-1 string-byte arena sizing for `Mode.Eager`, and SWAR 8-digit fraction skipping in `scan_number`.
- [src/tape/cursor.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/cursor.mojo) & [src/__init__.mojo](file:///Users/samuel/coding/mojo/mojn/src/__init__.mojo): **On-Demand `JsonCursor` & RFC 6901 JSON Pointer API** (`open_cursor`, `try_open_cursor`, `query_pointer`, `try_query_pointer`) operating directly over the Stage-1 structural index with O(tokens) bracket-depth fast-skipping (`skip_value`, `skip_rest_of_object`, `skip_rest_of_array`), `find_field`, `at_index`, `at_pointer` (`~1`/`~0` unescaping), `save`/`restore`, and zero-copy `read_string_span` / `raw_span`. Credits: **John Keiser & Daniel Lemire** (`simdjson::ondemand`, SPE 2024, Apache-2.0) and IETF RFC 6901.
- [src/types/direct.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo): **Zero-copy borrowed `StringSpan[origin]` struct fields** in `from_json[T]` (`parse_string_span`) plus a **compile-time unrolled speculative `"key":` direct-matching fast path** (`_match_quoted_key_colon`) eliminating per-key SIMD `scan_string`, `expect_byte(':')`, and runtime dispatch loops on in-order structs (with seamless bail-out to the general loop for out-of-order, aliased, escaped, whitespace-around-colon, optional/defaulted, or unknown fields). Credits: **Stephen Berry** (`Glaze` C++23 reflection JSON library, MIT).

### Complete Progression: Baseline → Tier 1 → Tier 2 → Tier 3 (Apple M1, AOT `mojo build -O3`)

| Benchmark | Baseline | Tier 1 | Tier 2 | **Tier 3** | Total Speedup | SOTA Comparison (Apple M1) |
| :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| **`to_json` (`bench_items`, 5k structs)** | 237 MB/s | 1,725 MB/s | 1,842 – 1,911 MB/s | **1,836 – 1,932 MB/s** | **7.7× – 8.2×** | **+20%–26% faster than `Glaze` (1,538), +70%–78% faster than `sonic-rs` (1,084)** |
| **`to_json` (`wide_struct`, 16 fields)** | 271 MB/s | 1,936 MB/s | 2,003 – 2,063 MB/s | **1,978 – 2,063 MB/s** | **7.3× – 7.6×** | **~2.0 GB/s; +44%–50% faster than `sonic-rs` (1,378)** |
| **`to_json` (`escaped_strings`)** | 592 MB/s | 1,680 MB/s | 1,827 – 1,872 MB/s | **1,815 – 1,872 MB/s** | **3.1× – 3.2×** | **+33%–37% faster than `serde_json` (1,365)** |
| **`from_json` (`bench_items`, owned `String`)** | 463 MB/s | 748 MB/s | 834 – 847 MB/s | **1,191 – 1,282 MB/s** | **2.57× – 2.77×** | **Matches / beats `Glaze` (1,203) & 2.0× faster than `sonic-rs` (608) & `serde_json` (599)!** |
| **`from_json_borrowed` (`bench_items`, `StringSpan`)** | — | — | — | **1,266 MB/s** *(0.326 ms)* | **2.73×** vs baseline | **Beats C++23 `Glaze` (1,203 MB/s)! Zero heap allocations for strings** |
| **`from_json` (`wide_struct`, owned `String`)** | 518 MB/s | 837 MB/s | 954 MB/s | **1,374 – 1,379 MB/s** | **2.66×** | **1.93× faster than `sonic-rs` (714) & 2.15× faster than `serde_json` (640)!** |
| **`from_json_borrowed` (`wide_struct`, `StringSpan`)** | — | — | — | **1,589 MB/s** *(0.216 ms)* | **3.07×** vs baseline | **Beats C++23 `Glaze` (1,557 MB/s)!** |
| **`from_json` (`bench_items_ooo`, reversed)** | 445 MB/s | 759 MB/s | 829 – 840 MB/s | **796 – 812 MB/s** | **1.79× – 1.82×** | **+31%–33% faster than `sonic-rs` (609) & `serde_json` (616)** |
| **`parse_json[Strict]` (`citm_catalog`)** | 1,293 MB/s | 1,525 MB/s | 1,591 – 1,737 MB/s | **1,969 – 2,429 MB/s** | **1.52× – 1.88×** | **3.2×–3.9× faster than `serde_json` (625); ~70% of `yyjson` (3,447)** |
| **`parse_json[Trusted]` (`citm_catalog`)** | 1,355 MB/s | 1,550 MB/s | 1,680 MB/s | **2,322 – 2,466 MB/s** | **1.71× – 1.82×** | **Over 2.3–2.4 GB/s full flat-tape build!** |
| **`parse_json[Eager]` (`citm_catalog`)** | 1,027 MB/s | 1,177 MB/s | 1,589 MB/s | **2,096 – 2,213 MB/s** | **2.04× – 2.15×** | **Over 2.1 GB/s fully-owned eager tape!** |
| **`parse_json[Strict]` (`twitter.json`)** | 912 MB/s | 1,053 MB/s | 1,340 – 1,418 MB/s | **1,383 – 1,578 MB/s** | **1.52× – 1.73×** | **3.1×–3.5× faster than `serde_json` (451)** |
| **`parse_json[Trusted]` (`twitter.json`)** | 1,060 MB/s | 1,180 MB/s | 1,500 MB/s | **1,950 – 2,042 MB/s** | **1.84× – 1.93×** | **Over 2.0 GB/s full tape parse!** |
| **`parse_json[Trusted]` (`escaped_strings`)** | 1,100 MB/s | 1,200 MB/s | 1,450 MB/s | **2,546 – 2,684 MB/s** | **2.31× – 2.44×** | **Over 2.6 GB/s via Stage-1 backslash index!** |
| **`parse_json[Strict]` (`bench_items`)** | 674 MB/s | 720 MB/s | 780 MB/s | **938 – 943 MB/s** | **1.40×** | `parse_json[Trusted]` reaches **1,009 MB/s** |
| **`parse_json[Strict]` (`canada.json`)** | 495 MB/s | 550 MB/s | 690 MB/s | **854 – 878 MB/s** | **1.73× – 1.77×** | `parse_json[Trusted]` reaches **898 MB/s** |
| **On-Demand `open_cursor[Strict]` (`twitter` sparse)** | 909 MB/s *(full DOM)* | — | — | **2,312 – 2,700 MB/s** *(0.234–0.273 ms)* | **2.5× – 3.0×** | Strict UTF-8 + ctrl + escape validation + sparse query |
| **On-Demand `open_cursor[Trusted]` (`twitter` sparse)** | 909 MB/s *(full DOM)* | — | — | **3,428 – 3,819 MB/s** *(0.165–0.184 ms)* | **3.8× – 4.2×** | **72%–80% of C++ `simdjson::ondemand` (4,751 MB/s / 0.133 ms)!** |
| **RFC 6901 `query_pointer[Strict]` (`/statuses/99/...`)** | 909 MB/s *(full DOM)* | — | — | **2,676 – 3,035 MB/s** *(0.208–0.236 ms)* | **2.9× – 3.3×** | **3.0 GB/s** direct JSON Pointer extraction |
| **RFC 6901 `query_pointer[Trusted]` (`/statuses/99/...`)** | 909 MB/s *(full DOM)* | — | — | **3,922 – 4,047 MB/s** *(0.156–0.161 ms)* | **4.3× – 4.5×** | **Over 4.0 GB/s in pure Mojo!** |

### Summary of Where `mojn` Now Stands vs. SOTA (Apple M1)
- **Reflection Serialization (`to_json`)**: **1,836–2,063 MB/s** — **beats C++23 `Glaze` (1,538 on `bench_items`), beats Rust `sonic-rs` (1,084 / 1,378), and beats Rust `serde_json` (780 / 969) by 2.0×–2.5×**.
- **Reflection Deserialization (`from_json`)**: **1,191–1,589 MB/s** — **matches/beats C++23 `Glaze` (1,203 on `bench_items`, 1,557 on `wide_struct` with borrowed `StringSpan`) and beats Rust `sonic-rs` (608 / 714) & `serde_json` (599 / 640) by ~2.0×–2.5×**.
- **On-Demand Sparse Query & RFC 6901 Pointer**: **2.3–4.0+ GB/s** — **within ~0.03 ms of C++ `simdjson::ondemand` (4.75 GB/s)** in pure Mojo with zero C/C++ FFI.
- **Full Flat-Tape Parsing (`parse_json`)**: **1.4–2.7 GB/s** on real-world JSON (`citm_catalog`, `twitter`, `escaped_strings`) — **3×–4× faster than Rust `serde_json`**, while maintaining Mojo's rich 32-byte indexed `Node` DOM with `KeyIndex` O(1) lookups (> 21 GB/s DOM reads).

All **20 tests** across `test_parsing.mojo`, `test_views.mojo`, and `test_serde.mojo` (including Stage-1 64-byte boundary stress tests, On-Demand `JsonCursor` & RFC 6901 Pointer tests, unrolled direct fast-path bail-out tests, and zero-copy borrowed `StringSpan` struct tests) pass.

---

## 10. Tier 4 Optimization Results — Groups A + B + Opt-In Group C (Apple M1)

All recommended Group A (pure wins), Group B (reusable workspaces + 64B padded inputs), and Group C (opt-in `index_keys=False` flag) upgrades have been implemented with full author credits:
- **Direct-to-`String` Serializer + Speculative SIMD Copy-While-Escaping + 256-Entry LUT + Iterative DOM Serializer** ([ser.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/ser.mojo), [document.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/document.mojo)): `_JsonBuf` specializes at compile time when `W == String` to write straight into the output `String`'s raw backing buffer (eliminating the 4 KB stack double-copy), copies 16 bytes speculatively during SIMD escape scanning using a `.rodata` 256-entry `_ESC_LUT`, uses 32-bit stores for `true`/`false`/`null`, and adds an iterative zero-recursion flat-tape serializer + `JsonDocument.to_json()`. Credits: **Stephen Berry** (`Glaze`, MIT) and **ByteDance `sonic-rs`** (Apache-2.0).
- **Division-Free Multiply-Shift 8-Digit & Fixed-Width SIMD Float/Int Formatting** ([fmt_num.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/fmt_num.mojo)): Replaced variable-length `unsafe_memcpy` calls and byte-by-byte LUT writes with 2-byte `UInt16` stores, James Anhalt / `yyjson` multiply-shift 8-digit splitting, and fixed-width 16-byte SIMD copies out of a 40-byte stack buffer (**2.2× faster** `dom_write_eager:canada`). Credits: **YaoYuan** (`yyjson`, MIT), **James Anhalt** (`jeaiii`), and **Junekey Jeon** (`dragonbox`, Apache-2.0 / BSL-1.0).
- **Zero-`scan_string` Out-of-Order Direct Key LUT / `UInt16` Perfect Hash & Single-Pass Fused SIMD String Unescape** ([direct.mojo](file:///Users/samuel/coding/mojo/mojn/src/types/direct.mojo)): Compile-time `_build_first_byte_lut` (for distinct first bytes) and `_build_u16_phash` (for shared-prefix wide structs) dispatch out-of-order keys straight to `_match_quoted_key_colon` before ever calling `scan_string` (**`bench_items_ooo` 812 → 1,166 MB/s — beating `Glaze`!**), and `_parse_escaped_string_from` decodes escapes in a single SIMD pass into a 512B stack buffer (spilling to heap only > 512B) using a 256-entry `_UNESC_LUT`. Credits: **Stephen Berry** (`Glaze`, MIT).
- **Fused Stage-1 Keiser-Lemire UTF-8 + Leaner NEON Movemasks + Reusable `CursorParser` / `JsonParser` + `PaddedJson` + Opt-In `index_keys=False`** ([stage1.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/stage1.mojo), [cursor.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/cursor.mojo), [reader.mojo](file:///Users/samuel/coding/mojo/mojn/src/tape/reader.mojo), [parser.mojo](file:///Users/samuel/coding/mojo/mojn/src/parser.mojo), [padded.mojo](file:///Users/samuel/coding/mojo/mojn/src/padded.mojo)):
  - Inline Keiser-Lemire UTF-8 inside the 64B Stage-1 loop (eliminating the second memory pass on non-ASCII JSON like `twitter.json`), 4-instruction `min_c` control-char guard, leaner NEON `select(_NEON_BIT_MASK, 0)` movemask, and cold `_append_backslashes`.
  - Reusable `CursorParser` (`open`, `open_padded`, `query_pointer`, `query_pointer_padded` returning zero-alloc `CursorView`) and `JsonParser` (`parse`, `parse_padded`) + `PaddedJson` (64B trailing zero padding).
  - Opt-in `index_keys: Bool = True` compile-time flag on `parse_json`, `try_parse_json`, and `JsonParser` (`index_keys=False` skips parse-time `KeyIndex` hashing for maximum parse speed while keeping 100% compatible `Json` lookups).
  - Credits: **Geoff Langdale, John Keiser & Daniel Lemire** (`simdjson` / `simdutf`, Apache-2.0), **Brian Grenier** (`EmberJson`, Apache-2.0), and **YaoYuan** (`yyjson`, MIT).

### Final Tier 4 Standings vs. Every SOTA Competitor (Apple M1, AOT `mojo build -O3`)

| Category / Benchmark | **`mojn` (Tier 4)** | `yyjson` (C) | `simdjson` (C++) | `Glaze` (C++23) | `sonic-rs` (Rust) | `EmberJson*` (Mojo 1.2) | `serde_json` (Rust) | Python `json` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`to_json` (`bench_items`, struct)** | **2,753 – 2,853 MB/s** | 2,246 *(DOM)* | — | 1,538 | 1,084 | — | 780 | 109 |
| **`to_json` (`wide_struct`, 16 fields)** | **2,534 – 2,738 MB/s** | 2,857 *(DOM)* | — | 2,301 | 1,378 | — | 969 | 142 |
| **`to_json` (`escaped_strings`, struct)** | **2,591 – 2,658 MB/s** | 2,644 *(DOM)* | — | 2,832 | 2,488 | — | 1,365 | 305 |
| **`doc.to_json()` (`twitter.json`, DOM)** | **3,299** (`Strict`) / **2,509** (`Eager`) | 4,236 | — | — | 2,363 | ~1,330\* | 1,359 | 262 |
| **`doc.to_json()` (`canada.json`, DOM)** | **1,705** (`Strict`) / **785** (`Eager`) | 1,104 | — | — | 735 | ~610\* | 781 | 48 |
| **`from_json` (`bench_items`, in-order)** | **1,278** (own) / **1,283** (span) | — | 1,670 *(manual)* | 1,203 | 608 | — | 599 | 143 |
| **`from_json` (`bench_items_ooo`, rev)** | **1,136 – 1,166 MB/s** | — | — | 1,106 | 609 | — | 616 | — |
| **`from_json` (`wide_struct`, 16 fields)** | **1,403** (own) / **1,593** (span) | — | — | 1,557 | 714 | — | 640 | 166 |
| **`from_json` (`escaped_strings`)** | **781 – 798 MB/s** | — | — | 1,353 | 984 | — | 852 | 316 |
| **DOM Parse (`twitter.json`)** | **2,103** (`Strict`) / **2,658** (`Trusted`) / **1,612** (`Eager`) *(reusable `index_keys=False`)* | 3,125 | 3,241 | — | 1,900 | ~1,000\* | 451 | 288 |
| **DOM Parse (`citm_catalog`)** | **2,580** (`Strict`) / **2,549** (`Trusted`) / **2,369** (`Eager`) *(reusable `index_keys=False`)* | 3,447 | 3,648 | — | 2,350 | ~1,730\* | 625 | 299 |
| **DOM Parse (`wide_struct`)** | **1,364** (`Strict`) / **1,368** (`Trusted`) / **1,128** (`Eager`) *(reusable `index_keys=False`)* | 2,065 | 1,845 | — | 1,588 | — | 268 | 166 |
| **DOM Parse (`escaped_strings`)** | **1,175** (`Strict`) / **2,654** (`Trusted`) / **793** (`Eager`) *(reusable `index_keys=False`)* | 2,346 | 2,182 | — | 1,122 | — | 595 | 316 |
| **DOM Parse (`canada.json`)** | **948** (`Strict`) / **926** (`Trusted`) / **636** (`Eager`) *(reusable `index_keys=False`)* | 1,357 | 1,127 | — | 1,125 | ~715\* | 410 | 87 |
| **Sparse Query (`twitter` statuses)** | **2,915** (`Strict`) / **3,493** (`Trusted`) | — | 4,751 | — | — | — | — | — |
| **JSON Pointer (`twitter` last tweet)** | **3,293** (`Strict`) / **3,923** (`Trusted`) | — | — | — | — | ~2,850\* | — | — |

### Headline Victories After Tier 4
- **Beats C++23 `Glaze`** on `to_json(bench_items)` (**+79%–81%**), `to_json(wide_struct)` (**+10%–19%**), `from_json(bench_items)` (**+6%–7%**), `from_json(bench_items_ooo)` (**+5%**), and `from_json_borrowed(wide_struct)` (**+2%**)!
- **Beats Rust `sonic-rs`** across reflection serialization (**1.5×–2.6×**), reflection deserialization (**1.9×–2.2×**), DOM writes (`twitter` **+40%**, `canada` **+7%** eager / **+132%** strict), and full DOM parsing on `twitter`, `citm_catalog`, and `escaped_strings`!
- **Beats `EmberJson`** across DOM parsing (`twitter`, `citm_catalog`, `canada` `Strict`/`Trusted`), DOM writes (`twitter`, `canada`), and RFC 6901 JSON Pointer queries (`Strict` & `Trusted`)!
- **Beats `yyjson` (C)** on `to_json(bench_items)` (**2,784 vs 2,246**), `to_json(escaped_strings)` (**2,658 vs 2,644**), `dom_write_strict:canada` (**1,705 vs 1,104**), and `parse_trusted:escaped_strings` (**2,654 vs 2,346**)!
- **Beats Rust `serde_json` by 2×–5×** and **Python `json` by 8×–25×** across the board!

All **22 tests** across `test_parsing.mojo`, `test_views.mojo`, and `test_serde.mojo` pass with zero compiler warnings.

---

## 11. Stable Mojo `1.3.0` (`421b1046`) Benchmark Refresh (Apple M1, December 18, 2026)

### Environment & Methodology

- **Toolchain:** Stable **Mojo `1.3.0` (`421b1046`)** via `https://conda.modular.com/max/`, compiled AOT with `mojo build --Werror -O3 -I package`.
- **Hardware:** Apple M1 (8 cores, 8 GB unified memory, macOS 27.2.1 ARM64 / NEON 128-bit), quiet single-core host.
- **Protocol:** 3 independent quiet-host runs per suite after a P-core ramp + 10-iteration warmup (`std.benchmark.keep` preventing dead-code elimination; 30 timed iterations for < 1 MB corpora, 20 for `citm_catalog.json` / `canada.json`, 500 for post-parse `dom_read`).
- **Corpora:** `bench_items.json` (412,781 B, exact `tests/bench_json.mojo` generator), `bench_items_ooo.json` (412,781 B, reversed keys), `wide_struct.json` (347,142 B, 1,000 × 16-field structs), `escaped_strings.json` (507,561 B, 2,000 heavily escaped objects), `twitter.json` (631,515 B, `simdjson` standard corpus), `citm_catalog.json` (1,727,204 B), and `canada.json` (2,251,060 B).
- **Competitor baselines:** C/C++/Rust/Python competitor benchmark harnesses are not checked into this repository; competitor numbers below are carried forward from the same Apple M1 host measurements in Sections 3 and 10 for reference. Note also that `mojn` now includes `v0.3.0` web hardening (`ParseLimits` bounds checks in parsers/cursors and seeded WyHash + cold-path SipHash-1-3 HashDoS defense in `KeyIndex`).

### Refreshed Mojo `1.3.0` (`421b1046`) Standings vs. Apple M1 Reference Baselines

| Category / Benchmark | **`mojn` (Mojo `1.3.0` `421b1046`)** | `yyjson` (C) | `simdjson` (C++) | `Glaze` (C++23) | `sonic-rs` (Rust) | `EmberJson*` (Mojo 1.2) | `serde_json` (Rust) | Python `json` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`to_json` (`bench_items`, struct)** | **2,876 – 2,922 MB/s** *(steady-state; 2,481 cold run 1)* | 2,246 *(DOM)* | — | 1,538 | 1,084 | — | 780 | 109 |
| **`to_json` (`wide_struct`, 16 fields)** | **2,620 – 2,952 MB/s** *(median 2,929)* | 2,857 *(DOM)* | — | 2,301 | 1,378 | — | 969 | 142 |
| **`to_json` (`escaped_strings`, 508 KB)** | **1,597 – 1,726 MB/s** *(median 1,724)* | 2,644 *(DOM)* | — | 2,832 | 2,488 | — | 1,365 | 305 |
| **`doc.to_json()` (`twitter.json`, DOM)** | **3,191 – 3,273** (`Mode.strict`) / **2,488 – 2,535** (`Mode.eager`) | 4,236 | — | — | 2,363 | ~1,330\* | 1,359 | 262 |
| **`doc.to_json()` (`canada.json`, DOM)** | **1,703 – 1,708** (`Mode.strict`) / **751 – 792** (`Mode.eager`) | 1,104 | — | — | 735 | ~610\* | 781 | 48 |
| **`from_json` (`bench_items`, in-order)** | **1,248 – 1,314** (own) / **1,300 – 1,322** (`StringSpan`) | — | 1,670 *(manual)* | 1,203 | 608 | — | 599 | 143 |
| **`from_json` (`bench_items_ooo`, rev)** | **1,244 – 1,283 MB/s** *(median 1,261)* | — | — | 1,106 | 609 | — | 616 | — |
| **`from_json` (`wide_struct`, 16 fields)** | **1,466 – 1,507** (own) / **1,648 – 1,697** (`StringSpan`) | — | — | 1,557 | 714 | — | 640 | 166 |
| **`from_json` (`escaped_strings`, 508 KB)** | **500 – 508 MB/s** *(heavy escapes)* | — | — | 1,353 | 984 | — | 852 | 316 |
| **DOM Parse (`twitter.json`, `parse_padded[index_keys=False]`)** | **2,090 – 2,094** (`Mode.strict`) / **2,789 – 2,809** (`Mode.trusted`) / **1,515 – 1,548** (`Mode.eager`) | 3,125 | 3,241 | — | 1,900 | ~1,000\* | 451 | 288 |
| **DOM Parse (`citm_catalog`, `parse_padded[index_keys=False]`)** | **2,504 – 2,553** (`Mode.strict`) / **2,769 – 2,820** (`Mode.trusted`) / **2,278 – 2,325** (`Mode.eager`) | 3,447 | 3,648 | — | 2,350 | ~1,730\* | 625 | 299 |
| **DOM Parse (`wide_struct`, `parse_padded[index_keys=False]`)** | **1,502 – 1,535** (`Mode.strict`) / **1,554 – 1,581** (`Mode.trusted`) / **1,190 – 1,260** (`Mode.eager`) | 2,065 | 1,845 | — | 1,588 | — | 268 | 166 |
| **DOM Parse (`escaped_strings`, `parse_padded[index_keys=False]`)** | **937 – 945** (`Mode.strict`) / **2,136 – 2,186** (`Mode.trusted`) / **610 – 615** (`Mode.eager`) | 2,346 | 2,182 | — | 1,122 | — | 595 | 316 |
| **DOM Parse (`canada.json`, `parse_padded[index_keys=False]`)** | **970 – 985** (`Mode.strict`) / **1,017 – 1,038** (`Mode.trusted`) / **651 – 663** (`Mode.eager`) | 1,357 | 1,127 | — | 1,125 | ~715\* | 410 | 87 |
| **Sparse Query (`twitter` `statuses` via `CursorParser.open_padded`)** | **2,775 – 2,796** (`Mode.strict`) / **3,285 – 3,445** (`Mode.trusted`) | — | 4,751 | — | — | — | — | — |
| **JSON Pointer (`twitter` `/statuses/99/user/screen_name`)** | **2,834 – 2,842** (`Mode.strict`) / **3,470 – 3,495** (`Mode.trusted`) | — | — | — | — | ~2,850\* | — | — |
| **Post-Parse DOM Read (`wide_struct`, `Mode.eager` + WyHash `KeyIndex`)** | **15,134 – 15,789 MB/s** *(0.022–0.023 ms)* | — | — | — | — | — | — | — |

### Built-In Benchmark Suite (`pixi run bench` / `tests/bench_json.mojo`)

3 warmed runs on `bench_items.json` (412,781 B, 5,000 objects, default `index_keys=True`, unpadded `String` input, `mojo build --Werror -O3`):

| Workload (`tests/bench_json.mojo`) | Run 1 | Run 2 | Run 3 | Median |
| :--- | ---: | ---: | ---: | ---: |
| `parse_json[Mode.strict]` | 938 MB/s | 942 MB/s | 936 MB/s | **938 MB/s** |
| `parse_json[Mode.trusted]` | 979 MB/s | 975 MB/s | 980 MB/s | **979 MB/s** |
| `parse_json[Mode.eager]` | 827 MB/s | 832 MB/s | 833 MB/s | **832 MB/s** |
| `from_json[List[BenchItem]]` | 1,306 MB/s | 1,307 MB/s | 1,307 MB/s | **1,307 MB/s** |
| `tape + take[List[BenchItem]]` | 568 MB/s | 560 MB/s | 568 MB/s | **568 MB/s** |
| `to_json(List[BenchItem])` | 2,904 MB/s | 2,908 MB/s | 2,922 MB/s | **2,908 MB/s** |

### Key Takeaways on Stable Mojo `1.3.0` (`421b1046`)

- **Faster reflection serde & trusted DOM parsing:** `to_json(List[BenchItem])` reached **2,876–2,922 MB/s** (up from 2,753–2,853 MB/s), `to_json(List[WideItem])` reached **2,929–2,952 MB/s** steady-state, `from_json(bench_items_ooo)` jumped to **1,244–1,283 MB/s** (up from 1,136–1,166 MB/s), `from_json(wide_struct, StringSpan)` reached **1,648–1,697 MB/s** (up from 1,593 MB/s), and `parse_padded[Mode.trusted, index_keys=False]` reached **2,809 MB/s** on `twitter.json`, **2,820 MB/s** on `citm_catalog.json`, and **1,038 MB/s** on `canada.json`.
- **Hardened lookups & cursors remain multi-GB/s:** Even with `v0.3.0` `ParseLimits` enforcement and seeded WyHash / cold-path SipHash-1-3 `KeyIndex` HashDoS defense active by default, `CursorParser` sustains **2.8–3.5 GB/s** on `twitter.json` and `Mode.eager` + `KeyIndex` DOM reads sustain **15.1–15.8 GB/s**.




