"""High-throughput zero-allocation integer (`itoa`) and IEEE-754 float formatters.

Credits:
- Two-digit lookup table (`00..99`) integer formatting technique popularized by
  Andrei Alexandrescu ("Three Optimization Tips for C++") and `itoa` / `yyjson`.
- Shortest round-trip binary-to-decimal float conversion uses the Dragonbox
  algorithm by Junekey Jeon (https://github.com/jk-jeon/dragonbox, Apache-2.0 /
  BSL-1.0) via Mojo stdlib's `std.builtin._format_float._to_decimal`.
"""

from std.builtin._format_float import _to_decimal
from std.collections import Array
from std.math import isinf, isnan
from std.memory import ImmPointer, MutPointer, unsafe_memcpy
from std.utils.numerics import FPUtils

comptime _DIGIT_PAIRS: StaticString = (
    "00010203040506070809"
    "10111213141516171819"
    "20212223242526272829"
    "30313233343536373839"
    "40414243444546474849"
    "50515253545556575859"
    "60616263646566676869"
    "70717273747576777879"
    "80818283848586878889"
    "90919293949596979899"
)

comptime MAX_INT_BYTES: Int = 24
comptime MAX_FLOAT_BYTES: Int = 32


@inline(.always)
def _write_u32_digits_rev(
    val: UInt32, dst_end: MutPointer[Byte, _], lut: ImmPointer[Byte, _]
) -> Int:
    """Write `val` (> 0) digits backward ending at `dst_end`; return digit count.
    """
    var pos = 0
    var v = val
    while v >= 100:
        var q = v // 100
        var r = Int(v - q * 100) * 2
        v = q
        pos -= 2
        dst_end[unsafe_offset=pos] = lut[unsafe_offset=r]
        dst_end[unsafe_offset=pos + 1] = lut[unsafe_offset=r + 1]
    if v >= 10:
        var r = Int(v) * 2
        pos -= 2
        dst_end[unsafe_offset=pos] = lut[unsafe_offset=r]
        dst_end[unsafe_offset=pos + 1] = lut[unsafe_offset=r + 1]
    else:
        pos -= 1
        dst_end[unsafe_offset=pos] = Byte(ord("0")) + Byte(v)
    return -pos


@inline(.always)
def _write_8_digits(
    val: UInt32, dst: MutPointer[Byte, _], lut: ImmPointer[Byte, _]
):
    """Write exactly 8 zero-padded decimal digits of `val` (< 10^8) to `dst[0..8]`.
    """
    var hi = val // 10000
    var lo = val - hi * 10000
    var h1 = hi // 100
    var h2 = hi - h1 * 100
    var l1 = lo // 100
    var l2 = lo - l1 * 100
    var i0 = Int(h1) * 2
    var i1 = Int(h2) * 2
    var i2 = Int(l1) * 2
    var i3 = Int(l2) * 2
    dst[unsafe_offset=0] = lut[unsafe_offset=i0]
    dst[unsafe_offset=1] = lut[unsafe_offset=i0 + 1]
    dst[unsafe_offset=2] = lut[unsafe_offset=i1]
    dst[unsafe_offset=3] = lut[unsafe_offset=i1 + 1]
    dst[unsafe_offset=4] = lut[unsafe_offset=i2]
    dst[unsafe_offset=5] = lut[unsafe_offset=i2 + 1]
    dst[unsafe_offset=6] = lut[unsafe_offset=i3]
    dst[unsafe_offset=7] = lut[unsafe_offset=i3 + 1]


@inline(.always)
def _format_u64_to_tmp(
    val: UInt64, tptr: MutPointer[Byte, _], lut: ImmPointer[Byte, _]
) -> Int:
    """Format `val` backward into `tptr[..24]` and return start offset in `[0..24)`.
    """
    if val < 100_000_000:
        var n = _write_u32_digits_rev(UInt32(val), tptr.unsafe_offset(24), lut)
        return 24 - n
    var hi = val // 100_000_000
    var lo = UInt32(val - hi * 100_000_000)
    _write_8_digits(lo, tptr.unsafe_offset(16), lut)
    if hi < 100_000_000:
        var n = _write_u32_digits_rev(UInt32(hi), tptr.unsafe_offset(16), lut)
        return 16 - n
    var hi2 = hi // 100_000_000
    var mid = UInt32(hi - hi2 * 100_000_000)
    _write_8_digits(mid, tptr.unsafe_offset(8), lut)
    var n = _write_u32_digits_rev(UInt32(hi2), tptr.unsafe_offset(8), lut)
    return 8 - n


@inline(.always)
def format_u64(val: UInt64, dst: MutPointer[Byte, _]) -> Int:
    """Format `val` as ASCII decimal into `dst` (capacity >= 20) and return byte count.
    """
    if val < 10:
        dst[unsafe_offset=0] = Byte(ord("0")) + Byte(val)
        return 1
    var lut = _DIGIT_PAIRS.unsafe_ptr()
    if val < 100:
        var idx = Int(val) * 2
        dst[unsafe_offset=0] = lut[unsafe_offset=idx]
        dst[unsafe_offset=1] = lut[unsafe_offset=idx + 1]
        return 2

    var tmp = Array[Byte, 24](uninitialized=True)
    var tptr = tmp.unsafe_ptr()
    var pos = _format_u64_to_tmp(val, tptr, lut)
    var n = 24 - pos
    unsafe_memcpy(dest=dst, src=tptr.unsafe_offset(pos), count=n)
    return n


