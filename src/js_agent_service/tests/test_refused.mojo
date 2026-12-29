# =============================================================================
# test_refused.mojo: the answers of refusals (js_agent_service.refused).
#
# The port of `every_refusal_has_its_status_and_code`
# (crates/js-lease-server/src/agent_api/refused.rs). The cases:
#   * each registry refusal is answered with its status (400, 403, 409, 503)
#     and the compact body of its code, with `supported` beside
#     `unsupported-protocol`, `field` beside `host-contract` and
#     `execution-mismatch` and `reason` beside `shape-not-accepted`, and
#     nothing else (the registry's text never);
#   * a bad host id in a hello or a heartbeat is 400 with the message's own
#     malformed code;
#   * a route-level refusal is `{"error":<code>}` with its status, and an
#     answer of no body has none.
# =============================================================================

from std.testing import assert_equal

from js_agent_service.refused import (
    CERTIFICATE_HOST_MISMATCH,
    HOST_CERTIFICATE_REQUIRED,
    Reply,
    error_body,
    error_reply,
    refused,
    status_of,
)
from js_registry import Refusal, ShapeFault
from js_registry.testing import hello
from js_types.ids import IdError
from js_wire.protocol import ProtocolRange


def _expect(refusal: Refusal, status: Int, body: String) raises:
    var reply = refused(refusal)
    assert_equal(reply.status, status, body)
    assert_equal(status_of(refusal), status, body)
    assert_equal(reply.body, body)
    assert_equal(reply.headers, "")


def _unsupported() raises -> Refusal:
    """The refusal of a hello whose protocol range this server does not
    speak."""
    var h = hello("farm-1")
    h.protocol = ProtocolRange(2, 3)
    try:
        h.validate()
    except e:
        return Refusal.Invalid(e)
    raise Error("a hello of protocols 2 to 3 was valid")


def test_each_refusal_has_its_status_and_body() raises:
    """Every registry refusal, its status and its exact body."""
    _expect(_unsupported(), 400, '{"error":"unsupported-protocol","supported":{"min":1,"max":1}}')
    _expect(Refusal.BadHostId(IdError("host", "Bad Id")), 400, '{"error":"invalid-hello"}')
    _expect(Refusal.BadHeartbeatHostId(IdError("host", "Bad Id")), 400, '{"error":"invalid-heartbeat"}')
    _expect(Refusal.UnknownPool(), 403, '{"error":"unknown-pool"}')
    _expect(Refusal.HostBound(), 403, '{"error":"host-bound"}')
    _expect(Refusal.HostLive(), 409, '{"error":"host-live"}')
    _expect(Refusal.HostListed(), 403, '{"error":"host-listed"}')
    _expect(
        Refusal.ShapeNotAccepted(ShapeFault.BelowFloor),
        403,
        '{"error":"shape-not-accepted","reason":"below-floor"}',
    )
    _expect(
        Refusal.ShapeNotAccepted(ShapeFault.QuotaWithoutPoolDisk),
        403,
        '{"error":"shape-not-accepted","reason":"quota-without-pool-disk"}',
    )
    _expect(Refusal.HostContract("gpu-class"), 403, '{"error":"host-contract","field":"gpu-class"}')
    _expect(Refusal.ExecutionMismatch("isa"), 403, '{"error":"execution-mismatch","field":"isa"}')
    _expect(Refusal.PoolFull(), 403, '{"error":"pool-full"}')
    _expect(Refusal.UnknownHost(), 409, '{"error":"unknown-host"}')
    _expect(Refusal.StaleEpoch(), 409, '{"error":"stale-epoch"}')
    _expect(Refusal.SessionMismatch(), 403, '{"error":"session-mismatch"}')
    _expect(Refusal.SessionUnavailable(), 503, '{"error":"session-unavailable"}')


def test_a_route_refusal_is_its_code_alone() raises:
    """The 401 and 403 of the certificate are `{"error":<code>}`; an empty
    answer has no body."""
    var required = error_reply(401, HOST_CERTIFICATE_REQUIRED)
    assert_equal(required.status, 401)
    assert_equal(required.body, '{"error":"host-certificate-required"}')
    assert_equal(error_body(CERTIFICATE_HOST_MISMATCH), '{"error":"certificate-host-mismatch"}')
    var empty = Reply.empty(405)
    assert_equal(empty.status, 405)
    assert_equal(empty.body, "")
    assert_equal(String(empty), "Reply { status: 405, body:  }")


def main() raises:
    test_each_refusal_has_its_status_and_body()
    test_a_route_refusal_is_its_code_alone()
    print("test_refused: PASS")
