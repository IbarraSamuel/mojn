"""On-Demand Stage-1 JSON cursor and RFC 6901 JSON Pointer fast-skip API.

Builds only the 64-byte SIMD Stage-1 structural index (`build_stage1_index`)
with zero flat-tape `Node` allocation and zero `KeyIndex` hashing. Unused
subtrees are skipped in O(tokens) via an O(1)-stack bitset bracket matcher
without decoding skipped strings, numbers, or whitespace.

On-Demand validation semantics:
- Skipped subtrees are structurally bracket-balanced (`{}` / `[]` mismatch and
  `max_depth` are rejected), while scalar syntax inside skipped subtrees is
  deferred (matching simdjson On-Demand).
- `find_field` matches the first occurrence of a key in an object.
- For full RFC 8259 validation of an entire untrusted document (including
  unvisited subtrees), use `parse_json[Mode.strict]` or `from_json`.

Credits:
- On-Demand Stage-1 streaming cursor & fast-skip design inspired by
  John Keiser & Daniel Lemire (2024), "On-Demand JSON: A Better Way to Parse
  Documents?" (Software: Practice and Experience, arXiv:2312.17149,
  https://github.com/simdjson/simdjson, Apache-2.0).
- RFC 6901 JSON Pointer syntax & `~0`/`~1` unescaping per IETF RFC 6901.
"""

from std.collections import Array, ImmSpan, List, Span
from std.memory import ImmPointer, Pointer

from ..error import JsonError
from ..limits import DEFAULT_MAX_DEPTH, ParseLimits
from ..mode import Mode
from ..padded import PaddedJson
from ..result import Result
from .decode import decode_int64, decode_string, decode_uint64
from .fast_float import parse_float64_at
from .key_index import _bytes_equal
from .lexer import is_valid_utf8_fast, is_ws, scan_number
from .node import NodeFlags
from .reader import (
    _make_parse_error,
    _match_false,
    _match_null,
    _match_true,
    _string_has_escape_indexed,
    _validate_string_escapes,
)
from .stage1 import build_stage1_index, build_stage1_into

comptime _CURSOR_STACK_BITS: Int = 512


@inline(.always)
def _cursor_skip_container(
    data: ImmSpan[Byte, _],
    positions: ImmSpan[UInt32, _],
    start_ti: Int,
    open_byte: Byte,
    max_depth: Int,
) raises JsonError -> Int:
    """Skip tokens until the container opened by `open_byte` (`{` or `[`) closes.

    Validates exact `{}`/`[]` nesting via a 64-byte inline stack bitset (zero
    heap allocations up to depth 512, spilling to `List[UInt64]` only when
    `max_depth > 512`) and enforces `max_depth`.
    """
    var n_toks = len(positions)
    var ptr = data.unsafe_ptr()
    var pos_ptr = positions.unsafe_ptr()
    var limit = max_depth if max_depth > 0 else DEFAULT_MAX_DEPTH

    var bits = Array[UInt64, 8](fill=UInt64(0))
    var overflow = List[UInt64]()
    if open_byte == Byte(ord("{")):
        bits[0] = UInt64(1)
    var depth = 1
    var ti = start_ti

    while ti < n_toks and depth > 0:
        var tok_pos = Int(pos_ptr[unsafe_offset=ti])
        var c = ptr[unsafe_offset=tok_pos]
        if c == Byte(ord('"')):
            if ti + 1 >= n_toks:
                raise _make_parse_error(
                    data, tok_pos, "Unterminated JSON string."
                )
            ti += 2
            continue
        if c == Byte(ord("{")) or c == Byte(ord("[")):
            if depth >= limit:
                raise _make_parse_error(
                    data, tok_pos, "Maximum nesting depth exceeded.", .max_depth
                )
            var is_obj = c == Byte(ord("{"))
            if depth < _CURSOR_STACK_BITS:
                var word_idx = depth >> 6
                var mask = UInt64(1) << UInt64(depth & 63)
                if is_obj:
                    bits[word_idx] |= mask
                else:
                    bits[word_idx] &= ~mask
            else:
                var ov_bit = depth - _CURSOR_STACK_BITS
                var ov_word = ov_bit >> 6
                while len(overflow) <= ov_word:
                    overflow.append(UInt64(0))
                var mask = UInt64(1) << UInt64(ov_bit & 63)
                if is_obj:
                    overflow[ov_word] |= mask
                else:
                    overflow[ov_word] &= ~mask
            depth += 1
        elif c == Byte(ord("}")) or c == Byte(ord("]")):
            var idx = depth - 1
            var expected_obj: Bool
            if idx < _CURSOR_STACK_BITS:
                expected_obj = (
                    (bits[idx >> 6] >> UInt64(idx & 63)) & UInt64(1)
                ) != 0
            else:
                var ov_bit = idx - _CURSOR_STACK_BITS
                expected_obj = (
                    (overflow[ov_bit >> 6] >> UInt64(ov_bit & 63)) & UInt64(1)
                ) != 0
            var is_close_obj = c == Byte(ord("}"))
            if is_close_obj != expected_obj:
                raise _make_parse_error(
                    data,
                    tok_pos,
                    "Mismatched closing bracket while skipping JSON container.",
                )
            depth -= 1
        ti += 1

    if depth != 0:
        raise _make_parse_error(
            data, len(data), "Unclosed JSON container while skipping value."
        )
    return ti


@inline(.always)
def _unescape_pointer_segment(seg: StringSpan) raises JsonError -> String:
    """Decode RFC 6901 JSON Pointer escapes (`~1` -> `/`, `~0` -> `~`)."""
    var raw = seg.as_bytes()
    var n = len(raw)
    var ptr = raw.unsafe_ptr()
    var buf = List[Byte](capacity=n)
    var i = 0
    while i < n:
        var b = ptr[unsafe_offset=i]
        if b == Byte(ord("~")):
            if i + 1 >= n:
                raise JsonError.invalid_pointer(
                    "Invalid RFC 6901 JSON Pointer: trailing '~' escape."
                )
            var nxt = ptr[unsafe_offset=i + 1]
            if nxt == Byte(ord("1")):
                buf.append(Byte(ord("/")))
            elif nxt == Byte(ord("0")):
                buf.append(Byte(ord("~")))
            else:
                raise JsonError.invalid_pointer(
                    "Invalid RFC 6901 JSON Pointer: expected '~0' or '~1'."
                )
            i += 2
        else:
            buf.append(b)
            i += 1
    return String(unsafe_from_utf8=Span(buf))


@inline(.always)
def _segment_has_tilde(seg: StringSpan) -> Bool:
    return "~" in seg


