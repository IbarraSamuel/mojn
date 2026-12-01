"""Backing store for `JsonDocument` and non-allocating arena writer."""

from std.collections import List
from std.memory import Pointer, unsafe_memcpy

from ..tape.key_index import KeyIndex


struct _Store(Movable):
    """Shared backing store for `JsonDocument`.

    Lazy modes (`Mode.Strict`, `Mode.Trusted`) use `key_index` and `array_slots`.
    `Mode.Eager` additionally populates `arena` with decoded UTF-8 strings and keys.
    """

    var key_index: KeyIndex
    var arena: List[Byte]
    var array_slots: List[UInt32]

    @inline(.always)
    def __init__(
        out self,
        var key_index: KeyIndex,
        var array_slots: List[UInt32] = List[UInt32](),
    ):
        self.key_index = key_index^
        self.arena = List[Byte]()
        self.array_slots = array_slots^

    @inline(.always)
    def __init__(
        out self,
        var key_index: KeyIndex,
        var arena: List[Byte],
        var array_slots: List[UInt32],
    ):
        self.key_index = key_index^
        self.arena = arena^
        self.array_slots = array_slots^
