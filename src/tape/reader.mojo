"""Single-pass iterative flat-tape RFC 8259 JSON parser with cold `line:col` errors.

Supports both lazy borrowed tapes (`eager=False`) and single-pass owned
materialization (`eager=True`) directly into a contiguous string arena with
inline 64-bit decoded scalars.
"""

from std.collections import ImmSpan, List, Span
from std.memory import ImmPointer, MutPointer, Pointer, bitcast, unsafe_memcpy

from ..error import JsonError, JsonErrorKind
from ..result import Result
from .decode import (
    decode_int64,
    decode_string_to_buf_unchecked,
    decode_uint64,
)
from .fast_float import parse_float64_at
from .key_index import KeyIndex
from .lexer import (
    _parse_hex4_inline,
    is_valid_utf8_fast,
    is_ws,
    scan_number,
    scan_string,
    skip_ws,
)
from .node import KeySeg, NO_NODE, Node, NodeFlags, NodeKind
from .stage1 import build_stage1_into

comptime MAX_JSON_DEPTH: Int = 512
comptime _ARRAY_SLOT_THRESHOLD: Int = 8


struct _ParsedTape(Movable):
    """Raw output of the flat-tape parser before wrapping in `JsonDocument`."""

    var nodes: List[Node]
    var key_index: KeyIndex
    var arena: List[Byte]
    var array_slots: List[UInt32]
    var root_idx: UInt32

    def __init__(
        out self,
        var nodes: List[Node],
        var key_index: KeyIndex,
        var arena: List[Byte],
        var array_slots: List[UInt32],
        root_idx: UInt32 = 0,
    ):
        self.nodes = nodes^
        self.key_index = key_index^
        self.arena = arena^
        self.array_slots = array_slots^
        self.root_idx = root_idx

    def into_parts(
        deinit self,
    ) -> Tuple[List[Node], KeyIndex, List[Byte], List[UInt32], UInt32]:
        return (
            self.nodes^,
            self.key_index^,
            self.arena^,
            self.array_slots^,
            self.root_idx,
        )


@fieldwise_init
struct _Frame(TrivialRegisterPassable):
    """Active container frame on the iterative parser stack."""

    var node_idx: UInt32
    var is_object: Bool
    var contiguous: Bool


@inline(.never)
def _make_parse_error(
    data: ImmSpan[Byte, _],
    byte_offset: Int,
    msg: StaticString,
    kind: JsonErrorKind = .syntax,
) -> JsonError:
    """Compute 1-based `line:col` lazily on the cold error path."""
    var ptr = data.unsafe_ptr()
    var limit = min(byte_offset, len(data))
    var line = 1
    var line_start = 0
    for i in range(limit):
        if ptr[unsafe_offset=i] == Byte(ord("\n")):
            line += 1
            line_start = i + 1
    var col = (limit - line_start) + 1
    return JsonError(
        t"JSON parse error at {line}:{col}: {msg}",
        kind=kind,
        line=line,
        column=col,
    )


@inline(.always)
def _link_child(
    mut nodes: List[Node],
    parent_idx: UInt32,
    child_idx: UInt32,
    mut parent_contiguous: Bool,
):
    var n_ptr = nodes.unsafe_ptr()
    ref pnode = n_ptr[unsafe_offset=Int(parent_idx)]
    if pnode.first_child == NO_NODE:
        pnode.first_child = child_idx
        pnode.last_child = child_idx
        pnode.len = 1
    else:
        var prev = pnode.last_child
        if child_idx != prev + 1:
            parent_contiguous = False
        n_ptr[unsafe_offset=Int(prev)].next_sibling = child_idx
        pnode.last_child = child_idx
        pnode.len += 1


@inline(.never)
def _finalize_array_slots(
    mut nodes: List[Node],
    mut array_slots: List[UInt32],
    arr_idx: UInt32,
    contiguous: Bool,
):
    var n_ptr = nodes.unsafe_ptr()
    ref anode = n_ptr[unsafe_offset=Int(arr_idx)]
    if anode.len == 0:
        return
    if contiguous:
        anode.flags |= NodeFlags.contiguous
        return
    if Int(anode.len) <= _ARRAY_SLOT_THRESHOLD:
        return
    var slot_start = UInt32(len(array_slots))
    var curr = anode.first_child
    while curr != NO_NODE:
        array_slots.append(curr)
        curr = n_ptr[unsafe_offset=Int(curr)].next_sibling
    anode.start = slot_start
    anode.flags |= NodeFlags.slotted


