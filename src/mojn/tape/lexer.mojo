"""SIMD-accelerated UTF-8, whitespace, string, and number scanners for RFC 8259 JSON.

Credits:
- Vectorized UTF-8 validation implements the Keiser-Lemire lookup algorithm:
  John Keiser & Daniel Lemire (2020), "Validating UTF-8 In Less Than One
  Instruction Per Byte" (simdjson / simdutf, Apache-2.0).
- Mojo `_dynamic_shuffle` + `llvm.usub.sat` + comptime-interpreter guard pattern
  adapted from Brian Grenier's EmberJson (https://github.com/bgreni/EmberJson,
  Apache-2.0).
"""

from std.bit import count_trailing_zeros
from std.collections import Array, ImmSpan
from std.memory import ImmPointer, bitcast, pack_bits, unsafe_memcpy
from std.sys.info import CompilationTarget
from std.sys.intrinsics import llvm_intrinsic

from .._compat import dynamic_shuffle_16

comptime _SIMD_W: Int = 16
comptime _U8x16 = SIMD[.uint8, 16]
comptime _HAS_BYTE_SHUFFLE = (
    CompilationTarget.has_neon() or CompilationTarget.has_avx2()
)


@inline(.always)
def _simd16_to_u64x2(mask: SIMD[.bool, 16]) -> SIMD[.uint64, 2]:
    """Reinterpret a 16-lane boolean mask as two `UInt64`s (0xFF per matching byte).

    On ARM64 NEON this avoids `pack_bits`'s multi-instruction horizontal reduction
    and `any()`'s `umaxv`, lowering to direct `fmov` + `orr` + `ctz >> 3`.
    """
    return bitcast[.uint64, 2](mask.select(_U8x16(0xFF), _U8x16(0)))


@inline(.always)
def _first_match_16(mask: SIMD[.bool, 16]) -> Int:
    """Return index `[0..15]` of first True lane, or `16` if none match."""
    comptime if CompilationTarget.has_neon():
        var m = _simd16_to_u64x2(mask)
        var lo = m[0]
        var hi = m[1]
        if (lo | hi) == 0:
            return 16
        if lo != 0:
            return Int(count_trailing_zeros(lo) >> 3)
        return 8 + Int(count_trailing_zeros(hi) >> 3)
    else:
        if not any(mask):
            return 16
        return Int(count_trailing_zeros(pack_bits(mask)))


@inline(.always)
def is_ws(b: Byte) -> Bool:
    """Return True if `b` is RFC 8259 insignificant whitespace."""
    return (
        b == Byte(0x20) or b == Byte(0x0A) or b == Byte(0x0D) or b == Byte(0x09)
    )


@inline(.always)
def skip_ws(ptr: ImmPointer[Byte, _], pos: Int, n: Int) -> Int:
    """Advance past RFC 8259 whitespace (` `, `\\t`, `\\n`, `\\r`) using a 1-branch fast path + SIMD.
    """
    var p = pos
    if p < n:
        var b = ptr[unsafe_offset=p]
        if b > Byte(0x20):
            return p
        if not is_ws(b):
            return p
        p += 1
        if p < n:
            var b2 = ptr[unsafe_offset=p]
            if b2 > Byte(0x20):
                return p
            if not is_ws(b2):
                return p
    while p + _SIMD_W <= n:
        var v = ptr.unsafe_load[width=_SIMD_W](p)
        var ws_mask = (
            v.eq(Byte(0x20))
            | v.eq(Byte(0x0A))
            | v.eq(Byte(0x0D))
            | v.eq(Byte(0x09))
        )
        var idx = _first_match_16(~ws_mask)
        if idx == _SIMD_W:
            p += _SIMD_W
            continue
        return p + idx
    while p < n and is_ws(ptr[unsafe_offset=p]):
        p += 1
    return p


# --- Keiser-Lemire Vectorized UTF-8 Validator ---

comptime _UTF8_TOO_SHORT: UInt8 = 1 << 0
comptime _UTF8_TOO_LONG: UInt8 = 1 << 1
comptime _UTF8_OVERLONG_3: UInt8 = 1 << 2
comptime _UTF8_TOO_LARGE: UInt8 = 1 << 3
comptime _UTF8_SURROGATE: UInt8 = 1 << 4
comptime _UTF8_OVERLONG_2: UInt8 = 1 << 5
comptime _UTF8_TOO_LARGE_1000: UInt8 = 1 << 6
comptime _UTF8_OVERLONG_4: UInt8 = 1 << 6
comptime _UTF8_TWO_CONTS: UInt8 = 1 << 7
comptime _UTF8_CARRY: UInt8 = _UTF8_TOO_SHORT | _UTF8_TOO_LONG | _UTF8_TWO_CONTS

