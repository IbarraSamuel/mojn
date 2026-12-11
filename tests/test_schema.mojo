"""Comprehensive tests for OpenAPI 3.1 / JSON Schema 2020-12 emitter, `JsonSchemaOverride`, and `mojn.meta`."""

from std.collections import Array, Dict, List, Set, Span
from std.memory import MutPointer
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_true,
)

from mojn import (
    DEFAULT_SCHEMA_MAX_DEPTH,
    ByteBufferSink,
    CaseStyle,
    JsonDecoder,
    JsonDeserializable,
    JsonError,
    JsonErrorKind,
    JsonSchemaOverride,
    JsonSerializable,
    JsonSerializer,
    Mode,
    OneOf,
    json_attr,
    json_schema,
    parse_json,
    write_json_schema,
    write_json_to_sink,
    write_raw_to_sink,
)
from mojn.meta import (
    effective_case_name,
    effective_field_name,
    enum_case_count,
    field_alias_at,
    field_alias_count,
    field_explicit_rename,
    field_has_default,
    field_has_default_init,
    field_has_default_value,
    field_is_flattened,
    field_is_required,
    field_is_skipped,
    field_skip_if_empty,
    field_skip_if_none,
    is_fieldless_enum,
    is_json_union,
    is_one_of,
    struct_deny_unknown,
    type_rename_all,
    union_content,
    union_tag,
)


# --- Custom sink & codec fixtures ---


struct _TestSink(ByteBufferSink, Movable):
    var buf: List[Byte]
    var _len: Int

    def __init__(out self, capacity: Int = 256):
        var cap = max(capacity, 1)
        self.buf = List[Byte](capacity=cap)
        self.buf.resize(unsafe_uninit_length=self.buf.capacity())
        self._len = 0

    def as_str(ref self) -> StringSpan[origin_of(self.buf)]:
        return StringSpan(unsafe_from_utf8=Span(self.buf)[0 : self._len])

    def byte_len(self) -> Int:
        return self._len

    def ensure_spare(mut self, min_spare: Int):
        var need = self._len + min_spare
        if len(self.buf) < need:
            self.buf.reserve(max(len(self.buf) * 2, need))
            self.buf.resize(unsafe_uninit_length=self.buf.capacity())

    def unsafe_spare_ptr(mut self) -> MutPointer[Byte, MutUntrackedOrigin]:
        return (
            self.buf.unsafe_ptr()
            .unsafe_offset(self._len)
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )

    def spare_cap(self) -> Int:
        return len(self.buf) - self._len

    def unsafe_advance(mut self, n: Int):
        self._len += n


@fieldwise_init
struct _Base64Bytes(Copyable, JsonSchemaOverride, JsonSerializable):
    var data: List[Byte]

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_str("AAAA")

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(sink, '{"type":"string","contentEncoding":"base64"}')


@fieldwise_init
struct _InlineStr[N: Int](Copyable, JsonSchemaOverride, JsonSerializable):
    var value: String

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_str(self.value)

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(sink, '{"type":"string","maxLength":')
        write_json_to_sink(Self.N, sink)
        write_raw_to_sink(sink, "}")


@fieldwise_init
struct _RawJson(Copyable, JsonSchemaOverride, JsonSerializable):
    var raw: String

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_raw_json(self.raw)

    @staticmethod
    def write_json_schema[S: ByteBufferSink](mut sink: S) raises JsonError:
        write_raw_to_sink(sink, "{}")


@fieldwise_init
struct _OpaqueCodecNoOverride(Copyable, JsonDeserializable, JsonSerializable):
    var v: Int64

    def write_json(self, mut out: Some[JsonSerializer]):
        out.write_i64(self.v)

    @staticmethod
    def from_json_decoder(mut dec: Some[JsonDecoder]) raises JsonError -> Self:
        return Self(dec.read_int64())


# --- Enum, struct, flatten, union, recursive fixtures ---


@__annotation(json_attr.kebab_case)
__enum _Role(Copyable, Equatable, Movable, Writable):
    case super_admin
    case store_staff


