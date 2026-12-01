"""Throughput benchmarks for `mojson` parsing modes, lookup, direct `from_json`, and `to_json`."""

from std.time import perf_counter_ns

from mojson import Kind, Mode, from_json, parse_json, to_json


@fieldwise_init
struct BenchItem(Copyable, Movable):
    var id: Int64
    var serial: Int64
    var name: String
    var active: Bool
    var price: Float64


def _make_corpus(n: Int) -> String:
    var out = String("[")
    for i in range(n):
        if i > 0:
            out += ","
        out += String(
            t'{{"id":{i},"serial":{100000 + i},"name":"BRAND-OPTIC-{i}","active":true,"price":129.95}}'
        )
    out += "]"
    return out^


def main() raises:
    var corpus = _make_corpus(5000)
    var nbytes = Float64(corpus.byte_length())
    var iters = 20

    # 1. Mode.Strict flat-tape parse
    var t0 = perf_counter_ns()
    for _ in range(iters):
        var doc = parse_json[Mode.Strict](corpus)
        _ = len(doc)
    var dt_strict = Float64(perf_counter_ns() - t0) / Float64(iters)

    # 2. Mode.Trusted flat-tape parse
    t0 = perf_counter_ns()
    for _ in range(iters):
        var doc = parse_json[Mode.Trusted](corpus)
        _ = len(doc)
    var dt_trusted = Float64(perf_counter_ns() - t0) / Float64(iters)

    # 3. Mode.Eager parse + materialize
    t0 = perf_counter_ns()
    for _ in range(iters):
        var doc = parse_json[Mode.Eager](corpus)
        _ = len(doc)
    var dt_eager = Float64(perf_counter_ns() - t0) / Float64(iters)

    # 4. Zero-tape direct `from_json[List[BenchItem]]`
    t0 = perf_counter_ns()
    var items = List[BenchItem]()
    for _ in range(iters):
        items = from_json[List[BenchItem]](corpus)
    var dt_direct = Float64(perf_counter_ns() - t0) / Float64(iters)

    # 5. Tape + `take[List[BenchItem]]`
    t0 = perf_counter_ns()
    for _ in range(iters):
        var doc = parse_json[Mode.Strict](corpus)
        items = doc.take[List[BenchItem]]()
    var dt_tape_take = Float64(perf_counter_ns() - t0) / Float64(iters)

    # 6. `to_json(items)`
    t0 = perf_counter_ns()
    var ser_len = 0
    for _ in range(iters):
        var s = to_json(items)
        ser_len = s.byte_length()
    var dt_ser = Float64(perf_counter_ns() - t0) / Float64(iters)

    print("Corpus size:", Int(nbytes), "bytes (5,000 objects)")
    print(
        "  parse_json[Strict]:        ",
        Int(nbytes / dt_strict * 1000.0),
        "MB/s",
    )
    print(
        "  parse_json[Trusted]:       ",
        Int(nbytes / dt_trusted * 1000.0),
        "MB/s",
    )
    print(
        "  parse_json[Eager]:         ", Int(nbytes / dt_eager * 1000.0), "MB/s"
    )
    print(
        "  from_json[List[Struct]]:   ",
        Int(nbytes / dt_direct * 1000.0),
        "MB/s",
    )
    print(
        "  tape + take[List[Struct]]: ",
        Int(nbytes / dt_tape_take * 1000.0),
        "MB/s",
    )
    print(
        "  to_json(List[Struct]):     ",
        Int(Float64(ser_len) / dt_ser * 1000.0),
        "MB/s",
    )
