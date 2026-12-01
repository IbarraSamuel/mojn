"""Single-pass iterative flat-tape RFC 8259 JSON parser with cold `line:col` errors."""

from std.collections import List, Span
from std.memory import ImmPointer

from ..result import Result
from .key_index import KeyIndex
from .lexer import is_valid_utf8_fast, scan_number, scan_string, skip_ws
from .node import KeySeg, NO_NODE, Node, NodeFlags, NodeKind

comptime MAX_JSON_DEPTH: Int = 512
comptime _ARRAY_SLOT_THRESHOLD: Int = 8


struct _ParsedTape(Movable):
    """Raw output of the flat-tape parser before wrapping in `JsonDocument`."""

    var nodes: List[Node]
    var key_index: KeyIndex
    var array_slots: List[UInt32]
    var root_idx: UInt32

    def __init__(
        out self,
        var nodes: List[Node],
        var key_index: KeyIndex,
        var array_slots: List[UInt32],
        root_idx: UInt32 = 0,
    ):
        self.nodes = nodes^
        self.key_index = key_index^
        self.array_slots = array_slots^
        self.root_idx = root_idx

    def into_parts(
        deinit self,
    ) -> Tuple[List[Node], KeyIndex, List[UInt32], UInt32]:
        return (
            self.nodes^,
            self.key_index^,
            self.array_slots^,
            self.root_idx,
        )


@fieldwise_init
struct _Frame(Copyable, Movable, TrivialRegisterPassable):
    """Active container frame on the iterative parser stack."""

    var node_idx: UInt32
    var is_object: Bool
    var contiguous: Bool


@inline(.never)
def _make_parse_error(
    data: Span[Byte, _], byte_offset: Int, msg: StaticString
) -> Error:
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
    return Error(String(t"JSON parse error at {line}:{col}: {msg}"))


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
        anode.flags |= NodeFlags.CONTIGUOUS
        return
    if Int(anode.len) <= _ARRAY_SLOT_THRESHOLD:
        return
    var slot_start = UInt32(len(array_slots))
    var curr = anode.first_child
    while curr != NO_NODE:
        array_slots.append(curr)
        curr = n_ptr[unsafe_offset=Int(curr)].next_sibling
    anode.start = slot_start
    anode.flags |= NodeFlags.SLOTTED


