"""Structured `JsonError` and `JsonErrorKind` raised by `mojn` APIs."""


__enum JsonErrorKind(Equatable, ImplicitlyCopyable, Writable):
    """Categorized error kind carried by `JsonError`."""

    case syntax
    case invalid_utf8
    case max_depth
    case type_mismatch
    case range_overflow
    case missing_field
    case unknown_field
    case invalid_pointer
    case pointer_not_found
    case limit_exceeded
    case io

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .syntax:
                writer.write("syntax")
            case .invalid_utf8:
                writer.write("invalid_utf8")
            case .max_depth:
                writer.write("max_depth")
            case .type_mismatch:
                writer.write("type_mismatch")
            case .range_overflow:
                writer.write("range_overflow")
            case .missing_field:
                writer.write("missing_field")
            case .unknown_field:
                writer.write("unknown_field")
            case .invalid_pointer:
                writer.write("invalid_pointer")
            case .pointer_not_found:
                writer.write("pointer_not_found")
            case .limit_exceeded:
                writer.write("limit_exceeded")
            case .io:
                writer.write("io")


struct JsonError(Equatable, ImplicitlyCopyable, Writable):
    """Structured error raised by `mojn` parsing, cursor, file, and serde APIs.

    Carries a typed `kind` (`JsonErrorKind`), human-readable `message`, and
    1-based `line` / `column` coordinates when available (`0` if unspecified).
    """

    var kind: JsonErrorKind
    var message: String
    var line: Int
    var column: Int

    @inline(.never)
    def __init__(
        out self,
        msg: Some[Writable],
        *,
        kind: JsonErrorKind = .syntax,
        line: Int = 0,
        column: Int = 0,
    ):
        self.kind = kind
        self.message = String(msg)
        self.line = line
        self.column = column

    @inline(.never)
    def __init__(
        out self,
        var message: String,
        *,
        kind: JsonErrorKind = .syntax,
        line: Int = 0,
        column: Int = 0,
    ):
        self.kind = kind
        self.message = message^
        self.line = line
        self.column = column

    @staticmethod
    @inline(.never)
    def syntax(msg: Some[Writable], line: Int = 0, column: Int = 0) -> Self:
        return Self(msg, kind=.syntax, line=line, column=column)

    @staticmethod
    @inline(.never)
    def invalid_utf8(
        msg: Some[Writable], line: Int = 0, column: Int = 0
    ) -> Self:
        return Self(msg, kind=.invalid_utf8, line=line, column=column)

    @staticmethod
    @inline(.never)
    def max_depth(
        msg: Some[Writable] = "Maximum JSON nesting depth exceeded.",
        line: Int = 0,
        column: Int = 0,
    ) -> Self:
        return Self(msg, kind=.max_depth, line=line, column=column)

    @staticmethod
    @inline(.never)
    def type_mismatch(
        msg: Some[Writable], line: Int = 0, column: Int = 0
    ) -> Self:
        return Self(msg, kind=.type_mismatch, line=line, column=column)

    @staticmethod
    @inline(.never)
    def range_overflow(
        msg: Some[Writable], line: Int = 0, column: Int = 0
    ) -> Self:
        return Self(msg, kind=.range_overflow, line=line, column=column)

    @staticmethod
    @inline(.never)
    def missing_field(
        msg: Some[Writable], line: Int = 0, column: Int = 0
    ) -> Self:
        return Self(msg, kind=.missing_field, line=line, column=column)

    @staticmethod
    @inline(.never)
    def unknown_field(
        msg: Some[Writable], line: Int = 0, column: Int = 0
    ) -> Self:
        return Self(msg, kind=.unknown_field, line=line, column=column)

    @staticmethod
    @inline(.never)
    def invalid_pointer(msg: Some[Writable]) -> Self:
        return Self(msg, kind=.invalid_pointer)

    @staticmethod
    @inline(.never)
    def pointer_not_found(msg: Some[Writable]) -> Self:
        return Self(msg, kind=.pointer_not_found)

    @staticmethod
    @inline(.never)
    def limit_exceeded(
        msg: Some[Writable], line: Int = 0, column: Int = 0
    ) -> Self:
        return Self(msg, kind=.limit_exceeded, line=line, column=column)

    @staticmethod
    @inline(.never)
    def io(msg: Some[Writable]) -> Self:
        return Self(msg, kind=.io)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.line == other.line
            and self.column == other.column
            and self.message == other.message
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write(
            t"JsonError(kind={self.kind}, line={self.line},"
            t" column={self.column}, message={repr(self.message)})"
        )