@__annotation(json_attr.screaming_snake_case)
__enum _Priority(Copyable, Equatable, Movable, Writable):
    case low_prio
    case high_prio


@__annotation(json_attr.camel_case, json_attr.deny_unknown_fields)
@fieldwise_init
struct _AnnotatedUser(Movable):
    @__annotation(json_attr.default_init)
    var user_id: Int64

    @__annotation(
        json_attr.rename("full_name"),
        json_attr.alias("name"),
        json_attr.alias("displayName"),
    )
    var display_name: String

    @__annotation(json_attr.default(True))
    var is_active: Bool

    @__annotation(json_attr.skip_if_none)
    var bio: Optional[String]

    @__annotation(json_attr.skip_if_empty)
    var tags: List[String]

    @__annotation(json_attr.default(_Role.store_staff))
    var role: _Role

    @__annotation(json_attr.skip)
    var internal_secret: String


@fieldwise_init
struct _MetaBlock(Copyable, Movable):
    var version: Int
    var region: String


@__annotation(json_attr.deny_unknown_fields)
@fieldwise_init
struct _FlattenedEnvelope(Movable):
    var id: Int64

    @__annotation(json_attr.flatten)
    var meta: _MetaBlock

    @__annotation(json_attr.flatten)
    var extra: Dict[String, Int32]


@fieldwise_init
struct _EmptyStruct(Copyable, Movable):
    pass


@fieldwise_init
struct _TcpTarget(Copyable, Movable):
    var host: String
    var port: UInt16


@fieldwise_init
struct _UnixTarget(Copyable, Movable):
    var socket_path: String


@__annotation(
    json_attr.tag("kind"), json_attr.content("payload"), json_attr.kebab_case
)
__union _AdjUnion(Copyable, Movable):
    case heart_beat()
    case tcp_connect(_TcpTarget)
    case pair_vals(Int64, String)
    case maybe_msg(Optional[String])


@__annotation(
    json_attr.tag("type"), json_attr.camel_case, json_attr.deny_unknown_fields
)
__union _InternalUnion(Copyable, Movable):
    case health_ping()
    case tcp_route(_TcpTarget)


__union _UntaggedUnion(Copyable, Movable):
    case empty_mark()
    case tcp(_TcpTarget)
    case pair(Int32, Bool)


@fieldwise_init
struct _CodecHolder(Movable):
    var blob: _Base64Bytes
    var code: _InlineStr[16]
    var raw: _RawJson
    var opaque: _OpaqueCodecNoOverride

    @__annotation(json_attr.alias("short_code"))
    var aliased_code: _InlineStr[8]


# Recursive & mutually recursive fixtures


@fieldwise_init
struct _TreeNode(Movable):
    var name: String
    var children: List[_TreeNode]


@fieldwise_init
struct _TreeWrapper(Movable):
    var title: String
    var root: _TreeNode


@fieldwise_init
struct _MutualA(Movable):
    var a_val: Int64
    var bs: List[_MutualB]


@fieldwise_init
struct _MutualB(Movable):
    var b_tag: String
    var as_list: List[_MutualA]


@__annotation(json_attr.tag("op"), json_attr.content("val"))
__union _RecursiveExpr(Movable):
    case lit(Int64)
    case add(List[_RecursiveExpr])


@fieldwise_init
struct _ExprArgs(Movable):
    var args: List[_InternalRecExpr]


@__annotation(json_attr.tag("op"))
__union _InternalRecExpr(Movable):
    case zero()
    case sum(_ExprArgs)


@fieldwise_init
struct _Depth3(Movable):
    var leaf: Int


@fieldwise_init
struct _Depth2(Movable):
    var d3: _Depth3


@fieldwise_init
struct _Depth1(Movable):
    var d2: _Depth2


# --- Tests ---


