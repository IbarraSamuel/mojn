"""Adaptive open-addressing hash index with seeded WyHash + cold-path SipHash-1-3 HashDoS defense."""

from std.collections import Array, ImmSpan, List, Span
from std.memory import ImmPointer, Pointer, bitcast, unsafe_memset_zero

from .._compat import default_hash_seed
from .decode import _decode_string_to_buf_impl, decode_string
from .node import KeySeg, NO_NODE, Node, NodeFlags

comptime KEY_ESCAPE_BIT: UInt32 = 0x80000000
comptime SMALL_OBJECT_LIMIT: Int = 8

comptime MAX_FAST_PROBE_LEN: Int = 64
comptime MAX_SIP_PROBE_LEN: Int = 128

comptime _WY_SECRET0: UInt64 = 0xA0761D6478BD642F
comptime _WY_SECRET1: UInt64 = 0xE7037ED1A0B428DB
comptime _WY_SECRET2: UInt64 = 0x8EBC6AF09C88C6E3
comptime _WY_SECRET3: UInt64 = 0x589965CC75374CC3


@inline(.always)
def _load_u64_unaligned(ptr: ImmPointer[Byte, _], offset: Int) -> UInt64:
    return bitcast[.uint64, 1](ptr.unsafe_load[width=8](offset))


@inline(.always)
def _load_u32_unaligned(ptr: ImmPointer[Byte, _], offset: Int) -> UInt32:
    return bitcast[.uint32, 1](ptr.unsafe_load[width=4](offset))


@inline(.always)
def _rotl64(x: UInt64, r: UInt64) -> UInt64:
    return (x << r) | (x >> (64 - r))


@inline(.always)
def _wymix(a: UInt64, b: UInt64) -> UInt64:
    """128-bit multiply-fold mixing step (hardware `mul` + `umulh`)."""
    var p = UInt128(a) * UInt128(b)
    return UInt64(p) ^ UInt64(p >> 64)


@inline(.always)
def _splitmix64(mut state: UInt64) -> UInt64:
    state += UInt64(0x9E3779B97F4A7C15)
    var z = state
    z = (z ^ (z >> 30)) * UInt64(0xBF58476D1CE4E5B9)
    z = (z ^ (z >> 27)) * UInt64(0x94D049BB133111EB)
    return z ^ (z >> 31)


@inline(.always)
def _bytes_equal(
    p1: ImmPointer[Byte, _], p2: ImmPointer[Byte, _], n: Int
) -> Bool:
    """Fast word-wise byte slice equality for known-equal length `n`."""
    if n <= 8:
        if n >= 4:
            return _load_u32_unaligned(p1, 0) == _load_u32_unaligned(
                p2, 0
            ) and _load_u32_unaligned(p1, n - 4) == _load_u32_unaligned(
                p2, n - 4
            )
        if n == 0:
            return True
        if p1[unsafe_offset=0] != p2[unsafe_offset=0]:
            return False
        if n == 1:
            return True
        if p1[unsafe_offset=1] != p2[unsafe_offset=1]:
            return False
        if n == 2:
            return True
        return p1[unsafe_offset=2] == p2[unsafe_offset=2]

    var i = 0
    while i + 8 < n:
        if _load_u64_unaligned(p1, i) != _load_u64_unaligned(p2, i):
            return False
        i += 8
    return _load_u64_unaligned(p1, n - 8) == _load_u64_unaligned(p2, n - 8)


