"""Pure-stdlib `ByteBufferSink` trait and localized `__extension String(ByteBufferSink)`."""

from std.memory import MutPointer, unsafe_memcpy


trait ByteBufferSink:
    """Zero-copy growable byte buffer sink for high-throughput JSON serialization.

    Implementors (such as `String` via localized `__extension`, or
    `perno.bytes.BytesMut`) expose a contiguous writable spare window so
    `mojn`'s SIMD serializer writes directly into the destination buffer with
    zero intermediate copies or flushes.

    Contract:
    - `ensure_spare(min_spare)` ensures `spare_cap() >= min_spare`.
    - `unsafe_spare_ptr()` returns a mutable pointer to the start of the
      writable spare region (`spare_cap()` bytes valid for writes).
    - `unsafe_advance(n)` commits `n` (`0 <= n <= spare_cap()`) newly
      initialized UTF-8 bytes written starting at `unsafe_spare_ptr()`.
    """

    def ensure_spare(mut self, min_spare: Int):
        """Ensure at least `min_spare` writable bytes exist beyond current length.
        """
        ...

    def unsafe_spare_ptr(mut self) -> MutPointer[Byte, MutUntrackedOrigin]:
        """Return a pointer to the start of the writable spare region."""
        ...

    def spare_cap(self) -> Int:
        """Return the number of writable bytes currently available."""
        ...

    def unsafe_advance(mut self, n: Int):
        """Commit `n` newly written bytes from the spare region."""
        ...


__extension String(ByteBufferSink):
    @inline(.always)
    def ensure_spare(mut self, min_spare: Int):
        var cur_len = self.byte_length()
        var needed = cur_len + min_spare
        var cur_cap = self.capacity_bytes()
        if needed > cur_cap:
            var target = max(cur_cap * 2, needed + 256)
            _ = self.unsafe_ptr_mut(target)
        else:
            _ = self.unsafe_ptr_mut(cur_cap)

    @inline(.always)
    def unsafe_spare_ptr(mut self) -> MutPointer[Byte, MutUntrackedOrigin]:
        return (
            self.unsafe_ptr_mut()
            .unsafe_offset(self.byte_length())
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )

    @inline(.always)
    def spare_cap(self) -> Int:
        return self.capacity_bytes() - self.byte_length()

    @inline(.always)
    def unsafe_advance(mut self, n: Int):
        self.resize(unsafe_uninit_length=self.byte_length() + n)


def write_raw_to_sink[S: ByteBufferSink](mut sink: S, raw: StringSpan):
    """Copy raw UTF-8 bytes directly into any `ByteBufferSink` with zero intermediate buffers.

    Intended for custom `JsonSchemaOverride` implementations writing compact
    JSON Schema fragments (e.g. `'{"type":"string","contentEncoding":"base64"}'`).
    """
    var b = raw.as_bytes()
    var n = len(b)
    if n == 0:
        return
    if sink.spare_cap() < n:
        sink.ensure_spare(n)
    unsafe_memcpy(dest=sink.unsafe_spare_ptr(), src=b.unsafe_ptr(), count=n)
    sink.unsafe_advance(n)


def _is_byte_buffer_sink[T: AnyType]() -> Bool:
    """Return True if `T` conforms to `ByteBufferSink` (including via `__extension`).

    Evaluating `conforms_to` on a type parameter ensures Mojo 1.3 resolves
    `__extension` conformances even when instantiated with a concrete type like
    `_JsonBuf[String, ...]`.
    """
    return conforms_to(T, ByteBufferSink)
