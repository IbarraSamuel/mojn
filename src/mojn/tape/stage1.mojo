"""64-byte SIMD Stage-1 structural indexer with fused Keiser-Lemire UTF-8 validation.

Credits:
- Algorithm & bit algebra from Geoff Langdale & Daniel Lemire (2019),
  "Parsing Gigabytes of JSON per Second" (VLDB Journal, arXiv:1902.08318,
  https://github.com/simdjson/simdjson, Apache-2.0).
- Fused Keiser-Lemire SIMD UTF-8 validation from John Keiser & Daniel Lemire
  (2020), "Validating UTF-8 In Less Than One Instruction Per Byte"
  (simdjson / simdutf, Apache-2.0).
- Mojo NEON/x86 LLVM intrinsic feature-gating (`_has_feature["aes"]`/`pclmul`,
  `llvm.aarch64.neon.addp.v16i8`, `llvm.aarch64.neon.pmull64`, comptime guard)
  adapted from Brian Grenier's EmberJson (https://github.com/bgreni/EmberJson,
  Apache-2.0).
"""

from std.bit import count_trailing_zeros, pop_count
from std.collections import Array, List, Span
from std.memory import ImmPointer, MutPointer, bitcast, pack_bits, unsafe_memcpy
from std.sys.info import CompilationTarget
from std.sys.intrinsics import llvm_intrinsic

from .._compat import dynamic_shuffle_16, has_cpu_feature
from .lexer import _is_valid_utf8_scalar, _utf8_check_chunk16, _utf8_step16

comptime _U8x16 = SIMD[.uint8, 16]
comptime _B16 = SIMD[.bool, 16]
comptime _NEON = CompilationTarget.has_neon()
comptime _AVX2 = CompilationTarget.has_avx2()
comptime _HAS_BYTE_SHUFFLE = _NEON or _AVX2
comptime _PMULL = _NEON and has_cpu_feature["aes"]()
comptime _PCLMUL = _AVX2 and has_cpu_feature["pclmul"]()

# Combined nibble LUTs classifying structural operators (bits 0..2 = 0x07)
# and RFC 8259 whitespace (bits 3..4 = 0x18) in a single lookup:
#   ',' (0x2C) -> 1 | ':' (0x3A) -> 2 | '[',']','{','}' -> 4
#   ' ' (0x20) -> 8 | '\t','\n','\r' (0x09,0x0A,0x0D) -> 16
comptime _CLASS_LO = _U8x16(8, 0, 0, 0, 0, 0, 0, 0, 0, 16, 18, 4, 1, 20, 0, 0)
comptime _CLASS_HI = _U8x16(16, 0, 9, 2, 0, 4, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0)
comptime _OP_BITS: UInt8 = 0x07
comptime _WS_BITS: UInt8 = 0x18

comptime _NEON_BIT_MASK = _U8x16(
    0x01,
    0x02,
    0x04,
    0x08,
    0x10,
    0x20,
    0x40,
    0x80,
    0x01,
    0x02,
    0x04,
    0x08,
    0x10,
    0x20,
    0x40,
    0x80,
)

comptime _STAGE1_SLACK: Int = 16
comptime STAGE1_PADDING: Int = 64


@inline(.always)
def _movemask_b64(b0: _B16, b1: _B16, b2: _B16, b3: _B16) -> UInt64:
    """Pack four 16-lane bool masks into a 64-bit bitmask via NEON `addp` tree.
    """
    comptime if _NEON:
        if not __is_run_in_comptime_interpreter:
            var t0 = b0.select(_NEON_BIT_MASK, _U8x16(0))
            var t1 = b1.select(_NEON_BIT_MASK, _U8x16(0))
            var t2 = b2.select(_NEON_BIT_MASK, _U8x16(0))
            var t3 = b3.select(_NEON_BIT_MASK, _U8x16(0))
            var s0 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](
                t0, t1
            )
            var s1 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](
                t2, t3
            )
            s0 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](s0, s1)
            s0 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](s0, s0)
            return bitcast[.uint64, 2](s0)[0]
    return (
        UInt64(pack_bits(b0))
        | (UInt64(pack_bits(b1)) << 16)
        | (UInt64(pack_bits(b2)) << 32)
        | (UInt64(pack_bits(b3)) << 48)
    )


