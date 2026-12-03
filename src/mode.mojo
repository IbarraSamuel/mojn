"""Parsing and access modes for `mojn`."""

from std.builtin.enum_like import EnumLike
from std.builtin.variadics import ParameterList, TypeList


struct Mode(EnumLike, Equatable, TrivialRegisterPassable, Writable):
    """Parsing and access modes for `parse_json` and `Json`.

    - `Mode.strict` (default): Lazy zero-copy parser with full RFC 8259 validation.
    - `Mode.eager`: Strict RFC 8259 validation + owned materialized arena & O(1) scalars/arrays.
    - `Mode.trusted`: Lazy zero-copy parser skipping validation for maximum throughput.
    """

    var _value: Int

    @always_inline("builtin")
    def __init__(out self, _value: Int):
        self._value = _value

    comptime eager = Self(0)
    comptime strict = Self(1)
    comptime trusted = Self(2)

    comptime _enum_case_names = ParameterList.of[
        "eager".value, "strict".value, "trusted".value
    ].values
    comptime _enum_case_types = TypeList.splat[3, Tuple[]].values

    @inline(.always)
    def _get_enum_discriminant(self) -> Int:
        return self._value

    @inline(.always)
    def _unsafe_get_enum_payload[
        id: Int
    ](ref self) -> ref[self] TypeList[Trait=AnyType, Self._enum_case_types]()[
        id
    ]:
        comptime assert False, "Mode has no payload"

    @always_inline("builtin")
    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    @always_inline("builtin")
    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .eager:
                w.write("eager")
            case .strict:
                w.write("strict")
            case .trusted:
                w.write("trusted")
