"""Public JSON value kinds (`Kind`) and runtime tag (`KindTag`)."""


__enum KindTag(Equatable, ImplicitlyCopyable, Writable):
    """Runtime kind tag returned by `Json.kind()`."""

    case null
    case boolean
    case integer
    case float
    case string
    case array
    case object
    case missing

    @inline(.always)
    def __eq__[id: Int](self, other: _Kind[id]) -> Bool:
        comptime tag_id = 4 if id == 8 else id
        return Int(self._get_enum_discriminant()) == tag_id

    @inline(.always)
    def __ne__[id: Int](self, other: _Kind[id]) -> Bool:
        comptime tag_id = 4 if id == 8 else id
        return Int(self._get_enum_discriminant()) != tag_id

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .null:
                w.write("null")
            case .boolean:
                w.write("boolean")
            case .integer:
                w.write("integer")
            case .float:
                w.write("float")
            case .string:
                w.write("string")
            case .array:
                w.write("array")
            case .object:
                w.write("object")
            case .missing:
                w.write("missing")


@fieldwise_init
struct _Kind[id: Int](Equatable, TrivialRegisterPassable, Writable):
    """Compile-time kind token used to cast and inspect `Json` values."""

    @inline(.always)
    def __eq__(self, other: KindTag) -> Bool:
        comptime tag_id = 4 if Self.id == 8 else Self.id
        return tag_id == Int(other._get_enum_discriminant())

    @inline(.always)
    def __ne__(self, other: KindTag) -> Bool:
        comptime tag_id = 4 if Self.id == 8 else Self.id
        return tag_id != Int(other._get_enum_discriminant())

    @inline(.always)
    def __eq__[other_id: Int](self, other: _Kind[other_id]) -> Bool:
        return Self.id == other_id

    @inline(.always)
    def __ne__[other_id: Int](self, other: _Kind[other_id]) -> Bool:
        return Self.id != other_id

    def write_to(self, mut w: Some[Writer]):
        comptime match Self.id:
            case 0:
                w.write("null")
            case 1:
                w.write("boolean")
            case 2:
                w.write("integer")
            case 3:
                w.write("float")
            case 4:
                w.write("string")
            case 5:
                w.write("array")
            case 6:
                w.write("object")
            case 8:
                w.write("str")
            case _:
                w.write("missing")


struct Kind:
    """Public JSON value kinds (`Kind.string`, `Kind.str`, `Kind.integer`, etc.).
    """

    comptime null = _Kind[0]()
    comptime boolean = _Kind[1]()
    comptime integer = _Kind[2]()
    comptime float = _Kind[3]()
    comptime string = _Kind[4]()
    comptime array = _Kind[5]()
    comptime object = _Kind[6]()
    comptime missing = _Kind[7]()
    comptime str = _Kind[8]()
