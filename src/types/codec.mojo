"""Custom codec traits (`JsonSerializer`, `JsonSerializable`, `JsonDecoder`, `JsonDeserializable`).

Allows user types (such as `Uuid`, `Timestamp`, `Decimal`, or opaque newtypes)
to override default struct reflection for both serialization (`to_json`,
`write_json`, `write_json_to_sink`) and deserialization (`from_json`,
`try_from_json`, `Json.take[T]`) with zero dynamic dispatch and zero extra
allocations.
"""

from std.collections import MutSpan

from ..error import JsonError
from .kind import KindTag


trait JsonSerializer:
    """Structured RFC 8259 JSON serializer passed to `JsonSerializable.write_json`.

    Implemented directly by `mojn`'s zero-copy buffer writer (`_JsonBuf`),
    writing straight into any `ByteBufferSink` (`String`, `BytesMut`, etc.) or
    `Writer`.
    """

    def write_null(mut self):
        """Emit JSON `null`."""
        ...

    def write_bool(mut self, v: Bool):
        """Emit JSON `true` or `false`."""
        ...

    def write_i64(mut self, v: Int64):
        """Emit a signed 64-bit JSON integer."""
        ...

    def write_u64(mut self, v: UInt64):
        """Emit an unsigned 64-bit JSON integer."""
        ...

    def write_f64(mut self, v: Float64):
        """Emit a 64-bit JSON floating-point number."""
        ...

    def write_f32(mut self, v: Float32):
        """Emit a 32-bit JSON floating-point number."""
        ...

    def write_str(mut self, s: StringSpan):
        """Emit a JSON-quoted and escaped UTF-8 string."""
        ...

    def write_raw_json(mut self, raw: StringSpan):
        """Emit pre-encoded valid RFC 8259 JSON bytes verbatim."""
        ...

    def begin_object(mut self):
        """Emit `{`."""
        ...

    def end_object(mut self):
        """Emit `}`."""
        ...

    def write_key(mut self, key: StringSpan):
        """Emit a JSON-quoted object key followed by `:`."""
        ...

    def begin_array(mut self):
        """Emit `[`."""
        ...

    def end_array(mut self):
        """Emit `]`."""
        ...

    def write_comma(mut self):
        """Emit `,`."""
        ...

    def write_value[V: AnyType](mut self, ref val: V):
        """Serialize any `mojn`-supported nested value `val`."""
        ...


trait JsonSerializable:
    """Custom JSON serialization hook honored by `to_json`, `write_json`, and `write_json_to_sink`.
    """

    def write_json(self, mut out: Some[JsonSerializer]):
        """Serialize `self` into `out`."""
        ...


trait JsonDecoder:
    """Structured RFC 8259 JSON decoder passed to `JsonDeserializable.from_json_decoder`.

    Implemented by both `mojn`'s zero-tape streaming reader (`from_json[T]`)
    and flat-tape view decoder (`doc.take[T]()`).
    """

    def peek_kind(mut self) raises JsonError -> KindTag:
        """Return the `KindTag` of the next JSON value without consuming it."""
        ...

    def is_null(mut self) raises JsonError -> Bool:
        """Return `True` if the next JSON value is `null`, without consuming it.
        """
        ...

    def read_null(mut self) raises JsonError:
        """Consume JSON `null`."""
        ...

    def read_bool(mut self) raises JsonError -> Bool:
        """Consume a JSON boolean."""
        ...

    def read_int64(mut self) raises JsonError -> Int64:
        """Consume a signed 64-bit JSON integer."""
        ...

    def read_uint64(mut self) raises JsonError -> UInt64:
        """Consume an unsigned 64-bit JSON integer."""
        ...

    def read_float64(mut self) raises JsonError -> Float64:
        """Consume a JSON number as `Float64`."""
        ...

    def read_string(mut self) raises JsonError -> String:
        """Consume and decode a JSON string into an owned `String`."""
        ...

    def read_string_into(
        mut self, dst: MutSpan[Byte, _]
    ) raises JsonError -> Int:
        """Decode a JSON string directly into caller-provided `dst` with zero heap allocation.

        Returns the number of UTF-8 bytes written, or raises
        `JsonError.range_overflow` if the decoded string exceeds `len(dst)`.
        """
        ...

    def skip_value(mut self) raises JsonError:
        """Validate and skip the next JSON value."""
        ...

    def enter_object(mut self) raises JsonError -> Bool:
        """Consume `{`. Returns `False` (consuming `}`) if empty, else `True` at first key.
        """
        ...

    def read_key(mut self) raises JsonError -> String:
        """Consume an object key and `:`."""
        ...

    def next_object_field(mut self) raises JsonError -> Bool:
        """Consume `,` (`True` at next key) or `}` (`False`)."""
        ...

    def enter_array(mut self) raises JsonError -> Bool:
        """Consume `[`. Returns `False` (consuming `]`) if empty, else `True` at element 0.
        """
        ...

    def next_array_element(mut self) raises JsonError -> Bool:
        """Consume `,` (`True` at next element) or `]` (`False`)."""
        ...

    def read_value[V: Movable & Deinitable](mut self) raises JsonError -> V:
        """Deserialize any `mojn`-supported nested value `V`."""
        ...


trait JsonDeserializable(Movable & Deinitable):
    """Custom JSON deserialization hook honored by `from_json`, `try_from_json`, and `Json.take[T]`.
    """

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        """Deserialize an instance of `Self` from `dec`."""
        ...