@inline(.always)
def _prefix_xor(bitmask: UInt64) -> UInt64:
    """Inclusive XOR-scan across 64 bits (PMULL64 / PCLMULQDQ / portable)."""
    comptime if _PMULL:
        if not __is_run_in_comptime_interpreter:
            var prod = llvm_intrinsic["llvm.aarch64.neon.pmull64", _U8x16](
                bitmask, ~UInt64(0)
            )
            return bitcast[.uint64, 2](prod)[0]
    comptime if _PCLMUL:
        if not __is_run_in_comptime_interpreter:
            var prod = llvm_intrinsic["llvm.x86.pclmulqdq", SIMD[.uint64, 2]](
                SIMD[.uint64, 2](bitmask, 0),
                SIMD[.uint64, 2](~UInt64(0), 0),
                Int8(0),
            )
            return prod[0]
    var x = bitmask
    x ^= x << 1
    x ^= x << 2
    x ^= x << 4
    x ^= x << 8
    x ^= x << 16
    x ^= x << 32
    return x


@inline(.always)
def _escape_mask(
    backslash: UInt64, prev_carry: UInt64
) -> Tuple[UInt64, UInt64]:
    """Return `(escaped_mask, next_carry)` using simdjson's odd-bits parity algebra.
    """
    if (backslash | prev_carry) == 0:
        return (UInt64(0), UInt64(0))
    comptime ODD_BITS: UInt64 = 0xAAAAAAAAAAAAAAAA
    var potential_escape = backslash & ~prev_carry
    var maybe_escaped = potential_escape << 1
    var maybe_escaped_and_odd = maybe_escaped | ODD_BITS
    var even_series_and_odd = maybe_escaped_and_odd - potential_escape
    var escape_and_terminal = even_series_and_odd ^ ODD_BITS
    var escaped = escape_and_terminal ^ (backslash | prev_carry)
    var escape = escape_and_terminal & backslash
    return (escaped, escape >> 63)


@inline(.always)
def _classify_16(c: _U8x16) -> _U8x16:
    comptime if _HAS_BYTE_SHUFFLE:
        if not __is_run_in_comptime_interpreter:
            return dynamic_shuffle_16(
                _CLASS_LO, c & _U8x16(0x0F)
            ) & dynamic_shuffle_16(_CLASS_HI, c >> 4)
    var op = (
        c.eq(Byte(ord(",")))
        | c.eq(Byte(ord(":")))
        | c.eq(Byte(ord("[")))
        | c.eq(Byte(ord("]")))
        | c.eq(Byte(ord("{")))
        | c.eq(Byte(ord("}")))
    )
    var ws = (
        c.eq(Byte(0x20))
        | c.eq(Byte(0x09))
        | c.eq(Byte(0x0A))
        | c.eq(Byte(0x0D))
    )
    return op.select(_U8x16(1), _U8x16(0)) | ws.select(_U8x16(8), _U8x16(0))


