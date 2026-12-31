# =============================================================================
# test_transport.mojo: the transport a publish sends its requests over: one
# request per call, to the host of the request, over http for a plain-http
# entry and over https for every other, with the answers a publish reads
# (status, `Location`, `Docker-Content-Digest`, `Content-Type`,
# `WWW-Authenticate`) and a failure worded as the Rust client words it.
#
# New tests (the Rust client's transport, crates/js-oci/src/http.rs, is hyper
# and rustls and is not ported: komira's `http_client` is the transport here).
# The connector is http_core's `ScriptedConnector`: an in-process stream that
# replays the server's bytes, opens no socket and looks no name up (the
# precedent is komira's src/oci/tests/test_oci_pull_http_transport.mojo).
# The scripted connector opens no socket, so no loopback server is needed.
#
# The address rule (`AddressGuard` refusing a name that resolves to a refused
# class) acts at connect time in komira's client, which a scripted connector
# does not do; what the package owns of it, the Rust words of its refusal, is
# asserted here (`transport_failure`), and the rule for IP literals is asserted
# in test_publish.mojo and test_policy.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_core.codec.types import HTTP_METHOD_GET, HTTP_METHOD_PUT
from http_core.transport.scripted import ScriptedConnector, ScriptedStream
from oci.oci_transport import OciRequest, OciResponse, OciTransport

from js_oci import (
    Allow,
    Kind,
    Layout,
    Location,
    OciError,
    OciErrorKind,
    Policy,
    Published,
    RegistryTransport,
    Repository,
    Tag,
    transport_failure,
)
from js_oci.testing import Artifact, Scratch, write_layout

comptime _HOST: String = "registry.test:5000"
comptime _REPO: String = "team/bundle"
comptime _DIGEST: String = "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _stream(head: String, body: String) -> ScriptedStream:
    var script = _bytes(head)
    script.extend(Span(body.as_bytes()))
    var stream = ScriptedStream.from_read_script(script^)
    stream.set_max_read_per_call(1000)
    return stream^


def _answer(status_line: String, headers: String, body: String) -> String:
    """An HTTP/1.1 response head for `body`, with `headers` (each line ending in CRLF)."""
    return "HTTP/1.1 " + status_line + "\r\nContent-Length: " + String(body.byte_length()) + "\r\n" + headers + "\r\n"


def _tls_ok(host: String) -> ScriptedConnector:
    return ScriptedConnector.with_stream_tls(_stream(_answer("200 OK", "Docker-Content-Digest: " + _DIGEST + "\r\nContent-Type: application/vnd.oci.image.manifest.v1+json\r\n", "the manifest"), "the manifest"))


def _plain_ok(host: String) -> ScriptedConnector:
    return ScriptedConnector.with_stream(_stream(_answer("200 OK", "", "plain"), "plain"))


def _tls_for_one_host(host: String) -> ScriptedConnector:
    """200 for the registry's own host as the request names it, 404 for anything else."""
    if host == _HOST:
        return _tls_ok(host)
    return ScriptedConnector.with_stream_tls(_stream(_answer("404 Not Found", "", ""), ""))


def _tls_created(host: String) -> ScriptedConnector:
    var head = _answer("201 Created", "Location: /v2/team/bundle/blobs/uploads/sess-1\r\nDocker-Content-Digest: " + _DIGEST + "\r\n", "")
    return ScriptedConnector.with_stream_tls(_stream(head, ""))


def _tls_challenge(host: String) -> ScriptedConnector:
    var challenge = 'Bearer realm="https://registry.test:5000/token",service="fake-registry"'
    return ScriptedConnector.with_stream_tls(_stream(_answer("401 Unauthorized", "WWW-Authenticate: " + challenge + "\r\n", ""), ""))


def _tls_refused(host: String) -> ScriptedConnector:
    var connector = ScriptedConnector()
    connector.arm_connect_error(Int64(111))
    return connector^


def _get(host: String, path: String) -> OciRequest:
    return OciRequest(HTTP_METHOD_GET, host.copy(), path.copy())


def _send(mut transport: RegistryTransport[ScriptedConnector], var request: OciRequest) raises -> OciResponse:
    """`request` sent through `transport` on a blocking runtime of its own, as a publish sends it."""
    var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    return transport.send[BlockingRuntime[NoopSink]](request^, reactor)


def test_a_registry_is_reached_over_https() raises:
    var transport = RegistryTransport[ScriptedConnector](_tls_ok, False)
    var response = _send(transport, _get(_HOST, "/v2/" + _REPO + "/manifests/1"))
    assert_equal(response.status, 200)
    assert_equal(String(unsafe_from_utf8=Span(response.body)), "the manifest")
    assert_equal(response.header("docker-content-digest"), _DIGEST)
    assert_equal(response.header("Content-Type"), "application/vnd.oci.image.manifest.v1+json")


def test_a_plain_http_entry_is_reached_over_http() raises:
    var transport = RegistryTransport[ScriptedConnector](_plain_ok, True)
    var response = _send(transport, _get("127.0.0.1:5000", "/v2/" + _REPO + "/manifests/1"))
    assert_equal(response.status, 200)
    assert_equal(String(unsafe_from_utf8=Span(response.body)), "plain")


