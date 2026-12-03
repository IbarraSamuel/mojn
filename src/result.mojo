"""Linear `Result` union and register-passable `ScalarResult` helper."""

from std.memory import forget_deinit
from std.os import abort

from .error import JsonError


@fieldwise_init
struct ScalarResult[T: TrivialRegisterPassable](TrivialRegisterPassable):
    """Lightweight register-passable result wrapper for scalar decoders."""

    var _val: Self.T
    var _ok: Bool

    @inline(.always)
    def __init__(out self, val: Self.T):
        self._val = val
        self._ok = True

    @inline(.always)
    def is_ok(self) -> Bool:
        return self._ok

    @inline(.always)
    def take(self) raises JsonError -> Self.T:
        if not self._ok:
            raise JsonError.syntax("Invalid scalar value.")
        return self._val

    @inline(.always)
    def unsafe_take_value(self) -> Self.T:
        if not self._ok:
            abort("Unable to take a Value on an Err ScalarResult.")
        return self._val

    @inline(.always)
    def or_else(self, default: Self.T) -> Self.T:
        return self._val if self._ok else default

    @inline(.always)
    def as_optional(self) -> Optional[Self.T]:
        if self._ok:
            return self._val
        return None


__union Result[T: Movable, E: Movable & Writable & Deinitable = JsonError](
    not Deinitable else (
        "Result must be consumed via take(), unwrap_value(), forget(), or"
        " pattern matching"
    ),
):
    """Explicitly consumed result type returned by non-raising and `comptime` APIs.
    """

    case err(Self.E)
    case ok(Self.T)

    @inline(.always)
    def is_ok(self) -> Bool:
        if case .ok(_) = self:
            return True
        return False

    @inline(.always)
    def is_err(self) -> Bool:
        if case .err(_) = self:
            return True
        return False

    @inline(.always)
    def forget(deinit self) where conforms_to(Self.T, Deinitable):
        pass

    @inline(.always)
    def unsafe_take_value(deinit self, out o: Self.T):
        """Take the `ok` payload. Caller must verify the variant is `.ok`."""
        # SAFETY: Caller verified the active variant is `.ok` (discriminant 1).
        o = Pointer(
            to=self._unsafe_get_enum_payload[1]()[0]
        ).unsafe_take_pointee()
        forget_deinit(self^)

    @inline(.always)
    def unsafe_take_error(deinit self, out o: Self.E):
        """Take the `err` payload. Caller must verify the variant is `.err`."""
        # SAFETY: Caller verified the active variant is `.err` (discriminant 0).
        o = Pointer(
            to=self._unsafe_get_enum_payload[0]()[0]
        ).unsafe_take_pointee()
        forget_deinit(self^)

    @inline(.always)
    def unwrap_value(deinit self) -> Self.T:
        """Take the `ok` payload or abort if `.err`."""
        if case .err(_) = self:
            abort("Unable to take a value on an err Result.")
        return self^.unsafe_take_value()

    @inline(.always)
    def unwrap_error(deinit self) -> Self.E:
        """Take the `err` payload or abort if `.ok`."""
        if case .ok(_) = self:
            abort("Unable to take an error on an ok Result.")
        return self^.unsafe_take_error()

    @inline(.always)
    def take_error(
        deinit self,
    ) raises JsonError -> Self.E where conforms_to(Self.T, Deinitable):
        """Take the `err` payload or raise if `.ok`."""
        if case .ok(_) = self:
            self^.forget()
            raise JsonError.type_mismatch(
                "Result holds an ok value, not an err."
            )
        return self^.unsafe_take_error()

    @inline(.always)
    def take(deinit self) raises Self.E -> Self.T:
        """Take the `ok` payload or raise the contained `err`."""
        if case .err(_) = self:
            raise self^.unsafe_take_error()
        return self^.unsafe_take_value()

    @inline(.always)
    def as_optional(deinit self) -> Optional[Self.T]:
        """Convert to `Optional`, discarding any `err` payload."""
        if case .err(_) = self:
            _ = self^.unsafe_take_error()
            return None
        return self^.unsafe_take_value()

    @inline(.always)
    def or_else(
        deinit self, var default: Self.T
    ) -> Self.T where conforms_to(Self.T, Deinitable):
        """Take the `ok` payload or return `default` on `.err`."""
        if case .err(_) = self:
            self^.forget()
            return default^
        return self^.unsafe_take_value()