@inline(.always)
def hash_raw_bytes_seeded(
    ptr: ImmPointer[Byte, _], length: Int, seed: UInt64
) -> UInt32:
    """Compute a fast seeded 128-bit multiply-fold 32-bit hash over `ptr[0..length]`.
    """
    var s = seed ^ _WY_SECRET0
    if length <= 8:
        var a: UInt64
        var b: UInt64
        if length >= 4:
            a = UInt64(_load_u32_unaligned(ptr, 0))
            b = UInt64(_load_u32_unaligned(ptr, length - 4))
        elif length > 0:
            var b0 = UInt64(ptr[unsafe_offset=0])
            var b1 = UInt64(ptr[unsafe_offset=length >> 1])
            var b2 = UInt64(ptr[unsafe_offset=length - 1])
            a = (b0 << 16) | (b1 << 8) | b2
            b = UInt64(length)
        else:
            a = 0
            b = 0
        var h = _wymix(a ^ s, b ^ _WY_SECRET1)
        h = _wymix(h ^ UInt64(length), _WY_SECRET2)
        return UInt32((h ^ (h >> 32)) & 0xFFFFFFFF)

    var h = _wymix(s, _WY_SECRET1)
    var i = 0
    while i + 8 < length:
        var w = _load_u64_unaligned(ptr, i)
        h = _wymix(w ^ h, _WY_SECRET2)
        i += 8
    var tail = _load_u64_unaligned(ptr, length - 8)
    h = _wymix(tail ^ h, _WY_SECRET3)
    h = _wymix(h ^ UInt64(length), _WY_SECRET1)
    return UInt32((h ^ (h >> 32)) & 0xFFFFFFFF)


@inline(.always)
def mix_parent_hash_seeded(
    key_hash: UInt32, parent: UInt32, seed: UInt64
) -> UInt32:
    """Combine a 32-bit key hash with its scoping parent node index using `seed`.
    """
    var x = (UInt64(parent) << 32) | UInt64(key_hash)
    var h = _wymix(x ^ seed, _WY_SECRET0)
    return UInt32((h ^ (h >> 32)) & 0xFFFFFFFF)


# --- Cold-Path Cryptographic SipHash-1-3 Fallback (HashDoS Defense) ---


@inline(.always)
def _sipround(mut v0: UInt64, mut v1: UInt64, mut v2: UInt64, mut v3: UInt64):
    v0 += v1
    v1 = _rotl64(v1, 13)
    v1 ^= v0
    v0 = _rotl64(v0, 32)
    v2 += v3
    v3 = _rotl64(v3, 16)
    v3 ^= v2
    v0 += v3
    v3 = _rotl64(v3, 21)
    v3 ^= v0
    v2 += v1
    v1 = _rotl64(v1, 17)
    v1 ^= v2
    v2 = _rotl64(v2, 32)


@inline(.never)
def siphash_1_3(
    ptr: ImmPointer[Byte, _], length: Int, k0: UInt64, k1: UInt64
) -> UInt64:
    """Cryptographic SipHash-1-3 PRF (Aumasson & Bernstein) used on collision upgrade.
    """
    var v0 = k0 ^ UInt64(0x736F6D6570736575)
    var v1 = k1 ^ UInt64(0x646F72616E646F6D)
    var v2 = k0 ^ UInt64(0x6C7967656E657261)
    var v3 = k1 ^ UInt64(0x7465646279746573)

    var i = 0
    while i + 8 <= length:
        var m = _load_u64_unaligned(ptr, i)
        v3 ^= m
        _sipround(v0, v1, v2, v3)
        v0 ^= m
        i += 8

    var b = UInt64(length & 0xFF) << 56
    var rem = length - i
    if rem >= 7:
        b |= UInt64(ptr[unsafe_offset=i + 6]) << 48
    if rem >= 6:
        b |= UInt64(ptr[unsafe_offset=i + 5]) << 40
    if rem >= 5:
        b |= UInt64(ptr[unsafe_offset=i + 4]) << 32
    if rem >= 4:
        b |= UInt64(ptr[unsafe_offset=i + 3]) << 24
    if rem >= 3:
        b |= UInt64(ptr[unsafe_offset=i + 2]) << 16
    if rem >= 2:
        b |= UInt64(ptr[unsafe_offset=i + 1]) << 8
    if rem >= 1:
        b |= UInt64(ptr[unsafe_offset=i])

    v3 ^= b
    _sipround(v0, v1, v2, v3)
    v0 ^= b

    v2 ^= UInt64(0xFF)
    _sipround(v0, v1, v2, v3)
    _sipround(v0, v1, v2, v3)
    _sipround(v0, v1, v2, v3)
    return v0 ^ v1 ^ v2 ^ v3