@inline(.always)
def _parse_eager_number(
    ptr: ImmPointer[Byte, _],
    start: Int,
    n: Int,
    mut out_kind: NodeKind,
    mut out_flags: UInt8,
    mut out_bits: UInt64,
    mut err_pos: Int,
) -> Int:
    """Single-pass strict number parse directly into inline 64-bit eager payload.

    Returns exclusive end offset on success, or `-1` on syntax error.
    """
    var p = start
    var neg = False
    if p < n and ptr[unsafe_offset=p] == Byte(ord("-")):
        neg = True
        p += 1
    if p >= n:
        err_pos = p
        return -1

    var first = ptr[unsafe_offset=p]
    var acc: UInt64 = 0
    var num_start = p
    var overflow_i64 = False

    if first == Byte(ord("0")):
        p += 1
        if p < n:
            var nb = ptr[unsafe_offset=p]
            if (nb - Byte(ord("0"))) <= 9:
                err_pos = p
                return -1
    elif first >= Byte(ord("1")) and first <= Byte(ord("9")):
        acc = UInt64(first - Byte(ord("0")))
        p += 1
        var fast_end = min(n, num_start + 18)
        while p < fast_end:
            var d = ptr[unsafe_offset=p] - Byte(ord("0"))
            if d > 9:
                break
            acc = acc * 10 + UInt64(d)
            p += 1
        if (
            p == fast_end
            and p < n
            and (ptr[unsafe_offset=p] - Byte(ord("0"))) <= 9
        ):
            overflow_i64 = True
            while p < n and (ptr[unsafe_offset=p] - Byte(ord("0"))) <= 9:
                p += 1
    else:
        err_pos = p
        return -1

    # Float if followed by '.' or 'e'/'E': parse directly via Eisel-Lemire.
    if p < n:
        var ch = ptr[unsafe_offset=p]
        if ch == Byte(ord(".")) or ch == Byte(ord("e")) or ch == Byte(ord("E")):
            var fv, end_pos, ok = parse_float64_at(ptr, start, n)
            if not ok:
                err_pos = end_pos
                return -1
            out_kind = NodeKind.float
            out_flags = 0
            out_bits = bitcast[.uint64, 1](fv)
            return end_pos

    # Pure integer fast path (<= 18 digits): guaranteed to fit in Int64.
    if not overflow_i64:
        out_kind = NodeKind.integer
        out_flags = 0
        out_bits = (UInt64(0) - acc) if neg else acc
        return p

    # Slow path (>= 19 digits): try Int64 -> UInt64 -> Float64 promotion.
    var raw = Span(unsafe_ptr=ptr.unsafe_offset(start), length=p - start)
    var ri = decode_int64(raw)
    if ri.is_ok():
        out_kind = NodeKind.integer
        out_flags = 0
        out_bits = UInt64(ri.unsafe_take_value())
        return p
    var ru = decode_uint64(raw)
    if ru.is_ok():
        out_kind = NodeKind.integer
        out_flags = NodeFlags.is_unsigned
        out_bits = ru.unsafe_take_value()
        return p
    var fv, end_pos, ok = parse_float64_at(ptr, start, n)
    if not ok:
        err_pos = end_pos
        return -1
    out_kind = NodeKind.float
    out_flags = 0
    out_bits = bitcast[.uint64, 1](fv)
    return p


@inline(.always)
def _match_true(ptr: ImmPointer[Byte, _], pos: Int, n: Int) -> Bool:
    if pos + 4 > n:
        return False
    if __is_run_in_comptime_interpreter:
        return (
            ptr[unsafe_offset=pos + 1] == Byte(ord("r"))
            and ptr[unsafe_offset=pos + 2] == Byte(ord("u"))
            and ptr[unsafe_offset=pos + 3] == Byte(ord("e"))
        )
    return bitcast[.uint32, 1](ptr.unsafe_load[width=4](pos)) == UInt32(
        0x65757274
    )


@inline(.always)
def _match_false(ptr: ImmPointer[Byte, _], pos: Int, n: Int) -> Bool:
    if pos + 5 > n:
        return False
    if __is_run_in_comptime_interpreter:
        return (
            ptr[unsafe_offset=pos + 1] == Byte(ord("a"))
            and ptr[unsafe_offset=pos + 2] == Byte(ord("l"))
            and ptr[unsafe_offset=pos + 3] == Byte(ord("s"))
            and ptr[unsafe_offset=pos + 4] == Byte(ord("e"))
        )
    return bitcast[.uint32, 1](ptr.unsafe_load[width=4](pos + 1)) == UInt32(
        0x65736C61
    )


@inline(.always)
def _match_null(ptr: ImmPointer[Byte, _], pos: Int, n: Int) -> Bool:
    if pos + 4 > n:
        return False
    if __is_run_in_comptime_interpreter:
        return (
            ptr[unsafe_offset=pos + 1] == Byte(ord("u"))
            and ptr[unsafe_offset=pos + 2] == Byte(ord("l"))
            and ptr[unsafe_offset=pos + 3] == Byte(ord("l"))
        )
    return bitcast[.uint32, 1](ptr.unsafe_load[width=4](pos)) == UInt32(
        0x6C6C756E
    )


@inline(.always)
def _stage_eager_bytes(
    src_ptr: ImmPointer[Byte, _],
    start: Int,
    length: Int,
    has_esc: Bool,
    arena_ptr: MutPointer[Byte, _],
    mut arena_pos: Int,
) -> Tuple[UInt32, UInt32, Byte]:
    """Copy or unescape `src_ptr[start..start+length]` directly into `arena`."""
    var dst_start = arena_pos
    var written: Int
    if not has_esc:
        if length > 0:
            unsafe_memcpy(
                dest=arena_ptr.unsafe_offset(arena_pos),
                src=src_ptr.unsafe_offset(start),
                count=length,
            )
        written = length
    else:
        var raw = Span(unsafe_ptr=src_ptr.unsafe_offset(start), length=length)
        written = decode_string_to_buf_unchecked(
            raw, NodeFlags.has_escape, arena_ptr.unsafe_offset(arena_pos)
        )
    arena_pos += written
    var first_b = arena_ptr[unsafe_offset=dst_start] if written > 0 else Byte(0)
    return (UInt32(dst_start), UInt32(written), first_b)


