"""64-byte SIMD Stage-1 structural indexer for RFC 8259 JSON.

Credits:
- Algorithm & bit algebra from Geoff Langdale & Daniel Lemire (2019),
  "Parsing Gigabytes of JSON per Second" (VLDB Journal, arXiv:1902.08318,
  https://github.com/simdjson/simdjson, Apache-2.0).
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

comptime _U8x16 = SIMD[DType.uint8, 16]
comptime _B16 = SIMD[DType.bool, 16]
comptime _NEON = CompilationTarget.has_neon()
comptime _AVX2 = CompilationTarget.has_avx2()
comptime _HAS_BYTE_SHUFFLE = _NEON or _AVX2
comptime _PMULL = _NEON and CompilationTarget._has_feature["aes"]()
comptime _PCLMUL = _AVX2 and CompilationTarget._has_feature["pclmul"]()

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


@inline(.always)
def _movemask_u8x64(m0: _U8x16, m1: _U8x16, m2: _U8x16, m3: _U8x16) -> UInt64:
    """Pack four 16-byte `0xFF`/`0x00` masks into a single 64-bit bitmask."""
    comptime if _NEON:
        if not __is_run_in_comptime_interpreter:
            var t0 = m0 & _NEON_BIT_MASK
            var t1 = m1 & _NEON_BIT_MASK
            var t2 = m2 & _NEON_BIT_MASK
            var t3 = m3 & _NEON_BIT_MASK
            var s0 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](
                t0, t1
            )
            var s1 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](
                t2, t3
            )
            s0 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](s0, s1)
            s0 = llvm_intrinsic["llvm.aarch64.neon.addp.v16i8", _U8x16](s0, s0)
            return bitcast[DType.uint64, 2](s0)[0]
    return (
        UInt64(pack_bits(m0.ne(0)))
        | (UInt64(pack_bits(m1.ne(0))) << 16)
        | (UInt64(pack_bits(m2.ne(0))) << 32)
        | (UInt64(pack_bits(m3.ne(0))) << 48)
    )


@inline(.always)
def _movemask_b64(b0: _B16, b1: _B16, b2: _B16, b3: _B16) -> UInt64:
    comptime if _NEON:
        if not __is_run_in_comptime_interpreter:
            return _movemask_u8x64(
                b0.select(_U8x16(0xFF), _U8x16(0)),
                b1.select(_U8x16(0xFF), _U8x16(0)),
                b2.select(_U8x16(0xFF), _U8x16(0)),
                b3.select(_U8x16(0xFF), _U8x16(0)),
            )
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
            return bitcast[DType.uint64, 2](prod)[0]
    comptime if _PCLMUL:
        if not __is_run_in_comptime_interpreter:
            var prod = llvm_intrinsic[
                "llvm.x86.pclmulqdq", SIMD[DType.uint64, 2]
            ](
                SIMD[DType.uint64, 2](bitmask, 0),
                SIMD[DType.uint64, 2](~UInt64(0), 0),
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
            return _CLASS_LO._dynamic_shuffle(
                c & _U8x16(0x0F)
            ) & _CLASS_HI._dynamic_shuffle(c >> 4)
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


struct Stage1Index(Movable):
    """Output of 64-byte SIMD Stage-1 structural indexing."""

    var positions: List[UInt32]
    var backslashes: List[UInt32]
    var string_bytes: Int
    var has_non_ascii: Bool
    var has_string_ctrl: Bool
    var unclosed_string: Bool

    def __init__(
        out self,
        var positions: List[UInt32],
        var backslashes: List[UInt32],
        string_bytes: Int,
        has_non_ascii: Bool,
        has_string_ctrl: Bool,
        unclosed_string: Bool,
    ):
        self.positions = positions^
        self.backslashes = backslashes^
        self.string_bytes = string_bytes
        self.has_non_ascii = has_non_ascii
        self.has_string_ctrl = has_string_ctrl
        self.unclosed_string = unclosed_string

    def into_parts(deinit self) -> Tuple[List[UInt32], List[UInt32]]:
        return (self.positions^, self.backslashes^)


def build_stage1_index[
    check_ctrl: Bool = True,
    track_backslashes: Bool = True,
    count_string_bytes: Bool = False,
](ptr: ImmPointer[Byte, _], n: Int) -> Stage1Index:
    """Index all JSON structural tokens (operators, real quotes, scalar starts) in 64B SIMD blocks.

    Also tracks whether any non-ASCII byte (>= 0x80) was observed so callers can
    skip a separate UTF-8 validation pass on pure-ASCII inputs, and optionally
    computes an exact upper bound on total string bytes for eager arena sizing.
    Requires zero heap copies of the input buffer (stages only the final <64B tail
    through a zeroed stack array).
    """
    var cap = n + _STAGE1_SLACK
    var positions = List[UInt32](capacity=cap)
    positions.resize(unsafe_uninit_length=cap)
    var pos_ptr = positions.unsafe_ptr()
    var pos_count = 0

    var backslashes = List[UInt32]()

    var prev_esc_carry: UInt64 = 0
    var prev_in_string: UInt64 = 0
    var prev_scalar_carry: UInt64 = 0
    var string_ctrl_err: UInt64 = 0
    var non_ascii_acc = _U8x16(0)
    var string_bytes = 0

    var offset = 0
    while offset + 64 <= n:
        var c0 = ptr.unsafe_load[width=16](offset)
        var c1 = ptr.unsafe_load[width=16](offset + 16)
        var c2 = ptr.unsafe_load[width=16](offset + 32)
        var c3 = ptr.unsafe_load[width=16](offset + 48)

        comptime if check_ctrl:
            non_ascii_acc |= c0 | c1 | c2 | c3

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
            if in_string != 0:
                var ctrl = _movemask_b64(
                    c0.lt(Byte(0x20)),
                    c1.lt(Byte(0x20)),
                    c2.lt(Byte(0x20)),
                    c3.lt(Byte(0x20)),
                )
                string_ctrl_err |= ctrl & in_string

        comptime if track_backslashes:
            var str_bs = bs & in_string
            if str_bs != 0:
                var b = str_bs
                var base = UInt32(offset)
                while b != 0:
                    backslashes.append(base + UInt32(count_trailing_zeros(b)))
                    b &= b - 1

        var structural_ops = (op & ~in_string) | real_quotes
        var scalar = ~(ws | op | real_quotes | in_string)
        var scalar_start = scalar & ~((scalar << 1) | prev_scalar_carry)
        prev_scalar_carry = (scalar >> 63) & 1

        var structurals = structural_ops | scalar_start
        _scatter_bits(structurals, UInt32(offset), pos_ptr, pos_count)
        offset += 64

    # Final partial tail (< 64 bytes), staged through a zeroed stack buffer.
    var rem = n - offset
    if rem > 0:
        var tail = Array[Byte, 64](fill=0)
        var tptr = tail.unsafe_ptr()
        unsafe_memcpy(dest=tptr, src=ptr.unsafe_offset(offset), count=rem)
        var c0 = tptr.unsafe_load[width=16](0)
        var c1 = tptr.unsafe_load[width=16](16)
        var c2 = tptr.unsafe_load[width=16](32)
        var c3 = tptr.unsafe_load[width=16](48)

        comptime if check_ctrl:
            non_ascii_acc |= c0 | c1 | c2 | c3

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
            string_ctrl_err |= ctrl & in_string

        comptime if track_backslashes:
            var str_bs = bs & in_string
            if str_bs != 0:
                var b = str_bs
                var base = UInt32(offset)
                while b != 0:
                    backslashes.append(base + UInt32(count_trailing_zeros(b)))
                    b &= b - 1

        var structural_ops = (op & ~in_string) | real_quotes
        var scalar = ~(ws | op | real_quotes | in_string) & valid_mask
        var scalar_start = scalar & ~((scalar << 1) | prev_scalar_carry)

        var structurals = structural_ops | scalar_start
        _scatter_bits(structurals, UInt32(offset), pos_ptr, pos_count)

    positions.resize(unsafe_uninit_length=pos_count)
    var has_non_ascii = (non_ascii_acc & _U8x16(0x80)).reduce_or() != 0
    return Stage1Index(
        positions^,
        backslashes^,
        string_bytes,
        has_non_ascii,
        string_ctrl_err != 0,
        prev_in_string != 0,
    )