def test_primitives_and_containers() raises:
    assert_equal(json_schema[Bool](), '{"type":"boolean"}')
    assert_equal(
        json_schema[Int8](),
        '{"type":"integer","format":"int8","minimum":-128,"maximum":127}',
    )
    assert_equal(
        json_schema[Int16](),
        '{"type":"integer","format":"int16","minimum":-32768,"maximum":32767}',
    )
    assert_equal(
        json_schema[Int32](),
        '{"type":"integer","format":"int32","minimum":-2147483648,"maximum":2147483647}',
    )
    assert_equal(json_schema[Int64](), '{"type":"integer","format":"int64"}')
    assert_equal(json_schema[Int](), '{"type":"integer","format":"int64"}')
    assert_equal(
        json_schema[UInt8](),
        '{"type":"integer","format":"uint8","minimum":0,"maximum":255}',
    )
    assert_equal(
        json_schema[UInt16](),
        '{"type":"integer","format":"uint16","minimum":0,"maximum":65535}',
    )
    assert_equal(
        json_schema[UInt32](),
        '{"type":"integer","format":"uint32","minimum":0,"maximum":4294967295}',
    )
    assert_equal(
        json_schema[UInt64](),
        '{"type":"integer","format":"uint64","minimum":0}',
    )
    assert_equal(
        json_schema[UInt](),
        '{"type":"integer","format":"uint64","minimum":0}',
    )
    assert_equal(json_schema[Float32](), '{"type":"number","format":"float"}')
    assert_equal(json_schema[Float64](), '{"type":"number","format":"double"}')
    assert_equal(json_schema[String](), '{"type":"string"}')
    assert_equal(json_schema[StaticString](), '{"type":"string"}')
    assert_equal(
        json_schema[StringSpan[ImmStaticOrigin]](), '{"type":"string"}'
    )
    assert_equal(json_schema[NoneType](), '{"type":"null"}')

    # Containers
    assert_equal(
        json_schema[Optional[String]](),
        '{"anyOf":[{"type":"string"},{"type":"null"}]}',
    )
    assert_equal(
        json_schema[List[Int32]](),
        '{"type":"array","items":{"type":"integer","format":"int32","minimum":-2147483648,"maximum":2147483647}}',
    )
    assert_equal(
        json_schema[Set[String]](),
        '{"type":"array","items":{"type":"string"},"uniqueItems":true}',
    )
    assert_equal(
        json_schema[Array[Bool, 4]](),
        '{"type":"array","items":{"type":"boolean"},"minItems":4,"maxItems":4}',
    )
    assert_equal(
        json_schema[Dict[String, Float64]](),
        '{"type":"object","additionalProperties":{"type":"number","format":"double"}}',
    )
    assert_equal(
        json_schema[Tuple[Int64, String, Bool]](),
        '{"type":"array","prefixItems":[{"type":"integer","format":"int64"},{"type":"string"},{"type":"boolean"}],"minItems":3,"maxItems":3,"items":false}',
    )
    assert_equal(
        json_schema[Tuple[]](),
        '{"type":"array","prefixItems":[],"minItems":0,"maxItems":0,"items":false}',
    )

    # OneOf
    assert_equal(
        json_schema[OneOf[Int64, String, List[String]]](),
        '{"oneOf":[{"type":"integer","format":"int64"},{"type":"string"},{"type":"array","items":{"type":"string"}}]}',
    )

    # Fieldless __enum with CaseStyle
    assert_equal(
        json_schema[_Role](),
        '{"type":"string","enum":["super-admin","store-staff"]}',
    )
    assert_equal(
        json_schema[_Priority](),
        '{"type":"string","enum":["LOW_PRIO","HIGH_PRIO"]}',
    )


