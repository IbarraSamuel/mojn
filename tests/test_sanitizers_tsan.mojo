"""Multi-threaded TSan + ASan/LSan lifecycle & partial-unwind stress tests (Gate 9)."""

from std.collections import Array, List
from std.ffi import c_int, external_call
from std.memory import MutPointer, Pointer
from std.testing import TestSuite, assert_equal, assert_true

from mojn import (
    CursorParser,
    JsonError,
    JsonParser,
    Mode,
    ParseLimits,
    from_json,
    parse_json,
    to_json,
    try_from_json,
    try_parse_json,
)


@fieldwise_init
struct _SanitizerModel(Copyable, Equatable):
    var id: Int
    var name: String
    var tags: List[String]
    var score: Float64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.name == other.name
            and self.tags == other.tags
            and self.score == other.score
        )


def _run_worker_iteration(worker_id: Int) raises:
    # Build > 16-key object to trigger KeyIndex hash promotion + concurrent
    # lock-free `default_hash_seed()` initialization across threads.
    var obj = String("{")
    for k in range(24):
        if k > 0:
            obj += ","
        obj += '"field_' + String(k) + '":' + String(worker_id * 100 + k)
    obj += "}"

    var doc = parse_json[Mode.strict](obj)
    for k in range(24):
        if doc["field_" + String(k)].take[Int]() != worker_id * 100 + k:
            raise Error("unexpected value in strict doc")

    var edoc = parse_json[Mode.eager](obj)
    if edoc["field_23"].take[Int]() != worker_id * 100 + 23:
        raise Error("unexpected value in eager doc")

    var payload = (
        '{"id":'
        + String(worker_id)
        + ',"name":"worker_'
        + String(worker_id)
        + '","tags":["alpha","beta","gamma"],"score":12.5}'
    )
    var m = from_json[_SanitizerModel](payload, limits=ParseLimits.web())
    if m.id != worker_id or len(m.tags) != 3:
        raise Error("from_json mismatch")
    var out = to_json(m)
    var m2 = from_json[_SanitizerModel](out)
    if not (m2 == m):
        raise Error("roundtrip mismatch")

    var cp = CursorParser[Mode.strict]()
    var view = cp.query_pointer(payload, "/tags/2", limits=ParseLimits.web())
    if view.read_string_span() != "gamma":
        raise Error("cursor mismatch")


def _pthread_entry(
    arg: MutPointer[Int64, MutUntrackedOrigin],
) abi("C") -> Optional[MutPointer[Byte, MutUntrackedOrigin]]:
    var worker_id = Int(arg[])
    var ok: Int64 = 1
    try:
        for _ in range(16):
            _run_worker_iteration(worker_id)
    except:
        ok = 0
    arg[] = ok
    return None


def test_multithreaded_concurrent_seed_and_parse_tsan() raises:
    """Spawn 8 OS threads concurrently initializing `default_hash_seed()` and parsing JSON.
    """
    comptime NTHREADS = 8
    var tids = Array[UInt64, NTHREADS](fill=UInt64(0))
    var slots = Array[Int64, NTHREADS](fill=Int64(0))
    for i in range(NTHREADS):
        slots[i] = Int64(i)

    var fn_ptr = _pthread_entry
    var null_attr = Optional[MutPointer[Byte, MutUntrackedOrigin]](None)
    var null_ret = Optional[
        MutPointer[
            Optional[MutPointer[Byte, MutUntrackedOrigin]], MutUntrackedOrigin
        ]
    ](None)
    for i in range(NTHREADS):
        var tid_ptr = tids.unsafe_ptr().unsafe_offset(i)
        var arg_ptr = (
            slots.unsafe_ptr()
            .unsafe_offset(i)
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )
        var rc = external_call["pthread_create", c_int](
            tid_ptr,
            null_attr,
            fn_ptr,
            arg_ptr,
        )
        assert_equal(Int(rc), 0)

    for i in range(NTHREADS):
        var rc = external_call["pthread_join", c_int](tids[i], null_ret)
        assert_equal(Int(rc), 0)

    for i in range(NTHREADS):
        assert_equal(slots[i], Int64(1))


def test_partial_unwind_and_reusable_lifecycle_asan_lsan() raises:
    """Stress error-unwind paths (partial structs, arrays, Stage-1 growth) for zero leaks.
    """
    var jp = JsonParser()
    for i in range(50):
        # Partial struct init failure on field 3 (`tags` expects list of strings, gets int).
        var bad1 = (
            '{"id":1,"name":"heap_allocated_long_string_exceeding_sso_23_bytes",'
            '"tags":["one","two",999],"score":1.5}'
        )
        var r1 = try_from_json[_SanitizerModel](bad1)
        var r1_err = r1.is_err()
        r1^.forget()
        assert_true(r1_err)

        # Missing required field after allocating heap Strings/Lists.
        var bad2 = (
            '{"id":2,"name":"another_long_heap_allocated_string_for_lsan",'
            '"tags":["x","y","z"]}'
        )
        var r2 = try_from_json[_SanitizerModel](bad2)
        var r2_err = r2.is_err()
        r2^.forget()
        assert_true(r2_err)

        # Reusable JsonParser across varying sizes + error cases.
        var ok_doc = jp.parse(
            '{"a":' + String(i) + ',"items":[1,2,3,4,5,6,7,8,9,10]}'
        )
        assert_equal(ok_doc["a"].take[Int](), i)
        var bad_doc = try_parse_json(
            '{"a":1,"bad":[1,2,3', limits=ParseLimits.web()
        )
        var bd_err = bad_doc.is_err()
        bad_doc^.forget()
        assert_true(bd_err)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