@inline(.never)
def siphash_key_parent(
    ptr: ImmPointer[Byte, _],
    length: Int,
    parent: UInt32,
    k0: UInt64,
    k1: UInt64,
) -> UInt32:
    """Compute a SipHash-1-3 32-bit hash bound to both key bytes and `parent`.
    """
    var kh = siphash_1_3(ptr, length, k0 ^ UInt64(parent), k1)
    return UInt32((kh ^ (kh >> 32)) & 0xFFFFFFFF)


@inline(.never)
def compute_escaped_key_hash_seeded(
    raw_bytes: ImmSpan[Byte, _],
    mut scratch: String,
    seed: UInt64,
    use_siphash: Bool,
    parent: UInt32,
    sip_k0: UInt64,
    sip_k1: UInt64,
) -> UInt32:
    """Decode an escaped key into `scratch` and return its parent-mixed logical hash.
    """
    var n = len(raw_bytes)
    if n <= 256:
        var sbuf = Array[Byte, 256](uninitialized=True)
        var err_msg: StaticString = ""
        var written = _decode_string_to_buf_impl[False](
            raw_bytes, NodeFlags.has_escape, sbuf.unsafe_ptr(), err_msg
        )
        if use_siphash:
            return siphash_key_parent(
                sbuf.unsafe_ptr(), written, parent, sip_k0, sip_k1
            )
        var kh = hash_raw_bytes_seeded(sbuf.unsafe_ptr(), written, seed)
        return mix_parent_hash_seeded(kh, parent, seed)
    scratch.resize(unsafe_uninit_length=0)
    var dst = scratch.unsafe_ptr_mut(n)
    var err_msg: StaticString = ""
    var written = _decode_string_to_buf_impl[False](
        raw_bytes, NodeFlags.has_escape, dst, err_msg
    )
    scratch.resize(unsafe_uninit_length=written)
    var sp = scratch.as_bytes().unsafe_ptr()
    if use_siphash:
        return siphash_key_parent(sp, written, parent, sip_k0, sip_k1)
    var kh = hash_raw_bytes_seeded(sp, written, seed)
    return mix_parent_hash_seeded(kh, parent, seed)


@inline(.never)
def _escaped_key_matches_bytes(
    raw_ptr: ImmPointer[Byte, _],
    raw_n: Int,
    tgt_ptr: ImmPointer[Byte, _],
    tgt_n: Int,
) -> Bool:
    """Compare an escaped raw JSON key slice against an unescaped byte span."""
    var raw_key = Span(unsafe_ptr=raw_ptr, length=raw_n)
    if raw_n <= 256:
        var sbuf = Array[Byte, 256](uninitialized=True)
        var err_msg: StaticString = ""
        var written = _decode_string_to_buf_impl[True](
            raw_key, NodeFlags.has_escape, sbuf.unsafe_ptr(), err_msg
        )
        if written < 0 or written != tgt_n:
            return False
        return _bytes_equal(sbuf.unsafe_ptr(), tgt_ptr, tgt_n)
    var r = decode_string(raw_key, NodeFlags.has_escape)
    if case .ok(_) = r:
        var s = r^.unsafe_take_value()
        var sb = s.as_bytes()
        return len(sb) == tgt_n and _bytes_equal(
            sb.unsafe_ptr(), tgt_ptr, tgt_n
        )
    _ = r^.unsafe_take_error()
    return False


