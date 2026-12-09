"""Runtime safety limits and hash seeding configuration (`ParseLimits`)."""

from ._compat import default_hash_seed

comptime DEFAULT_MAX_DEPTH: Int = 512
comptime WEB_DEFAULT_MAX_DEPTH: Int = 64
comptime MAX_JSON_BYTES_HARD_LIMIT: Int = 0x7FFF_FFFF  # 2 GiB - 1 (UInt32 offset guard)


struct ParseLimits(Equatable, TrivialRegisterPassable, Writable):
    """Runtime resource bounds and optional deterministic hash seed for parsing.

    Fields:
        max_depth: Maximum JSON container nesting depth (`512` default; `64`
            recommended for untrusted web requests on 64-256 KiB fibers).
        max_bytes: Maximum input payload size in bytes, clamped to
            `MAX_JSON_BYTES_HARD_LIMIT` (2 GiB - 1) for `UInt32` offset safety.
        max_nodes: Maximum number of parsed JSON values/nodes (`0` = unlimited,
            bounded only by input size). Enforced early in Stage-1 indexing and
            Stage-2 tape construction.
        hash_seed: Caller-supplied hash seed for `KeyIndex` (`0` = use lock-free
            process-wide OS CSPRNG seed; pass a non-zero seed from an injected
            PRNG such as `io.io_fill_random(...)` for deterministic simulation
            testing).
    """

    var max_depth: Int
    var max_bytes: Int
    var max_nodes: Int
    var hash_seed: UInt64

    @inline(.always)
    def __init__(
        out self,
        *,
        max_depth: Int = DEFAULT_MAX_DEPTH,
        max_bytes: Int = MAX_JSON_BYTES_HARD_LIMIT,
        max_nodes: Int = 0,
        hash_seed: UInt64 = 0,
    ):
        self.max_depth = max_depth
        self.max_bytes = max_bytes
        self.max_nodes = max_nodes
        self.hash_seed = hash_seed

    @staticmethod
    @inline(.always)
    def web(
        *,
        max_depth: Int = WEB_DEFAULT_MAX_DEPTH,
        max_bytes: Int = 2 * 1024 * 1024,
        max_nodes: Int = 0,
        hash_seed: UInt64 = 0,
    ) -> Self:
        """Return web-hardened limits suitable for untrusted network payloads.
        """
        return Self(
            max_depth=max_depth,
            max_bytes=max_bytes,
            max_nodes=max_nodes,
            hash_seed=hash_seed,
        )

    @inline(.always)
    def with_seed(self, seed: UInt64) -> Self:
        """Return a copy of `self` with `hash_seed` overridden when `seed != 0`.
        """
        if seed == 0:
            return self
        return Self(
            max_depth=self.max_depth,
            max_bytes=self.max_bytes,
            max_nodes=self.max_nodes,
            hash_seed=seed,
        )

    @inline(.always)
    def with_remaining_depth(self, used_depth: Int) -> Self:
        """Return limits adjusted for nested sub-parses after `used_depth` levels.
        """
        var rem = self.effective_max_depth() - used_depth
        if rem < 1:
            rem = 1
        return Self(
            max_depth=rem,
            max_bytes=self.max_bytes,
            max_nodes=self.max_nodes,
            hash_seed=self.hash_seed,
        )

    @inline(.always)
    def effective_max_depth(self) -> Int:
        return self.max_depth if self.max_depth > 0 else DEFAULT_MAX_DEPTH

    @inline(.always)
    def effective_max_bytes(self) -> Int:
        if self.max_bytes <= 0 or self.max_bytes > MAX_JSON_BYTES_HARD_LIMIT:
            return MAX_JSON_BYTES_HARD_LIMIT
        return self.max_bytes

    @inline(.always)
    def effective_stage1_max_tokens(self) -> Int:
        """Conservative Stage-1 structural token upper bound derived from `max_nodes`.

        A JSON document with `N` nodes contains at most `6 * N + 16` structural
        tokens (worst case: object entries with `"key": "val",`), so capping
        Stage-1 tokens here rejects adversarial inputs like `[[[[...` before
        allocating 4x input bytes without false-positiving valid documents.
        """
        if self.max_nodes <= 0:
            return 0
        if self.max_nodes > (MAX_JSON_BYTES_HARD_LIMIT - 16) // 6:
            return 0
        return self.max_nodes * 6 + 16

    @inline(.always)
    def resolved_seed(self) -> UInt64:
        """Return the effective non-zero hash seed (`hash_seed` or OS CSPRNG).
        """
        if self.hash_seed != 0:
            return self.hash_seed
        return default_hash_seed()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_depth == other.max_depth
            and self.max_bytes == other.max_bytes
            and self.max_nodes == other.max_nodes
            and self.hash_seed == other.hash_seed
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            t"ParseLimits(max_depth={self.max_depth},"
            t" max_bytes={self.max_bytes}, max_nodes={self.max_nodes},"
            t" hash_seed={self.hash_seed})"
        )
