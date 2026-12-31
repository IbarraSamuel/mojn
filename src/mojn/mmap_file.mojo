"""Read-only, memory-mapped file access for zero-copy JSON file parsing.

WARNING: `MappedFile` performs synchronous, blocking POSIX file I/O (`open`,
`lseek`, `mmap`, `munmap`) and must NOT be called directly on async reactor /
P-core worker threads.
"""

from std.collections import ImmSpan
from std.ffi import c_int, c_size_t, external_call
from std.memory import ImmPointer, MutPointer, Pointer
from std.os import PathLike as StdPathLike, SEEK_END

from ._compat import file_raw_fd, get_libc_errno
from .error import JsonError

comptime _PROT_READ: c_int = 0x1
comptime _MAP_PRIVATE: c_int = 0x2


struct MappedFile(Movable, Sized):
    """An owned, read-only memory mapping of a file."""

    var address: Int
    var length: Int

    def __init__[
        PathLike: StdPathLike
    ](out self, path: PathLike) raises JsonError:
        self.address = 0
        self.length = 0

        try:
            var file = open(path, "r")
            self.length = Int(file.seek(0, SEEK_END))
            if self.length == 0:
                return

            var fd_val = file_raw_fd(file)
            var null_address: Optional[
                Pointer[NoneType, MutUntrackedOrigin]
            ] = None
            var address = external_call["mmap", Int](
                null_address,
                c_size_t(self.length),
                _PROT_READ,
                _MAP_PRIVATE,
                fd_val,
                Int64(0),
            )
            if address == -1:
                raise JsonError.io(
                    t"Failed to memory-map file: {get_libc_errno()}"
                )
            self.address = address
            # Keep the file handle alive until mmap has consumed its descriptor.
            if file_raw_fd(file) != fd_val:
                raise JsonError.io(
                    "File descriptor changed while mapping file."
                )
        except err:
            raise JsonError.io(String(err))

    def __deinit__(deinit self):
        try:
            self.close()
        except:
            pass

    def __len__(self) -> Int:
        return self.length

    def bytes(self) -> ImmSpan[Byte, origin_of(self)]:
        """Return a zero-copy view of the mapped bytes."""
        if self.length == 0:
            return ImmSpan[Byte, origin_of(self)]()
        # SAFETY: `self.address` is a valid read-only `mmap` region of
        # `self.length` bytes alive until `self.close()` or `__deinit__`.
        var pointer = ImmPointer[Byte, ImmUntrackedOrigin](
            unsafe_from_address=self.address
        ).unsafe_origin_cast[origin_of(self)]()
        return ImmSpan[Byte, origin_of(self)](
            unsafe_ptr=pointer, length=self.length
        )

    def unsafe_view(self) -> StringSpan[origin_of(self)]:
        """Return mapped bytes as a `StringSpan` without validating UTF-8."""
        return StringSpan(unsafe_from_utf8=self.bytes())

    def close(mut self) raises JsonError:
        """Unmap this file. Safe to call more than once."""
        if self.address == 0:
            return

        # SAFETY: `self.address` and `self.length` came from `mmap` and have
        # not yet been unmapped.
        var result = external_call["munmap", c_int](
            MutPointer[Byte, MutUntrackedOrigin](
                unsafe_from_address=self.address
            ),
            c_size_t(self.length),
        )
        if result < 0:
            raise JsonError.io(t"Failed to unmap file: {get_libc_errno()}")

        self.address = 0
        self.length = 0
