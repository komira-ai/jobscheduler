# =============================================================================
# test_loopback.mojo: the real client over a real socket: a server on the
# loopback address (port 0) and a server that hangs up. The mapping of a timeout
# and of a refused connection is proven over the scripted transport
# (test_http_wire.mojo), which needs no wait and no released port. Everything else about the client is proven over the scripted
# transport (test_http_*); this file proves that the transport the client is
# built with carries a request out, brings an answer in and tells its failures.
#
# New tests of this port (the Rust crate has no test of the real client over a
# socket outside the live tests, which need a real cloud). The server of the
# provider's own tests of Lambda Labs is the model: a server stepped by one
# thread while the client call runs on another.
#
# The API these tests assume:
#   js_provider_ec2/http_api.mojo: RealEc2 (the comptime alias of the client over
#     the real transport and the system wall clock) and connect(region: Region,
#     credentials: Credentials, base_url: Optional[String], limit_ns: UInt64)
#     raises SettingsError -> RealEc2: the client of the cloud, whose requests
#     go to `base_url` (a plain `http://host:port` address, for a test) when
#     there is one and to `https://ec2.<region>.amazonaws.com/` when not; every
#     call is bound by `limit_ns`. RealEc2.limit_ns(self) -> UInt64. Writable as
#     `HttpEc2(region: <code>)`. The call that cannot reach the address is
#     ApiError.Transport and the call that outlives the limit is
#     ApiError.Timeout().
#   js_provider_ec2/loopback.mojo (the port of the canned server of
#     tests/http/script.rs for a real socket, kept in the package as the Lambda
#     provider keeps its own):
#     Reply.text(status: Int, body: String) (an answer with that status and
#       text body), Reply.close() (the connection closed with no answer).
#     Seen: the request the server parsed: `method`, `target`, header(name:
#       String) -> Optional[String] (name lower-case), body_text() -> String.
#     Asked(Movable): `error: Optional[ApiError]` and `types:
#       List[InstanceTypeInfo]` of one call.
#     CannedServer.plain() raises -> CannedServer, bound to 127.0.0.1 port 0;
#       port(self) -> UInt16; url(self) -> String (`http://127.0.0.1:<port>`);
#       reply(mut self, var reply: Reply) (the replies are given to the
#       requests in order and the last one repeats); seen(self) -> List[Seen];
#       ask_instance_types(mut self, api: RealEc2, region: Region) -> Asked: the
#       call runs on a second thread while the server steps on this one.
#       A server that gets no request ends the wait after a bounded number of idle
#       steps, so a client that never started fails the test instead of
#       hanging it; no test measures how long a call took.
# The credentials are given keys; the process environment is not read.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_ec2.credential import Credentials, StaticKeys
from js_provider_ec2.error import ApiError
from js_provider_ec2.http_api import RealEc2, connect
from js_provider_ec2.loopback import CannedServer, Reply
from js_provider_ec2.model import Region
from js_provider_ec2.script import xml

comptime _PATIENT_NS: UInt64 = 30_000_000_000
comptime _SHORT_NS: UInt64 = 300_000_000

comptime _TYPE: String = (
    "<item><instanceType>m7g.metal</instanceType>"
    "<vCpuInfo><defaultVCpus>64</defaultVCpus></vCpuInfo>"
    "<memoryInfo><sizeInMiB>262144</sizeInMiB></memoryInfo>"
    "<processorInfo><supportedArchitectures><item>arm64</item></supportedArchitectures></processorInfo>"
    "<gpuInfo/><bareMetal>true</bareMetal></item>"
)


def _keys() -> Credentials:
    return Credentials.Keys(StaticKeys.new("AKIAEXAMPLE", "example-secret-access-key", Optional[String]()))


def _connect(url: String, limit_ns: UInt64) raises -> RealEc2:
    return connect(Region.new("region-a"), _keys(), Optional[String](url), limit_ns)


def test_the_real_client_talks_to_a_port_zero_server() raises:
    """The real client sends one signed POST over a socket to the address it was
    given and reads the answer it gets: the request carries the form of the call,
    a signature header and a host that names the address, and the instance type
    in the answer is read. It catches a client that signs but never sends, one
    that sends to the cloud's own address, and one that cannot read an answer
    off the wire."""
    var server = CannedServer.plain()
    server.reply(Reply.text(200, xml("DescribeInstanceTypesResponse", "<instanceTypeSet>" + _TYPE + "</instanceTypeSet>")))
    var api = _connect(server.url(), _PATIENT_NS)
    assert_equal(api.limit_ns(), _PATIENT_NS)
    assert_equal(_connect(server.url(), _SHORT_NS).limit_ns(), _SHORT_NS)
    assert_equal(String(api), "HttpEc2(region: region-a)")
    var asked = server.ask_instance_types(api, Region.new("region-a"))
    assert_false(Bool(asked.error))
    assert_equal(len(asked.types), 1)
    assert_equal(asked.types[0].name.as_str(), "m7g.metal")
    assert_equal(asked.types[0].vcpus, UInt32(64))
    var seen = server.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].target, "/")
    assert_equal(seen[0].header("host").value(), "127.0.0.1:" + String(Int(server.port())))
    assert_true(Bool(seen[0].header("authorization")))
    assert_true(seen[0].header("authorization").value().startswith("AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/"))
    assert_true(seen[0].body_text().find("Action=DescribeInstanceTypes").or_else(-1) >= 0)


def test_a_server_that_hangs_up_is_a_transport_failure() raises:
    """A connection closed with no answer is a transport failure, not an empty
    list. It catches a hang-up read as an answer with nothing in it."""
    var server = CannedServer.plain()
    server.reply(Reply.close())
    var api = _connect(server.url(), _PATIENT_NS)
    var asked = server.ask_instance_types(api, Region.new("region-a"))
    assert_true(Bool(asked.error))
    assert_true(asked.error.value().is_transport())
    assert_equal(len(asked.types), 0)


def main() raises:
    test_the_real_client_talks_to_a_port_zero_server()
    test_a_server_that_hangs_up_is_a_transport_failure()
    print("test_loopback: PASS")
