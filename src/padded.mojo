"""64-byte SIMD-padded JSON input buffer for zero-tail-copy parsing and cursor queries.

Credits:
- 64-byte SIMD input padding convention (`SIMDJSON_PADDING`) popularized by
  Geoff Langdale & Daniel Lemire's `simdjson` (Apache-2.0) and YaoYuan's `yyjson` (MIT).
"""

from std.collections import List, Span
from std.memory import unsafe_memcpy

from .tape.stage1 import STAGE1_PADDING


struct PaddedJson(Movable):
    """Owns a JSON byte buffer with `STAGE1_PADDING` (64) trailing zero bytes.

    Passing a `PaddedJson` to `JsonParser.parse_padded` or `CursorParser.open_padded`
    allows Stage-1 SIMD indexing to read full 64-byte chunks through the end of the
    document without staging a stack tail buffer.
    """

    var _buf: List[Byte]
    var _len: Int

    def __init__(out self, data: Span[Byte, _]):
        var n = len(data)
        var total = n + STAGE1_PADDING
        self._buf = List[Byte](capacity=total)
        self._buf.resize(unsafe_uninit_length=total)
        var dst = self._buf.unsafe_ptr()
        if n > 0:
            unsafe_memcpy(dest=dst, src=data.unsafe_ptr(), count=n)
        for i in range(n, total):
            dst[unsafe_offset=i] = Byte(0)
        self._len = n

    def __init__(out self, src: StringSpan):
        self = Self(src.as_bytes())

    @inline(.always)
    def __len__(self) -> Int:
        return self._len

    @inline(.always)
    def as_bytes(
        ref self,
    ) -> Span[Byte, ImmOrigin(origin_of(self))]:
        return Span[Byte, ImmOrigin(origin_of(self))](
            unsafe_ptr=self._buf.unsafe_ptr()
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            length=self._len,
        )
