"""Single-pass RFC 8259 Float64 parser using Clinger + Eisel-Lemire + SWAR 8-digit parsing.

Credits:
- William D. Clinger (1990), "How to Read Floating Point Numbers Accurately" (PLDI 1990).
- Michael Eisel & Daniel Lemire (2021), "Number Parsing at a Gigabyte per Second"
  (https://github.com/fastfloat/fast_float, Apache-2.0 / MIT).
- Noble Mushtak & Daniel Lemire (2022), "Fast Number Parsing Without Fallback"
  (https://arxiv.org/abs/2212.06644, simdjson Apache-2.0).
- Johnny Lee & Daniel Lemire, SWAR 8-digit ASCII decimal parsing (`parse_eight_digits_unrolled`).
"""

from std.bit import count_leading_zeros
from std.builtin.globals import global_constant
from std.collections import Span
from std.math import isinf
from std.memory import ImmPointer, Pointer, bitcast

from .fast_float_tables import (
    LARGEST_POWER_OF_FIVE,
    POWER_OF_FIVE_128,
    POWER_OF_TEN_F64,
    SMALLEST_POWER_OF_FIVE,
)


@inline(.always)
def _is_4_digits(val: UInt32) -> Bool:
    """SWAR test: return True iff all 4 bytes in `val` are ASCII `'0'..'9'`."""
    var a = val + UInt32(0x46464646)
    var b = val - UInt32(0x30303030)
    return ((a | b) & UInt32(0x80808080)) == 0


@inline(.always)
def _parse_4_digits(val: UInt32) -> UInt64:
    """SWAR convert 4 little-endian ASCII digit bytes in `val` to `[0..9999]`.
    """
    var v = val - UInt32(0x30303030)
    v = (v * 10) + (v >> 8)
    var hi = UInt64(v & UInt32(0x000000FF))
    var lo = UInt64((v >> 16) & UInt32(0x000000FF))
    return hi * 100 + lo


@inline(.always)
def _is_8_digits(val: UInt64) -> Bool:
    """SWAR test: return True iff all 8 bytes in `val` are ASCII `'0'..'9'`."""
    var a = val + UInt64(0x4646464646464646)
    var b = val - UInt64(0x3030303030303030)
    return ((a | b) & UInt64(0x8080808080808080)) == 0


@inline(.always)
def _parse_8_digits(val: UInt64) -> UInt64:
    """SWAR convert 8 little-endian ASCII digit bytes in `val` to an integer `[0..99999999]`.
    """
    var v = val - UInt64(0x3030303030303030)
    var mask = UInt64(0x000000FF000000FF)
    var mul1 = UInt64(0x000F424000000064)  # 100 + (1_000_000 << 32)
    var mul2 = UInt64(0x0000271000000001)  # 1 + (10_000 << 32)
    v = (v * 10) + (v >> 8)
    var v1 = (v & mask) * mul1
    var v2 = ((v >> 16) & mask) * mul2
    return ((v1 + v2) >> 32) & UInt64(0xFFFFFFFF)


@inline(.always)
def _bits_to_f64(bits: UInt64) -> Float64:
    return bitcast[DType.float64, 1](bits)


@inline(.always)
def _to_double(
    mantissa: UInt64, real_exponent: Int64, negative: Bool
) -> Float64:
    var bits = (mantissa & ((UInt64(1) << 52) - 1)) | (
        UInt64(real_exponent) << 52
    )
    if negative:
        bits |= UInt64(1) << 63
    return _bits_to_f64(bits)


