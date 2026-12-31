"""RFC 8259 string, integer, float, and boolean decoders with SIMD fast paths."""

from std.bit import count_trailing_zeros
from std.collections import Array, ImmSpan, Span
from std.memory import ImmPointer, MutPointer, pack_bits, unsafe_memcpy

from ..error import JsonError
from ..result import Result, ScalarResult
from .fast_float import decode_float64_fast
from .lexer import _first_match_16, _parse_hex4_inline
from .node import NodeFlags

comptime _SIMD_W: Int = 16


@inline(.always)
def _write_utf8_cp(dst: MutPointer[Byte, _], pos: Int, cp: UInt32) -> Int:
    """Encode a Unicode scalar value `cp` as UTF-8 into `dst[pos..]` and return new pos.
    """
    if cp < 0x80:
        dst[unsafe_offset=pos] = Byte(cp)
        return pos + 1
    if cp < 0x800:
        dst[unsafe_offset=pos] = Byte(0xC0 | (cp >> 6))
        dst[unsafe_offset=pos + 1] = Byte(0x80 | (cp & 0x3F))
        return pos + 2
    if cp < 0x10000:
        dst[unsafe_offset=pos] = Byte(0xE0 | (cp >> 12))
        dst[unsafe_offset=pos + 1] = Byte(0x80 | ((cp >> 6) & 0x3F))
        dst[unsafe_offset=pos + 2] = Byte(0x80 | (cp & 0x3F))
        return pos + 3
    dst[unsafe_offset=pos] = Byte(0xF0 | (cp >> 18))
    dst[unsafe_offset=pos + 1] = Byte(0x80 | ((cp >> 12) & 0x3F))
    dst[unsafe_offset=pos + 2] = Byte(0x80 | ((cp >> 6) & 0x3F))
    dst[unsafe_offset=pos + 3] = Byte(0x80 | (cp & 0x3F))
    return pos + 4


def _decode_string_to_buf_impl[
    validate: Bool
](
    raw: ImmSpan[Byte, _],
    flags: UInt8,
    dst: MutPointer[Byte, _],
    mut err_msg: StaticString,
) -> Int:
    """Decode JSON string body (without outer quotes) into `dst` (capacity >= `len(raw)`).

    Returns decoded byte count, or `-1` on error when `validate=True`.
    """
    var n = len(raw)
    var src = raw.unsafe_ptr()
    if (flags & NodeFlags.has_escape) == 0:
        if n > 0:
            unsafe_memcpy(dest=dst, src=src, count=n)
        return n

    var i = 0
    var out = 0
    while i < n:
        var run_start = i
        while i + _SIMD_W <= n:
            var v = src.unsafe_load[width=_SIMD_W](i)
            var bs = v.eq(Byte(ord("\\")))
            var idx = _first_match_16(bs)
            if idx == _SIMD_W:
                i += _SIMD_W
                continue
            i += idx
            break
        while i < n and src[unsafe_offset=i] != Byte(ord("\\")):
            i += 1
        var run_len = i - run_start
        if run_len > 0:
            unsafe_memcpy(
                dest=dst.unsafe_offset(out),
                src=src.unsafe_offset(run_start),
                count=run_len,
            )
            out += run_len
        if i >= n:
            break

        i += 1
        comptime if validate:
            if i >= n:
                err_msg = "Unterminated escape sequence in JSON string."
                return -1
        var esc = src[unsafe_offset=i]
        i += 1
        match esc:
            case == Byte(ord('"')):
                dst[unsafe_offset=out] = Byte(ord('"'))
                out += 1
            case == Byte(ord("\\")):
                dst[unsafe_offset=out] = Byte(ord("\\"))
                out += 1
            case == Byte(ord("/")):
                dst[unsafe_offset=out] = Byte(ord("/"))
                out += 1
            case == Byte(ord("b")):
                dst[unsafe_offset=out] = Byte(0x08)
                out += 1
            case == Byte(ord("f")):
                dst[unsafe_offset=out] = Byte(0x0C)
                out += 1
            case == Byte(ord("n")):
                dst[unsafe_offset=out] = Byte(ord("\n"))
                out += 1
            case == Byte(ord("r")):
                dst[unsafe_offset=out] = Byte(ord("\r"))
                out += 1
            case == Byte(ord("t")):
                dst[unsafe_offset=out] = Byte(ord("\t"))
                out += 1
            case == Byte(ord("u")):
                comptime if validate:
                    if i + 4 > n:
                        err_msg = "Truncated \\uXXXX escape in JSON string."
                        return -1
                var cp = _parse_hex4_inline(src, i)
                comptime if validate:
                    if cp < 0:
                        err_msg = "Invalid hex digit in \\uXXXX escape."
                        return -1
                i += 4
                if cp >= 0xD800 and cp <= 0xDBFF:
                    if (
                        i + 6 <= n
                        and src[unsafe_offset=i] == Byte(ord("\\"))
                        and src[unsafe_offset=i + 1] == Byte(ord("u"))
                    ):
                        var lo = _parse_hex4_inline(src, i + 2)
                        if lo >= 0xDC00 and lo <= 0xDFFF:
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                            i += 6
                        else:
                            comptime if validate:
                                err_msg = (
                                    "Invalid low surrogate in JSON string."
                                )
                                return -1
                    else:
                        comptime if validate:
                            err_msg = "Unpaired high surrogate in JSON string."
                            return -1
                elif cp >= 0xDC00 and cp <= 0xDFFF:
                    comptime if validate:
                        err_msg = "Unpaired low surrogate in JSON string."
                        return -1
                out = _write_utf8_cp(dst, out, UInt32(cp))
            case _:
                comptime if validate:
                    err_msg = "Invalid escape sequence in JSON string."
                    return -1
                dst[unsafe_offset=out] = esc
                out += 1

    return out


