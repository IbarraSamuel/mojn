"""SIMD-accelerated UTF-8, whitespace, string, and number scanners for RFC 8259 JSON."""

from std.bit import count_trailing_zeros
from std.collections import Span
from std.memory import ImmPointer, pack_bits

comptime _SIMD_W: Int = 16


@inline(.always)
def is_ws(b: Byte) -> Bool:
    """Return True if `b` is RFC 8259 insignificant whitespace."""
    return (
        b == Byte(0x20) or b == Byte(0x0A) or b == Byte(0x0D) or b == Byte(0x09)
    )


@inline(.always)
def skip_ws(ptr: ImmPointer[Byte, _], pos: Int, n: Int) -> Int:
    """Advance past RFC 8259 whitespace (` `, `\\t`, `\\n`, `\\r`) using a SIMD fast path.
    """
    var p = pos
    if p < n and not is_ws(ptr[unsafe_offset=p]):
        return p
    while p + _SIMD_W <= n:
        var v = ptr.unsafe_load[width=_SIMD_W](p)
        var ws_mask = (
            v.eq(Byte(0x20))
            | v.eq(Byte(0x0A))
            | v.eq(Byte(0x0D))
            | v.eq(Byte(0x09))
        )
        if all(ws_mask):
            p += _SIMD_W
            continue
        var non_ws = ~ws_mask
        return p + Int(count_trailing_zeros(pack_bits(non_ws)))
    while p < n and is_ws(ptr[unsafe_offset=p]):
        p += 1
    return p


def is_valid_utf8_fast(data: Span[Byte, _]) -> Bool:
    """Validate RFC 3629 UTF-8 with a 16-byte ASCII SIMD fast path."""
    var ptr = data.unsafe_ptr()
    var n = len(data)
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
            var stop: SIMD[DType.bool, _SIMD_W]
            comptime if strict:
                stop = (
                    v.eq(Byte(ord('"')))
                    | v.eq(Byte(ord("\\")))
                    | v.lt(Byte(0x20))
                )
            else:
                stop = v.eq(Byte(ord('"'))) | v.eq(Byte(ord("\\")))
            if not any(stop):
                p += _SIMD_W
                continue
            p += Int(count_trailing_zeros(pack_bits(stop)))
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

    Returns the exclusive end offset, or `-1` on error.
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
        while (
            p < n
            and ptr[unsafe_offset=p] >= Byte(ord("0"))
            and ptr[unsafe_offset=p] <= Byte(ord("9"))
        ):
            p += 1
    else:
        err_pos = p
        return -1

    if p < n and ptr[unsafe_offset=p] == Byte(ord(".")):
        is_float = True
        p += 1
        var frac_start = p
        while (
            p < n
            and ptr[unsafe_offset=p] >= Byte(ord("0"))
            and ptr[unsafe_offset=p] <= Byte(ord("9"))
        ):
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
        while (
            p < n
            and ptr[unsafe_offset=p] >= Byte(ord("0"))
            and ptr[unsafe_offset=p] <= Byte(ord("9"))
        ):
            p += 1
        comptime if strict:
            if p == exp_start:
                err_pos = p
                return -1

    return p
