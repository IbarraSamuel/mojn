"""Isolated Mojo 1.3 compiler and stdlib compatibility layer for `mojn`.

Every private Mojo compiler/stdlib hook used by `mojn` is centralized in this
module so toolchain upgrades require patching only `src/mojn/_compat/`.
"""

from std.atomic import Atomic
from std.builtin._enum import EnumLike, __Enum, __Union, __UnionStorage
from std.builtin._format_float import _to_decimal, cache_f64
from std.builtin.globals import global_constant
from std.builtin.rebind import downcast, rebind_var
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import ParameterList, TypeList, _MLIR
from std.collections.string.string_span import (
    _get_kgen_string,
    get_static_string,
)
from std.ffi import c_int, c_size_t, c_ssize_t, c_uint, external_call
from std.memory import MaybeUninit, MutPointer, Pointer, forget_deinit
from std.sys import CompilationTarget, align_of, size_of
from std.sys._libc_errno import ErrNo, get_errno

comptime _ZERO_U64: UInt64 = 0
comptime _COMPTIME_DEFAULT_SEED: UInt64 = 0x9E3779B97F4A7C15

# Re-export Dragonbox f64 table and decimal converter under stable internal names.
comptime dragonbox_cache_f64 = cache_f64
comptime to_decimal = _to_decimal

# Dict internal field layout (isolated from reflection.mojo / ser.mojo / direct.mojo).
comptime DictEntryType[DictT: Iterable] = downcast[
    reflect[DictT.IteratorType[origin_of()]].FieldAt[0].T, Iterator
].Element

comptime DictKeyType[DictT: Iterable] = reflect[DictEntryType[DictT]].FieldAt[
    1
].T

comptime DictValType[DictT: Iterable] = reflect[DictEntryType[DictT]].FieldAt[
    2
].T


@inline(.always)
def has_cpu_feature[feature: StaticString]() -> Bool:
    """Return True if the active compilation target supports `feature`."""
    return CompilationTarget._has_feature[feature]()


@inline(.always)
def dynamic_shuffle_16(
    table: SIMD[.uint8, 16], indices: SIMD[.uint8, 16]
) -> SIMD[.uint8, 16]:
    """16-byte SIMD LUT shuffle (`vqtbl1q` / `pshufb` / `vpshufb`)."""
    return table._dynamic_shuffle(indices)


@inline(.always)
def get_libc_errno() -> ErrNo:
    """Return the current thread's C `errno`."""
    return get_errno()


@inline(.always)
def file_raw_fd(ref file: FileHandle) -> c_int:
    """Return the underlying POSIX file descriptor for an open `FileHandle`."""
    return file._get_raw_fd()._value


@inline(.always)
def union_payload_ptr[
    E: __Union,
    case_idx: Int,
](ref uv: E) -> Pointer[
    TypeList[Trait=AnyType, E._enum_case_types]()[case_idx],
    origin_of(uv),
]:
    """Return a pointer to case `case_idx`'s payload tuple inside `__union` `uv`.
    """
    return (
        uv.__get_enum_storage()
        .payload_ptr[case_idx]()
        .unsafe_origin_cast[origin_of(uv)]()
    )


def init_union_from_case_tuple[
    E: __Union & Movable & Deinitable,
    case_idx: Int,
](var case_tuple: TypeList[Trait=AnyType, E._enum_case_types]()[case_idx]) -> E:
    """Construct case `case_idx` of union `E` directly from its `CaseTuple` payload.
    """
    comptime Storage = __UnionStorage[E._enum_case_types]
    comptime CaseT = TypeList[Trait=AnyType, E._enum_case_types]()[case_idx]
    comptime assert conforms_to(CaseT, Movable)
    var out_uninit = MaybeUninit[E]()
    var storage_ptr = out_uninit.unsafe_ptr().unsafe_bitcast[Storage]()
    __get_address_as_uninit_lvalue(storage_ptr._get_kgen_pointer()) = Storage(
        unsafe_uninitialized=()
    )
    storage_ptr[]._discriminant() = Storage._Discriminant(from_int=case_idx)
    storage_ptr[].payload_ptr[case_idx]().unsafe_write(case_tuple^)
    return out_uninit^.unsafe_assume_init()


# ===-----------------------------------------------------------------------===#
# Lock-Free, Zero-TLS, TSan-Clean OS CSPRNG Default Hash Seed (`LD-5`)
# ===-----------------------------------------------------------------------===#


@inline(.never)
def _hash_seed_slot() -> MutPointer[Atomic[UInt64], MutUnsafeUntrackedOrigin]:
    """Process-wide zero-initialized BSS atomic slot holding the CSPRNG seed."""
    var raw = Pointer[UInt64, MutUnsafeUntrackedOrigin](
        kgen_pointer=__mlir_op.`pop.global_alloc`[
            name=_get_kgen_string["_mojn_key_index_hash_seed"](),
            count=Int(1).__mlir_index__(),
            _type=Pointer[
                UInt64, MutUnsafeUntrackedOrigin
            ]._mlir_kgen_pointer_type,
            alignment=align_of[UInt64]().__mlir_index__(),
            initializer=_ZERO_U64,
        ]()
    )
    return raw.unsafe_bitcast[Atomic[UInt64]]()


@inline(.never)
def os_random_u64() -> UInt64:
    """Read 8 random bytes from the OS CSPRNG (zero-TLS, thread-safe)."""
    if __is_run_in_comptime_interpreter:
        return _COMPTIME_DEFAULT_SEED

    var val: UInt64 = 0
    var dst = Pointer(to=val).unsafe_bitcast[NoneType]()
    comptime if CompilationTarget.is_macos():
        external_call["arc4random_buf", NoneType](
            dst, c_size_t(size_of[UInt64]())
        )
        return val
    elif CompilationTarget.is_linux():
        var filled = 0
        var base = Pointer(to=val).unsafe_bitcast[UInt8]()
        var attempts = 0
        while filled < size_of[UInt64]() and attempts < 16:
            attempts += 1
            var n = external_call["getrandom", c_ssize_t](
                base.unsafe_offset(filled).unsafe_bitcast[NoneType](),
                c_size_t(size_of[UInt64]() - filled),
                c_uint(0),
            )
            if n > 0:
                filled += Int(n)
            elif n < 0:
                # Retry on EINTR (errno 4 on Linux); abort loop on other errors.
                if Int(get_errno().value) == 4:
                    continue
                break
            else:
                break
        if filled == size_of[UInt64]():
            return val
        # Fallback mix with stack address if getrandom failed unexpectedly.
        return UInt64(Int(base)) ^ _COMPTIME_DEFAULT_SEED
    else:
        return UInt64(Int(dst)) ^ _COMPTIME_DEFAULT_SEED


@inline(.always)
def default_hash_seed() -> UInt64:
    """Return a non-zero process-wide CSPRNG hash seed (lock-free, zero-TLS, zero-alloc).
    """
    if __is_run_in_comptime_interpreter:
        return _COMPTIME_DEFAULT_SEED
    var slot = _hash_seed_slot()
    var cached = slot[].load[ordering=.acquire]()
    if cached != 0:
        return cached
    var fresh = os_random_u64()
    if fresh == 0:
        fresh = _COMPTIME_DEFAULT_SEED
    var expected = UInt64(0)
    if slot[].compare_exchange[
        success_ordering=.acquire_release, failure_ordering=.acquire
    ](expected, fresh):
        return fresh
    return expected