@inline(.always)
def decode_string_to_buf_unchecked(
    raw: ImmSpan[Byte, _], flags: UInt8, dst: MutPointer[Byte, _]
) -> Int:
    """Unchecked fast string decode directly into `dst` (for `Mode.eager` arena).
    """
    var err_msg: StaticString = ""
    return _decode_string_to_buf_impl[False](raw, flags, dst, err_msg)


def decode_string(raw: ImmSpan[Byte, _], flags: UInt8) -> Result[String]:
    """Decode a JSON string body with validation into an owned `String`."""
    var n = len(raw)
    if (flags & NodeFlags.has_escape) == 0:
        return .ok(String(StringSpan(unsafe_from_utf8=raw)))
    var out = String(capacity_bytes=n)
    var dst = out.unsafe_ptr_mut(n)
    var err_msg: StaticString = ""
    var written = _decode_string_to_buf_impl[True](raw, flags, dst, err_msg)
    if written < 0:
        return .err(JsonError.syntax(err_msg))
    out.resize(unsafe_uninit_length=written)
    return .ok(out^)


def decode_string_unchecked(raw: ImmSpan[Byte, _], flags: UInt8) -> String:
    """Unchecked fast string decode into an owned `String`."""
    var n = len(raw)
    if (flags & NodeFlags.has_escape) == 0:
        return String(StringSpan(unsafe_from_utf8=raw))
    var out = String(capacity_bytes=n)
    var dst = out.unsafe_ptr_mut(n)
    var err_msg: StaticString = ""
    var written = _decode_string_to_buf_impl[False](raw, flags, dst, err_msg)
    out.resize(unsafe_uninit_length=written)
    return out^


def decode_string_to_writer[
    validate: Bool
](raw: ImmSpan[Byte, _], flags: UInt8, mut w: Some[Writer]) raises JsonError:
    """Stream a decoded JSON string directly into `w` with zero heap allocation.
    """
    var n = len(raw)
    if (flags & NodeFlags.has_escape) == 0:
        if n > 0:
            w.write_string(StringSpan(unsafe_from_utf8=raw))
        return

    var src = raw.unsafe_ptr()
    var i = 0
    while i < n:
        var run_start = i
        while i + _SIMD_W <= n:
            var v = src.unsafe_load[width=_SIMD_W](i)
            var bs = v.eq(Byte(ord("\\")))
            var idx = _first_match_16(bs)
            if idx == _SIMD_W:
                i += _SIMD_W
                continue
            i += idx
            break
        while i < n and src[unsafe_offset=i] != Byte(ord("\\")):
            i += 1
        if i > run_start:
            w.write_string(
                StringSpan(
                    unsafe_from_utf8=Span(
                        unsafe_ptr=src.unsafe_offset(run_start),
                        length=i - run_start,
                    )
                )
            )
        if i >= n:
            break

        i += 1
        comptime if validate:
            if i >= n:
                raise JsonError.syntax(
                    "Unterminated escape sequence in JSON string."
                )
        var esc = src[unsafe_offset=i]
        i += 1
        match esc:
            case == Byte(ord('"')):
                w.write('"')
            case == Byte(ord("\\")):
                w.write("\\")
            case == Byte(ord("/")):
                w.write("/")
            case == Byte(ord("b")):
                w.write("\x08")
            case == Byte(ord("f")):
                w.write("\x0c")
            case == Byte(ord("n")):
                w.write("\n")
            case == Byte(ord("r")):
                w.write("\r")
            case == Byte(ord("t")):
                w.write("\t")
            case == Byte(ord("u")):
                comptime if validate:
                    if i + 4 > n:
                        raise JsonError.syntax(
                            "Truncated \\uXXXX escape in JSON string."
                        )
                var cp = _parse_hex4_inline(src, i)
                comptime if validate:
                    if cp < 0:
                        raise JsonError.syntax(
                            "Invalid hex digit in \\uXXXX escape."
                        )
                i += 4
                if cp >= 0xD800 and cp <= 0xDBFF:
                    if (
                        i + 6 <= n
                        and src[unsafe_offset=i] == Byte(ord("\\"))
                        and src[unsafe_offset=i + 1] == Byte(ord("u"))
                    ):
                        var lo = _parse_hex4_inline(src, i + 2)
                        if lo >= 0xDC00 and lo <= 0xDFFF:
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                            i += 6
                        else:
                            comptime if validate:
                                raise JsonError.syntax(
                                    "Invalid low surrogate in JSON string."
                                )
                    else:
                        comptime if validate:
                            raise JsonError.syntax(
                                "Unpaired high surrogate in JSON string."
                            )
                elif cp >= 0xDC00 and cp <= 0xDFFF:
                    comptime if validate:
                        raise JsonError.syntax(
                            "Unpaired low surrogate in JSON string."
                        )
                var tmp = Array[Byte, 4](fill=Byte(0))
                var wlen = _write_utf8_cp(tmp.unsafe_ptr(), 0, UInt32(cp))
                w.write_string(
                    StringSpan(
                        unsafe_from_utf8=Span(
                            unsafe_ptr=tmp.unsafe_ptr(), length=wlen
                        )
                    )
                )
            case _:
                comptime if validate:
                    raise JsonError.syntax(
                        "Invalid escape sequence in JSON string."
                    )
                var b_arr = Array[Byte, 1](fill=esc)
                w.write_string(StringSpan(unsafe_from_utf8=Span(b_arr)))


