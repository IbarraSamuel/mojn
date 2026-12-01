"""Public JSON value kinds (`Kind`) and runtime tag (`KindTag`)."""


__enum KindTag(Equatable, ImplicitlyCopyable, Writable):
    """Runtime kind tag returned by `Json.kind()`."""

    case Null
    case Boolean
    case Integer
    case Float
    case String
    case Array
    case Object
    case Missing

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
            case .Null:
                w.write("Null")
            case .Boolean:
                w.write("Boolean")
            case .Integer:
                w.write("Integer")
            case .Float:
                w.write("Float")
            case .String:
                w.write("String")
            case .Array:
                w.write("Array")
            case .Object:
                w.write("Object")
            case .Missing:
                w.write("Missing")


@fieldwise_init
struct _Kind[id: Int](
    Equatable, ImplicitlyCopyable, TrivialRegisterPassable, Writable
):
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
                w.write("Null")
            case 1:
                w.write("Boolean")
            case 2:
                w.write("Integer")
            case 3:
                w.write("Float")
            case 4:
                w.write("String")
            case 5:
                w.write("Array")
            case 6:
                w.write("Object")
            case 8:
                w.write("Str")
            case _:
                w.write("Missing")


struct Kind:
    """Public JSON value kinds (`Kind.String`, `Kind.Str`, `Kind.Integer`, etc.).
    """

    comptime Null = _Kind[0]()
    comptime Boolean = _Kind[1]()
    comptime Integer = _Kind[2]()
    comptime Float = _Kind[3]()
    comptime String = _Kind[4]()
    comptime Array = _Kind[5]()
    comptime Object = _Kind[6]()
    comptime Missing = _Kind[7]()
    comptime Str = _Kind[8]()