@inline(.always)
def _parse_pointer_index(seg: StringSpan) -> Int:
    """Parse an RFC 6901 array index (non-negative decimal, no leading zeros).
    """
    var raw = seg.as_bytes()
    var n = len(raw)
    if n == 0:
        return -1
    var ptr = raw.unsafe_ptr()
    var b0 = ptr[unsafe_offset=0]
    if b0 == Byte(ord("0")):
        return 0 if n == 1 else -1
    var acc = 0
    for i in range(n):
        var d = Int(ptr[unsafe_offset=i]) - ord("0")
        if d < 0 or d > 9:
            return -1
        if acc > (Int.max - d) // 10:
            return -1
        acc = acc * 10 + d
    return acc


struct JsonCursor[origin: ImmOrigin, mode: Mode = Mode.strict](Movable):
    """On-Demand cursor over a Stage-1 structural index.

    Provides zero-tape O(depth) subtree skipping, streaming object/array
    traversal, RFC 6901 JSON Pointer navigation (`at_pointer`), and typed
    scalar readers with zero-copy `StringSpan` extraction.
    """

    var _data: ImmSpan[Byte, Self.origin]
    var _positions: List[UInt32]
    var _backslashes: List[UInt32]
    var _ti: Int
    var _bs_cursor: Int
    var _max_depth: Int

    def __init__(
        out self,
        data: ImmSpan[Byte, Self.origin],
        var positions: List[UInt32],
        var backslashes: List[UInt32],
        ti: Int = 0,
        max_depth: Int = DEFAULT_MAX_DEPTH,
    ) __accesses(none Self.origin):
        self._data = data
        self._positions = positions^
        self._backslashes = backslashes^
        self._ti = ti
        self._bs_cursor = 0
        self._max_depth = max_depth if max_depth > 0 else DEFAULT_MAX_DEPTH

    @inline(.always)
    def save(self) -> Int __accesses(none Self.origin):
        """Save the current cursor token position for later `restore()`."""
        return self._ti

    @inline(.always)
    def restore(mut self, mark: Int) __accesses(none Self.origin):
        """Restore the cursor to a previously saved token position."""
        if mark < self._ti:
            self._bs_cursor = 0
        self._ti = mark

    @inline(.always)
    def at_end(self) -> Bool __accesses(none Self.origin):
        """Return `True` if the cursor has consumed all structural tokens."""
        return self._ti >= len(self._positions)

    @inline(.always)
    def _tok_pos(self, idx: Int) -> Int:
        return Int(self._positions.unsafe_ptr()[unsafe_offset=idx])

    @inline(.always)
    def peek_byte(self) raises JsonError -> Byte:
        """Return the first byte of the current JSON value."""
        if self._ti >= len(self._positions):
            raise JsonError.syntax("Unexpected end of JSON input in cursor.")
        return self._data.unsafe_ptr()[unsafe_offset=self._tok_pos(self._ti)]

    @inline(.always)
    def is_object(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord("{"))

    @inline(.always)
    def is_array(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord("["))

    @inline(.always)
    def is_string(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord('"'))

    @inline(.always)
    def is_bool(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        var b = self._data.unsafe_ptr()[unsafe_offset=self._tok_pos(self._ti)]
        return b == Byte(ord("t")) or b == Byte(ord("f"))

    @inline(.always)
    def is_null(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord("n"))

    @inline(.always)
    def is_number(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        var b = self._data.unsafe_ptr()[unsafe_offset=self._tok_pos(self._ti)]
        return b == Byte(ord("-")) or (b - Byte(ord("0"))) <= 9

    @inline(.always)
    def _has_escape(mut self, open_q: Int, close_q: Int) -> Bool:
        var bs_len = len(self._backslashes)
        if bs_len == 0:
            return False
        return _string_has_escape_indexed(
            UInt32(open_q),
            UInt32(close_q),
            self._backslashes.unsafe_ptr(),
            bs_len,
            self._bs_cursor,
        )

    @inline(.always)
    def skip_value(mut self) raises JsonError:
        """Skip the current JSON value in O(tokens), checking bracket balance and `max_depth`.
        """
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax(
                "Unexpected end of JSON input while skipping value."
            )
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var b = ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])]
        if b == Byte(ord('"')):
            if self._ti + 1 >= n_toks:
                raise JsonError.syntax("Unterminated JSON string.")
            self._ti += 2
            return
        if b == Byte(ord("{")) or b == Byte(ord("[")):
            self._ti = _cursor_skip_container(
                self._data,
                ImmSpan(
                    unsafe_ptr=self._positions.unsafe_ptr().unsafe_mut_cast[
                        False
                    ](),
                    length=n_toks,
                ),
                self._ti + 1,
                b,
                self._max_depth,
            )
            return
        # Scalar literal or number occupies a single structural token.
        self._ti += 1

    @inline(.always)
    def skip_rest_of_object(mut self) raises JsonError:
        """Skip any remaining fields of the current open object and consume its closing `}`.
        """
        self._ti = _cursor_skip_container(
            self._data,
            ImmSpan(
                unsafe_ptr=self._positions.unsafe_ptr().unsafe_mut_cast[
                    False
                ](),
                length=len(self._positions),
            ),
            self._ti,
            Byte(ord("{")),
            self._max_depth,
        )

    @inline(.always)
    def skip_rest_of_array(mut self) raises JsonError:
        """Skip any remaining elements of the current open array and consume its closing `]`.
        """
        self._ti = _cursor_skip_container(
            self._data,
            ImmSpan(
                unsafe_ptr=self._positions.unsafe_ptr().unsafe_mut_cast[
                    False
                ](),
                length=len(self._positions),
            ),
            self._ti,
            Byte(ord("[")),
            self._max_depth,
        )

    @inline(.always)
    def enter_object(mut self) raises JsonError -> Bool:
        """Consume `{`. Returns `False` (consuming `}`) if empty, else `True` at first key.
        """
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected '{' to enter JSON object.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] != Byte(
            ord("{")
        ):
            raise JsonError.syntax("Expected '{' to enter JSON object.")
        self._ti += 1
        if self._ti >= n_toks:
            raise JsonError.syntax("Unexpected end of JSON object.")
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] == Byte(
            ord("}")
        ):
            self._ti += 1
            return False
        return True

    @inline(.always)
    def next_object_field(mut self) raises JsonError -> Bool:
        """Consume `,` (return `True` at next key) or `}` (return `False`)."""
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax(
                "Unexpected end of JSON object; expected ',' or '}'."
            )
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var sep = ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])]
        if sep == Byte(ord(",")):
            self._ti += 1
            return True
        if sep == Byte(ord("}")):
            self._ti += 1
            return False
        raise JsonError.syntax("Expected ',' or '}' in JSON object.")

    @inline(.always)
    def enter_array(mut self) raises JsonError -> Bool:
        """Consume `[`. Returns `False` (consuming `]`) if empty, else `True` at element 0.
        """
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected '[' to enter JSON array.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] != Byte(
            ord("[")
        ):
            raise JsonError.syntax("Expected '[' to enter JSON array.")
        self._ti += 1
        if self._ti >= n_toks:
            raise JsonError.syntax("Unexpected end of JSON array.")
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] == Byte(
            ord("]")
        ):
            self._ti += 1
            return False
        return True

    @inline(.always)
    def next_array_element(mut self) raises JsonError -> Bool:
        """Consume `,` (return `True` at next element) or `]` (return `False`).
        """
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax(
                "Unexpected end of JSON array; expected ',' or ']'."
            )
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var sep = ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])]
        if sep == Byte(ord(",")):
            self._ti += 1
            return True
        if sep == Byte(ord("]")):
            self._ti += 1
            return False
        raise JsonError.syntax("Expected ',' or ']' in JSON array.")

    @inline(.always)
    def _read_raw_key_and_colon(
        mut self,
    ) raises JsonError -> Tuple[Int, Int, Bool]:
        """Consume `"key"` and `:`, returning `(content_start, content_len, has_escape)`.
        """
        var n_toks = len(self._positions)
        if self._ti + 2 >= n_toks:
            raise JsonError.syntax("Expected JSON object key and ':'.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var open_q = Int(pos_ptr[unsafe_offset=self._ti])
        var close_q = Int(pos_ptr[unsafe_offset=self._ti + 1])
        if ptr[unsafe_offset=open_q] != Byte(ord('"')) or ptr[
            unsafe_offset=close_q
        ] != Byte(ord('"')):
            raise JsonError.syntax("Expected quoted string key in JSON object.")
        var colon_p = Int(pos_ptr[unsafe_offset=self._ti + 2])
        if ptr[unsafe_offset=colon_p] != Byte(ord(":")):
            raise JsonError.syntax("Expected ':' after JSON object key.")
        var has_esc = self._has_escape(open_q, close_q)
        comptime if Self.mode != Mode.trusted:
            if has_esc:
                var err_pos = 0
                if not _validate_string_escapes(
                    ptr, open_q + 1, close_q, err_pos
                ):
                    raise JsonError.syntax(
                        "Invalid escape sequence in JSON object key."
                    )
        self._ti += 3
        return (open_q + 1, close_q - (open_q + 1), has_esc)

    @inline(.always)
    def read_key_span(mut self) raises JsonError -> StringSpan[Self.origin]:
        """Consume an unescaped object key + `:` and return a zero-copy `StringSpan`.

        Raises if the key contains JSON escape sequences.
        """
        var ks, kl, has_esc = self._read_raw_key_and_colon()
        if has_esc:
            raise JsonError.syntax(
                "Cannot borrow zero-copy StringSpan from escaped JSON key."
            )
        return StringSpan(unsafe_from_utf8=self._data[ks : ks + kl])

    @inline(.always)
    def read_key(mut self) raises JsonError -> String:
        """Consume an object key + `:` and return its decoded `String`."""
        var ks, kl, has_esc = self._read_raw_key_and_colon()
        if not has_esc:
            return String(StringSpan(unsafe_from_utf8=self._data[ks : ks + kl]))
        return decode_string(
            self._data[ks : ks + kl], NodeFlags.has_escape
        ).take()

    def find_field(mut self, key: StringSpan) raises JsonError -> Bool:
        """Search the current JSON object for `key`, fast-skipping non-matching values.

        If found, leaves the cursor directly on the field's value and returns `True`.
        Callers that want to resume enclosing containers after reading the value can
        call `skip_rest_of_object()`. If not found, consumes the closing `}` and
        returns `False`.
        """
        if not self.enter_object():
            return False
        var key_bytes = key.as_bytes()
        var klen = len(key_bytes)
        var kptr = key_bytes.unsafe_ptr()
        var ptr = self._data.unsafe_ptr()

        while True:
            var ks, kl, has_esc = self._read_raw_key_and_colon()
            var hit = False
            if not has_esc:
                if kl == klen and _bytes_equal(
                    ptr.unsafe_offset(ks), kptr, klen
                ):
                    hit = True
            else:
                var decoded = decode_string(
                    self._data[ks : ks + kl], NodeFlags.has_escape
                ).take()
                if decoded.as_bytes() == key_bytes:
                    hit = True
            if hit:
                return True
            self.skip_value()
            if not self.next_object_field():
                return False

    def at_index(mut self, index: Int) raises JsonError -> Bool:
        """Position the cursor on element `index` of the current JSON array.

        Fast-skips elements `0..index-1`. Returns `False` (consuming `]`) if out of bounds.
        """
        if index < 0:
            return False
        if not self.enter_array():
            return False
        var i = 0
        while i < index:
            self.skip_value()
            if not self.next_array_element():
                return False
            i += 1
        return True

    def at_pointer(mut self, pointer: StringSpan) raises JsonError -> Bool:
        """Navigate directly to an RFC 6901 JSON Pointer (e.g. `"/statuses/0/user/screen_name"`).

        Skips every non-matching branch in O(tokens) without building a tape.
        Returns `True` with the cursor positioned on the target value, or `False` if
        any path segment is missing.
        """
        var raw = pointer.as_bytes()
        var n = len(raw)
        if n == 0:
            return True
        var pptr = raw.unsafe_ptr()
        if pptr[unsafe_offset=0] != Byte(ord("/")):
            raise JsonError.invalid_pointer(
                "Invalid RFC 6901 JSON Pointer: non-empty pointer must start"
                " with '/'."
            )

        var pos = 1
        var depth = 0
        while True:
            depth += 1
            if depth > self._max_depth:
                raise JsonError.max_depth(
                    "JSON Pointer nesting depth exceeds max_depth limit."
                )
            var seg_start = pos
            while pos < n and pptr[unsafe_offset=pos] != Byte(ord("/")):
                pos += 1
            var seg = StringSpan(unsafe_from_utf8=raw[seg_start:pos])

            if self.is_object():
                if _segment_has_tilde(seg):
                    var decoded = _unescape_pointer_segment(seg)
                    if not self.find_field(decoded):
                        return False
                else:
                    if not self.find_field(seg):
                        return False
            elif self.is_array():
                var idx = _parse_pointer_index(seg)
                if idx < 0 or not self.at_index(idx):
                    return False
            else:
                return False

            if pos >= n:
                return True
            pos += 1  # consume '/'

    @inline(.always)
    def read_string_span(mut self) raises JsonError -> StringSpan[Self.origin]:
        """Read an unescaped JSON string as a zero-copy `StringSpan` and advance cursor.
        """
        var n_toks = len(self._positions)
        if self._ti + 1 >= n_toks:
            raise JsonError.syntax("Expected JSON string.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var open_q = Int(pos_ptr[unsafe_offset=self._ti])
        var close_q = Int(pos_ptr[unsafe_offset=self._ti + 1])
        if ptr[unsafe_offset=open_q] != Byte(ord('"')) or ptr[
            unsafe_offset=close_q
        ] != Byte(ord('"')):
            raise JsonError.syntax("Expected JSON string.")
        if self._has_escape(open_q, close_q):
            raise JsonError.syntax(
                "Cannot borrow zero-copy StringSpan from escaped JSON string."
            )
        self._ti += 2
        return StringSpan(unsafe_from_utf8=self._data[open_q + 1 : close_q])

    @inline(.always)
    def read_string(mut self) raises JsonError -> String:
        """Read a JSON string (decoding escapes if present) and advance cursor.
        """
        var n_toks = len(self._positions)
        if self._ti + 1 >= n_toks:
            raise JsonError.syntax("Expected JSON string.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var open_q = Int(pos_ptr[unsafe_offset=self._ti])
        var close_q = Int(pos_ptr[unsafe_offset=self._ti + 1])
        if ptr[unsafe_offset=open_q] != Byte(ord('"')) or ptr[
            unsafe_offset=close_q
        ] != Byte(ord('"')):
            raise JsonError.syntax("Expected JSON string.")
        var has_esc = self._has_escape(open_q, close_q)
        comptime if Self.mode != Mode.trusted:
            if has_esc:
                var err_pos = 0
                if not _validate_string_escapes(
                    ptr, open_q + 1, close_q, err_pos
                ):
                    raise JsonError.syntax(
                        "Invalid escape sequence in JSON string."
                    )
        self._ti += 2
        if not has_esc:
            return String(
                StringSpan(unsafe_from_utf8=self._data[open_q + 1 : close_q])
            )
        return decode_string(
            self._data[open_q + 1 : close_q], NodeFlags.has_escape
        ).take()

    @inline(.always)
    def read_bool(mut self) raises JsonError -> Bool:
        """Read a JSON boolean (`true` / `false`) and advance cursor."""
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON boolean.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        var b = ptr[unsafe_offset=pos]
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        if b == Byte(ord("t")):
            comptime if Self.mode != Mode.trusted:
                if not _match_true(ptr, pos, n) or (
                    pos + 4 != next_p
                    and (
                        pos + 4 > next_p
                        or not is_ws(ptr[unsafe_offset=pos + 4])
                    )
                ):
                    raise JsonError.syntax("Invalid JSON boolean literal.")
            return True
        if b == Byte(ord("f")):
            comptime if Self.mode != Mode.trusted:
                if not _match_false(ptr, pos, n) or (
                    pos + 5 != next_p
                    and (
                        pos + 5 > next_p
                        or not is_ws(ptr[unsafe_offset=pos + 5])
                    )
                ):
                    raise JsonError.syntax("Invalid JSON boolean literal.")
            return False
        raise JsonError.syntax("Expected JSON boolean.")

    @inline(.always)
    def read_null(mut self) raises JsonError:
        """Consume a JSON `null` literal and advance cursor."""
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON null.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        if ptr[unsafe_offset=pos] != Byte(ord("n")):
            raise JsonError.syntax("Expected JSON null.")
        self._ti += 1
        comptime if Self.mode != Mode.trusted:
            var next_p = (
                Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
            )
            if not _match_null(ptr, pos, n) or (
                pos + 4 != next_p
                and (pos + 4 > next_p or not is_ws(ptr[unsafe_offset=pos + 4]))
            ):
                raise JsonError.syntax("Invalid JSON null literal.")

    @inline(.always)
    def read_int64(mut self) raises JsonError -> Int64:
        """Read a JSON signed 64-bit integer and advance cursor."""
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON integer.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var is_float = False
        var err_pos = 0
        var end_pos = scan_number[Self.mode != Mode.trusted](
            ptr, pos, n, is_float, err_pos
        )
        if end_pos < 0 or is_float:
            raise JsonError.syntax("Expected JSON integer.")
        comptime if Self.mode != Mode.trusted:
            if end_pos != next_p and (
                end_pos > next_p or not is_ws(ptr[unsafe_offset=end_pos])
            ):
                raise JsonError.syntax("Malformed JSON integer.")
        return decode_int64(self._data[pos:end_pos]).take()

    @inline(.always)
    def read_uint64(mut self) raises JsonError -> UInt64:
        """Read a JSON unsigned 64-bit integer and advance cursor."""
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON unsigned integer.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var is_float = False
        var err_pos = 0
        var end_pos = scan_number[Self.mode != Mode.trusted](
            ptr, pos, n, is_float, err_pos
        )
        if end_pos < 0 or is_float:
            raise JsonError.syntax("Expected JSON unsigned integer.")
        comptime if Self.mode != Mode.trusted:
            if end_pos != next_p and (
                end_pos > next_p or not is_ws(ptr[unsafe_offset=end_pos])
            ):
                raise JsonError.syntax("Malformed JSON unsigned integer.")
        return decode_uint64(self._data[pos:end_pos]).take()

    @inline(.always)
    def read_float64(mut self) raises JsonError -> Float64:
        """Read a JSON floating-point number (Eisel-Lemire fast path) and advance cursor.
        """
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON number.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var val, end_pos, ok = parse_float64_at(ptr, pos, n)
        if not ok:
            raise JsonError.syntax("Malformed JSON float.")
        comptime if Self.mode != Mode.trusted:
            if end_pos != next_p and (
                end_pos > next_p or not is_ws(ptr[unsafe_offset=end_pos])
            ):
                raise JsonError.syntax("Malformed JSON float.")
        return val

    def raw_span(mut self) raises JsonError -> ImmSpan[Byte, Self.origin]:
        """Return the raw JSON byte slice of the current value and advance past it.
        """
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Unexpected end of JSON input.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var start_pos = Int(pos_ptr[unsafe_offset=self._ti])
        var b = ptr[unsafe_offset=start_pos]
        if b == Byte(ord('"')):
            if self._ti + 1 >= n_toks:
                raise JsonError.syntax("Unterminated JSON string.")
            var end_q = Int(pos_ptr[unsafe_offset=self._ti + 1]) + 1
            self._ti += 2
            return self._data[start_pos:end_q]
        if b == Byte(ord("{")) or b == Byte(ord("[")):
            self.skip_value()
            var end_c = self._tok_pos(self._ti - 1) + 1
            return self._data[start_pos:end_c]
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var end_s = next_p
        while end_s > start_pos and is_ws(ptr[unsafe_offset=end_s - 1]):
            end_s -= 1
        return self._data[start_pos:end_s]


def try_open_cursor[
    mode: Mode = .strict
](
    data: ImmSpan[Byte, _],
    *,
    limits: ParseLimits = ParseLimits(),
) -> Result[
    JsonCursor[data.origin, mode]
]:
    """Build a Stage-1 structural index and return an On-Demand `JsonCursor`.

    See module docs for On-Demand validation semantics (`skip_value` validates
    container bracket matching and `limits.max_depth`, while scalar validation
    inside skipped subtrees is deferred).
    """
    var n = len(data)
    var max_bytes = limits.effective_max_bytes()
    if n > max_bytes:
        return .err(
            JsonError.limit_exceeded(
                t"JSON input size {n} exceeds limit of {max_bytes} bytes."
            )
        )
    comptime strict = mode != Mode.trusted
    var max_tokens = limits.effective_stage1_max_tokens()
    var s1 = build_stage1_index[
        check_ctrl=strict, track_backslashes=True, validate_utf8=strict
    ](data.unsafe_ptr(), n, max_tokens=max_tokens)
    if s1.token_limit_exceeded:
        return .err(
            JsonError.limit_exceeded(
                t"JSON structural token limit exceeded for"
                t" max_nodes={limits.max_nodes}."
            )
        )
    if s1.unclosed_string:
        return .err(
            _make_parse_error(
                data, n, "JSON cursor error: unterminated string."
            )
        )
    comptime if strict:
        if s1.has_string_ctrl:
            return .err(
                _make_parse_error(
                    data,
                    s1.string_ctrl_offset,
                    "JSON cursor error: unescaped control character.",
                )
            )
        if not s1.utf8_valid:
            return .err(
                JsonError.invalid_utf8(
                    "JSON cursor error: input is not valid UTF-8."
                )
            )
    if len(s1.positions) == 0:
        return .err(
            _make_parse_error(data, 0, "JSON cursor error: empty input.")
        )
    var positions, backslashes = s1^.into_parts()
    return .ok(
        JsonCursor[data.origin, mode](
            data, positions^, backslashes^, 0, limits.effective_max_depth()
        )
    )


def try_open_cursor[
    mode: Mode = Mode.strict
](
    src: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
) -> Result[
    JsonCursor[src.origin, mode]
]:
    """Build a Stage-1 structural index from a `StringSpan` and return a `JsonCursor`.
    """
    return try_open_cursor[mode](src.as_bytes(), limits=limits)


@inline(.always)
def open_cursor[
    mode: Mode = .strict
](
    data: ImmSpan[Byte, _],
    *,
    limits: ParseLimits = ParseLimits(),
) raises JsonError -> JsonCursor[data.origin, mode]:
    """Open an On-Demand Stage-1 `JsonCursor` over UTF-8 JSON bytes."""
    return try_open_cursor[mode](data, limits=limits).take()


@inline(.always)
def open_cursor[
    mode: Mode = .strict
](
    src: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
) raises JsonError -> JsonCursor[src.origin, mode]:
    """Open an On-Demand Stage-1 `JsonCursor` over a JSON `StringSpan`."""
    return try_open_cursor[mode](src.as_bytes(), limits=limits).take()


def query_pointer[
    mode: Mode = .strict
](
    data: ImmSpan[Byte, _],
    pointer: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
) raises JsonError -> JsonCursor[data.origin, mode]:
    """Open a `JsonCursor` and position it directly at the RFC 6901 `pointer`.

    Raises if the JSON is malformed or the pointer path does not exist.
    """
    var cur = open_cursor[mode](data, limits=limits)
    if not cur.at_pointer(pointer):
        raise JsonError.pointer_not_found(
            t"JSON Pointer path not found: '{pointer}'."
        )
    return cur^


def query_pointer[
    mode: Mode = .strict
](
    src: StringSpan,
    pointer: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
) raises JsonError -> JsonCursor[src.origin, mode]:
    """Open a `JsonCursor` over `src` and position it directly at `pointer`."""
    return query_pointer[mode](src.as_bytes(), pointer, limits=limits)


def try_query_pointer[
    mode: Mode = .strict
](
    data: ImmSpan[Byte, _],
    pointer: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
) -> Result[JsonCursor[data.origin, mode]]:
    """Non-raising `query_pointer` returning `Result[JsonCursor]`."""
    try:
        return .ok(query_pointer[mode](data, pointer, limits=limits))
    except err:
        return .err(err^)


def try_query_pointer[
    mode: Mode = Mode.strict
](
    src: StringSpan,
    pointer: StringSpan,
    *,
    limits: ParseLimits = ParseLimits(),
) -> Result[JsonCursor[src.origin, mode]]:
    """Non-raising `query_pointer` over `StringSpan` returning `Result[JsonCursor]`.
    """
    return try_query_pointer[mode](src.as_bytes(), pointer, limits=limits)


# --- Zero-Allocation Reusable `CursorParser` & Borrowed `CursorView` ---


struct CursorView[
    data_origin: ImmOrigin,
    idx_origin: ImmOrigin,
    mode: Mode = .strict,
](Copyable):
    """Non-owning On-Demand cursor borrowing Stage-1 index buffers from `CursorParser`.

    Zero heap allocations per query in steady state.
    """

    var _data: ImmSpan[Byte, Self.data_origin]
    var _positions: ImmSpan[UInt32, Self.idx_origin]
    var _backslashes: ImmSpan[UInt32, Self.idx_origin]
    var _ti: Int
    var _bs_cursor: Int
    var _max_depth: Int

    @inline(.always)
    def __init__(
        out self,
        data: ImmSpan[Byte, Self.data_origin],
        positions: ImmSpan[UInt32, Self.idx_origin],
        backslashes: ImmSpan[UInt32, Self.idx_origin],
        ti: Int = 0,
        max_depth: Int = DEFAULT_MAX_DEPTH,
    ) __accesses(none Self.data_origin, none Self.idx_origin):
        self._data = data
        self._positions = positions
        self._backslashes = backslashes
        self._ti = ti
        self._bs_cursor = 0
        self._max_depth = max_depth if max_depth > 0 else DEFAULT_MAX_DEPTH

    @inline(.always)
    def save(
        self,
    ) -> Int __accesses(none Self.data_origin, none Self.idx_origin):
        return self._ti

    @inline(.always)
    def restore(
        mut self, mark: Int
    ) __accesses(none Self.data_origin, none Self.idx_origin):
        if mark < self._ti:
            self._bs_cursor = 0
        self._ti = mark

    @inline(.always)
    def at_end(self) -> Bool __accesses(none Self.data_origin):
        return self._ti >= len(self._positions)

    @inline(.always)
    def _tok_pos(self, idx: Int) -> Int:
        return Int(self._positions.unsafe_ptr()[unsafe_offset=idx])

    @inline(.always)
    def peek_byte(self) raises JsonError -> Byte:
        if self._ti >= len(self._positions):
            raise JsonError.syntax("Unexpected end of JSON input in cursor.")
        return self._data.unsafe_ptr()[unsafe_offset=self._tok_pos(self._ti)]

    @inline(.always)
    def is_object(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord("{"))

    @inline(.always)
    def is_array(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord("["))

    @inline(.always)
    def is_string(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord('"'))

    @inline(.always)
    def is_bool(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        var b = self._data.unsafe_ptr()[unsafe_offset=self._tok_pos(self._ti)]
        return b == Byte(ord("t")) or b == Byte(ord("f"))

    @inline(.always)
    def is_null(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        return self._data.unsafe_ptr()[
            unsafe_offset=self._tok_pos(self._ti)
        ] == Byte(ord("n"))

    @inline(.always)
    def is_number(self) -> Bool:
        if self._ti >= len(self._positions):
            return False
        var b = self._data.unsafe_ptr()[unsafe_offset=self._tok_pos(self._ti)]
        return b == Byte(ord("-")) or (b - Byte(ord("0"))) <= 9

    @inline(.always)
    def _has_escape(mut self, open_q: Int, close_q: Int) -> Bool:
        var bs_len = len(self._backslashes)
        if bs_len == 0:
            return False
        return _string_has_escape_indexed(
            UInt32(open_q),
            UInt32(close_q),
            self._backslashes.unsafe_ptr(),
            bs_len,
            self._bs_cursor,
        )

    @inline(.always)
    def skip_value(mut self) raises JsonError:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax(
                "Unexpected end of JSON input while skipping value."
            )
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var b = ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])]
        if b == Byte(ord('"')):
            if self._ti + 1 >= n_toks:
                raise JsonError.syntax("Unterminated JSON string.")
            self._ti += 2
            return
        if b == Byte(ord("{")) or b == Byte(ord("[")):
            self._ti = _cursor_skip_container(
                self._data,
                self._positions,
                self._ti + 1,
                b,
                self._max_depth,
            )
            return
        self._ti += 1

    @inline(.always)
    def skip_rest_of_object(mut self) raises JsonError:
        self._ti = _cursor_skip_container(
            self._data,
            self._positions,
            self._ti,
            Byte(ord("{")),
            self._max_depth,
        )

    @inline(.always)
    def skip_rest_of_array(mut self) raises JsonError:
        self._ti = _cursor_skip_container(
            self._data,
            self._positions,
            self._ti,
            Byte(ord("[")),
            self._max_depth,
        )

    @inline(.always)
    def enter_object(mut self) raises JsonError -> Bool:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected '{' to enter JSON object.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] != Byte(
            ord("{")
        ):
            raise JsonError.syntax("Expected '{' to enter JSON object.")
        self._ti += 1
        if self._ti >= n_toks:
            raise JsonError.syntax("Unexpected end of JSON object.")
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] == Byte(
            ord("}")
        ):
            self._ti += 1
            return False
        return True

    @inline(.always)
    def next_object_field(mut self) raises JsonError -> Bool:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax(
                "Unexpected end of JSON object; expected ',' or '}'."
            )
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var sep = ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])]
        if sep == Byte(ord(",")):
            self._ti += 1
            return True
        if sep == Byte(ord("}")):
            self._ti += 1
            return False
        raise JsonError.syntax("Expected ',' or '}' in JSON object.")

    @inline(.always)
    def enter_array(mut self) raises JsonError -> Bool:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected '[' to enter JSON array.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] != Byte(
            ord("[")
        ):
            raise JsonError.syntax("Expected '[' to enter JSON array.")
        self._ti += 1
        if self._ti >= n_toks:
            raise JsonError.syntax("Unexpected end of JSON array.")
        if ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])] == Byte(
            ord("]")
        ):
            self._ti += 1
            return False
        return True

    @inline(.always)
    def next_array_element(mut self) raises JsonError -> Bool:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax(
                "Unexpected end of JSON array; expected ',' or ']'."
            )
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var sep = ptr[unsafe_offset=Int(pos_ptr[unsafe_offset=self._ti])]
        if sep == Byte(ord(",")):
            self._ti += 1
            return True
        if sep == Byte(ord("]")):
            self._ti += 1
            return False
        raise JsonError.syntax("Expected ',' or ']' in JSON array.")

    @inline(.always)
    def _read_raw_key_and_colon(
        mut self,
    ) raises JsonError -> Tuple[Int, Int, Bool]:
        var n_toks = len(self._positions)
        if self._ti + 2 >= n_toks:
            raise JsonError.syntax("Expected JSON object key and ':'.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var open_q = Int(pos_ptr[unsafe_offset=self._ti])
        var close_q = Int(pos_ptr[unsafe_offset=self._ti + 1])
        if ptr[unsafe_offset=open_q] != Byte(ord('"')) or ptr[
            unsafe_offset=close_q
        ] != Byte(ord('"')):
            raise JsonError.syntax("Expected quoted string key in JSON object.")
        var colon_p = Int(pos_ptr[unsafe_offset=self._ti + 2])
        if ptr[unsafe_offset=colon_p] != Byte(ord(":")):
            raise JsonError.syntax("Expected ':' after JSON object key.")
        var has_esc = self._has_escape(open_q, close_q)
        comptime if Self.mode != Mode.trusted:
            if has_esc:
                var err_pos = 0
                if not _validate_string_escapes(
                    ptr, open_q + 1, close_q, err_pos
                ):
                    raise JsonError.syntax(
                        "Invalid escape sequence in JSON object key."
                    )
        self._ti += 3
        return (open_q + 1, close_q - (open_q + 1), has_esc)

    @inline(.always)
    def read_key_span(
        mut self,
    ) raises JsonError -> StringSpan[Self.data_origin]:
        var ks, kl, has_esc = self._read_raw_key_and_colon()
        if has_esc:
            raise JsonError.syntax(
                "Cannot borrow zero-copy StringSpan from escaped JSON key."
            )
        return StringSpan(unsafe_from_utf8=self._data[ks : ks + kl])

    @inline(.always)
    def read_key(mut self) raises JsonError -> String:
        var ks, kl, has_esc = self._read_raw_key_and_colon()
        if not has_esc:
            return String(StringSpan(unsafe_from_utf8=self._data[ks : ks + kl]))
        return decode_string(
            self._data[ks : ks + kl], NodeFlags.has_escape
        ).take()

    def find_field(mut self, key: StringSpan) raises JsonError -> Bool:
        if not self.enter_object():
            return False
        var key_bytes = key.as_bytes()
        var klen = len(key_bytes)
        var kptr = key_bytes.unsafe_ptr()
        var ptr = self._data.unsafe_ptr()
        while True:
            var ks, kl, has_esc = self._read_raw_key_and_colon()
            var hit = False
            if not has_esc:
                if kl == klen and _bytes_equal(
                    ptr.unsafe_offset(ks), kptr, klen
                ):
                    hit = True
            else:
                var decoded = decode_string(
                    self._data[ks : ks + kl], NodeFlags.has_escape
                ).take()
                if decoded.as_bytes() == key_bytes:
                    hit = True
            if hit:
                return True
            self.skip_value()
            if not self.next_object_field():
                return False

    def at_index(mut self, index: Int) raises JsonError -> Bool:
        if index < 0:
            return False
        if not self.enter_array():
            return False
        var i = 0
        while i < index:
            self.skip_value()
            if not self.next_array_element():
                return False
            i += 1
        return True

    def at_pointer(mut self, pointer: StringSpan) raises JsonError -> Bool:
        var raw = pointer.as_bytes()
        var n = len(raw)
        if n == 0:
            return True
        var pptr = raw.unsafe_ptr()
        if pptr[unsafe_offset=0] != Byte(ord("/")):
            raise JsonError.invalid_pointer(
                "Invalid RFC 6901 JSON Pointer: non-empty pointer must start"
                " with '/'."
            )
        var pos = 1
        var depth = 0
        while True:
            depth += 1
            if depth > self._max_depth:
                raise JsonError.max_depth(
                    "JSON Pointer nesting depth exceeds max_depth limit."
                )
            var seg_start = pos
            while pos < n and pptr[unsafe_offset=pos] != Byte(ord("/")):
                pos += 1
            var seg = StringSpan(unsafe_from_utf8=raw[seg_start:pos])
            if self.is_object():
                if _segment_has_tilde(seg):
                    var decoded = _unescape_pointer_segment(seg)
                    if not self.find_field(decoded):
                        return False
                else:
                    if not self.find_field(seg):
                        return False
            elif self.is_array():
                var idx = _parse_pointer_index(seg)
                if idx < 0 or not self.at_index(idx):
                    return False
            else:
                return False
            if pos >= n:
                return True
            pos += 1

    @inline(.always)
    def read_string_span(
        mut self,
    ) raises JsonError -> StringSpan[Self.data_origin]:
        var n_toks = len(self._positions)
        if self._ti + 1 >= n_toks:
            raise JsonError.syntax("Expected JSON string.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var open_q = Int(pos_ptr[unsafe_offset=self._ti])
        var close_q = Int(pos_ptr[unsafe_offset=self._ti + 1])
        if ptr[unsafe_offset=open_q] != Byte(ord('"')) or ptr[
            unsafe_offset=close_q
        ] != Byte(ord('"')):
            raise JsonError.syntax("Expected JSON string.")
        if self._has_escape(open_q, close_q):
            raise JsonError.syntax(
                "Cannot borrow zero-copy StringSpan from escaped JSON string."
            )
        self._ti += 2
        return StringSpan(unsafe_from_utf8=self._data[open_q + 1 : close_q])

    @inline(.always)
    def read_string(mut self) raises JsonError -> String:
        var n_toks = len(self._positions)
        if self._ti + 1 >= n_toks:
            raise JsonError.syntax("Expected JSON string.")
        var ptr = self._data.unsafe_ptr()
        var pos_ptr = self._positions.unsafe_ptr()
        var open_q = Int(pos_ptr[unsafe_offset=self._ti])
        var close_q = Int(pos_ptr[unsafe_offset=self._ti + 1])
        if ptr[unsafe_offset=open_q] != Byte(ord('"')) or ptr[
            unsafe_offset=close_q
        ] != Byte(ord('"')):
            raise JsonError.syntax("Expected JSON string.")
        var has_esc = self._has_escape(open_q, close_q)
        comptime if Self.mode != Mode.trusted:
            if has_esc:
                var err_pos = 0
                if not _validate_string_escapes(
                    ptr, open_q + 1, close_q, err_pos
                ):
                    raise JsonError.syntax(
                        "Invalid escape sequence in JSON string."
                    )
        self._ti += 2
        if not has_esc:
            return String(
                StringSpan(unsafe_from_utf8=self._data[open_q + 1 : close_q])
            )
        return decode_string(
            self._data[open_q + 1 : close_q], NodeFlags.has_escape
        ).take()

    @inline(.always)
    def read_bool(mut self) raises JsonError -> Bool:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON boolean.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        var b = ptr[unsafe_offset=pos]
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        if b == Byte(ord("t")):
            comptime if Self.mode != Mode.trusted:
                if not _match_true(ptr, pos, n) or (
                    pos + 4 != next_p
                    and (
                        pos + 4 > next_p
                        or not is_ws(ptr[unsafe_offset=pos + 4])
                    )
                ):
                    raise JsonError.syntax("Invalid JSON boolean literal.")
            return True
        if b == Byte(ord("f")):
            comptime if Self.mode != Mode.trusted:
                if not _match_false(ptr, pos, n) or (
                    pos + 5 != next_p
                    and (
                        pos + 5 > next_p
                        or not is_ws(ptr[unsafe_offset=pos + 5])
                    )
                ):
                    raise JsonError.syntax("Invalid JSON boolean literal.")
            return False
        raise JsonError.syntax("Expected JSON boolean.")

    @inline(.always)
    def read_null(mut self) raises JsonError:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON null.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        if ptr[unsafe_offset=pos] != Byte(ord("n")):
            raise JsonError.syntax("Expected JSON null.")
        self._ti += 1
        comptime if Self.mode != Mode.trusted:
            var next_p = (
                Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
            )
            if not _match_null(ptr, pos, n) or (
                pos + 4 != next_p
                and (pos + 4 > next_p or not is_ws(ptr[unsafe_offset=pos + 4]))
            ):
                raise JsonError.syntax("Invalid JSON null literal.")

    @inline(.always)
    def read_int64(mut self) raises JsonError -> Int64:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON integer.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var is_float = False
        var err_pos = 0
        var end_pos = scan_number[Self.mode != Mode.trusted](
            ptr, pos, n, is_float, err_pos
        )
        if end_pos < 0 or is_float:
            raise JsonError.syntax("Expected JSON integer.")
        comptime if Self.mode != Mode.trusted:
            if end_pos != next_p and (
                end_pos > next_p or not is_ws(ptr[unsafe_offset=end_pos])
            ):
                raise JsonError.syntax("Malformed JSON integer.")
        return decode_int64(self._data[pos:end_pos]).take()

    @inline(.always)
    def read_uint64(mut self) raises JsonError -> UInt64:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON unsigned integer.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var is_float = False
        var err_pos = 0
        var end_pos = scan_number[Self.mode != Mode.trusted](
            ptr, pos, n, is_float, err_pos
        )
        if end_pos < 0 or is_float:
            raise JsonError.syntax("Expected JSON unsigned integer.")
        comptime if Self.mode != Mode.trusted:
            if end_pos != next_p and (
                end_pos > next_p or not is_ws(ptr[unsafe_offset=end_pos])
            ):
                raise JsonError.syntax("Malformed JSON unsigned integer.")
        return decode_uint64(self._data[pos:end_pos]).take()

    @inline(.always)
    def read_float64(mut self) raises JsonError -> Float64:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Expected JSON number.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var pos = Int(pos_ptr[unsafe_offset=self._ti])
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var val, end_pos, ok = parse_float64_at(ptr, pos, n)
        if not ok:
            raise JsonError.syntax("Malformed JSON float.")
        comptime if Self.mode != Mode.trusted:
            if end_pos != next_p and (
                end_pos > next_p or not is_ws(ptr[unsafe_offset=end_pos])
            ):
                raise JsonError.syntax("Malformed JSON float.")
        return val

    def raw_span(mut self) raises JsonError -> ImmSpan[Byte, Self.data_origin]:
        var n_toks = len(self._positions)
        if self._ti >= n_toks:
            raise JsonError.syntax("Unexpected end of JSON input.")
        var ptr = self._data.unsafe_ptr()
        var n = len(self._data)
        var pos_ptr = self._positions.unsafe_ptr()
        var start_pos = Int(pos_ptr[unsafe_offset=self._ti])
        var b = ptr[unsafe_offset=start_pos]
        if b == Byte(ord('"')):
            if self._ti + 1 >= n_toks:
                raise JsonError.syntax("Unterminated JSON string.")
            var end_q = Int(pos_ptr[unsafe_offset=self._ti + 1]) + 1
            self._ti += 2
            return self._data[start_pos:end_q]
        if b == Byte(ord("{")) or b == Byte(ord("[")):
            self.skip_value()
            var end_c = self._tok_pos(self._ti - 1) + 1
            return self._data[start_pos:end_c]
        self._ti += 1
        var next_p = (
            Int(pos_ptr[unsafe_offset=self._ti]) if self._ti < n_toks else n
        )
        var end_s = next_p
        while end_s > start_pos and is_ws(ptr[unsafe_offset=end_s - 1]):
            end_s -= 1
        return self._data[start_pos:end_s]


struct CursorParser[mode: Mode = Mode.strict](Movable):
    """Reusable On-Demand Stage-1 parser workspace (zero steady-state heap allocations).

    Reuses internal `positions` and `backslashes` buffers across `open(...)` /
    `query_pointer(...)` calls, eliminating `mmap`/`munmap` overhead on repeated
    queries (matching `simdjson::ondemand::parser`).
    """

    var _positions: List[UInt32]
    var _backslashes: List[UInt32]

    def __init__(out self, capacity: Int = 0):
        self._positions = List[UInt32](capacity=capacity)
        self._backslashes = List[UInt32]()

    def _index[
        padded: Bool
    ](
        mut self,
        data: ImmSpan[Byte, _],
        limits: ParseLimits = ParseLimits(),
    ) raises JsonError:
        var n = len(data)
        var max_bytes = limits.effective_max_bytes()
        if n > max_bytes:
            raise JsonError.limit_exceeded(
                t"JSON input size {n} exceeds limit of {max_bytes} bytes."
            )
        comptime strict = Self.mode != Mode.trusted
        var max_tokens = limits.effective_stage1_max_tokens()
        var meta = build_stage1_into[
            check_ctrl=strict,
            track_backslashes=True,
            validate_utf8=strict,
            padded=padded,
        ](
            data.unsafe_ptr(),
            n,
            self._positions,
            self._backslashes,
            max_tokens=max_tokens,
        )
        if meta.token_limit_exceeded:
            raise JsonError.limit_exceeded(
                t"JSON structural token limit exceeded for"
                t" max_nodes={limits.max_nodes}."
            )
        if meta.unclosed_string:
            raise _make_parse_error(
                data, n, "JSON cursor error: unterminated string."
            )
        comptime if strict:
            if meta.has_string_ctrl:
                raise _make_parse_error(
                    data,
                    meta.string_ctrl_offset,
                    "JSON cursor error: unescaped control character.",
                )
            if not meta.utf8_valid:
                raise JsonError.invalid_utf8(
                    "JSON cursor error: input is not valid UTF-8."
                )
        if len(self._positions) == 0:
            raise _make_parse_error(data, 0, "JSON cursor error: empty input.")

    @inline(.always)
    def _view[
        data_origin: ImmOrigin
    ](
        ref self,
        data: ImmSpan[Byte, data_origin],
        max_depth: Int = DEFAULT_MAX_DEPTH,
    ) -> CursorView[data_origin, ImmOrigin(origin_of(self)), Self.mode]:
        var pos_span = ImmSpan[UInt32, ImmOrigin(origin_of(self))](
            unsafe_ptr=self._positions.unsafe_ptr()
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            length=len(self._positions),
        )
        var bs_span = ImmSpan[UInt32, ImmOrigin(origin_of(self))](
            unsafe_ptr=self._backslashes.unsafe_ptr()
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            length=len(self._backslashes),
        )
        return CursorView[data_origin, ImmOrigin(origin_of(self)), Self.mode](
            data, pos_span, bs_span, 0, max_depth
        )

    def open(
        mut self,
        data: ImmSpan[Byte, _],
        *,
        limits: ParseLimits = ParseLimits(),
    ) raises JsonError -> CursorView[
        data.origin, ImmOrigin(origin_of(self)), Self.mode
    ]:
        """Index `data` into the reusable workspace and return a zero-alloc `CursorView`.
        """
        self._index[False](data, limits)
        return self._view(data, limits.effective_max_depth())

    def open(
        mut self,
        src: StringSpan,
        *,
        limits: ParseLimits = ParseLimits(),
    ) raises JsonError -> CursorView[
        src.origin, ImmOrigin(origin_of(self)), Self.mode
    ]:
        """Index `src` into the reusable workspace and return a zero-alloc `CursorView`.
        """
        return self.open(src.as_bytes(), limits=limits)

    def open_padded(
        mut self,
        ref padded: PaddedJson,
        *,
        limits: ParseLimits = ParseLimits(),
    ) raises JsonError -> CursorView[
        ImmOrigin(origin_of(padded)), ImmOrigin(origin_of(self)), Self.mode
    ]:
        """Index a 64B-padded `PaddedJson` buffer with zero tail copy and zero allocations.
        """
        var data = padded.as_bytes()
        self._index[True](data, limits)
        return self._view(data, limits.effective_max_depth())

    def query_pointer(
        mut self,
        data: ImmSpan[Byte, _],
        pointer: StringSpan,
        *,
        limits: ParseLimits = ParseLimits(),
    ) raises JsonError -> CursorView[
        data.origin, ImmOrigin(origin_of(self)), Self.mode
    ]:
        """Index `data` and position a `CursorView` directly at RFC 6901 `pointer`.
        """
        var cur = self.open(data, limits=limits)
        if not cur.at_pointer(pointer):
            raise JsonError.pointer_not_found(
                t"JSON Pointer path not found: '{pointer}'."
            )
        return cur^

    def query_pointer(
        mut self,
        src: StringSpan,
        pointer: StringSpan,
        *,
        limits: ParseLimits = ParseLimits(),
    ) raises JsonError -> CursorView[
        src.origin, ImmOrigin(origin_of(self)), Self.mode
    ]:
        return self.query_pointer(src.as_bytes(), pointer, limits=limits)

    def query_pointer_padded(
        mut self,
        ref padded: PaddedJson,
        pointer: StringSpan,
        *,
        limits: ParseLimits = ParseLimits(),
    ) raises JsonError -> CursorView[
        ImmOrigin(origin_of(padded)), ImmOrigin(origin_of(self)), Self.mode
    ]:
        var cur = self.open_padded(padded, limits=limits)
        if not cur.at_pointer(pointer):
            raise JsonError.pointer_not_found(
                t"JSON Pointer path not found: '{pointer}'."
            )
        return cur^
