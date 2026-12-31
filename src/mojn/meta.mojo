"""Public read-only compile-time metadata queries for `mojn` `@__annotation(json_attr.*)` types.

Exposes clean, zero-private-API wrappers over `mojn`'s internal annotation and
type classification helpers so downstream schema registries (such as
`perno_web_mojn` OpenAPI 3.1 adapters) can inspect `json_attr.*` modifiers,
enum/union shapes, and `OneOf[*Ts]` wrappers without importing private Mojo
compiler traits or `mojn` internal modules.
"""

from ._compat import EnumLike, TypeList, __Union, downcast
from .types.attr import (
    CaseStyle,
    _effective_case_name,
    _effective_field_name,
    _field_alias_at,
    _field_alias_count,
    _field_explicit_rename,
    _field_has_default_init,
    _field_has_default_value,
    _field_is_flattened,
    _field_is_skipped,
    _field_skip_if_empty,
    _field_skip_if_none,
    _struct_deny_unknown,
    _type_rename_all,
    _union_content,
    _union_tag,
)
from .types.reflection import (
    _IsFieldlessEnum,
    _IsValidJsonUnion,
    _VariantConstructible,
)
from .types.schema import _is_schema_field_required


def type_rename_all[T: AnyType]() -> Optional[CaseStyle]:
    """Return the `CaseStyle` configured via `@__annotation(json_attr.rename_all(...))` on `T`, if any.
    """
    return _type_rename_all[T]()


def struct_deny_unknown[T: AnyType]() -> Bool:
    """Return `True` if `T` is annotated with `@__annotation(json_attr.deny_unknown_fields)`.
    """
    return _struct_deny_unknown[T]()


def union_tag[E: AnyType]() -> Optional[StaticString]:
    """Return the tag key configured via `@__annotation(json_attr.tag(...))` on `__union` `E`, if any.
    """
    return _union_tag[E]()


def union_content[E: AnyType]() -> Optional[StaticString]:
    """Return the content key configured via `@__annotation(json_attr.content(...))` on `__union` `E`, if any.
    """
    return _union_content[E]()


def field_explicit_rename[T: AnyType, idx: Int]() -> Optional[StaticString]:
    """Return the explicit `json_attr.rename(...)` name on field `idx` of struct `T`, if any.
    """
    return _field_explicit_rename[T, idx]()


def effective_field_name[T: AnyType, idx: Int]() -> StaticString:
    """Return the effective JSON key name for field `idx` of struct `T` (`rename` > `rename_all` > field name).
    """
    return _effective_field_name[T, idx]()


def enum_case_count[E: AnyType]() -> Int:
    """Return the number of cases in `__enum` or `__union` `E` (or `0` for non-enum types).
    """
    comptime if conforms_to(E, EnumLike):
        return TypeList[
            Trait=AnyType, downcast[E, EnumLike]._enum_case_types
        ].length
    return 0


def effective_case_name[E: AnyType, idx: Int]() -> StaticString:
    """Return the effective JSON case name for case `idx` of `__enum` or `__union` `E`.
    """
    comptime assert conforms_to(
        E, EnumLike
    ), "effective_case_name requires an __enum or __union type"
    return _effective_case_name[downcast[E, EnumLike], idx]()


def field_is_skipped[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` has `@__annotation(json_attr.skip)`.
    """
    return _field_is_skipped[T, idx]()


def field_is_flattened[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` has `@__annotation(json_attr.flatten)`.
    """
    return _field_is_flattened[T, idx]()


def field_skip_if_none[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` has `@__annotation(json_attr.skip_if_none)`.
    """
    return _field_skip_if_none[T, idx]()


def field_skip_if_empty[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` has `@__annotation(json_attr.skip_if_empty)`.
    """
    return _field_skip_if_empty[T, idx]()


def field_has_default_value[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` has `@__annotation(json_attr.default(...))`.
    """
    return _field_has_default_value[T, idx]()


def field_has_default_init[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` has `@__annotation(json_attr.default_init)`.
    """
    return _field_has_default_init[T, idx]()


def field_has_default[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` has either `json_attr.default(...)` or `json_attr.default_init`.
    """
    return (
        _field_has_default_value[T, idx]() or _field_has_default_init[T, idx]()
    )


def field_is_required[T: AnyType, idx: Int]() -> Bool:
    """Return `True` if field `idx` of `T` is required in JSON Schema (not skipped, flattened, optional, or defaulted).
    """
    return _is_schema_field_required[T, idx]()


def field_alias_count[T: AnyType, idx: Int]() -> Int:
    """Return the number of `@__annotation(json_attr.alias(...))` annotations on field `idx` of `T`.
    """
    return _field_alias_count[T, idx]()


def field_alias_at[T: AnyType, idx: Int, target_alias: Int]() -> StaticString:
    """Return the `target_alias`-th alias name on field `idx` of `T`."""
    return _field_alias_at[T, idx, target_alias]()


def is_fieldless_enum[T: AnyType]() -> Bool:
    """Return `True` if `T` is a fieldless `__enum`."""
    return _IsFieldlessEnum[T]


def is_json_union[T: AnyType]() -> Bool:
    """Return `True` if `T` is a JSON-serializable `__union`."""
    comptime if conforms_to(T, __Union):
        return _IsValidJsonUnion[downcast[T, __Union]]
    return False


def is_one_of[T: AnyType]() -> Bool:
    """Return `True` if `T` is a `OneOf[*Ts]` wrapper."""
    return conforms_to(T, _VariantConstructible)
