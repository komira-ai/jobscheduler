# =============================================================================
# answer.mojo: the answers that are not a call's response: the error table of
# the crate documentation of js-api-gateway, one `Answer` per row, and the
# JSON body each is written as.
#
# The port of crates/js-api-gateway/src/answer.rs. What differs: the Rust
# `Answer::of_status` reads the refusal of a status out of its encoded
# details (`js_proto::refusal::refusal_of`); a `CallStatus` of the Mojo job
# service carries the refusal itself, so `of_status` reads `status.refusal`
# (a status whose details do not decode cannot exist here). The status is a
# number and the `Allow` verbs are their names.
#
# The reasons of a 400 (`NOT_JSON` ...) are input.rs's constants; they are
# here because an answer is built from them by every module that refuses a
# request.
# =============================================================================

from connect import (
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNIMPLEMENTED,
)
from http_core.codec.types import HttpResponse
from json import JsonValue

from js_job_service.status import CallStatus
from js_proto.job import RefusalCode

comptime NOT_JSON = "the body is not valid JSON"
"""The reason of a 400 for a body that is not JSON."""
comptime NOT_AN_OBJECT = "the body is not a JSON object"
"""The reason of a 400 for a body that is JSON but not an object."""
comptime MEMBER_TWICE = "an object of the body gives a member twice"
"""The reason of a 400 for a body with an object that gives one member twice."""
comptime NO_BODY = "this route takes no body; its fields are set by the path and the query"
"""The reason of a 400 for a body sent to a route that takes none."""
comptime NO_QUERY = "this route takes its fields in the body, not in the query"
"""The reason of a 400 for a query string sent to a route whose body is the
request."""
comptime NOT_TEXT = "the text has a malformed percent escape or does not decode as UTF-8"
"""The reason of a 400 for path or query text with a malformed percent escape,
or that does not decode as UTF-8."""
comptime UNKNOWN_FIELD = "the request has no such field"
"""The reason of a 400 for a query parameter that names no field."""
comptime MALFORMED_KEY = "a map field is set as name[key]=value, any other field as name=value"
"""The reason of a 400 for a query parameter of a map that names no key, or of
another field that names one."""
comptime TWICE = "the field is set twice"
"""The reason of a 400 for a field set twice."""
comptime WRONG_VALUE = "the field is unknown, or does not hold a value of its type"
"""The reason of a 400 for a body or query field the request does not have, or
that holds a value of the wrong kind."""
comptime BAD_ID = "the field is not a valid id"
"""The reason of a 400 for an id outside its grammar."""
comptime SET_BY_PATH = "the field is set by the path"
"""The reason of a 400 for a body or query field that the path sets."""

comptime _WALL_LIMIT_FIELD = "spec.wallLimitSeconds"
comptime _JSON = "application/json"