def test_annotated_struct_and_flatten() raises:
    var s = json_schema[_AnnotatedUser]()
    var doc = parse_json[Mode.strict](s)

    assert_equal(doc["type"].as_string().value(), "object")
    assert_false(doc["additionalProperties"].as_bool().value())

    # Skipped field must be absent.
    assert_false("internalSecret" in doc["properties"])
    assert_false("internal_secret" in doc["properties"])

    # Effective names: rename overrides camel_case.
    assert_true("userId" in doc["properties"])
    assert_true("full_name" in doc["properties"])
    assert_true("isActive" in doc["properties"])
    assert_true("bio" in doc["properties"])
    assert_true("tags" in doc["properties"])
    assert_true("role" in doc["properties"])

    # Defaults and aliases.
    assert_true(doc["properties"]["isActive"]["default"].as_bool().value())
    assert_equal(
        doc["properties"]["role"]["default"].as_string().value(), "store-staff"
    )
    var aliases = doc["properties"]["full_name"]["x-aliases"]
    assert_equal(len(aliases), 2)
    assert_equal(aliases[0].as_string().value(), "name")
    assert_equal(aliases[1].as_string().value(), "displayName")

    # Only `full_name` is required (others have default_init, default, Optional, skip_if_empty, skip).
    var req = doc["required"]
    assert_equal(len(req), 1)
    assert_equal(req[0].as_string().value(), "full_name")

    # Flatten: MetaBlock fields spliced into properties & required; Dict[String, Int32] sets additionalProperties.
    var env_s = json_schema[_FlattenedEnvelope]()
    var env_doc = parse_json[Mode.strict](env_s)
    assert_true("id" in env_doc["properties"])
    assert_true("version" in env_doc["properties"])
    assert_true("region" in env_doc["properties"])
    assert_false("meta" in env_doc["properties"])
    assert_false("extra" in env_doc["properties"])
    assert_equal(
        env_doc["additionalProperties"]["format"].as_string().value(), "int32"
    )
    assert_equal(len(env_doc["required"]), 3)
    assert_equal(env_doc["required"][0].as_string().value(), "id")
    assert_equal(env_doc["required"][1].as_string().value(), "version")
    assert_equal(env_doc["required"][2].as_string().value(), "region")

    # Empty struct omits empty `required`.
    var empty_s = json_schema[_EmptyStruct]()
    assert_equal(empty_s, '{"type":"object","properties":{}}')


def test_unions_tagged_internal_and_untagged() raises:
    # 1. Adjacently tagged union
    var adj = parse_json[Mode.strict](json_schema[_AdjUnion]())
    assert_equal(
        adj["discriminator"]["propertyName"].as_string().value(), "kind"
    )
    var adj_cases = adj["oneOf"]
    assert_equal(len(adj_cases), 4)
    # case heart_beat() -> kebab-case "heart-beat", required: ["kind"]
    assert_equal(
        adj_cases[0]["properties"]["kind"]["const"].as_string().value(),
        "heart-beat",
    )
    assert_equal(len(adj_cases[0]["required"]), 1)
    # case tcp_connect(_TcpTarget)
    assert_equal(
        adj_cases[1]["properties"]["kind"]["const"].as_string().value(),
        "tcp-connect",
    )
    assert_equal(
        adj_cases[1]["properties"]["payload"]["properties"]["port"]["format"]
        .as_string()
        .value(),
        "uint16",
    )
    assert_equal(len(adj_cases[1]["required"]), 2)
    # case pair_vals(Int64, String) -> tuple payload
    assert_equal(
        adj_cases[2]["properties"]["payload"]["minItems"].as_int64().value(),
        Int64(2),
    )
    # case maybe_msg(Optional[String]) -> payload optional, only "kind" required
    assert_equal(len(adj_cases[3]["required"]), 1)
    assert_equal(
        adj_cases[3]["properties"]["payload"]["anyOf"][1]["type"]
        .as_string()
        .value(),
        "null",
    )

    # 2. Internally tagged union
    var intl = parse_json[Mode.strict](json_schema[_InternalUnion]())
    assert_equal(
        intl["discriminator"]["propertyName"].as_string().value(), "type"
    )
    var intl_cases = intl["oneOf"]
    assert_equal(len(intl_cases), 2)
    assert_equal(
        intl_cases[0]["properties"]["type"]["const"].as_string().value(),
        "healthPing",
    )
    assert_false(intl_cases[0]["additionalProperties"].as_bool().value())
    assert_equal(
        intl_cases[1]["properties"]["type"]["const"].as_string().value(),
        "tcpRoute",
    )
    assert_true("host" in intl_cases[1]["properties"])
    assert_true("port" in intl_cases[1]["properties"])
    assert_equal(len(intl_cases[1]["required"]), 3)
    assert_false(intl_cases[1]["additionalProperties"].as_bool().value())

    # 3. Untagged union
    var unt = parse_json[Mode.strict](json_schema[_UntaggedUnion]())
    assert_false("discriminator" in unt)
    var unt_cases = unt["oneOf"]
    assert_equal(len(unt_cases), 3)
    assert_equal(unt_cases[0]["const"].as_string().value(), "empty_mark")
    assert_equal(unt_cases[1]["type"].as_string().value(), "object")
    assert_equal(unt_cases[2]["minItems"].as_int64().value(), Int64(2))