comptime _UTF8_B1_HI = _U8x16(
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TWO_CONTS,
    _UTF8_TWO_CONTS,
    _UTF8_TWO_CONTS,
    _UTF8_TWO_CONTS,
    _UTF8_TOO_SHORT | _UTF8_OVERLONG_2,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT | _UTF8_OVERLONG_3 | _UTF8_SURROGATE,
    _UTF8_TOO_SHORT | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000 | _UTF8_OVERLONG_4,
)

comptime _UTF8_B1_LO = _U8x16(
    _UTF8_CARRY | _UTF8_OVERLONG_3 | _UTF8_OVERLONG_2 | _UTF8_OVERLONG_4,
    _UTF8_CARRY | _UTF8_OVERLONG_2,
    _UTF8_CARRY,
    _UTF8_CARRY,
    _UTF8_CARRY | _UTF8_TOO_LARGE,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000 | _UTF8_SURROGATE,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
)

comptime _UTF8_B2_HI = _U8x16(
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_OVERLONG_3
    | _UTF8_TOO_LARGE_1000
    | _UTF8_OVERLONG_4,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_OVERLONG_3
    | _UTF8_TOO_LARGE,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_SURROGATE
    | _UTF8_TOO_LARGE,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_SURROGATE
    | _UTF8_TOO_LARGE,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
)

comptime _UTF8_MAX_VALUE = _U8x16(
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    0xEF,
    0xDF,
    0xBF,
)


@inline(.always)
def _satsub16(a: _U8x16, b: _U8x16) -> _U8x16:
    return llvm_intrinsic["llvm.usub.sat.v16i8", _U8x16](a, b)


@inline(.always)
def _prev16[n: Int](prev: _U8x16, cur: _U8x16) -> _U8x16:
    return prev.join(cur).slice[16, offset=16 - n]()


@inline(.always)
def _utf8_check_chunk16(cur: _U8x16, prev: _U8x16, mut err: _U8x16):
    var prev1 = _prev16[1](prev, cur)
    var sc = (
        dynamic_shuffle_16(_UTF8_B1_HI, prev1 >> 4)
        & dynamic_shuffle_16(_UTF8_B1_LO, prev1 & _U8x16(0x0F))
        & dynamic_shuffle_16(_UTF8_B2_HI, cur >> 4)
    )
    var prev2 = _prev16[2](prev, cur)
    var prev3 = _prev16[3](prev, cur)
    var must23 = _satsub16(prev2, _U8x16(0xE0 - 0x80)) | _satsub16(
        prev3, _U8x16(0xF0 - 0x80)
    )
    err |= (must23 & _U8x16(0x80)) ^ sc


@inline(.always)
def _utf8_step16(
    cur: _U8x16,
    mut prev: _U8x16,
    mut prev_incomplete: _U8x16,
    mut err: _U8x16,
):
    if (cur & _U8x16(0x80)).reduce_or() == 0:
        err |= prev_incomplete
    else:
        _utf8_check_chunk16(cur, prev, err)
    prev_incomplete = _satsub16(cur, _UTF8_MAX_VALUE)
    prev = cur


def _is_valid_utf8_simd16(ptr: ImmPointer[Byte, _], n: Int) -> Bool:
    var err = _U8x16(0)
    var prev = _U8x16(0)
    var prev_incomplete = _U8x16(0)
    var i = 0

    # 64-byte unrolled ASCII fast path (4x 16-byte vectors).
    while i + 64 <= n:
        var c0 = ptr.unsafe_load[width=16](i)
        var c1 = ptr.unsafe_load[width=16](i + 16)
        var c2 = ptr.unsafe_load[width=16](i + 32)
        var c3 = ptr.unsafe_load[width=16](i + 48)
        if ((c0 | c1 | c2 | c3) & _U8x16(0x80)).reduce_or() == 0:
            err |= prev_incomplete
            prev_incomplete = _U8x16(0)
            prev = c3
        else:
            _utf8_step16(c0, prev, prev_incomplete, err)
            _utf8_step16(c1, prev, prev_incomplete, err)
            _utf8_step16(c2, prev, prev_incomplete, err)
            _utf8_step16(c3, prev, prev_incomplete, err)
        i += 64

    while i + 16 <= n:
        var cur = ptr.unsafe_load[width=16](i)
        _utf8_step16(cur, prev, prev_incomplete, err)
        i += 16

    if i < n:
        var tail = Array[Byte, 16](fill=0)
        unsafe_memcpy(
            dest=tail.unsafe_ptr(), src=ptr.unsafe_offset(i), count=n - i
        )
        var cur = tail.unsafe_ptr().unsafe_load[width=16](0)
        _utf8_check_chunk16(cur, prev, err)
    else:
        err |= prev_incomplete

    return err.reduce_or() == 0