@inline(.always)
def format_i64(val: Int64, dst: MutPointer[Byte, _]) -> Int:
    """Format signed `val` as ASCII decimal into `dst` (capacity >= 21) and return byte count.
    """
    if val < 0:
        dst[unsafe_offset=0] = Byte(ord("-"))
        var mag = UInt64(0) - UInt64(val)
        return 1 + format_u64(mag, dst.unsafe_offset(1))
    return format_u64(UInt64(val), dst)


@inline(.always)
def format_float[
    dtype: DType
](val: Scalar[dtype], dst: MutPointer[Byte, _]) -> Int where (
    dtype == DType.float64 or dtype == DType.float32
):
    """Format `Float64`/`Float32` into `dst` (capacity >= 32) using Dragonbox + 2-digit LUT.

    Emits shortest round-trip RFC 8259 JSON decimal text (`null` for NaN/Inf).
    """
    if isinf(val) or isnan(val):
        dst[unsafe_offset=0] = Byte(ord("n"))
        dst[unsafe_offset=1] = Byte(ord("u"))
        dst[unsafe_offset=2] = Byte(ord("l"))
        dst[unsafe_offset=3] = Byte(ord("l"))
        return 4

    var sig = FPUtils.get_mantissa_uint(val)
    var exp = Int(FPUtils.get_exponent_biased(val))
    var sign = FPUtils.get_sign(val)

    var out = 0
    if sign:
        dst[unsafe_offset=0] = Byte(ord("-"))
        out = 1

    if sig == 0 and exp == 0:
        dst[unsafe_offset=out] = Byte(ord("0"))
        dst[unsafe_offset=out + 1] = Byte(ord("."))
        dst[unsafe_offset=out + 2] = Byte(ord("0"))
        return out + 3

    _to_decimal[dtype](sig, exp)

    # Convert decimal significand `sig` into ASCII digits using 8-digit UInt32 chunks.
    var d_buf = Array[Byte, 24](uninitialized=True)
    var d_ptr = d_buf.unsafe_ptr()
    var lut = _DIGIT_PAIRS.unsafe_ptr()
    var d_pos = _format_u64_to_tmp(UInt64(sig), d_ptr, lut)

    var ndigits = 24 - d_pos
    var digits = d_ptr.unsafe_offset(d_pos)
    var sci_exp = exp + ndigits - 1

    # Match JSON/Python shortest decimal style: scientific if < 1e-4 or >= 1e16.
    if sci_exp < -4 or sci_exp > 15:
        dst[unsafe_offset=out] = digits[unsafe_offset=0]
        out += 1
        if ndigits > 1:
            dst[unsafe_offset=out] = Byte(ord("."))
            out += 1
            unsafe_memcpy(
                dest=dst.unsafe_offset(out),
                src=digits.unsafe_offset(1),
                count=ndigits - 1,
            )
            out += ndigits - 1

        dst[unsafe_offset=out] = Byte(ord("e"))
        var abs_e: Int
        if sci_exp < 0:
            dst[unsafe_offset=out + 1] = Byte(ord("-"))
            abs_e = -sci_exp
        else:
            dst[unsafe_offset=out + 1] = Byte(ord("+"))
            abs_e = sci_exp
        out += 2

        if abs_e >= 100:
            var h = abs_e // 100
            var rem = (abs_e - h * 100) * 2
            dst[unsafe_offset=out] = Byte(ord("0") + h)
            dst[unsafe_offset=out + 1] = lut[unsafe_offset=rem]
            dst[unsafe_offset=out + 2] = lut[unsafe_offset=rem + 1]
            return out + 3
        var rem = abs_e * 2
        dst[unsafe_offset=out] = lut[unsafe_offset=rem]
        dst[unsafe_offset=out + 1] = lut[unsafe_offset=rem + 1]
        return out + 2

    if sci_exp < 0:
        # 0.00...<digits>
        dst[unsafe_offset=out] = Byte(ord("0"))
        dst[unsafe_offset=out + 1] = Byte(ord("."))
        out += 2
        var z = -sci_exp - 1
        for _ in range(z):
            dst[unsafe_offset=out] = Byte(ord("0"))
            out += 1
        unsafe_memcpy(dest=dst.unsafe_offset(out), src=digits, count=ndigits)
        return out + ndigits

    if exp >= 0:
        # Integer-valued float: <digits><exp zeros>.0
        unsafe_memcpy(dest=dst.unsafe_offset(out), src=digits, count=ndigits)
        out += ndigits
        for _ in range(exp):
            dst[unsafe_offset=out] = Byte(ord("0"))
            out += 1
        dst[unsafe_offset=out] = Byte(ord("."))
        dst[unsafe_offset=out + 1] = Byte(ord("0"))
        return out + 2

    # Decimal point falls inside `digits`: int_len = sci_exp + 1, frac_len = -exp.
    var int_len = sci_exp + 1
    var frac_len = ndigits - int_len
    unsafe_memcpy(dest=dst.unsafe_offset(out), src=digits, count=int_len)
    out += int_len
    dst[unsafe_offset=out] = Byte(ord("."))
    out += 1
    unsafe_memcpy(
        dest=dst.unsafe_offset(out),
        src=digits.unsafe_offset(int_len),
        count=frac_len,
    )
    return out + frac_len