def parse_tape[strict: Bool](data: Span[Byte, _]) -> Result[_ParsedTape]:
    """Parse RFC 8259 JSON bytes into a flat tape of 32-byte `Node`s."""
    comptime if strict:
        if not is_valid_utf8_fast(data):
            return .Err(Error("JSON parse error: input is not valid UTF-8."))

    var n = len(data)
    var ptr = data.unsafe_ptr()
    var pos = skip_ws(ptr, 0, n)
    if pos >= n:
        return .Err(_make_parse_error(data, pos, "Empty JSON input."))

    var est_nodes = max(16, n // 12)
    var nodes = List[Node](capacity=est_nodes)
    var key_index = KeyIndex()
    var array_slots = List[UInt32]()
    var stack = List[_Frame](capacity=32)
    var esc_scratch = String()

    # Track whether we are currently parsing an object member key or a value.
    var has_pending_key = False
    var pending_key = KeySeg()

    # Main iterative state machine:
    # Each iteration parses one JSON value (scalar or container open), then
    # resolves container closings / commas / next object key.
    while True:
        var b = ptr[unsafe_offset=pos]
        var node_idx = UInt32(len(nodes))

        var k_start = pending_key.start if has_pending_key else UInt32(0)
        var k_len = pending_key.len if has_pending_key else UInt32(0)
        var k_tag = pending_key.first_byte if has_pending_key else UInt8(0)
        var k_flags = NodeFlags.HAS_ESCAPE if (
            has_pending_key and pending_key.has_escape
        ) else UInt8(0)

        var opened_container = False

        if b == Byte(ord("{")):
            if len(stack) >= MAX_JSON_DEPTH:
                return .Err(
                    _make_parse_error(
                        data, pos, "Maximum nesting depth exceeded."
                    )
                )
            nodes.append(
                Node(
                    kind=NodeKind.Object,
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
                if top.is_object:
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
                    return .Err(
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
                    return .Err(
                        _make_parse_error(
                            data,
                            err_pos,
                            "Unterminated or invalid object key string.",
                        )
                    )
                var ks = pos + 1
                var kl = close_q - ks
                var kfirst = ptr[unsafe_offset=ks] if kl > 0 else Byte(0)
                pending_key = KeySeg(UInt32(ks), UInt32(kl), kfirst, has_esc)
                has_pending_key = True
                pos = skip_ws(ptr, close_q + 1, n)
                if pos >= n or ptr[unsafe_offset=pos] != Byte(ord(":")):
                    return .Err(
                        _make_parse_error(
                            data, pos, "Expected ':' after object key."
                        )
                    )
                pos = skip_ws(ptr, pos + 1, n)
                if pos >= n:
                    return .Err(
                        _make_parse_error(
                            data, pos, "Unexpected end of input after ':'."
                        )
                    )
                opened_container = True

        elif b == Byte(ord("[")):
            if len(stack) >= MAX_JSON_DEPTH:
                return .Err(
                    _make_parse_error(
                        data, pos, "Maximum nesting depth exceeded."
                    )
                )
            nodes.append(
                Node(
                    kind=NodeKind.Array,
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
                if top.is_object:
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
                    return .Err(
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
                return .Err(
                    _make_parse_error(
                        data, err_pos, "Unterminated or invalid JSON string."
                    )
                )
            var s_start = pos + 1
            var s_len = close_q - s_start
            nodes.append(
                Node(
                    kind=NodeKind.String,
                    flags=NodeFlags.HAS_ESCAPE if has_esc else 0,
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
                if top.is_object:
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
                if (
                    pos + 4 > n
                    or ptr[unsafe_offset=pos + 1] != Byte(ord("r"))
                    or ptr[unsafe_offset=pos + 2] != Byte(ord("u"))
                    or ptr[unsafe_offset=pos + 3] != Byte(ord("e"))
                ):
                    return .Err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'true'."
                        )
                    )
            else:
                if pos + 4 > n:
                    return .Err(
                        _make_parse_error(
                            data, pos, "Truncated 'true' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.Boolean,
                    flags=NodeFlags.BOOL_TRUE,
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
                if top.is_object:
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
                if (
                    pos + 5 > n
                    or ptr[unsafe_offset=pos + 1] != Byte(ord("a"))
                    or ptr[unsafe_offset=pos + 2] != Byte(ord("l"))
                    or ptr[unsafe_offset=pos + 3] != Byte(ord("s"))
                    or ptr[unsafe_offset=pos + 4] != Byte(ord("e"))
                ):
                    return .Err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'false'."
                        )
                    )
            else:
                if pos + 5 > n:
                    return .Err(
                        _make_parse_error(
                            data, pos, "Truncated 'false' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.Boolean,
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
                if top.is_object:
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
                if (
                    pos + 4 > n
                    or ptr[unsafe_offset=pos + 1] != Byte(ord("u"))
                    or ptr[unsafe_offset=pos + 2] != Byte(ord("l"))
                    or ptr[unsafe_offset=pos + 3] != Byte(ord("l"))
                ):
                    return .Err(
                        _make_parse_error(
                            data, pos, "Invalid literal; expected 'null'."
                        )
                    )
            else:
                if pos + 4 > n:
                    return .Err(
                        _make_parse_error(
                            data, pos, "Truncated 'null' literal."
                        )
                    )
            nodes.append(
                Node(
                    kind=NodeKind.Null,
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
                if top.is_object:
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

        elif b == Byte(ord("-")) or (
            b >= Byte(ord("0")) and b <= Byte(ord("9"))
        ):
            var is_float = False
            var err_pos = 0
            var end_pos = scan_number[strict](ptr, pos, n, is_float, err_pos)
            if end_pos < 0:
                return .Err(
                    _make_parse_error(data, err_pos, "Malformed JSON number.")
                )
            nodes.append(
                Node(
                    kind=NodeKind.Float if is_float else NodeKind.Integer,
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
                if top.is_object:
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
            return .Err(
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
                return .Err(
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
                        return .Err(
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
                        return .Err(
                            _make_parse_error(
                                data,
                                err_pos,
                                "Unterminated or invalid object key string.",
                            )
                        )
                    var ks = pos + 1
                    var kl = close_q - ks
                    var kfirst = ptr[unsafe_offset=ks] if kl > 0 else Byte(0)
                    pending_key = KeySeg(
                        UInt32(ks), UInt32(kl), kfirst, has_esc
                    )
                    has_pending_key = True
                    pos = skip_ws(ptr, close_q + 1, n)
                    if pos >= n or ptr[unsafe_offset=pos] != Byte(ord(":")):
                        return .Err(
                            _make_parse_error(
                                data, pos, "Expected ':' after object key."
                            )
                        )
                    pos = skip_ws(ptr, pos + 1, n)
                    if pos >= n:
                        return .Err(
                            _make_parse_error(
                                data, pos, "Unexpected end of input after ':'."
                            )
                        )
                    break
                elif sep == Byte(ord("}")):
                    _ = stack.pop()
                    pos += 1
                else:
                    return .Err(
                        _make_parse_error(
                            data, pos, "Expected ',' or '}' in JSON object."
                        )
                    )
            else:
                if sep == Byte(ord(",")):
                    pos = skip_ws(ptr, pos + 1, n)
                    if pos >= n:
                        return .Err(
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
                    return .Err(
                        _make_parse_error(
                            data, pos, "Expected ',' or ']' in JSON array."
                        )
                    )

        if len(stack) == 0:
            break

    comptime if strict:
        pos = skip_ws(ptr, pos, n)
        if pos != n:
            return .Err(
                _make_parse_error(
                    data, pos, "Unexpected trailing content in JSON."
                )
            )

    return .Ok(_ParsedTape(nodes^, key_index^, array_slots^, 0))