# --- Scalar Number Decoders ---

comptime _I64_MAX_U64: UInt64 = 9223372036854775807
comptime _I64_MIN_ABS_U64: UInt64 = 9223372036854775808
comptime _U64_MAX_DIV10: UInt64 = 1844674407370955161
comptime _U64_MAX_MOD10: UInt64 = 5


@inline(.always)
def decode_int64(raw: ImmSpan[Byte, _]) -> ScalarResult[Int64]:
    """Parse a signed 64-bit JSON integer with overflow checking."""
    var n = len(raw)
    if n == 0:
        return ScalarResult[Int64](0, False)
    var ptr = raw.unsafe_ptr()
    var i = 0
    var neg = False
    if ptr[unsafe_offset=0] == Byte(ord("-")):
        neg = True
        i = 1
        if i >= n:
            return ScalarResult[Int64](0, False)

    var acc: UInt64 = 0
    var limit = _I64_MIN_ABS_U64 if neg else _I64_MAX_U64
    var lim_div10 = limit // 10
    var lim_mod10 = limit % 10

    while i < n:
        var b = ptr[unsafe_offset=i]
        if b < Byte(ord("0")) or b > Byte(ord("9")):
            return ScalarResult[Int64](0, False)
        var d = UInt64(b - Byte(ord("0")))
        if acc > lim_div10 or (acc == lim_div10 and d > lim_mod10):
            return ScalarResult[Int64](0, False)
        acc = acc * 10 + d
        i += 1

    if neg:
        if acc == _I64_MIN_ABS_U64:
            return ScalarResult[Int64](Int64(-9223372036854775807) - 1)
        return ScalarResult[Int64](-Int64(acc))
    return ScalarResult[Int64](Int64(acc))


@inline(.always)
def decode_uint64(raw: ImmSpan[Byte, _]) -> ScalarResult[UInt64]:
    """Parse an unsigned 64-bit JSON integer with overflow checking."""
    var n = len(raw)
    if n == 0:
        return ScalarResult[UInt64](0, False)
    var ptr = raw.unsafe_ptr()
    if ptr[unsafe_offset=0] == Byte(ord("-")):
        return ScalarResult[UInt64](0, False)

    var acc: UInt64 = 0
    for i in range(n):
        var b = ptr[unsafe_offset=i]
        if b < Byte(ord("0")) or b > Byte(ord("9")):
            return ScalarResult[UInt64](0, False)
        var d = UInt64(b - Byte(ord("0")))
        if acc > _U64_MAX_DIV10 or (
            acc == _U64_MAX_DIV10 and d > _U64_MAX_MOD10
        ):
            return ScalarResult[UInt64](0, False)
        acc = acc * 10 + d
    return ScalarResult[UInt64](acc)


@inline(.always)
def decode_int64_unchecked(raw: ImmSpan[Byte, _]) -> Int64:
    """Fast branch-minimal `Int64` parse assuming valid JSON integer bytes."""
    var n = len(raw)
    var ptr = raw.unsafe_ptr()
    var i = 0
    var neg = False
    if n > 0 and ptr[unsafe_offset=0] == Byte(ord("-")):
        neg = True
        i = 1
    var acc: UInt64 = 0
    while i < n:
        acc = acc * 10 + UInt64(ptr[unsafe_offset=i] - Byte(ord("0")))
        i += 1
    if neg:
        return Int64(UInt64(0) - acc)
    return Int64(acc)


@inline(.always)
def decode_float64(raw: ImmSpan[Byte, _]) -> ScalarResult[Float64]:
    """Parse a JSON number into IEEE-754 `Float64` using Clinger + Eisel-Lemire.
    """
    var v, ok = decode_float64_fast(raw)
    if not ok:
        return ScalarResult[Float64](0.0, False)
    return ScalarResult[Float64](v)


@inline(.always)
def decode_float64_unchecked(raw: ImmSpan[Byte, _]) -> Float64:
    """Fast `Float64` parse assuming valid JSON number bytes."""
    var v, ok = decode_float64_fast(raw)
    return v if ok else 0.0