@inline(.always)
def _scatter_bits(
    mut bits: UInt64,
    base: UInt32,
    dst: MutPointer[UInt32, _],
    mut count: Int,
):
    """Branch-minimal bit scattering (simdjson unconditional + pair loop)."""
    if bits == 0:
        return
    var cnt = Int(pop_count(bits))
    var p = dst.unsafe_offset(count)
    # 8 unconditional writes (safe via _STAGE1_SLACK tail slots).
    p[unsafe_offset=0] = base + UInt32(count_trailing_zeros(bits))
    bits &= bits - 1
    p[unsafe_offset=1] = base + UInt32(count_trailing_zeros(bits))
    bits &= bits - 1
    p[unsafe_offset=2] = base + UInt32(count_trailing_zeros(bits))
    bits &= bits - 1
    p[unsafe_offset=3] = base + UInt32(count_trailing_zeros(bits))
    bits &= bits - 1
    if cnt > 4:
        p[unsafe_offset=4] = base + UInt32(count_trailing_zeros(bits))
        bits &= bits - 1
        p[unsafe_offset=5] = base + UInt32(count_trailing_zeros(bits))
        bits &= bits - 1
        p[unsafe_offset=6] = base + UInt32(count_trailing_zeros(bits))
        bits &= bits - 1
        p[unsafe_offset=7] = base + UInt32(count_trailing_zeros(bits))
        bits &= bits - 1
        if cnt > 8:
            var i = 8
            while bits != 0:
                p[unsafe_offset=i] = base + UInt32(count_trailing_zeros(bits))
                bits &= bits - 1
                p[unsafe_offset=i + 1] = base + UInt32(
                    count_trailing_zeros(bits)
                )
                bits &= bits - 1
                i += 2
    count += cnt


@inline(.never)
def _append_backslashes(
    mut backslashes: List[UInt32], mut mask: UInt64, base: UInt32
):
    """Cold helper appending string-interior backslash offsets (keeps hot loop registers clean).
    """
    while mask != 0:
        backslashes.append(base + UInt32(count_trailing_zeros(mask)))
        mask &= mask - 1


@fieldwise_init
struct Stage1Meta(TrivialRegisterPassable):
    """Summary metadata produced by `build_stage1_into`."""

    var string_bytes: Int
    var has_non_ascii: Bool
    var utf8_valid: Bool
    var has_string_ctrl: Bool
    var string_ctrl_offset: Int
    var unclosed_string: Bool
    var token_limit_exceeded: Bool


struct Stage1Index(Movable):
    """Output of 64-byte SIMD Stage-1 structural indexing."""

    var positions: List[UInt32]
    var backslashes: List[UInt32]
    var string_bytes: Int
    var has_non_ascii: Bool
    var utf8_valid: Bool
    var has_string_ctrl: Bool
    var string_ctrl_offset: Int
    var unclosed_string: Bool
    var token_limit_exceeded: Bool

    def __init__(
        out self,
        var positions: List[UInt32],
        var backslashes: List[UInt32],
        meta: Stage1Meta,
    ):
        self.positions = positions^
        self.backslashes = backslashes^
        self.string_bytes = meta.string_bytes
        self.has_non_ascii = meta.has_non_ascii
        self.utf8_valid = meta.utf8_valid
        self.has_string_ctrl = meta.has_string_ctrl
        self.string_ctrl_offset = meta.string_ctrl_offset
        self.unclosed_string = meta.unclosed_string
        self.token_limit_exceeded = meta.token_limit_exceeded

    def into_parts(deinit self) -> Tuple[List[UInt32], List[UInt32]]:
        return (self.positions^, self.backslashes^)


@inline(.never)
def _grow_positions_buf(
    mut positions: List[UInt32],
    min_needed: Int,
    max_cap: Int,
) -> Tuple[MutPointer[UInt32, MutUntrackedOrigin], Int]:
    """Cold helper growing the Stage-1 `positions` buffer and returning a fresh `(ptr, cap)`.
    """
    var cur_cap = positions.capacity()
    var next_cap = max(cur_cap * 2, min_needed)
    if next_cap > max_cap:
        next_cap = max_cap
    if next_cap < min_needed:
        next_cap = min_needed
    positions.reserve(next_cap)
    var actual_cap = positions.capacity()
    positions.resize(unsafe_uninit_length=actual_cap)
    return (
        positions.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](),
        actual_cap,
    )