@inline(.never)
def _validate_string_escapes(
    ptr: ImmPointer[Byte, _], start: Int, close_q: Int, mut err_pos: Int
) -> Bool:
    """Strict RFC 8259 escape & UTF-16 surrogate validator for a Stage-1 string body.
    """
    var p = start
    while p < close_q:
        var b = ptr[unsafe_offset=p]
        if b == Byte(ord("\\")):
            p += 1
            if p >= close_q:
                err_pos = p - 1
                return False
            var esc = ptr[unsafe_offset=p]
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
                if p + 4 >= close_q:
                    err_pos = p
                    return False
                var cp = _parse_hex4_inline(ptr, p + 1)
                if cp < 0:
                    err_pos = p + 1
                    return False
                p += 5
                if cp >= 0xD800 and cp <= 0xDBFF:
                    if (
                        p + 6 > close_q
                        or ptr[unsafe_offset=p] != Byte(ord("\\"))
                        or ptr[unsafe_offset=p + 1] != Byte(ord("u"))
                    ):
                        err_pos = p
                        return False
                    var lo = _parse_hex4_inline(ptr, p + 2)
                    if lo < 0xDC00 or lo > 0xDFFF:
                        err_pos = p + 2
                        return False
                    p += 6
                elif cp >= 0xDC00 and cp <= 0xDFFF:
                    err_pos = p - 4
                    return False
            else:
                err_pos = p
                return False
        else:
            p += 1
    return True


@inline(.always)
def _string_has_escape_indexed(
    open_q: UInt32,
    close_q: UInt32,
    bs_ptr: ImmPointer[UInt32, _],
    bs_len: Int,
    mut bs_cursor: Int,
) -> Bool:
    if bs_len == 0:
        return False
    while bs_cursor < bs_len and bs_ptr[unsafe_offset=bs_cursor] <= open_q:
        bs_cursor += 1
    return bs_cursor < bs_len and bs_ptr[unsafe_offset=bs_cursor] < close_q