def _is_valid_utf8_scalar(ptr: ImmPointer[Byte, _], n: Int) -> Bool:
    """Scalar / ASCII-fast RFC 3629 UTF-8 validator (comptime-safe)."""
    var i = 0
    while i < n:
        while i + _SIMD_W <= n:
            var v = ptr.unsafe_load[width=_SIMD_W](i)
            if not any(v.ge(Byte(0x80))):
                i += _SIMD_W
                continue
            break

        if i >= n:
            break

        var b0 = ptr[unsafe_offset=i]
        if b0 < 0x80:
            i += 1
        elif b0 >= 0xC2 and b0 <= 0xDF:
            if i + 1 >= n:
                return False
            var b1 = ptr[unsafe_offset=i + 1]
            if (b1 & 0xC0) != 0x80:
                return False
            i += 2
        elif b0 >= 0xE0 and b0 <= 0xEF:
            if i + 2 >= n:
                return False
            var b1 = ptr[unsafe_offset=i + 1]
            var b2 = ptr[unsafe_offset=i + 2]
            if (b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80:
                return False
            if b0 == 0xE0 and b1 < 0xA0:
                return False
            if b0 == 0xED and b1 >= 0xA0:
                return False
            i += 3
        elif b0 >= 0xF0 and b0 <= 0xF4:
            if i + 3 >= n:
                return False
            var b1 = ptr[unsafe_offset=i + 1]
            var b2 = ptr[unsafe_offset=i + 2]
            var b3 = ptr[unsafe_offset=i + 3]
            if (
                (b1 & 0xC0) != 0x80
                or (b2 & 0xC0) != 0x80
                or (b3 & 0xC0) != 0x80
            ):
                return False
            if b0 == 0xF0 and b1 < 0x90:
                return False
            if b0 == 0xF4 and b1 >= 0x90:
                return False
            i += 4
        else:
            return False

    return True


def is_valid_utf8_fast(data: ImmSpan[Byte, _]) -> Bool:
    """Validate RFC 3629 UTF-8 using Keiser-Lemire SIMD LUTs (scalar at comptime).
    """
    var ptr = data.unsafe_ptr()
    var n = len(data)
    comptime if _HAS_BYTE_SHUFFLE:
        if not __is_run_in_comptime_interpreter:
            return _is_valid_utf8_simd16(ptr, n)
    return _is_valid_utf8_scalar(ptr, n)


@inline(.always)
def scan_string[
    strict: Bool
](
    ptr: ImmPointer[Byte, _],
    start: Int,
    n: Int,
    mut has_escape: Bool,
    mut err_pos: Int,
) -> Int:
    """Scan a JSON string starting right after the opening `\"`.

    Returns the byte index of the closing `\"`, or `-1` on error (setting `err_pos`).
    """
    var p = start
    has_escape = False

    while p < n:
        while p + _SIMD_W <= n:
            var v = ptr.unsafe_load[width=_SIMD_W](p)
            var stop: SIMD[.bool, _SIMD_W]
            comptime if strict:
                stop = (
                    v.eq(Byte(ord('"')))
                    | v.eq(Byte(ord("\\")))
                    | v.lt(Byte(0x20))
                )
            else:
                stop = v.eq(Byte(ord('"'))) | v.eq(Byte(ord("\\")))
            var idx = _first_match_16(stop)
            if idx == _SIMD_W:
                p += _SIMD_W
                continue
            p += idx
            break

        if p >= n:
            break

        var b = ptr[unsafe_offset=p]
        if b == Byte(ord('"')):
            return p
        if b == Byte(ord("\\")):
            has_escape = True
            p += 1
            if p >= n:
                err_pos = p - 1
                return -1
            var esc = ptr[unsafe_offset=p]
            comptime if strict:
                if (
                    esc == Byte(ord('"'))
                    or esc == Byte(ord("\\"))
                    or esc == Byte(ord("/"))
                    or esc == Byte(ord("b"))
                    or esc == Byte(ord("f"))
                    or esc == Byte(ord("n"))
                    or esc == Byte(ord("r"))
                    or esc == Byte(ord("t"))
                ):
                    p += 1
                elif esc == Byte(ord("u")):
                    if p + 4 >= n:
                        err_pos = p
                        return -1
                    var cp = _parse_hex4_inline(ptr, p + 1)
                    if cp < 0:
                        err_pos = p + 1
                        return -1
                    p += 5
                    if cp >= 0xD800 and cp <= 0xDBFF:
                        # High surrogate must be followed by \uDC00..\uDFFF
                        if (
                            p + 6 > n
                            or ptr[unsafe_offset=p] != Byte(ord("\\"))
                            or ptr[unsafe_offset=p + 1] != Byte(ord("u"))
                        ):
                            err_pos = p
                            return -1
                        var lo = _parse_hex4_inline(ptr, p + 2)
                        if lo < 0xDC00 or lo > 0xDFFF:
                            err_pos = p + 2
                            return -1
                        p += 6
                    elif cp >= 0xDC00 and cp <= 0xDFFF:
                        err_pos = p - 4
                        return -1
                else:
                    err_pos = p
                    return -1
            else:
                p += 1
        else:
            comptime if strict:
                if b < 0x20:
                    err_pos = p
                    return -1
            p += 1

    err_pos = start
    return -1


@inline(.always)
def _hex_val(b: Byte) -> Int:
    if b >= Byte(ord("0")) and b <= Byte(ord("9")):
        return Int(b - Byte(ord("0")))
    if b >= Byte(ord("a")) and b <= Byte(ord("f")):
        return Int(b - Byte(ord("a"))) + 10
    if b >= Byte(ord("A")) and b <= Byte(ord("F")):
        return Int(b - Byte(ord("A"))) + 10
    return -1


@inline(.always)
def _parse_hex4_inline(ptr: ImmPointer[Byte, _], pos: Int) -> Int:
    var d0 = _hex_val(ptr[unsafe_offset=pos])
    var d1 = _hex_val(ptr[unsafe_offset=pos + 1])
    var d2 = _hex_val(ptr[unsafe_offset=pos + 2])
    var d3 = _hex_val(ptr[unsafe_offset=pos + 3])
    if (d0 | d1 | d2 | d3) < 0:
        return -1
    return (d0 << 12) | (d1 << 8) | (d2 << 4) | d3


@inline(.always)
def _is_8_digits_at(ptr: ImmPointer[Byte, _], p: Int) -> Bool:
    var v = bitcast[.uint64, 1](ptr.unsafe_load[width=8](p))[0]
    var a = v + 0x4646464646464646
    var b = v - 0x3030303030303030
    return ((a | b) & 0x8080808080808080) == 0


@inline(.always)
def scan_number[
    strict: Bool
](
    ptr: ImmPointer[Byte, _],
    start: Int,
    n: Int,
    mut is_float: Bool,
    mut err_pos: Int,
) -> Int:
    """Scan an RFC 8259 JSON number starting at `start`.

    Uses SWAR 8-digit / 4-digit fast skipping for long integer and fractional
    digit runs. Returns the exclusive end offset, or `-1` on error.
    """
    var p = start
    is_float = False

    if p < n and ptr[unsafe_offset=p] == Byte(ord("-")):
        p += 1

    if p >= n:
        err_pos = p
        return -1

    var first = ptr[unsafe_offset=p]
    if first == Byte(ord("0")):
        p += 1
        comptime if strict:
            if p < n:
                var next_b = ptr[unsafe_offset=p]
                if next_b >= Byte(ord("0")) and next_b <= Byte(ord("9")):
                    err_pos = p
                    return -1
    elif first >= Byte(ord("1")) and first <= Byte(ord("9")):
        p += 1
        while p < n and (ptr[unsafe_offset=p] - Byte(ord("0"))) <= 9:
            p += 1
    else:
        err_pos = p
        return -1

    if p < n and ptr[unsafe_offset=p] == Byte(ord(".")):
        is_float = True
        p += 1
        var frac_start = p
        if not __is_run_in_comptime_interpreter:
            while p + 8 <= n and _is_8_digits_at(ptr, p):
                p += 8
        while p < n and (ptr[unsafe_offset=p] - Byte(ord("0"))) <= 9:
            p += 1
        comptime if strict:
            if p == frac_start:
                err_pos = p
                return -1

    if p < n and (
        ptr[unsafe_offset=p] == Byte(ord("e"))
        or ptr[unsafe_offset=p] == Byte(ord("E"))
    ):
        is_float = True
        p += 1
        if p < n and (
            ptr[unsafe_offset=p] == Byte(ord("+"))
            or ptr[unsafe_offset=p] == Byte(ord("-"))
        ):
            p += 1
        var exp_start = p
        while p < n and (ptr[unsafe_offset=p] - Byte(ord("0"))) <= 9:
            p += 1
        comptime if strict:
            if p == exp_start:
                err_pos = p
                return -1

    return p