def test_json_schema_override_and_custom_sink() raises:
    assert_equal(
        json_schema[_Base64Bytes](),
        '{"type":"string","contentEncoding":"base64"}',
    )
    assert_equal(
        json_schema[_InlineStr[32]](), '{"type":"string","maxLength":32}'
    )
    assert_equal(json_schema[_RawJson](), "{}")
    # Custom JsonSerializable without JsonSchemaOverride -> open schema `{}`
    assert_equal(json_schema[_OpaqueCodecNoOverride](), "{}")

    # With include_schema_uri=True
    var with_uri = parse_json[Mode.strict](
        json_schema[_Base64Bytes](include_schema_uri=True)
    )
    assert_equal(
        with_uri["$schema"].as_string().value(),
        "https://json-schema.org/draft/2020-12/schema",
    )
    assert_equal(
        with_uri["allOf"][0]["contentEncoding"].as_string().value(), "base64"
    )

    var opaque_uri = parse_json[Mode.strict](
        json_schema[_OpaqueCodecNoOverride](include_schema_uri=True)
    )
    assert_equal(
        opaque_uri["$schema"].as_string().value(),
        "https://json-schema.org/draft/2020-12/schema",
    )

    # Exact 56-byte (and 1-byte) sink boundary test for open-schema custom codec + `$schema`
    var sink_56 = _TestSink(56)
    write_json_schema[_OpaqueCodecNoOverride](sink_56, include_schema_uri=True)
    assert_equal(
        String(sink_56.as_str()),
        '{"$schema":"https://json-schema.org/draft/2020-12/schema"}',
    )
    _ = parse_json[Mode.strict](sink_56.as_str())

    var sink_1 = _TestSink(1)
    write_json_schema[_OpaqueCodecNoOverride](sink_1, include_schema_uri=True)
    assert_equal(
        String(sink_1.as_str()),
        '{"$schema":"https://json-schema.org/draft/2020-12/schema"}',
    )
    _ = parse_json[Mode.strict](sink_1.as_str())

    # Embedded in struct & written directly to custom ByteBufferSink
    var sink = _TestSink(128)
    write_json_schema[_CodecHolder](sink)
    var holder_doc = parse_json[Mode.strict](sink.as_str())
    assert_equal(
        holder_doc["properties"]["blob"]["contentEncoding"].as_string().value(),
        "base64",
    )
    assert_equal(
        holder_doc["properties"]["code"]["maxLength"].as_int64().value(),
        Int64(16),
    )
    assert_equal(len(holder_doc["properties"]["raw"]), 0)
    assert_equal(len(holder_doc["properties"]["opaque"]), 0)
    # Field with JsonSchemaOverride + alias wraps cleanly in `allOf` + `x-aliases`
    assert_equal(
        holder_doc["properties"]["aliased_code"]["allOf"][0]["maxLength"]
        .as_int64()
        .value(),
        Int64(8),
    )
    assert_equal(
        holder_doc["properties"]["aliased_code"]["x-aliases"][0]
        .as_string()
        .value(),
        "short_code",
    )


