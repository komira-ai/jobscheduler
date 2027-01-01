# =============================================================================
# test_registry_dial.mojo: the registry transport `SystemServices.open_registry`
# makes, which every other test replaces with a fake.
#
# A transport for a plain-http entry dials a loopback registry named with its
# port (a receiver on 127.0.0.1, a port the system chose) and returns what it
# read; a plain transport still refuses an address the entry does not allow
# (a private one) before any socket is made; and a transport that is not plain
# is the TLS one, whose address guard refuses even the loopback server, so it
# never sends a request to it.
# =============================================================================

from std.testing import assert_equal

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_core.codec.types import HTTP_METHOD_GET
from oci.oci_transport import OciRequest, OciTransport

from js_alert import Receiver, ReceiverLeg
from js_bundle_cli import SystemServices
from js_oci import Allow


struct _Dial(ReceiverLeg):
    var registry: String
    var plain: Bool
    var status: Int
    var body: String
    var failed: String

    def __init__(out self, registry: String, plain: Bool):
        self.registry = registry
        self.plain = plain
        self.status = 0
        self.body = String("")
        self.failed = String("")

    def _dial(mut self) raises:
        var services = SystemServices()
        var allow = Allow.parse(self.registry + "/team")
        var transport = services.open_registry(self.registry, self.plain, allow)
        var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var answer = transport.send[BlockingRuntime[NoopSink]](OciRequest(HTTP_METHOD_GET, self.registry, "/v2/"), reactor)
        self.status = answer.status
        self.body = String(from_utf8_lossy=Span(answer.body))
        services.release_registry(transport)

    def run(mut self) raises:
        try:
            self._dial()
        except e:
            self.failed = String(e)


def test_a_plain_transport_sends_its_request_to_a_loopback_registry_and_reads_the_answer() raises:
    """The plain transport dials the loopback registry named with its port: the registry sees a GET of `/v2/`, and the
    transport returns the status and the body it read."""
    var receiver = Receiver.start_with(200, "pong")
    var leg = _Dial(receiver.addr(), True)
    receiver.during(leg)
    assert_equal(leg.failed, "")
    assert_equal(leg.status, 200)
    assert_equal(leg.body, "pong")
    var seen = receiver.requests()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].path, "/v2/")


def test_a_plain_transport_returns_an_error_status_as_an_answer() raises:
    """A 404 from the registry comes back as the status 404 with its body, not as a failure."""
    var receiver = Receiver.start_with(404, "no")
    var leg = _Dial(receiver.addr(), True)
    receiver.during(leg)
    assert_equal(leg.failed, "")
    assert_equal(leg.status, 404)
    assert_equal(leg.body, "no")
    assert_equal(len(receiver.requests()), 1)


def test_a_plain_transport_refuses_a_private_address_before_dialling() raises:
    """Only a loopback registry is let through: a private address named with a port is refused with the guard's
    words, and nothing is dialled."""
    var receiver = Receiver.start(200)
    var leg = _Dial("10.0.0.1:5000", True)
    receiver.during(leg)
    assert_equal(leg.failed, "AddressGuard: 10.0.0.1 resolves to 10.0.0.1, a private address")
    assert_equal(leg.status, 0)
    assert_equal(len(receiver.requests()), 0)


def test_a_transport_that_is_not_plain_is_the_tls_one_and_refuses_the_loopback_server() raises:
    """Without `plain` the connector is the TLS one, which allows no loopback address: the request to the loopback
    server is refused by the address guard and the server sees none."""
    var receiver = Receiver.start(200)
    var leg = _Dial(receiver.addr(), False)
    receiver.during(leg)
    assert_equal(leg.failed, "AddressGuard: 127.0.0.1 resolves to 127.0.0.1, a loopback address")
    assert_equal(leg.status, 0)
    assert_equal(len(receiver.requests()), 0)


def main() raises:
    test_a_plain_transport_sends_its_request_to_a_loopback_registry_and_reads_the_answer()
    test_a_plain_transport_returns_an_error_status_as_an_answer()
    test_a_plain_transport_refuses_a_private_address_before_dialling()
    test_a_transport_that_is_not_plain_is_the_tls_one_and_refuses_the_loopback_server()
