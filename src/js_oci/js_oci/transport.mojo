# =============================================================================
# transport.mojo: the transport a publish sends its requests over: komira's
# `http_client`, one request per call, to the host of the request, over http
# for a plain-http entry and over https for every other.
#
# komira's `HttpOciTransport` is https on port 443 only; this one takes the
# `host[:port]` of each request (the `registry` of an `OciRequest`) and a flag
# for plain http, and is otherwise the same `send`: a fresh connector for the
# request's host, one buffered request, the headers a publish reads lifted
# (`docker-content-digest`, `content-type`, `location`, `www-authenticate`).
# No redirect is followed. The connector is a parameter, so the address guard
# of komira's client (which refuses a name that resolves to a refused class at
# connect time) is the caller's to put in it; its refusal is worded as the
# Rust client words it by `transport_failure`.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client.body import BytesBody, EmptyBody
from http_client.client import HttpClient, build_request_with_body
from http_client.header_map import HeaderMap
from http_client.url import Url
from http_core.codec.types import HttpMethod
from http_core.transport.io_stream import Connector
from oci import query_escape
from oci.oci_transport import OciRequest, OciResponse, OciTransport

from .error import OciError, OciErrorKind
from .location import HTTP_PORT, HTTPS_PORT, parse_port
from .text import escape, url_shown

comptime _GUARD: String = "AddressGuard: "


def transport_failure(url: String, why: String) -> OciError:
    """The failure of the request to `url`: `<url without userinfo, query and
    fragment>: <why, escaped>`. A `why` that is komira's address guard's
    refusal (`AddressGuard: <host> resolves to <ip>, a <class> address`) is
    the Rust `Error::Address` instead, without the guard's name."""
    if why.startswith(_GUARD):
        return OciError(
            OciErrorKind.ADDRESS,
            String(why[byte = _GUARD.byte_length() : why.byte_length()]),
        )
    return OciError(OciErrorKind.TRANSPORT, url_shown(url) + ": " + escape(why))


struct RegistryTransport[C: Connector](OciTransport, Movable, Deinitable):
    """The `OciTransport` that reaches a registry: parametric over the
    connector `C` (a public-CA `TlsConnector` for https, a plain one for a
    plain-http entry), which is made per request from the request's host."""

    var _mk_connector: def (String) thin -> Self.C
    var _plain: Bool

    def __init__(out self, mk_connector: def (String) thin -> Self.C, plain: Bool):
        self._mk_connector = mk_connector
        self._plain = plain

    def _url(self, registry: String, var path: String) raises -> Url:
        """The URL of `path` on the registry `host[:port]`."""
        if registry.startswith("["):
            raise Error("an IPv6 literal registry cannot be dialled")
        var host = registry.copy()
        var default = HTTPS_PORT
        if self._plain:
            default = HTTP_PORT
        var port = default
        var colon = registry.find(":").or_else(-1)
        if colon >= 0:
            host = String(registry[byte=0:colon])
            var parsed = parse_port(String(registry[byte = colon + 1 : registry.byte_length()]))
            if not parsed:
                raise Error("the registry's port is not a port")
            port = parsed.value()
        if self._plain:
            return Url.http(host^, port, path^)
        return Url.https(host^, port, path^)

    def send(mut self, var request: OciRequest) raises -> OciResponse:
        var headers = HeaderMap()
        for i in range(len(request.header_names)):
            headers.append(
                String(request.header_names[i]),
                String(request.header_values[i]),
            )
        var url = self._url(request.registry, request.path.copy())
        var method = HttpMethod(code=request.method)

        var connector = self._mk_connector(request.registry.copy())
        var client = HttpClient[Self.C].with_defaults(connector^)
        var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()

        if len(request.body) == 0:
            var req = build_request_with_body[EmptyBody](
                method, url^, headers^, EmptyBody.new()
            )
            var cr = client.send_buffered[BlockingRuntime[NoopSink], EmptyBody](
                req^, reactor
            )
            return _lower_response(Int(cr.status), cr.headers, cr.body.take_bytes())

        var req2 = build_request_with_body[BytesBody](
            method, url^, headers^, BytesBody.from_bytes(request.take_body())
        )
        var cr2 = client.send_buffered[BlockingRuntime[NoopSink], BytesBody](
            req2^, reactor
        )
        return _lower_response(Int(cr2.status), cr2.headers, cr2.body.take_bytes())


def _lower_response(status: Int, headers: HeaderMap, var body: List[UInt8]) -> OciResponse:
    """Narrows an `HttpClient` response down to the seam's `OciResponse`: only
    the headers a publish gives meaning to are lifted."""
    var out = OciResponse(status)
    _lift_header(headers, String("docker-content-digest"), out)
    _lift_header(headers, String("content-type"), out)
    _lift_header(headers, String("location"), out)
    _lift_header(headers, String("www-authenticate"), out)
    out.with_body(body^)
    return out^


def _lift_header(headers: HeaderMap, name: String, mut out: OciResponse):
    var v = headers.get(name)
    if v:
        out.with_header(name.copy(), v.value())
