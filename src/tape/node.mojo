"""32-byte tape node representation for flat-tape JSON parsing."""

from std.builtin.enum_like import EnumLike
from std.builtin.variadics import ParameterList, TypeList

comptime NO_NODE: UInt32 = 0xFFFFFFFF


@fieldwise_init
struct NodeKind(
    EnumLike, Equatable, ImplicitlyCopyable, TrivialRegisterPassable
):
    """Type tag identifying the JSON value stored on the tape."""

    var _value: UInt8

    comptime Empty = Self(0)
    comptime Null = Self(1)
    comptime Boolean = Self(2)
    comptime Integer = Self(3)
    comptime Float = Self(4)
    comptime String = Self(5)
    comptime Array = Self(6)
    comptime Object = Self(7)

    comptime _enum_case_names = ParameterList.of[
        "Empty".value,
        "Null".value,
        "Boolean".value,
        "Integer".value,
        "Float".value,
        "String".value,
        "Array".value,
        "Object".value,
    ].values
    comptime _enum_case_types = TypeList.splat[8, Tuple[]].values

    @inline(.always)
    def _get_enum_discriminant(self) -> Int:
        return Int(self._value)

    @inline(.always)
    def _unsafe_get_enum_payload[
        id: Int
    ](ref self) -> ref[self] TypeList[Trait=AnyType, Self._enum_case_types]()[
        id
    ]:
        comptime assert False, "NodeKind has no payload"

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    @inline(.always)
    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct NodeFlags:
    """Bitmask attributes describing lexical or structural node properties.

    Disjoint `NodeKind`s reuse flag bits:
    - Bit 0: `HAS_ESCAPE` (`String` / key) / `BOOL_TRUE` (`Boolean`)
    - Bit 1: `IS_UNSIGNED` (`Integer` that exceeds `Int64.MAX` -> stored as `UInt64`)
    - Bit 5: `SLOTTED` (`Array` with O(1) slot table in `_Store.array_slots`)
    - Bit 6: `CONTIGUOUS` (`Array` whose children are contiguous indices `[first_child .. first_child + len)`)
    - Bit 7: `INDEXED` (`Object` promoted into `KeyIndex` for O(1) key lookup)
    """

    comptime HAS_ESCAPE: UInt8 = 1 << 0
    comptime BOOL_TRUE: UInt8 = 1 << 0
    comptime IS_UNSIGNED: UInt8 = 1 << 1
    comptime SLOTTED: UInt8 = 1 << 5
    comptime CONTIGUOUS: UInt8 = 1 << 6
    comptime INDEXED: UInt8 = 1 << 7


struct Node(Copyable, Movable, TrivialRegisterPassable):
    """Contiguous 32-byte tape node representing a parsed JSON value or container.

    Nodes form an intrusive tree over the tape via `first_child`, `last_child`,
    and `next_sibling`. `key_tag` caches the first unescaped key byte for fast
    small-object filtering. In `Mode.Eager`, `Integer`/`Float` pack their 64-bit
    decoded payload across `(start, len)` for zero-indirection O(1) loads.
    """

    var kind: NodeKind
    var flags: UInt8
    var key_flags: UInt8
    var key_tag: UInt8
    var start: UInt32
    var len: UInt32
    var key_start: UInt32
    var key_len: UInt32
    var first_child: UInt32
    var last_child: UInt32
    var next_sibling: UInt32

    @inline(.always)
    def __init__(
        out self,
        kind: NodeKind = NodeKind.Empty,
        flags: UInt8 = 0,
        key_flags: UInt8 = 0,
        key_tag: UInt8 = 0,
        start: UInt32 = 0,
        len: UInt32 = 0,
        key_start: UInt32 = 0,
        key_len: UInt32 = 0,
        first_child: UInt32 = NO_NODE,
        last_child: UInt32 = NO_NODE,
        next_sibling: UInt32 = NO_NODE,
    ):
        self.kind = kind
        self.flags = flags
        self.key_flags = key_flags
        self.key_tag = key_tag
        self.start = start
        self.len = len
        self.key_start = key_start
        self.key_len = key_len
        self.first_child = first_child
        self.last_child = last_child
        self.next_sibling = next_sibling

    @inline(.always)
    def is_object(self) -> Bool:
        return self.kind == NodeKind.Object

    @inline(.always)
    def is_array(self) -> Bool:
        return self.kind == NodeKind.Array

    @inline(.always)
    def has_flag(self, flag: UInt8) -> Bool:
        return (self.flags & flag) != 0

    @inline(.always)
    def set_flag(mut self, flag: UInt8):
        self.flags |= flag

    @inline(.always)
    def pack_u64(mut self, val: UInt64):
        self.start = UInt32(val & 0xFFFFFFFF)
        self.len = UInt32(val >> 32)

    @inline(.always)
    def unpack_u64(self) -> UInt64:
        return UInt64(self.start) | (UInt64(self.len) << 32)


struct KeySeg(Copyable, Movable, TrivialRegisterPassable):
    """Borrowed object key slice with offset, length, first byte tag, and escape flag.
    """

    var start: UInt32
    var len: UInt32
    var first_byte: UInt8
    var has_escape: Bool

    @inline(.always)
    def __init__(
        out self,
        start: UInt32 = 0,
        len: UInt32 = 0,
        first_byte: UInt8 = 0,
        has_escape: Bool = False,
    ):
        self.start = start
        self.len = len
        self.first_byte = first_byte
        self.has_escape = has_escape