@inline(.never)
def keys_equal_slow(
    s1: UInt32,
    l1: UInt32,
    esc1: Bool,
    s2: UInt32,
    l2: UInt32,
    esc2: Bool,
    doc_bytes: ImmSpan[Byte, _],
) -> Bool:
    """Compare two key segments when at least one contains escape sequences."""
    var d_ptr = doc_bytes.unsafe_ptr()
    if esc1 and not esc2:
        return _escaped_key_matches_bytes(
            d_ptr.unsafe_offset(Int(s1)),
            Int(l1),
            d_ptr.unsafe_offset(Int(s2)),
            Int(l2),
        )
    if esc2 and not esc1:
        return _escaped_key_matches_bytes(
            d_ptr.unsafe_offset(Int(s2)),
            Int(l2),
            d_ptr.unsafe_offset(Int(s1)),
            Int(l1),
        )

    var str1 = String()
    if esc1:
        var r1 = decode_string(
            doc_bytes[Int(s1) : Int(s1 + l1)], NodeFlags.has_escape
        )
        if case .ok(_) = r1:
            str1 = r1^.unsafe_take_value()
        else:
            _ = r1^.unsafe_take_error()
    else:
        str1 = String(
            StringSpan(unsafe_from_utf8=doc_bytes[Int(s1) : Int(s1 + l1)])
        )

    var str2 = String()
    if esc2:
        var r2 = decode_string(
            doc_bytes[Int(s2) : Int(s2 + l2)], NodeFlags.has_escape
        )
        if case .ok(_) = r2:
            str2 = r2^.unsafe_take_value()
        else:
            _ = r2^.unsafe_take_error()
    else:
        str2 = String(
            StringSpan(unsafe_from_utf8=doc_bytes[Int(s2) : Int(s2 + l2)])
        )

    return str1 == str2


struct KeySlot(TrivialRegisterPassable):
    """16-byte entry in the open-addressing key index hash table."""

    var parent: UInt32
    var node_idx: UInt32
    var hash_val: UInt32
    var key_len_flags: UInt32

    @inline(.always)
    def __init__(
        out self,
        parent: UInt32 = 0,
        node_idx: UInt32 = 0,
        hash_val: UInt32 = 0,
        key_len_flags: UInt32 = 0,
    ):
        self.parent = parent
        self.node_idx = node_idx
        self.hash_val = hash_val
        self.key_len_flags = key_len_flags

    @inline(.always)
    def is_empty(self) -> Bool:
        return self.node_idx == 0