def test_recursive_cycles_and_ref_prefix() raises:
    # 1. Direct self-recursion at root (default `#/$defs/`)
    var tree_s = json_schema[_TreeNode]()
    var tree_doc = parse_json[Mode.strict](tree_s)
    var root_ref = tree_doc["$ref"].as_string().value()
    assert_true(root_ref.startswith("#/$defs/"))
    var def_key = String(root_ref[byte=8:])
    assert_true(def_key in tree_doc["$defs"])
    var node_def = tree_doc["$defs"][def_key]
    assert_equal(
        node_def["properties"]["name"]["type"].as_string().value(), "string"
    )
    assert_equal(
        node_def["properties"]["children"]["items"]["$ref"].as_string().value(),
        root_ref,
    )

    # 2. Custom OpenAPI 3.1 ref_prefix (`#/components/schemas/TreeNode/$defs/`)
    var oapi_s = json_schema[_TreeNode](
        ref_prefix="#/components/schemas/TreeNode/$defs/"
    )
    var oapi_doc = parse_json[Mode.strict](oapi_s)
    assert_true(
        oapi_doc["$ref"]
        .as_string()
        .value()
        .startswith("#/components/schemas/TreeNode/$defs/")
    )

    # 3. Non-cyclic wrapper around cyclic struct
    var wrap_s = json_schema[_TreeWrapper]()
    var wrap_doc = parse_json[Mode.strict](wrap_s)
    assert_equal(wrap_doc["type"].as_string().value(), "object")
    assert_equal(
        wrap_doc["properties"]["root"]["$ref"].as_string().value(), root_ref
    )
    assert_true(def_key in wrap_doc["$defs"])

    # 4. Mutual recursion (_MutualA <-> _MutualB)
    var mut_s = json_schema[_MutualA]()
    var mut_doc = parse_json[Mode.strict](mut_s)
    var a_ref = mut_doc["$ref"].as_string().value()
    assert_true(a_ref.startswith("#/$defs/"))
    var a_key = String(a_ref[byte=8:])
    assert_true(a_key in mut_doc["$defs"])
    var b_items = mut_doc["$defs"][a_key]["properties"]["bs"]["items"]
    assert_equal(
        b_items["properties"]["as_list"]["items"]["$ref"].as_string().value(),
        a_ref,
    )

    # 5. Cyclic tagged __unions (adjacently tagged & internally tagged)
    var expr_s = json_schema[_RecursiveExpr]()
    var expr_doc = parse_json[Mode.strict](expr_s)
    var e_ref = expr_doc["$ref"].as_string().value()
    assert_true(e_ref.startswith("#/$defs/"))
    var e_key = String(e_ref[byte=8:])
    assert_equal(
        expr_doc["$defs"][e_key]["discriminator"]["propertyName"]
        .as_string()
        .value(),
        "op",
    )
    assert_equal(
        expr_doc["$defs"][e_key]["oneOf"][1]["properties"]["val"]["items"][
            "$ref"
        ]
        .as_string()
        .value(),
        e_ref,
    )

    var iexpr_s = json_schema[_InternalRecExpr]()
    var iexpr_doc = parse_json[Mode.strict](iexpr_s)
    var ie_ref = iexpr_doc["$ref"].as_string().value()
    assert_true(ie_ref.startswith("#/$defs/"))
    var ie_key = String(ie_ref[byte=8:])
    assert_equal(
        iexpr_doc["$defs"][ie_key]["oneOf"][1]["properties"]["args"]["items"][
            "$ref"
        ]
        .as_string()
        .value(),
        ie_ref,
    )


def test_max_depth_guard_writes_nothing_on_error() raises:
    assert_equal(DEFAULT_SCHEMA_MAX_DEPTH, 32)

    # _Depth1 (0) -> _Depth2 (1) -> _Depth3 (2) -> leaf: Int (3)
    var ok_s = json_schema[_Depth1](max_depth=3)
    _ = parse_json[Mode.strict](ok_s)

    # max_depth = 2 fails cleanly with JsonErrorKind.max_depth and leaves sink untouched
    var sink = _TestSink(64)
    var caught = False
    try:
        write_json_schema[_Depth1](sink, max_depth=2)
    except err:
        caught = True
        assert_equal(err.kind, JsonErrorKind.max_depth)
    assert_true(caught)
    assert_equal(sink.byte_len(), 0)

    # Negative max_depth rejected cleanly
    var neg_caught = False
    try:
        write_json_schema[Int64](sink, max_depth=-1)
    except err:
        neg_caught = True
        assert_equal(err.kind, JsonErrorKind.max_depth)
    assert_true(neg_caught)
    assert_equal(sink.byte_len(), 0)


