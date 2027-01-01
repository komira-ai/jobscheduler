# =============================================================================
# serve.mojo: the router: matching a request against the templates of the
# routes, decoding the request message, calling the service and writing the
# response as JSON.
#
# The port of crates/js-api-gateway/src/serve.rs. What differs from the Rust
# crate: it registers one axum route per resource and matches the templates
# itself; the Mojo gateway is one dispatcher and matches them the same way, so
# there is no per-resource registration (a path outside the resources of the
# routes matches no template and is a 404 `not-found` as the paths below a
# resource are; the Rust router leaves such a path to the router it is mounted
# in). The body is whole before the dispatcher runs, so a body that cannot be
# read (the Rust `Answer::invalid(None, "the body could not be read")`) cannot
# happen, and the limit is checked on the length.
# =============================================================================

from http_core.codec.types import HttpResponse
from json import JsonValue, parse_json_value

from js_job_service.caller import Caller
from js_job_service.status import CallStatus

from .answer import Answer
from .input import Variable, build
from .jsonx import sorted_value
from .rpc import RpcCalls
from .table import Route, Schema

comptime BODY_LIMIT: Int = 64 * 1024
"""The largest request body the gateway reads, in bytes: 64 KiB, the body limit
of the lease server's routes."""


@fieldwise_init
struct Segment(Copyable, Movable):
    """One `/`-separated segment of a path template."""

    var literal: Bool
    """True for a segment a request path must spell exactly, false for a
    variable."""
    var text: String
    """The literal's text, or the name of the request field a variable sets."""


struct Template(Copyable, Movable):
    """A path template, parsed: its segments (the first is always `v1`) and the
    custom verb after the last one."""

    var segments: List[Segment]
    """The segments, in order."""
    var verb: Optional[String]
    """The custom verb, without its colon: `cancel` for
    `/v1/jobs/{job_id}:cancel`."""

    def __init__(out self, var segments: List[Segment], var verb: Optional[String]):
        """A template of `segments` and `verb`."""
        self.segments = segments^
        self.verb = verb^

    def literals(self) -> Int:
        """How many segments are literals."""
        var count = 0
        for i in range(len(self.segments)):
            if self.segments[i].literal:
                count += 1
        return count

    @staticmethod
    def parse(text: String) -> Optional[Template]:
        """Parses a path template: `/v1/` and literal segments of `[a-z0-9._-]`
        and `{field}` variables, with an optional `:verb` of lower-case letters
        after a final variable, whose second segment (the resource) is a
        literal other than `leases` and `agent`. None for any other text."""
        if not text.startswith("/v1/"):
            return None
        var rest = String(text[byte=4:])
        var verb = Optional[String]()
        var path = rest.copy()
        var colon = rest.find(":").or_else(-1)
        if colon >= 0:
            path = String(rest[byte=:colon])
            verb = Optional[String](String(rest[byte = colon + 1 :]))
        var segments = List[Segment]()
        segments.append(Segment(True, String("v1")))
        var parts = split(path, UInt8(ord("/")))
        for i in range(len(parts)):
            var parsed = _segment(parts[i])
            if not parsed:
                return None
            segments.append(parsed.value().copy())
        if verb:
            if not _all_of(verb.value(), 0) or segments[len(segments) - 1].literal:
                return None
        var resource = segments[1].copy()
        if not resource.literal or resource.text == "leases" or resource.text == "agent":
            return None
        return Optional[Template](Template(segments^, verb^))


def split(text: String, delimiter: UInt8) -> List[String]:
    """`text` cut at each `delimiter` byte, empty parts kept."""
    var bytes = text.as_bytes()
    var out = List[String]()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == delimiter:
            out.append(String(unsafe_from_utf8=bytes[start:i]))
            start = i + 1
    out.append(String(unsafe_from_utf8=bytes[start : len(bytes)]))
    return out^


def _is_lower(byte: UInt8) -> Bool:
    return byte >= UInt8(ord("a")) and byte <= UInt8(ord("z"))


def _is_variable_byte(byte: UInt8) -> Bool:
    return _is_lower(byte) or (byte >= UInt8(ord("0")) and byte <= UInt8(ord("9"))) or byte == UInt8(ord("_"))


def _is_literal_byte(byte: UInt8) -> Bool:
    return (
        _is_lower(byte)
        or (byte >= UInt8(ord("0")) and byte <= UInt8(ord("9")))
        or byte == UInt8(ord("."))
        or byte == UInt8(ord("_"))
        or byte == UInt8(ord("-"))
    )


def _allowed(kind: Int, byte: UInt8) -> Bool:
    """Whether `byte` is in the set `kind`: 0 lower case, 1 variable, 2 literal."""
    if kind == 0:
        return _is_lower(byte)
    if kind == 1:
        return _is_variable_byte(byte)
    return _is_literal_byte(byte)