struct KeyIndex(Movable):
    """Flat open-addressing hash index with seeded WyHash and automatic SipHash-1-3 upgrade.

    Objects with `<= SMALL_OBJECT_LIMIT` (8) keys incur zero hash allocations.
    Wider objects use a fast seeded 128-bit multiply-fold hash; if any insertion
    exceeds `MAX_FAST_PROBE_LEN` (64) probes, the table upgrades once to
    cryptographic SipHash-1-3 (never degrading to O(N^2) linear scans), and
    fails fast if SipHash ever exceeds `MAX_SIP_PROBE_LEN` (128) probes.
    """

    var slots: List[KeySlot]
    var count: Int
    var mask: Int
    var grow_at: Int
    var seed: UInt64
    var sip_k0: UInt64
    var sip_k1: UInt64
    var use_siphash: Bool

    @inline(.always)
    def __init__(out self, seed: UInt64 = 0):
        self.slots = List[KeySlot]()
        self.count = 0
        self.mask = 0
        self.grow_at = 0
        self.seed = seed
        self.sip_k0 = 0
        self.sip_k1 = 0
        self.use_siphash = False

    @inline(.always)
    def _ensure_seed(mut self):
        if self.seed == 0:
            self.seed = default_hash_seed()

    @inline(.always)
    def _hash_key_span(
        self,
        parent: UInt32,
        start: UInt32,
        length: UInt32,
        has_esc: Bool,
        doc_bytes: ImmSpan[Byte, _],
        mut esc_scratch: String,
    ) -> UInt32:
        if not has_esc:
            var kp = doc_bytes.unsafe_ptr().unsafe_offset(Int(start))
            if not self.use_siphash:
                var kh = hash_raw_bytes_seeded(kp, Int(length), self.seed)
                return mix_parent_hash_seeded(kh, parent, self.seed)
            return siphash_key_parent(
                kp, Int(length), parent, self.sip_k0, self.sip_k1
            )
        return compute_escaped_key_hash_seeded(
            doc_bytes[Int(start) : Int(start + length)],
            esc_scratch,
            self.seed,
            self.use_siphash,
            parent,
            self.sip_k0,
            self.sip_k1,
        )

    @inline(.never)
    def _init_or_grow(mut self, doc_len: Int):
        self._ensure_seed()
        var old_cap = len(self.slots)
        var new_cap: Int
        if old_cap == 0:
            var target = max(64, doc_len // 16)
            if target > 262144:
                target = 262144
            new_cap = 64
            while new_cap < target:
                new_cap <<= 1
        else:
            new_cap = old_cap << 1

        var new_mask = new_cap - 1
        # SAFETY: `unsafe_memset_zero` initializes all `new_cap` slots (`KeySlot`
        # is `TrivialRegisterPassable` with all-zero representing an empty slot).
        var new_slots = List[KeySlot](unsafe_uninit_length=new_cap)
        unsafe_memset_zero(new_slots.unsafe_ptr(), new_cap)

        if old_cap > 0:
            var old_ptr = self.slots.unsafe_ptr()
            var new_ptr = new_slots.unsafe_ptr()
            for i in range(old_cap):
                var old_slot = old_ptr[unsafe_offset=i]
                if not old_slot.is_empty():
                    var idx = Int(old_slot.hash_val) & new_mask
                    while not new_ptr[unsafe_offset=idx].is_empty():
                        idx = (idx + 1) & new_mask
                    new_ptr[unsafe_offset=idx] = old_slot

        self.slots = new_slots^
        self.mask = new_mask
        self.grow_at = (new_cap * 7) // 10

    @inline(.never)
    def _upgrade_to_siphash(
        mut self,
        nodes_ptr: ImmPointer[Node, _],
        doc_bytes: ImmSpan[Byte, _],
        mut esc_scratch: String,
    ) -> Bool:
        """Cold-path upgrade from fast seeded WyHash to cryptographic SipHash-1-3.

        Derives independent 128-bit SipHash keys deterministically from `self.seed`
        (preserving DST reproducibility when a caller injects a seed) and rehashes
        all existing slots with a strict `MAX_SIP_PROBE_LEN` cap.
        """
        self._ensure_seed()
        var st = self.seed ^ UInt64(0xD1B54A32D192ED03)
        self.sip_k0 = _splitmix64(st)
        self.sip_k1 = _splitmix64(st)
        self.use_siphash = True

        var cap = len(self.slots)
        if cap == 0:
            return True
        var new_cap = cap
        var new_mask = new_cap - 1
        var new_slots = List[KeySlot](unsafe_uninit_length=new_cap)
        unsafe_memset_zero(new_slots.unsafe_ptr(), new_cap)

        var old_ptr = self.slots.unsafe_ptr()
        var new_ptr = new_slots.unsafe_ptr()
        for i in range(cap):
            var old_slot = old_ptr[unsafe_offset=i]
            if old_slot.is_empty():
                continue
            ref node = nodes_ptr[unsafe_offset=Int(old_slot.node_idx)]
            var has_esc = (old_slot.key_len_flags & KEY_ESCAPE_BIT) != 0
            var h = self._hash_key_span(
                old_slot.parent,
                node.key_start,
                node.key_len,
                has_esc,
                doc_bytes,
                esc_scratch,
            )
            var idx = Int(h) & new_mask
            var probes = 0
            while not new_ptr[unsafe_offset=idx].is_empty():
                probes += 1
                if probes > MAX_SIP_PROBE_LEN:
                    return False
                idx = (idx + 1) & new_mask
            new_ptr[unsafe_offset=idx] = KeySlot(
                old_slot.parent,
                old_slot.node_idx,
                h,
                old_slot.key_len_flags,
            )

        self.slots = new_slots^
        self.mask = new_mask
        return True

    @inline(.always)
    def _insert_or_overwrite_slot(
        mut self,
        parent: UInt32,
        node_idx: UInt32,
        seg: KeySeg,
        h_in: UInt32,
        klen_flags: UInt32,
        nodes_ptr: ImmPointer[Node, _],
        doc_bytes: ImmSpan[Byte, _],
        mut esc_scratch: String,
    ) -> Bool:
        if self.count >= self.grow_at:
            self._init_or_grow(len(doc_bytes))
        var h = h_in
        var idx = Int(h) & self.mask
        var s_ptr = self.slots.unsafe_ptr()
        var doc_ptr = doc_bytes.unsafe_ptr()
        var max_probes = (
            MAX_SIP_PROBE_LEN if self.use_siphash else MAX_FAST_PROBE_LEN
        )
        var probes = 0

        while True:
            var slot = s_ptr[unsafe_offset=idx]
            if slot.is_empty():
                s_ptr[unsafe_offset=idx] = KeySlot(
                    parent, node_idx, h, klen_flags
                )
                self.count += 1
                return True
            if slot.parent == parent and slot.hash_val == h:
                if not seg.has_escape and slot.key_len_flags == seg.len:
                    ref node = nodes_ptr[unsafe_offset=Int(slot.node_idx)]
                    if _bytes_equal(
                        doc_ptr.unsafe_offset(Int(seg.start)),
                        doc_ptr.unsafe_offset(Int(node.key_start)),
                        Int(seg.len),
                    ):
                        # Last-write-wins for duplicate JSON keys.
                        s_ptr[unsafe_offset=idx] = KeySlot(
                            parent, node_idx, h, klen_flags
                        )
                        return True
                elif seg.has_escape or (
                    (slot.key_len_flags & KEY_ESCAPE_BIT) != 0
                ):
                    ref node = nodes_ptr[unsafe_offset=Int(slot.node_idx)]
                    var node_esc = (slot.key_len_flags & KEY_ESCAPE_BIT) != 0
                    if keys_equal_slow(
                        seg.start,
                        seg.len,
                        seg.has_escape,
                        node.key_start,
                        node.key_len,
                        node_esc,
                        doc_bytes,
                    ):
                        s_ptr[unsafe_offset=idx] = KeySlot(
                            parent, node_idx, h, klen_flags
                        )
                        return True
            probes += 1
            if probes > max_probes:
                if not self.use_siphash:
                    if not self._upgrade_to_siphash(
                        nodes_ptr, doc_bytes, esc_scratch
                    ):
                        return False
                    h = self._hash_key_span(
                        parent,
                        seg.start,
                        seg.len,
                        seg.has_escape,
                        doc_bytes,
                        esc_scratch,
                    )
                    idx = Int(h) & self.mask
                    s_ptr = self.slots.unsafe_ptr()
                    max_probes = MAX_SIP_PROBE_LEN
                    probes = 0
                    continue
                return False
            idx = (idx + 1) & self.mask

    @inline(.never)
    def _promote_object(
        mut self,
        parent: UInt32,
        seg: KeySeg,
        new_node_idx: UInt32,
        mut nodes: List[Node],
        doc_bytes: ImmSpan[Byte, _],
        mut esc_scratch: String,
    ) -> Bool:
        self._ensure_seed()
        var doc_len = len(doc_bytes)
        if self.count + SMALL_OBJECT_LIMIT + 1 >= self.grow_at:
            self._init_or_grow(doc_len)

        var n_ptr = nodes.unsafe_ptr()
        var curr = n_ptr[unsafe_offset=Int(parent)].first_child
        while curr != NO_NODE:
            ref cnode = n_ptr[unsafe_offset=Int(curr)]
            var has_esc = (cnode.key_flags & NodeFlags.has_escape) != 0
            var h = self._hash_key_span(
                parent,
                cnode.key_start,
                cnode.key_len,
                has_esc,
                doc_bytes,
                esc_scratch,
            )
            var klf = cnode.key_len | (KEY_ESCAPE_BIT if has_esc else 0)
            var cseg = KeySeg(
                cnode.key_start, cnode.key_len, cnode.key_tag, has_esc
            )
            if not self._insert_or_overwrite_slot(
                parent, curr, cseg, h, klf, n_ptr, doc_bytes, esc_scratch
            ):
                return False
            curr = cnode.next_sibling

        var nh = self._hash_key_span(
            parent,
            seg.start,
            seg.len,
            seg.has_escape,
            doc_bytes,
            esc_scratch,
        )
        var nklf = seg.len | (KEY_ESCAPE_BIT if seg.has_escape else 0)
        if not self._insert_or_overwrite_slot(
            parent, new_node_idx, seg, nh, nklf, n_ptr, doc_bytes, esc_scratch
        ):
            return False
        n_ptr[unsafe_offset=Int(parent)].flags |= NodeFlags.indexed
        return True

    @inline(.always)
    def index_child(
        mut self,
        parent: UInt32,
        seg: KeySeg,
        new_node_idx: UInt32,
        mut nodes: List[Node],
        doc_bytes: ImmSpan[Byte, _],
        mut esc_scratch: String,
    ) -> Bool:
        """Record `new_node_idx` under `parent`, promoting to O(1) hash when > `SMALL_OBJECT_LIMIT`.

        Returns `False` only if even the SipHash-1-3 fallback exceeds `MAX_SIP_PROBE_LEN`.
        """
        var n_ptr = nodes.unsafe_ptr()
        ref pnode = n_ptr[unsafe_offset=Int(parent)]
        if (pnode.flags & NodeFlags.indexed) == 0:
            if Int(pnode.len) < SMALL_OBJECT_LIMIT:
                return True
            return self._promote_object(
                parent, seg, new_node_idx, nodes, doc_bytes, esc_scratch
            )

        var h = self._hash_key_span(
            parent,
            seg.start,
            seg.len,
            seg.has_escape,
            doc_bytes,
            esc_scratch,
        )
        var klf = seg.len | (KEY_ESCAPE_BIT if seg.has_escape else 0)
        return self._insert_or_overwrite_slot(
            parent, new_node_idx, seg, h, klf, n_ptr, doc_bytes, esc_scratch
        )

    @inline(.always)
    def find_by_bytes(
        self,
        parent: UInt32,
        key: ImmSpan[Byte, _],
        nodes_ptr: ImmPointer[Node, _],
        doc_ptr: ImmPointer[Byte, _],
    ) -> UInt32:
        """Find a child node by raw UTF-8 byte slice within `parent` (last-write-wins).
        """
        ref pnode = nodes_ptr[unsafe_offset=Int(parent)]
        if pnode.len == 0:
            return NO_NODE

        var key_ptr = key.unsafe_ptr()
        var key_n = len(key)
        var key_n_u32 = UInt32(key_n)

        if (pnode.flags & NodeFlags.indexed) == 0:
            var first_b: Byte = key_ptr[unsafe_offset=0] if key_n > 0 else 0
            var found = NO_NODE
            var curr = pnode.first_child
            while curr != NO_NODE:
                ref cnode = nodes_ptr[unsafe_offset=Int(curr)]
                if (cnode.key_flags & NodeFlags.has_escape) == 0:
                    if cnode.key_len == key_n_u32 and cnode.key_tag == first_b:
                        if _bytes_equal(
                            doc_ptr.unsafe_offset(Int(cnode.key_start)),
                            key_ptr,
                            key_n,
                        ):
                            found = curr
                else:
                    if _escaped_key_matches_bytes(
                        doc_ptr.unsafe_offset(Int(cnode.key_start)),
                        Int(cnode.key_len),
                        key_ptr,
                        key_n,
                    ):
                        found = curr
                curr = cnode.next_sibling
            return found

        var h: UInt32
        if not self.use_siphash:
            h = mix_parent_hash_seeded(
                hash_raw_bytes_seeded(key_ptr, key_n, self.seed),
                parent,
                self.seed,
            )
        else:
            h = siphash_key_parent(
                key_ptr, key_n, parent, self.sip_k0, self.sip_k1
            )
        var idx = Int(h) & self.mask
        var s_ptr = self.slots.unsafe_ptr()

        while True:
            var slot = s_ptr[unsafe_offset=idx]
            if slot.is_empty():
                return NO_NODE
            if slot.parent == parent and slot.hash_val == h:
                if slot.key_len_flags == key_n_u32:
                    ref node = nodes_ptr[unsafe_offset=Int(slot.node_idx)]
                    if _bytes_equal(
                        doc_ptr.unsafe_offset(Int(node.key_start)),
                        key_ptr,
                        key_n,
                    ):
                        return slot.node_idx
                elif (slot.key_len_flags & KEY_ESCAPE_BIT) != 0:
                    ref node = nodes_ptr[unsafe_offset=Int(slot.node_idx)]
                    if _escaped_key_matches_bytes(
                        doc_ptr.unsafe_offset(Int(node.key_start)),
                        Int(node.key_len),
                        key_ptr,
                        key_n,
                    ):
                        return slot.node_idx
            idx = (idx + 1) & self.mask
