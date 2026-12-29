# =============================================================================
# js_agent_service/refused.mojo -- the answers of the agent routes
# =============================================================================
#
# The port of crates/js-lease-server/src/agent_api/refused.rs: a refusal is
# answered with its status and the compact JSON `{"error":<code>}`, with
# `"supported"` beside an `unsupported-protocol`, `"field"` beside a
# `host-contract` or `execution-mismatch` and `"reason"` beside a
# `shape-not-accepted`, in that key order and nothing else. The registry's
# own text and a decoder's message are never sent: either could echo what a
# client wrote.
#
# A refusal's status: 400 for a message that is not valid (its validation
# code, or `invalid-hello` / `invalid-heartbeat` for a bad host id), 409 for
# `host-live`, `stale-epoch` and `unknown-host`, 503 for
# `session-unavailable`, 403 for the rest.
# =============================================================================

from js_registry import Refusal
from js_wire.codec import begin_object, end_object, member, put_string, text_of
from js_wire.protocol import ProtocolRange
from js_wire.refusal import HOST_LIVE, STALE_EPOCH, SESSION_UNAVAILABLE, UNKNOWN_HOST, UNSUPPORTED_PROTOCOL


comptime HOST_CERTIFICATE_REQUIRED: StaticString = "host-certificate-required"
"""The code of a request that came without a host certificate (401)."""
comptime CERTIFICATE_HOST_MISMATCH: StaticString = "certificate-host-mismatch"
"""The code of a request about another host than the certificate's (403)."""
comptime DISPATCH_NOT_SERVED: StaticString = "dispatch-not-served"
"""The code of a dispatch poll to a server without job tables (409)."""
comptime INVALID_CORDON: StaticString = "invalid-cordon"
"""The code of a cordon or uncordon body that cannot be read (400)."""
comptime NOT_FOUND: StaticString = "not-found"
"""The code of a host path that names no action (404)."""


struct Reply(Copyable, Movable, Writable):
    """One answer of the agent routes: a status, the headers beside the
    content type and length (each line ending `\\r\\n`), and the body, which
    is JSON unless it is empty."""

    # The HTTP status.
    var status: Int
    # The headers beside `Content-Type` and `Content-Length`.
    var headers: String
    # The body: compact JSON, or empty.
    var body: String

    def __init__(out self, status: Int, var headers: String, var body: String):
        """The answer of the given parts."""
        self.status = status
        self.headers = headers^
        self.body = body^

    @staticmethod
    def json(status: Int, var body: String) -> Reply:
        """An answer of `status` with the JSON text `body`."""
        return Reply(status, String(), body^)

    @staticmethod
    def empty(status: Int) -> Reply:
        """An answer of `status` with no body, as the router's 404 and 405."""
        return Reply(status, String(), String())

    def write_to(self, mut writer: Some[Writer]):
        """Writes the status and the body."""
        writer.write("Reply { status: ", self.status, ", body: ", self.body, " }")


def error_body(code: StaticString) -> String:
    """`{"error":<code>}`."""
    var buf = List[UInt8]()
    var sep = begin_object(buf)
    put_string(buf, sep, "error", String(code))
    end_object(buf)
    return text_of(buf)


def error_reply(status: Int, code: StaticString) -> Reply:
    """The answer of `status` with the body `{"error":<code>}`."""
    return Reply.json(status, error_body(code))


def status_of(refusal: Refusal) -> Int:
    """The HTTP status a refusal is answered with."""
    if refusal.is_invalid() or refusal.is_bad_host_id() or refusal.is_bad_heartbeat_host_id():
        return 400
    var code = refusal.code()
    if code == HOST_LIVE or code == STALE_EPOCH or code == UNKNOWN_HOST:
        return 409
    if code == SESSION_UNAVAILABLE:
        return 503
    return 403


def refusal_body(refusal: Refusal) -> String:
    """The JSON body of a refusal: its code, and what goes beside it."""
    var code = refusal.code()
    var buf = List[UInt8]()
    var sep = begin_object(buf)
    put_string(buf, sep, "error", String(code))
    if code == UNSUPPORTED_PROTOCOL:
        member(buf, sep, "supported")
        ProtocolRange.this().write_json(buf)
    var field = refusal.field()
    if field:
        put_string(buf, sep, "field", field.value())
    var reason = refusal.reason()
    if reason:
        put_string(buf, sep, "reason", String(reason.value()))
    end_object(buf)
    return text_of(buf)


def refused(refusal: Refusal) -> Reply:
    """The answer of a refusal: its status and its body."""
    return Reply.json(status_of(refusal), refusal_body(refusal))