@inline(.always)
def compute_float64(
    power: Int64, sig: UInt64, negative: Bool
) -> Tuple[Float64, Bool]:
    """Convert `(-1)^negative * sig * 10^power` to IEEE-754 `Float64`.

    Returns `(value, True)` on exact conversion, or `(0.0, False)` if caller
    should fall back to arbitrary-precision parsing (e.g. extreme exponent).
    """
    # Fast path 1: Clinger's exact binary64 fast path (3 instructions).
    if -22 <= power and power <= 22 and sig <= UInt64(9007199254740991):
        var d = Float64(sig)
        ref pow10 = global_constant[POWER_OF_TEN_F64]()
        if power < 0:
            d = d / pow10[Int(-power)]
        else:
            d = d * pow10[Int(power)]
        return (-d if negative else d, True)

    if sig == 0:
        return (-0.0 if negative else 0.0, True)

    if power < Int64(SMALLEST_POWER_OF_FIVE) or power > Int64(
        LARGEST_POWER_OF_FIVE
    ):
        return (0.0, False)

    # Fast path 2: Eisel-Lemire + Mushtak-Lemire 128-bit truncated power of 5.
    var exponent: Int64 = (((152170 + 65536) * power) >> 16) + 1024 + 63
    var lz = Int(count_leading_zeros(sig))
    var i = sig << UInt64(lz)

    var index = 2 * Int(power - Int64(SMALLEST_POWER_OF_FIVE))
    ref p5 = global_constant[POWER_OF_FIVE_128]()
    var prod1 = UInt128(i) * UInt128(p5[index])
    var first_hi = UInt64(prod1 >> 64)
    var first_lo = UInt64(prod1)

    if (first_hi & 0x1FF) == 0x1FF:
        var prod2 = UInt128(i) * UInt128(p5[index + 1])
        var second_hi = UInt64(prod2 >> 64)
        first_lo += second_hi
        if second_hi > first_lo:
            first_hi += 1

    var upperbit = first_hi >> 63
    var mantissa = first_hi >> (upperbit + 9)
    lz += Int(1 ^ upperbit)

    var real_exponent = exponent - Int64(lz)
    if real_exponent <= 0:
        if -real_exponent + 1 >= 64:
            return (-0.0 if negative else 0.0, True)
        mantissa >>= UInt64(-real_exponent + 1)
        mantissa += mantissa & 1
        mantissa >>= 1
        real_exponent = Int64(0) if mantissa < (UInt64(1) << 52) else Int64(1)
        return (_to_double(mantissa, real_exponent, negative), True)

    if first_lo <= 1 and power >= -4 and power <= 23 and (mantissa & 3) == 1:
        if (mantissa << (upperbit + 9)) == first_hi:
            mantissa &= ~UInt64(1)

    mantissa += mantissa & 1
    mantissa >>= 1

    if mantissa >= (UInt64(1) << 53):
        mantissa = UInt64(1) << 52
        real_exponent += 1

    if real_exponent >= 2047:
        # Overflow to +/-Inf -> rejected in strict JSON number parsing.
        return (0.0, False)

    return (_to_double(mantissa, real_exponent, negative), True)


@inline(.never)
def _fallback_atof(
    ptr: ImmPointer[Byte, _], start: Int, end: Int
) -> Tuple[Float64, Bool]:
    try:
        var v = atof(
            StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=ptr.unsafe_offset(start), length=end - start
                )
            )
        )
        if isinf(v):
            return (0.0, False)
        return (v, True)
    except:
        return (0.0, False)