def test_https_is_not_spoken_over_a_connection_that_is_not_tls() raises:
    var transport = RegistryTransport[ScriptedConnector](_plain_ok, False)
    var raised = False
    try:
        _ = _send(transport, _get(_HOST, "/v2/" + _REPO + "/manifests/1"))
    except:
        raised = True
    assert_true(raised, "a connection that is not TLS is not used for an https registry")


def test_the_connector_is_made_for_the_host_of_each_request() raises:
    var transport = RegistryTransport[ScriptedConnector](_tls_for_one_host, False)
    assert_equal(_send(transport, _get(_HOST, "/v2/")).status, 200)
    assert_equal(_send(transport, _get("other.test:5000", "/token?scope=x")).status, 404)
    assert_equal(_send(transport, _get(_HOST, "/v2/")).status, 200)


def test_a_put_with_a_body_gets_the_headers_a_publish_reads() raises:
    var transport = RegistryTransport[ScriptedConnector](_tls_created, False)
    var request = OciRequest(HTTP_METHOD_PUT, String(_HOST), "/v2/" + _REPO + "/manifests/1")
    request.with_header("content-type", "application/vnd.oci.image.manifest.v1+json")
    request.with_body(_bytes('{"schemaVersion":2}'))
    var response = _send(transport, request^)
    assert_equal(response.status, 201)
    assert_equal(response.header("location"), "/v2/team/bundle/blobs/uploads/sess-1")
    assert_equal(response.header("docker-content-digest"), _DIGEST)


def test_a_401_carries_its_challenge() raises:
    var transport = RegistryTransport[ScriptedConnector](_tls_challenge, False)
    var response = _send(transport, _get(_HOST, "/v2/" + _REPO + "/manifests/1"))
    assert_equal(response.status, 401)
    assert_equal(
        response.header("www-authenticate"),
        'Bearer realm="https://registry.test:5000/token",service="fake-registry"',
    )


def _open(
    var policy: Policy, var location: Location, var transport: RegistryTransport[ScriptedConnector]
) raises OciError -> Repository[RegistryTransport[ScriptedConnector]]:
    """The repository, made in a function that raises `OciError` as the constructor does (this toolchain's compiler
    crashes on the generic constructor where its typed error propagates into a function that raises untyped `Error`)."""
    return Repository[RegistryTransport[ScriptedConnector]](policy^, location^, transport^)


def test_a_failure_to_connect_is_a_transport_error_naming_the_url_without_its_query() raises:
    var scratch = Scratch("transport")
    var artifact = Artifact.bundle(List[List[UInt8]]())
    write_layout(scratch.path, artifact)
    var layout = Layout.open(scratch.path)
    var entries = List[Allow]()
    entries.append(Allow.parse(_HOST + "/team"))
    var repo = _open(
        Policy(entries^),
        Location.parse(_HOST + "/" + _REPO),
        RegistryTransport[ScriptedConnector](_tls_refused, False),
    )
    var refused = OciError(OciErrorKind.NONE, String(""))
    try:
        _ = repo.publish(layout, artifact.digest, Kind.bundle(), Tag.parse("1"))
    except e:
        refused = e^
    assert_equal(refused.kind, OciErrorKind.TRANSPORT, String(refused))
    assert_true(
        String(refused).startswith("https://" + _HOST + "/v2/" + _REPO + "/manifests/1: "),
        String(refused),
    )
    _ = scratch^  # the layout directory lives until the publish has read it


def test_a_transport_failure_is_worded_as_the_rust_client_words_it() raises:
    var plain = transport_failure("https://registry.test:5000/v2/team/bundle/manifests/1?sig=SECRET", "connection refused")
    assert_equal(plain.kind, OciErrorKind.TRANSPORT)
    assert_equal(String(plain), "https://registry.test:5000/v2/team/bundle/manifests/1: connection refused")
    var hostile = transport_failure("https://u:SECRET@h/x", "bad" + chr(0x1B) + "[0m" + chr(0x0A) + "line")
    assert_equal(String(hostile), "https://h/x: bad\\u{1b}[0m\\nline")
    # The address guard's refusal is the Rust text, without the guard's name.
    var `guard` = transport_failure(
        "https://registry.test:5000/v2/team/bundle/manifests/1",
        "AddressGuard: registry.test resolves to 127.0.0.1, a loopback address",
    )
    assert_equal(`guard`.kind, OciErrorKind.ADDRESS)
    assert_equal(String(`guard`), "registry.test resolves to 127.0.0.1, a loopback address")


def main() raises:
    test_a_registry_is_reached_over_https()
    test_a_plain_http_entry_is_reached_over_http()
    test_https_is_not_spoken_over_a_connection_that_is_not_tls()
    test_the_connector_is_made_for_the_host_of_each_request()
    test_a_put_with_a_body_gets_the_headers_a_publish_reads()
    test_a_401_carries_its_challenge()
    test_a_failure_to_connect_is_a_transport_error_naming_the_url_without_its_query()
    test_a_transport_failure_is_worded_as_the_rust_client_words_it()
    print("test_transport: PASS")