def _parse_tape_indexed[
    strict: Bool,
    eager: Bool,
    index_keys: Bool = True,
    padded: Bool = False,
](
    data: ImmSpan[Byte, _],
    mut positions: List[UInt32],
    mut backslashes: List[UInt32],
) -> Result[_ParsedTape]:
    """Stage-1 SIMD structural index + zero-whitespace Stage-2 flat-tape builder.
    """
    var n = len(data)
    var ptr = data.unsafe_ptr()

    var meta = build_stage1_into[
        check_ctrl=strict,
        track_backslashes=True,
        count_string_bytes=eager,
        validate_utf8=strict,
        padded=padded,
    ](ptr, n, positions, backslashes)
    if meta.unclosed_string:
        return .err(_make_parse_error(data, n, "Unterminated JSON string."))
    comptime if strict:
        if meta.has_string_ctrl:
            return .err(
                _make_parse_error(
                    data, 0, "Unescaped control character in JSON string."
                )
            )
        if not meta.utf8_valid:
            return .err(
                JsonError.invalid_utf8(
                    "JSON parse error: input is not valid UTF-8."
                )
            )

    var n_toks = len(positions)
    if n_toks == 0:
        return .err(_make_parse_error(data, 0, "Empty JSON input."))

    var pos_ptr = positions.unsafe_ptr()
    var bs_len = len(backslashes)
    var bs_ptr = backslashes.unsafe_ptr()
    var bs_cursor = 0

    # Proven upper bound: any JSON value with T tokens has <= (T + 1) // 2 nodes,
    # plus at most MAX_JSON_DEPTH unclosed containers before depth error.
    var est_nodes = max(16, min(n // 12, (n_toks + 1) // 2 + 1))
    var nodes = List[Node](capacity=est_nodes)
    var key_index = KeyIndex()
    var array_slots = List[UInt32]()
    var stack = List[_Frame](capacity=32)
    var esc_scratch = String()

    var arena_cap = max(1, meta.string_bytes) if eager else 0
    var arena = List[Byte](capacity=arena_cap)
    var arena_pos = 0
    comptime if eager:
        arena.resize(unsafe_uninit_length=arena_cap)

    var has_pending_key = False
    var pending_key = KeySeg()
    var ti = 0

    while True:
        var pos = Int(pos_ptr[unsafe_offset=ti])
        var b = ptr[unsafe_offset=pos]
        var node_idx = UInt32(len(nodes))

        var k_start = pending_key.start if has_pending_key else UInt32(0)
        var k_len = pending_key.len if has_pending_key else UInt32(0)
        var k_tag = pending_key.first_byte if has_pending_key else UInt8(0)
        var k_flags = NodeFlags.has_escape if (
            has_pending_key and pending_key.has_escape
        ) else UInt8(0)

        var opened_container = False

        if b == Byte(ord("{")):
            if len(stack) >= MAX_JSON_DEPTH:
                return .err(
                    _make_parse_error(
                        data, pos, "Maximum nesting depth exceeded.", .max_depth
                    )
                )
            nodes.append(
                Node(
                    kind=NodeKind.object,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=0,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=arena_cap
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            ti += 1
            if ti >= n_toks:
                return .err(
                    _make_parse_error(
                        data, n, "Unexpected end of input; unclosed object."
                    )
                )
            var next_pos = Int(pos_ptr[unsafe_offset=ti])
            if ptr[unsafe_offset=next_pos] == Byte(ord("}")):
                ti += 1
            else:
                stack.append(_Frame(node_idx, True, False))
                if ptr[unsafe_offset=next_pos] != Byte(ord('"')):
                    return .err(
                        _make_parse_error(
                            data, next_pos, "Expected object key string or '}'."
                        )
                    )
                if ti + 1 >= n_toks:
                    return .err(
                        _make_parse_error(
                            data,
                            next_pos,
                            "Unterminated or invalid object key string.",
                        )
                    )
                var close_q = Int(pos_ptr[unsafe_offset=ti + 1])
                if ptr[unsafe_offset=close_q] != Byte(ord('"')):
                    return .err(
                        _make_parse_error(
                            data,
                            close_q,
                            "Unterminated or invalid object key string.",
                        )
                    )
                var ks = next_pos + 1
                var kl = close_q - ks
                var has_esc = _string_has_escape_indexed(
                    UInt32(next_pos),
                    UInt32(close_q),
                    bs_ptr,
                    bs_len,
                    bs_cursor,
                )
                comptime if strict:
                    if has_esc:
                        var err_pos = 0
                        if not _validate_string_escapes(
                            ptr, ks, close_q, err_pos
                        ):
                            return .err(
                                _make_parse_error(
                                    data,
                                    err_pos,
                                    "Invalid escape in object key string.",
                                )
                            )
                comptime if eager:
                    var a_start, a_len, a_first = _stage_eager_bytes(
                        ptr, ks, kl, has_esc, arena.unsafe_ptr(), arena_pos
                    )
                    pending_key = KeySeg(a_start, a_len, a_first, False)
                else:
                    var kfirst = ptr[unsafe_offset=ks] if kl > 0 else Byte(0)
                    pending_key = KeySeg(
                        UInt32(ks), UInt32(kl), kfirst, has_esc
                    )
                has_pending_key = True
                ti += 2
                if ti >= n_toks or ptr[
                    unsafe_offset=Int(pos_ptr[unsafe_offset=ti])
                ] != Byte(ord(":")):
                    var ep = (
                        Int(pos_ptr[unsafe_offset=ti]) if ti < n_toks else n
                    )
                    return .err(
                        _make_parse_error(
                            data, ep, "Expected ':' after object key."
                        )
                    )
                ti += 1
                if ti >= n_toks:
                    return .err(
                        _make_parse_error(
                            data, n, "Unexpected end of input after ':'."
                        )
                    )
                opened_container = True

        elif b == Byte(ord("[")):
            if len(stack) >= MAX_JSON_DEPTH:
                return .err(
                    _make_parse_error(
                        data, pos, "Maximum nesting depth exceeded.", .max_depth
                    )
                )
            nodes.append(
                Node(
                    kind=NodeKind.array,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=0,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=arena_cap
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            ti += 1
            if ti >= n_toks:
                return .err(
                    _make_parse_error(
                        data, n, "Unexpected end of input inside array."
                    )
                )
            if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=ti])] == Byte(
                ord("]")
            ):
                ti += 1
            else:
                stack.append(_Frame(node_idx, False, True))
                opened_container = True

        elif b == Byte(ord('"')):
            if ti + 1 >= n_toks:
                return .err(
                    _make_parse_error(
                        data, pos, "Unterminated or invalid JSON string."
                    )
                )
            var close_q = Int(pos_ptr[unsafe_offset=ti + 1])
            if ptr[unsafe_offset=close_q] != Byte(ord('"')):
                return .err(
                    _make_parse_error(
                        data, close_q, "Unterminated or invalid JSON string."
                    )
                )
            var s_start = pos + 1
            var s_len = close_q - s_start
            var has_esc = _string_has_escape_indexed(
                UInt32(pos), UInt32(close_q), bs_ptr, bs_len, bs_cursor
            )
            comptime if strict:
                if has_esc:
                    var err_pos = 0
                    if not _validate_string_escapes(
                        ptr, s_start, close_q, err_pos
                    ):
                        return .err(
                            _make_parse_error(
                                data, err_pos, "Invalid escape in JSON string."
                            )
                        )
            comptime if eager:
                var a_start, a_len, _ = _stage_eager_bytes(
                    ptr, s_start, s_len, has_esc, arena.unsafe_ptr(), arena_pos
                )
                nodes.append(
                    Node(
                        kind=NodeKind.string,
                        flags=0,
                        key_flags=k_flags,
                        key_tag=k_tag,
                        start=a_start,
                        len=a_len,
                        key_start=k_start,
                        key_len=k_len,
                    )
                )
            else:
                nodes.append(
                    Node(
                        kind=NodeKind.string,
                        flags=NodeFlags.has_escape if has_esc else 0,
                        key_flags=k_flags,
                        key_tag=k_tag,
                        start=UInt32(s_start),
                        len=UInt32(s_len),
                        key_start=k_start,
                        key_len=k_len,
                    )
                )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=arena_cap
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            ti += 2

        elif b == Byte(ord("t")):
            ti += 1
            comptime if strict:
                var end_pos = pos + 4
                var next_p = (
                    Int(pos_ptr[unsafe_offset=ti]) if ti < n_toks else n
                )
                if not _match_true(ptr, pos, n) or (
                    end_pos != next_p
                    and (
                        end_pos > next_p
                        or not is_ws(ptr[unsafe_offset=end_pos])
                    )
                ):
                    return .err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'true'."
                        )
                    )
            else:
                if pos + 4 > n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Truncated 'true' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.boolean,
                    flags=NodeFlags.bool_true,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=4,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=arena_cap
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False

        elif b == Byte(ord("f")):
            ti += 1
            comptime if strict:
                var end_pos = pos + 5
                var next_p = (
                    Int(pos_ptr[unsafe_offset=ti]) if ti < n_toks else n
                )
                if not _match_false(ptr, pos, n) or (
                    end_pos != next_p
                    and (
                        end_pos > next_p
                        or not is_ws(ptr[unsafe_offset=end_pos])
                    )
                ):
                    return .err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'false'."
                        )
                    )
            else:
                if pos + 5 > n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Truncated 'false' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.boolean,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=5,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=arena_cap
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False

        elif b == Byte(ord("n")):
            ti += 1
            comptime if strict:
                var end_pos = pos + 4
                var next_p = (
                    Int(pos_ptr[unsafe_offset=ti]) if ti < n_toks else n
                )
                if not _match_null(ptr, pos, n) or (
                    end_pos != next_p
                    and (
                        end_pos > next_p
                        or not is_ws(ptr[unsafe_offset=end_pos])
                    )
                ):
                    return .err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'null'."
                        )
                    )
            else:
                if pos + 4 > n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Truncated 'null' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.null,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=4,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=arena_cap
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False

        elif b == Byte(ord("-")) or (b - Byte(ord("0"))) <= 9:
            ti += 1
            var next_p = Int(pos_ptr[unsafe_offset=ti]) if ti < n_toks else n
            comptime if eager:
                var num_kind = NodeKind.integer
                var num_flags: UInt8 = 0
                var num_bits: UInt64 = 0
                var err_pos = 0
                var end_pos = _parse_eager_number(
                    ptr, pos, n, num_kind, num_flags, num_bits, err_pos
                )
                if end_pos < 0 or (
                    end_pos != next_p
                    and (
                        end_pos > next_p
                        or not is_ws(ptr[unsafe_offset=end_pos])
                    )
                ):
                    return .err(
                        _make_parse_error(
                            data,
                            err_pos if end_pos < 0 else end_pos,
                            "Malformed JSON number.",
                        )
                    )
                nodes.append(
                    Node(
                        kind=num_kind,
                        flags=num_flags,
                        key_flags=k_flags,
                        key_tag=k_tag,
                        start=UInt32(num_bits & 0xFFFFFFFF),
                        len=UInt32(num_bits >> 32),
                        key_start=k_start,
                        key_len=k_len,
                    )
                )
                if len(stack) > 0:
                    ref top = stack[len(stack) - 1]
                    if index_keys and top.is_object:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=arena_cap
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    _link_child(nodes, top.node_idx, node_idx, top.contiguous)
                has_pending_key = False
            else:
                var is_float = False
                var err_pos = 0
                var end_pos = scan_number[strict](
                    ptr, pos, n, is_float, err_pos
                )
                if end_pos < 0:
                    return .err(
                        _make_parse_error(
                            data, err_pos, "Malformed JSON number."
                        )
                    )
                comptime if strict:
                    if end_pos != next_p and (
                        end_pos > next_p
                        or not is_ws(ptr[unsafe_offset=end_pos])
                    ):
                        return .err(
                            _make_parse_error(
                                data, end_pos, "Malformed JSON number."
                            )
                        )
                nodes.append(
                    Node(
                        kind=NodeKind.float if is_float else NodeKind.integer,
                        flags=0,
                        key_flags=k_flags,
                        key_tag=k_tag,
                        start=UInt32(pos),
                        len=UInt32(end_pos - pos),
                        key_start=k_start,
                        key_len=k_len,
                    )
                )
                if len(stack) > 0:
                    ref top = stack[len(stack) - 1]
                    if index_keys and top.is_object:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                    _link_child(nodes, top.node_idx, node_idx, top.contiguous)
                has_pending_key = False

        else:
            return .err(
                _make_parse_error(
                    data, pos, "Unexpected character in JSON value."
                )
            )

        if opened_container:
            continue

        # Value complete: close finished containers or advance to next sibling.
        while len(stack) > 0:
            if ti >= n_toks:
                return .err(
                    _make_parse_error(
                        data,
                        n,
                        "Unexpected end of input; unclosed container.",
                    )
                )
            var sep_pos = Int(pos_ptr[unsafe_offset=ti])
            var sep = ptr[unsafe_offset=sep_pos]
            var top_is_obj = stack[len(stack) - 1].is_object
            if top_is_obj:
                if sep == Byte(ord(",")):
                    ti += 1
                    if ti >= n_toks:
                        return .err(
                            _make_parse_error(
                                data, n, "Expected object key string after ','."
                            )
                        )
                    var key_pos = Int(pos_ptr[unsafe_offset=ti])
                    if ptr[unsafe_offset=key_pos] != Byte(ord('"')):
                        return .err(
                            _make_parse_error(
                                data,
                                key_pos,
                                "Expected object key string after ','.",
                            )
                        )
                    if ti + 1 >= n_toks:
                        return .err(
                            _make_parse_error(
                                data,
                                key_pos,
                                "Unterminated or invalid object key string.",
                            )
                        )
                    var close_q = Int(pos_ptr[unsafe_offset=ti + 1])
                    if ptr[unsafe_offset=close_q] != Byte(ord('"')):
                        return .err(
                            _make_parse_error(
                                data,
                                close_q,
                                "Unterminated or invalid object key string.",
                            )
                        )
                    var ks = key_pos + 1
                    var kl = close_q - ks
                    var has_esc = _string_has_escape_indexed(
                        UInt32(key_pos),
                        UInt32(close_q),
                        bs_ptr,
                        bs_len,
                        bs_cursor,
                    )
                    comptime if strict:
                        if has_esc:
                            var err_pos = 0
                            if not _validate_string_escapes(
                                ptr, ks, close_q, err_pos
                            ):
                                return .err(
                                    _make_parse_error(
                                        data,
                                        err_pos,
                                        "Invalid escape in object key string.",
                                    )
                                )
                    comptime if eager:
                        var a_start, a_len, a_first = _stage_eager_bytes(
                            ptr, ks, kl, has_esc, arena.unsafe_ptr(), arena_pos
                        )
                        pending_key = KeySeg(a_start, a_len, a_first, False)
                    else:
                        var kfirst = ptr[unsafe_offset=ks] if kl > 0 else Byte(
                            0
                        )
                        pending_key = KeySeg(
                            UInt32(ks), UInt32(kl), kfirst, has_esc
                        )
                    has_pending_key = True
                    ti += 2
                    if ti >= n_toks or ptr[
                        unsafe_offset=Int(pos_ptr[unsafe_offset=ti])
                    ] != Byte(ord(":")):
                        var ep = (
                            Int(pos_ptr[unsafe_offset=ti]) if ti < n_toks else n
                        )
                        return .err(
                            _make_parse_error(
                                data, ep, "Expected ':' after object key."
                            )
                        )
                    ti += 1
                    if ti >= n_toks:
                        return .err(
                            _make_parse_error(
                                data, n, "Unexpected end of input after ':'."
                            )
                        )
                    break
                elif sep == Byte(ord("}")):
                    _ = stack.pop()
                    ti += 1
                else:
                    return .err(
                        _make_parse_error(
                            data, sep_pos, "Expected ',' or '}' in JSON object."
                        )
                    )
            else:
                if sep == Byte(ord(",")):
                    ti += 1
                    if ti >= n_toks:
                        return .err(
                            _make_parse_error(
                                data,
                                n,
                                "Unexpected end of input after ',' in array.",
                            )
                        )
                    break
                elif sep == Byte(ord("]")):
                    var frame = stack.pop()
                    _finalize_array_slots(
                        nodes, array_slots, frame.node_idx, frame.contiguous
                    )
                    ti += 1
                else:
                    return .err(
                        _make_parse_error(
                            data, sep_pos, "Expected ',' or ']' in JSON array."
                        )
                    )

        if len(stack) == 0:
            break

    comptime if strict:
        if ti != n_toks:
            return .err(
                _make_parse_error(
                    data,
                    Int(pos_ptr[unsafe_offset=ti]),
                    "Unexpected trailing content in JSON.",
                )
            )

    comptime if eager:
        arena.resize(unsafe_uninit_length=arena_pos)

    return .ok(_ParsedTape(nodes^, key_index^, arena^, array_slots^, 0))