def build_stage1_into[
    check_ctrl: Bool = True,
    track_backslashes: Bool = True,
    count_string_bytes: Bool = False,
    validate_utf8: Bool = False,
    padded: Bool = False,
    force_scalar_utf8: Bool = False,
](
    ptr: ImmPointer[Byte, _],
    n: Int,
    mut positions: List[UInt32],
    mut backslashes: List[UInt32],
    max_tokens: Int = 0,
) -> Stage1Meta:
    """Index all JSON structural tokens in 64B SIMD blocks into reusable `positions` / `backslashes`.

    Allocates `positions` dynamically starting at `n // 4 + 80` and grows on
    demand (refreshing `pos_ptr` before `_scatter_bits`), avoiding upfront 4x
    memory amplification on typical JSON. When `max_tokens > 0`, fails fast
    inside Stage 1 once structural tokens exceed `max_tokens`.

    When `validate_utf8=True`, runs Keiser-Lemire UTF-8 validation inline on
    NEON/AVX2 targets and automatically falls back to `_is_valid_utf8_scalar`
    from the first non-ASCII byte on non-AVX2 x86_64 or comptime targets
    (zero extra pass on pure-ASCII payloads).
    """
    comptime _USE_SIMD_UTF8 = (
        validate_utf8 and _HAS_BYTE_SHUFFLE and not force_scalar_utf8
    )

    var max_pos_cap = n + _STAGE1_SLACK
    if max_tokens > 0:
        var tok_cap = max_tokens + 64 + _STAGE1_SLACK
        if max_pos_cap > tok_cap:
            max_pos_cap = tok_cap
    var init_cap = max(80, n // 4 + 80)
    if init_cap > max_pos_cap:
        init_cap = max_pos_cap
    if positions.capacity() < init_cap:
        positions.reserve(init_cap)
    var pos_cap = positions.capacity()
    positions.resize(unsafe_uninit_length=pos_cap)
    backslashes.clear()

    var pos_ptr = positions.unsafe_ptr().unsafe_origin_cast[
        MutUntrackedOrigin
    ]()
    var pos_count = 0

    var prev_esc_carry: UInt64 = 0
    var prev_in_string: UInt64 = 0
    var prev_scalar_carry: UInt64 = 0
    var string_ctrl_err: UInt64 = 0
    var first_string_ctrl: Int = -1
    var non_ascii_acc = _U8x16(0)
    var first_non_ascii: Int = -1
    var string_bytes = 0

    # Fused Keiser-Lemire SIMD UTF-8 state (active when _USE_SIMD_UTF8=True).
    var utf8_err = _U8x16(0)
    var utf8_prev = _U8x16(0)
    var utf8_prev_inc = _U8x16(0)

    var offset = 0
    while offset + 64 <= n:
        var c0 = ptr.unsafe_load[width=16](offset)
        var c1 = ptr.unsafe_load[width=16](offset + 16)
        var c2 = ptr.unsafe_load[width=16](offset + 32)
        var c3 = ptr.unsafe_load[width=16](offset + 48)

        comptime if _USE_SIMD_UTF8:
            if not __is_run_in_comptime_interpreter:
                var hi_or = c0 | c1 | c2 | c3
                if (hi_or & _U8x16(0x80)).reduce_or() == 0:
                    utf8_err |= utf8_prev_inc
                    utf8_prev_inc = _U8x16(0)
                    utf8_prev = c3
                else:
                    non_ascii_acc |= hi_or
                    _utf8_step16(c0, utf8_prev, utf8_prev_inc, utf8_err)
                    _utf8_step16(c1, utf8_prev, utf8_prev_inc, utf8_err)
                    _utf8_step16(c2, utf8_prev, utf8_prev_inc, utf8_err)
                    _utf8_step16(c3, utf8_prev, utf8_prev_inc, utf8_err)
            else:
                var hi_or = c0 | c1 | c2 | c3
                if (hi_or & _U8x16(0x80)).reduce_or() != 0:
                    if first_non_ascii < 0:
                        first_non_ascii = offset
                    non_ascii_acc |= hi_or
        elif validate_utf8 or check_ctrl:
            var hi_or = c0 | c1 | c2 | c3
            if (hi_or & _U8x16(0x80)).reduce_or() != 0:
                if first_non_ascii < 0:
                    first_non_ascii = offset
                non_ascii_acc |= hi_or

        var cl0 = _classify_16(c0)
        var cl1 = _classify_16(c1)
        var cl2 = _classify_16(c2)
        var cl3 = _classify_16(c3)

        var op = _movemask_b64(
            (cl0 & _U8x16(_OP_BITS)).ne(0),
            (cl1 & _U8x16(_OP_BITS)).ne(0),
            (cl2 & _U8x16(_OP_BITS)).ne(0),
            (cl3 & _U8x16(_OP_BITS)).ne(0),
        )
        var ws = _movemask_b64(
            (cl0 & _U8x16(_WS_BITS)).ne(0),
            (cl1 & _U8x16(_WS_BITS)).ne(0),
            (cl2 & _U8x16(_WS_BITS)).ne(0),
            (cl3 & _U8x16(_WS_BITS)).ne(0),
        )
        var quotes = _movemask_b64(
            c0.eq(Byte(ord('"'))),
            c1.eq(Byte(ord('"'))),
            c2.eq(Byte(ord('"'))),
            c3.eq(Byte(ord('"'))),
        )
        var bs = _movemask_b64(
            c0.eq(Byte(ord("\\"))),
            c1.eq(Byte(ord("\\"))),
            c2.eq(Byte(ord("\\"))),
            c3.eq(Byte(ord("\\"))),
        )

        var escaped, next_esc = _escape_mask(bs, prev_esc_carry)
        prev_esc_carry = next_esc

        var real_quotes = quotes & ~escaped
        var in_string = _prefix_xor(real_quotes) ^ prev_in_string
        prev_in_string = UInt64(Int64(in_string) >> 63)

        comptime if count_string_bytes:
            string_bytes += Int(pop_count(in_string))

        comptime if check_ctrl:
            if min(min(c0, c1), min(c2, c3)).reduce_min() < Byte(0x20):
                if in_string != 0:
                    var ctrl = _movemask_b64(
                        c0.lt(Byte(0x20)),
                        c1.lt(Byte(0x20)),
                        c2.lt(Byte(0x20)),
                        c3.lt(Byte(0x20)),
                    )
                    var ctrl_in_str = ctrl & in_string
                    if ctrl_in_str != 0 and first_string_ctrl < 0:
                        first_string_ctrl = offset + Int(
                            count_trailing_zeros(ctrl_in_str)
                        )
                    string_ctrl_err |= ctrl_in_str

        comptime if track_backslashes:
            var str_bs = bs & in_string
            if str_bs != 0:
                _append_backslashes(backslashes, str_bs, UInt32(offset))

        var structural_ops = (op & ~in_string) | real_quotes
        var scalar = ~(ws | op | real_quotes | in_string)
        var scalar_start = scalar & ~((scalar << 1) | prev_scalar_carry)
        prev_scalar_carry = (scalar >> 63) & 1

        var structurals = structural_ops | scalar_start
        if pos_count + 64 + _STAGE1_SLACK > pos_cap:
            pos_ptr, pos_cap = _grow_positions_buf(
                positions, pos_count + 64 + _STAGE1_SLACK, max_pos_cap
            )
        _scatter_bits(structurals, UInt32(offset), pos_ptr, pos_count)
        if max_tokens > 0 and pos_count > max_tokens:
            positions.resize(unsafe_uninit_length=pos_count)
            return Stage1Meta(
                string_bytes,
                False,
                True,
                False,
                0,
                False,
                True,
            )
        offset += 64

    # Final partial tail (< 64 bytes).
    var rem = n - offset
    if rem > 0:
        var c0: _U8x16
        var c1: _U8x16
        var c2: _U8x16
        var c3: _U8x16
        comptime if padded:
            c0 = ptr.unsafe_load[width=16](offset)
            c1 = ptr.unsafe_load[width=16](offset + 16)
            c2 = ptr.unsafe_load[width=16](offset + 32)
            c3 = ptr.unsafe_load[width=16](offset + 48)
        else:
            var tail = Array[Byte, 64](fill=0)
            var tptr = tail.unsafe_ptr()
            unsafe_memcpy(dest=tptr, src=ptr.unsafe_offset(offset), count=rem)
            c0 = tptr.unsafe_load[width=16](0)
            c1 = tptr.unsafe_load[width=16](16)
            c2 = tptr.unsafe_load[width=16](32)
            c3 = tptr.unsafe_load[width=16](48)

        comptime if _USE_SIMD_UTF8:
            if not __is_run_in_comptime_interpreter:
                # Validate valid bytes `[0..rem)` in 16B steps; padded bytes are zero (ASCII).
                if rem > 0:
                    var t_i = 0
                    while t_i + 16 <= rem:
                        var tc = c0 if t_i == 0 else (c1 if t_i == 16 else c2)
                        _utf8_step16(tc, utf8_prev, utf8_prev_inc, utf8_err)
                        t_i += 16
                    if t_i < rem:
                        var partial: _U8x16
                        comptime if padded:
                            # Mask bytes at/past `rem` to 0 so padding never affects UTF-8.
                            var pbuf = Array[Byte, 16](fill=0)
                            unsafe_memcpy(
                                dest=pbuf.unsafe_ptr(),
                                src=ptr.unsafe_offset(offset + t_i),
                                count=rem - t_i,
                            )
                            partial = pbuf.unsafe_ptr().unsafe_load[width=16](0)
                        else:
                            partial = c0 if t_i == 0 else (
                                c1 if t_i == 16 else (c2 if t_i == 32 else c3)
                            )
                        _utf8_check_chunk16(partial, utf8_prev, utf8_err)
                    else:
                        utf8_err |= utf8_prev_inc
            else:
                var hi_or = c0 | c1 | c2 | c3
                if (hi_or & _U8x16(0x80)).reduce_or() != 0:
                    if first_non_ascii < 0:
                        first_non_ascii = offset
                    non_ascii_acc |= hi_or
        elif validate_utf8 or check_ctrl:
            var hi_or = c0 | c1 | c2 | c3
            if (hi_or & _U8x16(0x80)).reduce_or() != 0:
                if first_non_ascii < 0:
                    first_non_ascii = offset
                non_ascii_acc |= hi_or

        var cl0 = _classify_16(c0)
        var cl1 = _classify_16(c1)
        var cl2 = _classify_16(c2)
        var cl3 = _classify_16(c3)

        var valid_mask = (UInt64(1) << UInt64(rem)) - 1
        var op = (
            _movemask_b64(
                (cl0 & _U8x16(_OP_BITS)).ne(0),
                (cl1 & _U8x16(_OP_BITS)).ne(0),
                (cl2 & _U8x16(_OP_BITS)).ne(0),
                (cl3 & _U8x16(_OP_BITS)).ne(0),
            )
            & valid_mask
        )
        var ws = (
            _movemask_b64(
                (cl0 & _U8x16(_WS_BITS)).ne(0),
                (cl1 & _U8x16(_WS_BITS)).ne(0),
                (cl2 & _U8x16(_WS_BITS)).ne(0),
                (cl3 & _U8x16(_WS_BITS)).ne(0),
            )
            & valid_mask
        )
        var quotes = (
            _movemask_b64(
                c0.eq(Byte(ord('"'))),
                c1.eq(Byte(ord('"'))),
                c2.eq(Byte(ord('"'))),
                c3.eq(Byte(ord('"'))),
            )
            & valid_mask
        )
        var bs = (
            _movemask_b64(
                c0.eq(Byte(ord("\\"))),
                c1.eq(Byte(ord("\\"))),
                c2.eq(Byte(ord("\\"))),
                c3.eq(Byte(ord("\\"))),
            )
            & valid_mask
        )

        var escaped, _ = _escape_mask(bs, prev_esc_carry)
        var real_quotes = quotes & ~escaped
        var in_string = (_prefix_xor(real_quotes) ^ prev_in_string) & valid_mask
        prev_in_string = UInt64(
            Int64(_prefix_xor(real_quotes) ^ prev_in_string) >> 63
        )

        comptime if count_string_bytes:
            string_bytes += Int(pop_count(in_string))

        comptime if check_ctrl:
            var ctrl = (
                _movemask_b64(
                    c0.lt(Byte(0x20)),
                    c1.lt(Byte(0x20)),
                    c2.lt(Byte(0x20)),
                    c3.lt(Byte(0x20)),
                )
                & valid_mask
            )
            var ctrl_in_str = ctrl & in_string
            if ctrl_in_str != 0 and first_string_ctrl < 0:
                first_string_ctrl = offset + Int(
                    count_trailing_zeros(ctrl_in_str)
                )
            string_ctrl_err |= ctrl_in_str

        comptime if track_backslashes:
            var str_bs = bs & in_string
            if str_bs != 0:
                _append_backslashes(backslashes, str_bs, UInt32(offset))

        var structural_ops = (op & ~in_string) | real_quotes
        var scalar = ~(ws | op | real_quotes | in_string) & valid_mask
        var scalar_start = scalar & ~((scalar << 1) | prev_scalar_carry)

        var structurals = structural_ops | scalar_start
        if pos_count + 64 + _STAGE1_SLACK > pos_cap:
            pos_ptr, _ = _grow_positions_buf(
                positions, pos_count + 64 + _STAGE1_SLACK, max_pos_cap
            )
        _scatter_bits(structurals, UInt32(offset), pos_ptr, pos_count)
        if max_tokens > 0 and pos_count > max_tokens:
            positions.resize(unsafe_uninit_length=pos_count)
            return Stage1Meta(
                string_bytes,
                False,
                True,
                False,
                0,
                False,
                True,
            )
    else:
        comptime if _USE_SIMD_UTF8:
            if not __is_run_in_comptime_interpreter:
                utf8_err |= utf8_prev_inc

    positions.resize(unsafe_uninit_length=pos_count)
    var has_non_ascii = (non_ascii_acc & _U8x16(0x80)).reduce_or() != 0
    var utf8_ok = True
    comptime if _USE_SIMD_UTF8:
        if not __is_run_in_comptime_interpreter:
            utf8_ok = utf8_err.reduce_or() == 0
        elif has_non_ascii:
            var start_off = first_non_ascii if first_non_ascii >= 0 else 0
            utf8_ok = _is_valid_utf8_scalar(
                ptr.unsafe_offset(start_off), n - start_off
            )
    elif validate_utf8:
        if has_non_ascii:
            var start_off = first_non_ascii if first_non_ascii >= 0 else 0
            utf8_ok = _is_valid_utf8_scalar(
                ptr.unsafe_offset(start_off), n - start_off
            )

    var ctrl_off = first_string_ctrl if first_string_ctrl >= 0 else 0
    return Stage1Meta(
        string_bytes,
        has_non_ascii,
        utf8_ok,
        string_ctrl_err != 0,
        ctrl_off,
        prev_in_string != 0,
        False,
    )


def build_stage1_index[
    check_ctrl: Bool = True,
    track_backslashes: Bool = True,
    count_string_bytes: Bool = False,
    validate_utf8: Bool = False,
    padded: Bool = False,
    force_scalar_utf8: Bool = False,
](ptr: ImmPointer[Byte, _], n: Int, max_tokens: Int = 0) -> Stage1Index:
    """Allocate and build a `Stage1Index` in 64B SIMD blocks."""
    var max_pos_cap = n + _STAGE1_SLACK
    if max_tokens > 0:
        var tok_cap = max_tokens + 64 + _STAGE1_SLACK
        if max_pos_cap > tok_cap:
            max_pos_cap = tok_cap
    var init_cap = max(80, n // 4 + 80)
    if init_cap > max_pos_cap:
        init_cap = max_pos_cap
    var positions = List[UInt32](capacity=init_cap)
    var backslashes = List[UInt32]()
    var meta = build_stage1_into[
        check_ctrl=check_ctrl,
        track_backslashes=track_backslashes,
        count_string_bytes=count_string_bytes,
        validate_utf8=validate_utf8,
        padded=padded,
        force_scalar_utf8=force_scalar_utf8,
    ](ptr, n, positions, backslashes, max_tokens=max_tokens)
    return Stage1Index(positions^, backslashes^, meta)