struct Answer(Copyable, Movable, Equatable, Writable):
    """An answer that is not a call's response: a status and `{"error":
    "<code>"}`, with `"field"` (the first offending field, by its JSON name)
    and `"reason"` (a fixed text that never repeats a value of the request)
    on a 400. A 405 also carries an `Allow` header."""

    var status: Int
    """The HTTP status."""
    var code: String
    """The code the body's `"error"` holds."""
    var field: Optional[String]
    """The field the body's `"field"` names, if any."""
    var reason: Optional[String]
    """The fixed text of the body's `"reason"`, if any."""
    var allow: List[String]
    """The methods of an `Allow` header, in order; empty for any other answer."""

    def __init__(out self, status: Int, var code: String):
        """The answer of `status` with `code` alone."""
        self.status = status
        self.code = code^
        self.field = None
        self.reason = None
        self.allow = List[String]()

    @staticmethod
    def refused(var code: String, var field: Optional[String], reason: String) -> Answer:
        """A 400 of `code` naming `field`, with `reason`."""
        var answer = Answer(400, code^)
        answer.field = field^
        answer.reason = Optional[String](reason)
        return answer^

    @staticmethod
    def invalid(var field: Optional[String], reason: String) -> Answer:
        """The 400 `invalid-argument` of a request the gateway cannot turn into
        the call's request message: `field` names the first offending field,
        if one is to blame."""
        return Answer.refused(String("invalid-argument"), field^, reason)

    @staticmethod
    def invalid_at(field: String, reason: String) -> Answer:
        """The 400 `invalid-argument` that names `field`."""
        return Answer.invalid(Optional[String](field), reason)

    @staticmethod
    def invalid_with(reason: String) -> Answer:
        """The 400 `invalid-argument` that names no field."""
        return Answer.invalid(Optional[String](), reason)

    @staticmethod
    def internal() -> Answer:
        """The 500 `internal`: a failure whose cause stays out of the answer."""
        return Answer(500, String("internal"))

    @staticmethod
    def not_found() -> Answer:
        """The 404 of a path under a resource of the gateway that no route
        matches."""
        return Answer(404, String("not-found"))

    @staticmethod
    def method_not_allowed(var allow: List[String]) -> Answer:
        """The 405 of a path that routes match for other methods only,
        `allow`."""
        var answer = Answer(405, String("method-not-allowed"))
        answer.allow = allow^
        return answer^

    @staticmethod
    def too_large() -> Answer:
        """The 413 of a body over `BODY_LIMIT`."""
        return Answer(413, String("request-too-large"))

    @staticmethod
    def of_refusal(code: RefusalCode) -> Answer:
        """The answer to a refused submit of kind `code`: the refusal rows of
        the error table. The value that is no refusal, which is also how a code
        this version does not know reads, is a 500 `internal`."""
        if code.value == RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT:
            return Answer(409, String("job-id-conflict"))
        if code.value == RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST:
            return Answer(422, String("no-capable-host"))
        if code.value == RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE:
            return Answer.refused(
                String("wall-time-not-positive"),
                Optional[String](String(_WALL_LIMIT_FIELD)),
                "the job has no wall limit, or one of 0",
            )
        if code.value == RefusalCode.REFUSAL_CODE_WALL_TIME_ABOVE_CEILING:
            return Answer.refused(
                String("wall-time-above-ceiling"),
                Optional[String](String(_WALL_LIMIT_FIELD)),
                "the job's wall limit is above the service's ceiling",
            )
        return Answer.internal()

    @staticmethod
    def of_status(status: CallStatus) -> Answer:
        """The answer to a call that answered `status`: by its refusal when it
        carries one (`of_refusal`), else by its gRPC code and its message,
        which the service sets to the code of the error table. The message is
        never written to the answer; an `INVALID_ARGUMENT` message `field:
        <name>` gives the answer's `"field"`, and `OUT_OF_RANGE` with `field:
        fromOffset` or `field: attempt` is a 400 naming that field."""
        if status.refusal:
            return Answer.of_refusal(status.refusal.value().code)
        var message = status.message.copy()
        var code = status.code
        if code == GRPC_STATUS_NOT_FOUND:
            if message == "unknown-job":
                return Answer(404, String("unknown-job"))
            if message == "expired":
                return Answer(410, String("expired"))
        elif code == GRPC_STATUS_FAILED_PRECONDITION:
            if message == "not-finished" or message == "no-log-sink" or message == "no-live-logs":
                return Answer(409, message^)
        elif code == GRPC_STATUS_INTERNAL:
            if message == "state-write-failed":
                return Answer(500, String("state-write-failed"))
        elif code == GRPC_STATUS_PERMISSION_DENIED:
            if message == "operator-only" or message == "read-only":
                return Answer(403, message^)
        elif code == GRPC_STATUS_UNIMPLEMENTED:
            return Answer(501, String("unimplemented"))
        elif code == GRPC_STATUS_INVALID_ARGUMENT:
            var field = Optional[String]()
            if message.startswith("field: "):
                field = Optional[String](String(message[byte=7:]))
            return Answer.invalid(field^, "the service refused an argument of the request")
        elif code == GRPC_STATUS_OUT_OF_RANGE:
            if message == "field: fromOffset":
                return Answer.refused(
                    String("out-of-range"),
                    Optional[String](String("fromOffset")),
                    "the offset is past the end of the stream",
                )
            if message == "field: attempt":
                return Answer.refused(
                    String("out-of-range"),
                    Optional[String](String("attempt")),
                    "the job has no such attempt yet",
                )
        elif code == GRPC_STATUS_RESOURCE_EXHAUSTED:
            if message == "too-many-follows":
                return Answer(429, String("too-many-follows"))
        elif code == GRPC_STATUS_UNAVAILABLE:
            if message == "log-store-unavailable" or message == "store-unavailable":
                return Answer(503, message^)
            if message == "state-write-failed":
                return Answer(503, String("state-write-failed"))
        return Answer.internal()

    def body(self) -> String:
        """The body: `{"error": code}`, with `"field"` and `"reason"` when the
        answer has them."""
        var object = JsonValue.empty_object()
        object.obj_keys.append(String("error"))
        object.children.append(JsonValue.from_string(self.code.copy()))
        if self.field:
            object.obj_keys.append(String("field"))
            object.children.append(JsonValue.from_string(self.field.value().copy()))
        if self.reason:
            object.obj_keys.append(String("reason"))
            object.children.append(JsonValue.from_string(self.reason.value().copy()))
        return object.serialize()

    def response(self) -> HttpResponse:
        """The HTTP response: the status, the JSON body, and an `Allow` header
        of the methods a 405 names."""
        var response = HttpResponse(status=Int32(self.status))
        response.headers[String("content-type")] = String(_JSON)
        if len(self.allow) > 0:
            var allow = String()
            for i in range(len(self.allow)):
                if i > 0:
                    allow += ", "
                allow += self.allow[i]
            response.headers[String("allow")] = allow^
        var text = self.body()
        response.body = List[UInt8](text.as_bytes())
        response.headers[String("content-length")] = String(len(response.body))
        return response^

    def __eq__(self, other: Self) -> Bool:
        if self.status != other.status or self.code != other.code:
            return False
        if Bool(self.field) != Bool(other.field) or Bool(self.reason) != Bool(other.reason):
            return False
        if self.field and self.field.value() != other.field.value():
            return False
        if self.reason and self.reason.value() != other.reason.value():
            return False
        if len(self.allow) != len(other.allow):
            return False
        for i in range(len(self.allow)):
            if self.allow[i] != other.allow[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the body, which names the code, the field and the reason, and
        the status before it."""
        writer.write(self.status, " ", self.body())


def answer_of(status: CallStatus) -> HttpResponse:
    """The HTTP response to a call that answered `status`: the answer of the
    error table (`Answer.of_status`), refusal first."""
    return Answer.of_status(status).response()