def _all_of(text: String, kind: Int) -> Bool:
    """Whether `text` is not empty and every byte of it is in the set `kind`."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        if not _allowed(kind, bytes[i]):
            return False
    return True


def _segment(part: String) -> Optional[Segment]:
    """One segment of a template, or none for a segment outside the grammar."""
    var bytes = part.as_bytes()
    var n = len(bytes)
    if n >= 2 and bytes[0] == UInt8(ord("{")) and bytes[n - 1] == UInt8(ord("}")):
        var name = String(unsafe_from_utf8=bytes[1 : n - 1])
        if _all_of(name, 1):
            return Optional[Segment](Segment(False, name^))
        return None
    if _all_of(part, 2):
        return Optional[Segment](Segment(True, part.copy()))
    return None


@fieldwise_init
struct Binding(Copyable, Movable):
    """A route with its parsed template."""

    var route: Route
    """The route."""
    var template: Template
    """Its template, parsed."""


def bindings_of(routes: List[Route]) -> Optional[List[Binding]]:
    """The bindings of `routes`, or none when a template is outside the grammar
    (every request is then a 500 `internal`)."""
    var out = List[Binding]()
    for i in range(len(routes)):
        var template = Template.parse(routes[i].template)
        if not template:
            return None
        out.append(Binding(routes[i].copy(), template.value().copy()))
    return Optional[List[Binding]](out^)


@fieldwise_init
struct Matched(Copyable, Movable):
    """A binding that serves a request, with the path variables it captured."""

    var index: Int
    """The position of the binding in the table."""
    var variables: List[Variable]
    """The captured variables, in the order of the template."""


def specificity(binding: Binding) -> Int:
    """How specific a binding's template is: whether it has a custom verb, then
    how many literal segments it has. A greater value wins."""
    var verb = 0
    if binding.template.verb:
        verb = 1
    return verb * 1000 + binding.template.literals()


def capture(template: Template, path: String) -> Optional[List[Variable]]:
    """The variables `template` captures from `path` (field name and text), or
    none when the path does not match. A variable captures one whole segment,
    the empty one too, as it is written; `build` decodes it. A literal and a
    custom verb are matched as written."""
    var text = path.copy()
    if template.verb:
        var tail = ":" + template.verb.value()
        if not text.endswith(tail):
            return None
        var cut = text.byte_length() - tail.byte_length()
        var head = String(text[byte=:cut])
        text = head^
    if not text.startswith("/"):
        return None
    var parts = split(String(text[byte=1:]), UInt8(ord("/")))
    if len(parts) != len(template.segments):
        return None
    var variables = List[Variable]()
    for i in range(len(parts)):
        ref segment = template.segments[i]
        if segment.literal:
            if segment.text != parts[i]:
                return None
        else:
            variables.append(Variable(segment.text.copy(), parts[i].copy()))
    return Optional[List[Variable]](variables^)


def find(bindings: List[Binding], method: String, path: String) raises Answer -> Matched:
    """The binding that serves `method` on `path`, with the path variables it
    captures. The path is matched first: of the templates that match it, only the
    most specific count (a custom verb before none, then more literal segments
    before fewer), so that `/v1/jobs/x:cancel` is the cancel route's path for
    every method and never a job id of `GetJob`. Among those, the binding of
    `method` serves, the first in the order of the table when two do. A 404 when
    no template matches the path, a 405 naming the methods of the most specific
    templates when none of them is `method`."""
    var hits = List[Matched]()
    var best = -1
    for i in range(len(bindings)):
        var variables = capture(bindings[i].template, path)
        if not variables:
            continue
        var rank = specificity(bindings[i])
        if rank > best:
            best = rank
        hits.append(Matched(i, variables.value().copy()))
    if len(hits) == 0:
        raise Answer.not_found()
    var allow = List[String]()
    for h in range(len(hits)):
        ref binding = bindings[hits[h].index]
        if specificity(binding) != best:
            continue
        if binding.route.verb == method:
            return hits[h].copy()
        allow.append(binding.route.verb.copy())
    raise Answer.method_not_allowed(allow^)


def respond(status: Int, json: String) raises Answer -> HttpResponse:
    """The success answer `status` of a call's response, written as the proto3
    JSON mapping gives it with the members of every object in key order, so
    that the same message is always the same bytes. A response that does not
    parse as JSON is a 500 `internal`."""
    var value = JsonValue()
    try:
        var text = json.copy()
        if text.byte_length() == 0:
            text = String("{}")
        value = parse_json_value(text)
    except e:
        _ = e
        raise Answer.internal()
    var response = HttpResponse(status=Int32(status))
    response.headers[String("content-type")] = String("application/json")
    response.body = List[UInt8](sorted_value(value).serialize().as_bytes())
    response.headers[String("content-length")] = String(len(response.body))
    return response^


def _serve[
    C: RpcCalls
](
    mut calls: C,
    schema: Schema,
    bindings: Optional[List[Binding]],
    caller: Optional[Caller],
    method: String,
    path: String,
    query: String,
    body: List[UInt8],
) raises Answer -> HttpResponse:
    if not bindings:
        raise Answer.internal()
    ref table = bindings.value()
    var hit = find(table, method, path)
    if len(body) > BODY_LIMIT:
        raise Answer.too_large()
    ref binding = table[hit.index]
    var request = build(
        schema, schema.find(binding.route.input), binding.route.body, hit.variables, query, body
    )
    var reply = String()
    try:
        reply = calls.call(caller, binding.route.rpc, request)
    except status:
        raise Answer.of_status(status)
    return respond(binding.route.status, reply)


def serve[
    C: RpcCalls
](
    mut calls: C,
    schema: Schema,
    bindings: Optional[List[Binding]],
    caller: Optional[Caller],
    method: String,
    path: String,
    query: String,
    body: List[UInt8],
) -> HttpResponse:
    """The response to a request of `method` on `path` with the query string
    `query` (no leading `?`) and `body`, made as `caller`: the call's response
    in JSON with the status of its route, or the answer that refuses the request.
    The body is read, up to `BODY_LIMIT`, only once a route matches."""
    try:
        return _serve(calls, schema, bindings, caller, method, path, query, body)
    except answer:
        return answer.response()