@inline(.always)
def parse_float64_at(
    ptr: ImmPointer[Byte, _], start: Int, n: Int
) -> Tuple[Float64, Int, Bool]:
    """Single-pass RFC 8259 JSON number -> `Float64` parser starting at `start`.

    Returns `(value, end_pos, ok)`. Enforces strict RFC 8259 number grammar
    (no leading zero, digits required after `.` and `e`/`E`, rejects Inf overflow).
    """
    var p = start
    if p >= n:
        return (0.0, p, False)

    var neg = False
    if ptr[unsafe_offset=p] == Byte(ord("-")):
        neg = True
        p += 1
        if p >= n:
            return (0.0, p, False)

    var sig: UInt64 = 0
    var digit_count = 0
    var truncated = False
    var exp10: Int64 = 0

    var first = ptr[unsafe_offset=p]
    if first == Byte(ord("0")):
        p += 1
        if p < n:
            var nb = ptr[unsafe_offset=p]
            if nb >= Byte(ord("0")) and nb <= Byte(ord("9")):
                return (0.0, p, False)
    elif first >= Byte(ord("1")) and first <= Byte(ord("9")):
        var int_start = p
        sig = UInt64(first - Byte(ord("0")))
        p += 1
        var fast_end = min(n, int_start + 19)
        while p < fast_end:
            var d = ptr[unsafe_offset=p] - Byte(ord("0"))
            if d > 9:
                break
            sig = sig * 10 + UInt64(d)
            p += 1
        digit_count = p - int_start
        if p == fast_end and p < n:
            var extra_start = p
            while p < n:
                var d = ptr[unsafe_offset=p] - Byte(ord("0"))
                if d > 9:
                    break
                truncated = True
                p += 1
            exp10 += Int64(p - extra_start)
    else:
        return (0.0, p, False)

    if p < n and ptr[unsafe_offset=p] == Byte(ord(".")):
        p += 1
        var frac_start = p
        # If integer part was 0, skip leading fractional zeros without using digit_count.
        if sig == 0:
            while p < n and ptr[unsafe_offset=p] == Byte(ord("0")):
                p += 1
        var sig_start = p
        var rem_digits = 19 - digit_count
        if rem_digits > 0:
            var fast_end = min(n, p + rem_digits)
            while p + 8 <= fast_end:
                var w = bitcast[DType.uint64, 1](ptr.unsafe_load[width=8](p))
                if not _is_8_digits(w):
                    break
                sig = sig * 100_000_000 + _parse_8_digits(w)
                p += 8
            if p + 4 <= fast_end:
                var w4 = bitcast[DType.uint32, 1](ptr.unsafe_load[width=4](p))
                if _is_4_digits(w4):
                    sig = sig * 10000 + _parse_4_digits(w4)
                    p += 4
            while p < fast_end:
                var d = ptr[unsafe_offset=p] - Byte(ord("0"))
                if d > 9:
                    break
                sig = sig * 10 + UInt64(d)
                p += 1
            digit_count += p - sig_start
        exp10 -= Int64(p - frac_start)
        # Consume any trailing digits beyond 19 significant digits.
        while p < n:
            var d = ptr[unsafe_offset=p] - Byte(ord("0"))
            if d > 9:
                break
            if d != 0:
                truncated = True
            p += 1
        if p == frac_start:
            return (0.0, p, False)

    if p < n and (
        ptr[unsafe_offset=p] == Byte(ord("e"))
        or ptr[unsafe_offset=p] == Byte(ord("E"))
    ):
        p += 1
        var exp_neg = False
        if p < n:
            var sb = ptr[unsafe_offset=p]
            if sb == Byte(ord("-")):
                exp_neg = True
                p += 1
            elif sb == Byte(ord("+")):
                p += 1
        var exp_start = p
        var exp_val: Int64 = 0
        while p < n:
            var d = ptr[unsafe_offset=p] - Byte(ord("0"))
            if d > 9:
                break
            if exp_val < 10000:
                exp_val = exp_val * 10 + Int64(d)
            p += 1
        if p == exp_start:
            return (0.0, p, False)
        if exp_neg:
            exp10 -= exp_val
        else:
            exp10 += exp_val

    if not truncated:
        var val, ok = compute_float64(exp10, sig, neg)
        if ok:
            return (val, p, True)

    # Exact fallback for >19 significant digits or extreme exponents.
    var fb_val, fb_ok = _fallback_atof(ptr, start, p)
    return (fb_val, p, fb_ok)


@inline(.always)
def decode_float64_fast(raw: Span[Byte, _]) -> Tuple[Float64, Bool]:
    """Fast IEEE-754 `Float64` decode for an entire JSON number byte span."""
    var n = len(raw)
    if n == 0:
        return (0.0, False)
    var val, end_pos, ok = parse_float64_at(raw.unsafe_ptr(), 0, n)
    if not ok or end_pos != n:
        return (0.0, False)
    return (val, True)
