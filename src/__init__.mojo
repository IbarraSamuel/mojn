"""Fast, RFC 8259 compliant flat-tape JSON parser, zero-copy views, and reflection serde for Mojo."""

from .error import JsonError, JsonErrorKind
from .limits import (
    DEFAULT_MAX_DEPTH,
    MAX_JSON_BYTES_HARD_LIMIT,
    WEB_DEFAULT_MAX_DEPTH,
    ParseLimits,
)
from .mode import Mode
from .padded import PaddedJson
from .parser import (
    JsonFile,
    JsonParser,
    parse_json,
    parse_json_file,
    try_parse_json,
)
from .result import Result
from .tape.cursor import (
    CursorParser,
    CursorView,
    JsonCursor,
    open_cursor,
    query_pointer,
    try_open_cursor,
    try_query_pointer,
)
from .types.attr import CaseStyle, json_attr
from .types.codec import (
    JsonDecoder,
    JsonDeserializable,
    JsonSerializable,
    JsonSerializer,
)
from .types.direct import from_json, try_from_json
from .types.document import JsonDocument
from .types.kind import Kind, KindTag, _Kind
from .types.one_of import OneOf
from .types.schema import (
    DEFAULT_SCHEMA_MAX_DEPTH,
    JsonSchemaOverride,
    json_schema,
    write_json_schema,
)
from .types.ser import (
    to_json,
    to_json_pretty,
    try_to_json,
    write_json,
    write_json_pretty,
    write_json_pretty_to_sink,
    write_json_string,
    write_json_to_sink,
)
from .types.sink import ByteBufferSink, write_raw_to_sink
from .types.view import (
    Json,
    JsonArray,
    JsonItemIter,
    JsonIter,
    JsonKeyIter,
    JsonObject,
    JsonSpanItemIter,
    JsonStrItemIter,
)