def parse_tape_with_workspace[
    strict: Bool,
    eager: Bool = False,
    index_keys: Bool = True,
    padded: Bool = False,
](
    data: ImmSpan[Byte, _],
    mut positions: List[UInt32],
    mut backslashes: List[UInt32],
) -> Result[_ParsedTape]:
    """Parse RFC 8259 JSON bytes reusing caller-owned Stage-1 workspace buffers.
    """
    if not __is_run_in_comptime_interpreter and len(data) >= 128:
        return _parse_tape_indexed[strict, eager, index_keys, padded](
            data, positions, backslashes
        )
    return parse_tape[strict, eager, index_keys](data)


def parse_tape[
    strict: Bool,
    eager: Bool = False,
    index_keys: Bool = True,
](data: ImmSpan[Byte, _]) -> Result[_ParsedTape]:
    """Parse RFC 8259 JSON bytes into a flat tape of 32-byte `Node`s.

    When `eager=True`, strings and keys are copied/unescaped directly into an
    owned byte arena and numbers are decoded inline in a single pass.
    When `index_keys=False`, skips parse-time `KeyIndex` hash promotion for
    higher parse throughput on object-heavy documents.
    Uses 64-byte SIMD Stage-1 indexing for runtime inputs >= 128 bytes.
    """
    if not __is_run_in_comptime_interpreter and len(data) >= 128:
        var positions = List[UInt32]()
        var backslashes = List[UInt32]()
        return _parse_tape_indexed[strict, eager, index_keys, False](
            data, positions, backslashes
        )

    comptime if strict:
        if not is_valid_utf8_fast(data):
            return .err(
                JsonError.invalid_utf8(
                    "JSON parse error: input is not valid UTF-8."
                )
            )

    var n = len(data)
    var ptr = data.unsafe_ptr()
    var pos = skip_ws(ptr, 0, n)
    if pos >= n:
        return .err(_make_parse_error(data, pos, "Empty JSON input."))

    var est_nodes = max(16, n // 12)
    var nodes = List[Node](capacity=est_nodes)
    var key_index = KeyIndex()
    var array_slots = List[UInt32]()
    var stack = List[_Frame](capacity=32)
    var esc_scratch = String()

    # In `eager=True`, decoded strings/keys are bounded by input length `n`.
    var arena = List[Byte](capacity=max(1, n) if eager else 0)
    var arena_pos = 0
    comptime if eager:
        arena.resize(unsafe_uninit_length=max(1, n))

    var has_pending_key = False
    var pending_key = KeySeg()

    while True:
        var b = ptr[unsafe_offset=pos]
        var node_idx = UInt32(len(nodes))

        var k_start = pending_key.start if has_pending_key else UInt32(0)
        var k_len = pending_key.len if has_pending_key else UInt32(0)
        var k_tag = pending_key.first_byte if has_pending_key else UInt8(0)
        var k_flags = NodeFlags.has_escape if (
            has_pending_key and pending_key.has_escape
        ) else UInt8(0)

        var opened_container = False

        if b == Byte(ord("{")):
            if len(stack) >= MAX_JSON_DEPTH:
                return .err(
                    _make_parse_error(
                        data, pos, "Maximum nesting depth exceeded.", .max_depth
                    )
                )
            nodes.append(
                Node(
                    kind=NodeKind.object,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=0,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=n
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            pos = skip_ws(ptr, pos + 1, n)
            if pos < n and ptr[unsafe_offset=pos] == Byte(ord("}")):
                pos += 1
            else:
                stack.append(_Frame(node_idx, True, False))
                if pos >= n or ptr[unsafe_offset=pos] != Byte(ord('"')):
                    return .err(
                        _make_parse_error(
                            data, pos, "Expected object key string or '}'."
                        )
                    )
                var has_esc = False
                var err_pos = 0
                var close_q = scan_string[strict](
                    ptr, pos + 1, n, has_esc, err_pos
                )
                if close_q < 0:
                    return .err(
                        _make_parse_error(
                            data,
                            err_pos,
                            "Unterminated or invalid object key string.",
                        )
                    )
                var ks = pos + 1
                var kl = close_q - ks
                comptime if eager:
                    var a_start, a_len, a_first = _stage_eager_bytes(
                        ptr, ks, kl, has_esc, arena.unsafe_ptr(), arena_pos
                    )
                    pending_key = KeySeg(a_start, a_len, a_first, False)
                else:
                    var kfirst = ptr[unsafe_offset=ks] if kl > 0 else Byte(0)
                    pending_key = KeySeg(
                        UInt32(ks), UInt32(kl), kfirst, has_esc
                    )
                has_pending_key = True
                pos = skip_ws(ptr, close_q + 1, n)
                if pos >= n or ptr[unsafe_offset=pos] != Byte(ord(":")):
                    return .err(
                        _make_parse_error(
                            data, pos, "Expected ':' after object key."
                        )
                    )
                pos = skip_ws(ptr, pos + 1, n)
                if pos >= n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Unexpected end of input after ':'."
                        )
                    )
                opened_container = True

        elif b == Byte(ord("[")):
            if len(stack) >= MAX_JSON_DEPTH:
                return .err(
                    _make_parse_error(
                        data, pos, "Maximum nesting depth exceeded.", .max_depth
                    )
                )
            nodes.append(
                Node(
                    kind=NodeKind.array,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=0,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=n
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            pos = skip_ws(ptr, pos + 1, n)
            if pos < n and ptr[unsafe_offset=pos] == Byte(ord("]")):
                pos += 1
            else:
                if pos >= n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Unexpected end of input inside array."
                        )
                    )
                stack.append(_Frame(node_idx, False, True))
                opened_container = True

        elif b == Byte(ord('"')):
            var has_esc = False
            var err_pos = 0
            var close_q = scan_string[strict](ptr, pos + 1, n, has_esc, err_pos)
            if close_q < 0:
                return .err(
                    _make_parse_error(
                        data, err_pos, "Unterminated or invalid JSON string."
                    )
                )
            var s_start = pos + 1
            var s_len = close_q - s_start
            comptime if eager:
                var a_start, a_len, _ = _stage_eager_bytes(
                    ptr, s_start, s_len, has_esc, arena.unsafe_ptr(), arena_pos
                )
                nodes.append(
                    Node(
                        kind=NodeKind.string,
                        flags=0,
                        key_flags=k_flags,
                        key_tag=k_tag,
                        start=a_start,
                        len=a_len,
                        key_start=k_start,
                        key_len=k_len,
                    )
                )
            else:
                nodes.append(
                    Node(
                        kind=NodeKind.string,
                        flags=NodeFlags.has_escape if has_esc else 0,
                        key_flags=k_flags,
                        key_tag=k_tag,
                        start=UInt32(s_start),
                        len=UInt32(s_len),
                        key_start=k_start,
                        key_len=k_len,
                    )
                )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=n
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            pos = close_q + 1

        elif b == Byte(ord("t")):
            comptime if strict:
                if not _match_true(ptr, pos, n):
                    return .err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'true'."
                        )
                    )
            else:
                if pos + 4 > n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Truncated 'true' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.boolean,
                    flags=NodeFlags.bool_true,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=4,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=n
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            pos += 4

        elif b == Byte(ord("f")):
            comptime if strict:
                if not _match_false(ptr, pos, n):
                    return .err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'false'."
                        )
                    )
            else:
                if pos + 5 > n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Truncated 'false' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.boolean,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=5,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=n
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            pos += 5

        elif b == Byte(ord("n")):
            comptime if strict:
                if not _match_null(ptr, pos, n):
                    return .err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'null'."
                        )
                    )
            else:
                if pos + 4 > n:
                    return .err(
                        _make_parse_error(
                            data, pos, "Truncated 'null' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.null,
                    flags=0,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(pos),
                    len=4,
                    key_start=k_start,
                    key_len=k_len,
                )
            )
            if len(stack) > 0:
                ref top = stack[len(stack) - 1]
                if index_keys and top.is_object:
                    comptime if eager:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=n
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    else:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                _link_child(nodes, top.node_idx, node_idx, top.contiguous)
            has_pending_key = False
            pos += 4

        elif b == Byte(ord("-")) or (b - Byte(ord("0"))) <= 9:
            comptime if eager:
                var num_kind = NodeKind.integer
                var num_flags: UInt8 = 0
                var num_bits: UInt64 = 0
                var err_pos = 0
                var end_pos = _parse_eager_number(
                    ptr, pos, n, num_kind, num_flags, num_bits, err_pos
                )
                if end_pos < 0:
                    return .err(
                        _make_parse_error(
                            data, err_pos, "Malformed JSON number."
                        )
                    )
                var num_node = Node(
                    kind=num_kind,
                    flags=num_flags,
                    key_flags=k_flags,
                    key_tag=k_tag,
                    start=UInt32(num_bits & 0xFFFFFFFF),
                    len=UInt32(num_bits >> 32),
                    key_start=k_start,
                    key_len=k_len,
                )
                nodes.append(num_node)
                if len(stack) > 0:
                    ref top = stack[len(stack) - 1]
                    if index_keys and top.is_object:
                        var key_buf = Span(
                            unsafe_ptr=arena.unsafe_ptr(), length=n
                        )
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            key_buf,
                            esc_scratch,
                        )
                    _link_child(nodes, top.node_idx, node_idx, top.contiguous)
                has_pending_key = False
                pos = end_pos
            else:
                var is_float = False
                var err_pos = 0
                var end_pos = scan_number[strict](
                    ptr, pos, n, is_float, err_pos
                )
                if end_pos < 0:
                    return .err(
                        _make_parse_error(
                            data, err_pos, "Malformed JSON number."
                        )
                    )
                nodes.append(
                    Node(
                        kind=NodeKind.float if is_float else NodeKind.integer,
                        flags=0,
                        key_flags=k_flags,
                        key_tag=k_tag,
                        start=UInt32(pos),
                        len=UInt32(end_pos - pos),
                        key_start=k_start,
                        key_len=k_len,
                    )
                )
                if len(stack) > 0:
                    ref top = stack[len(stack) - 1]
                    if index_keys and top.is_object:
                        key_index.index_child(
                            top.node_idx,
                            pending_key,
                            node_idx,
                            nodes,
                            data,
                            esc_scratch,
                        )
                    _link_child(nodes, top.node_idx, node_idx, top.contiguous)
                has_pending_key = False
                pos = end_pos

        else:
            return .err(
                _make_parse_error(
                    data, pos, "Unexpected character in JSON value."
                )
            )

        if opened_container:
            continue

        # Value complete: close any finished containers or advance to next sibling.
        while len(stack) > 0:
            pos = skip_ws(ptr, pos, n)
            if pos >= n:
                return .err(
                    _make_parse_error(
                        data,
                        pos,
                        "Unexpected end of input; unclosed container.",
                    )
                )
            var sep = ptr[unsafe_offset=pos]
            var top_is_obj = stack[len(stack) - 1].is_object
            if top_is_obj:
                if sep == Byte(ord(",")):
                    pos = skip_ws(ptr, pos + 1, n)
                    if pos >= n or ptr[unsafe_offset=pos] != Byte(ord('"')):
                        return .err(
                            _make_parse_error(
                                data,
                                pos,
                                "Expected object key string after ','.",
                            )
                        )
                    var has_esc = False
                    var err_pos = 0
                    var close_q = scan_string[strict](
                        ptr, pos + 1, n, has_esc, err_pos
                    )
                    if close_q < 0:
                        return .err(
                            _make_parse_error(
                                data,
                                err_pos,
                                "Unterminated or invalid object key string.",
                            )
                        )
                    var ks = pos + 1
                    var kl = close_q - ks
                    comptime if eager:
                        var a_start, a_len, a_first = _stage_eager_bytes(
                            ptr, ks, kl, has_esc, arena.unsafe_ptr(), arena_pos
                        )
                        pending_key = KeySeg(a_start, a_len, a_first, False)
                    else:
                        var kfirst = ptr[unsafe_offset=ks] if kl > 0 else Byte(
                            0
                        )
                        pending_key = KeySeg(
                            UInt32(ks), UInt32(kl), kfirst, has_esc
                        )
                    has_pending_key = True
                    pos = skip_ws(ptr, close_q + 1, n)
                    if pos >= n or ptr[unsafe_offset=pos] != Byte(ord(":")):
                        return .err(
                            _make_parse_error(
                                data, pos, "Expected ':' after object key."
                            )
                        )
                    pos = skip_ws(ptr, pos + 1, n)
                    if pos >= n:
                        return .err(
                            _make_parse_error(
                                data, pos, "Unexpected end of input after ':'."
                            )
                        )
                    break
                elif sep == Byte(ord("}")):
                    _ = stack.pop()
                    pos += 1
                else:
                    return .err(
                        _make_parse_error(
                            data, pos, "Expected ',' or '}' in JSON object."
                        )
                    )
            else:
                if sep == Byte(ord(",")):
                    pos = skip_ws(ptr, pos + 1, n)
                    if pos >= n:
                        return .err(
                            _make_parse_error(
                                data,
                                pos,
                                "Unexpected end of input after ',' in array.",
                            )
                        )
                    break
                elif sep == Byte(ord("]")):
                    var frame = stack.pop()
                    _finalize_array_slots(
                        nodes, array_slots, frame.node_idx, frame.contiguous
                    )
                    pos += 1
                else:
                    return .err(
                        _make_parse_error(
                            data, pos, "Expected ',' or ']' in JSON array."
                        )
                    )

        if len(stack) == 0:
            break

    comptime if strict:
        pos = skip_ws(ptr, pos, n)
        if pos != n:
            return .err(
                _make_parse_error(
                    data, pos, "Unexpected trailing content in JSON."
                )
            )

    comptime if eager:
        arena.resize(unsafe_uninit_length=arena_pos)

    return .ok(_ParsedTape(nodes^, key_index^, arena^, array_slots^, 0))