def test_mojn_meta_public_queries() raises:
    # Struct-level annotations
    assert_equal(type_rename_all[_AnnotatedUser]().value(), CaseStyle.camel)
    assert_true(struct_deny_unknown[_AnnotatedUser]())
    assert_false(struct_deny_unknown[_EmptyStruct]())
    assert_false(Bool(type_rename_all[_EmptyStruct]()))

    # Field-level annotations on _AnnotatedUser:
    # 0: user_id (default_init)
    assert_equal(effective_field_name[_AnnotatedUser, 0](), "userId")
    assert_false(Bool(field_explicit_rename[_AnnotatedUser, 0]()))
    assert_true(field_has_default_init[_AnnotatedUser, 0]())
    assert_false(field_has_default_value[_AnnotatedUser, 0]())
    assert_true(field_has_default[_AnnotatedUser, 0]())
    assert_false(field_is_required[_AnnotatedUser, 0]())

    # 1: display_name (rename="full_name", alias="name", alias="displayName")
    assert_equal(
        field_explicit_rename[_AnnotatedUser, 1]().value(), "full_name"
    )
    assert_equal(effective_field_name[_AnnotatedUser, 1](), "full_name")
    assert_equal(field_alias_count[_AnnotatedUser, 1](), 2)
    assert_equal(field_alias_at[_AnnotatedUser, 1, 0](), "name")
    assert_equal(field_alias_at[_AnnotatedUser, 1, 1](), "displayName")
    assert_true(field_is_required[_AnnotatedUser, 1]())

    # 2: is_active (default(True))
    assert_true(field_has_default_value[_AnnotatedUser, 2]())
    assert_true(field_has_default[_AnnotatedUser, 2]())
    assert_false(field_is_required[_AnnotatedUser, 2]())

    # 3: bio (skip_if_none)
    assert_true(field_skip_if_none[_AnnotatedUser, 3]())
    assert_false(field_is_required[_AnnotatedUser, 3]())

    # 4: tags (skip_if_empty)
    assert_true(field_skip_if_empty[_AnnotatedUser, 4]())
    assert_false(field_is_required[_AnnotatedUser, 4]())

    # 6: internal_secret (skip)
    assert_true(field_is_skipped[_AnnotatedUser, 6]())
    assert_false(field_is_required[_AnnotatedUser, 6]())

    # Flatten on _FlattenedEnvelope
    assert_false(field_is_flattened[_FlattenedEnvelope, 0]())
    assert_true(field_is_flattened[_FlattenedEnvelope, 1]())
    assert_true(field_is_flattened[_FlattenedEnvelope, 2]())

    # Enums, Unions, OneOf
    assert_true(is_fieldless_enum[_Role]())
    assert_false(is_json_union[_Role]())
    assert_equal(enum_case_count[_Role](), 2)
    assert_equal(effective_case_name[_Role, 0](), "super-admin")
    assert_equal(effective_case_name[_Role, 1](), "store-staff")

    assert_true(is_json_union[_AdjUnion]())
    assert_false(is_fieldless_enum[_AdjUnion]())
    assert_equal(union_tag[_AdjUnion]().value(), "kind")
    assert_equal(union_content[_AdjUnion]().value(), "payload")
    assert_equal(enum_case_count[_AdjUnion](), 4)
    assert_equal(effective_case_name[_AdjUnion, 0](), "heart-beat")

    assert_equal(union_tag[_InternalUnion]().value(), "type")
    assert_false(Bool(union_content[_InternalUnion]()))
    assert_false(Bool(union_tag[_UntaggedUnion]()))

    assert_true(is_one_of[OneOf[Int, String]]())
    assert_false(is_one_of[_AnnotatedUser]())
    assert_equal(enum_case_count[_AnnotatedUser](), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
