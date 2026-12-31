# =============================================================================
# net.mojo: downloads, over HTTPS only, for `fetch`.
#
# The port of crates/js-mdm/src/net.rs over komira's `http_client`: redirects are followed (release assets are served
# from a redirect target) at most ten times, every hop must be `https://` when `https_only`, no proxy setting is read, the
# public web roots komira bundles are trusted (never the host's store), a whole download may take 600 seconds, only 2xx
# answers are bodies (`answered <status>` otherwise) and a body over the limit is an error.
#
# `get_with` is the loop over any komira `Connector`, so a test drives it with a scripted one; `Net` is that loop over the
# kernel's TCP dial under TLS.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client.body import EmptyBody
from http_client import (
    ClientTlsConnector,
    HeaderMap,
    HttpClient,
    HttpClientConfig,
    TlsTrust,
    Url,
    build_get_request,
)
from http_core.tls import tls_init
from http_core.transport.io_stream import Connector
from http_core.transport.kernel_tcp import KernelTcpConnector

from .env import Download

comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Rt = BlockingRuntime[NoopSink]
comptime _TIMEOUT_US: Int = 600_000_000
comptime _MAX_REDIRECTS: Int = 10


def _is_scheme(text: String) -> Bool:
    """Whether `text` is a URL scheme: a letter, then letters, digits, `+`, `-` and `.`."""
    var raw = text.as_bytes()
    if len(raw) == 0:
        return False
    for i in range(len(raw)):
        var b = raw[i]
        var letter = (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        var other = (b >= 48 and b <= 57) or b == 43 or b == 45 or b == 46
        if not letter and not (other and i > 0):
            return False
    return True


def resolve_url(base: String, location: String) -> String:
    """The URL a `Location` of `location` names, answered by `base`: an absolute URL stays; `/path` replaces the path
    (the query is kept); any other text replaces the last segment of the base's path (a base with no path takes `/`), and
    the base's query is dropped."""
    var colon = location.find("://").or_else(-1)
    if colon > 0 and _is_scheme(String(location[byte=0:colon])):
        return location
    var start = base.find("://").or_else(-1)
    var after = 0
    if start >= 0:
        after = start + 3
    var raw = base.as_bytes()
    var origin_end = len(raw)
    for i in range(after, len(raw)):
        if raw[i] == 47 or raw[i] == 63 or raw[i] == 35:
            origin_end = i
            break
    var origin = String(base[byte=0:origin_end])
    if location.startswith("/"):
        return origin + location
    var path_end = len(raw)
    for i in range(origin_end, len(raw)):
        if raw[i] == 63 or raw[i] == 35:
            path_end = i
            break
    var path = String(base[byte=origin_end:path_end])
    if path.byte_length() == 0:
        path = "/"
    var cut = 0
    var bytes = path.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 47:
            cut = i
    return origin + String(path[byte=0 : cut + 1]) + location


def _redirect(status: Int) -> Bool:
    """Whether `status` is a redirect answer."""
    return status == 301 or status == 302 or status == 303 or status == 307 or status == 308


def get_with[
    C: Connector
](var connector: C, url: String, limit: Int, https_only: Bool) raises -> List[UInt8]:
    """The body of `url`, fetched over `connector`: it must answer 2xx and hold at most `limit` bytes. Redirects are
    followed (at most ten), and with `https_only` every hop must be `https://`, checked before the connection is made.
    Raises the reason as text: `answered <status>`, `too many redirects`, `<url>: not https`, or the client's."""
    var config = HttpClientConfig.defaults()
    config.max_response_body_bytes = limit
    config.request_timeout_us = _TIMEOUT_US
    var client = HttpClient[C](config, connector^)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var current = url
    for _ in range(_MAX_REDIRECTS + 1):
        var parsed = Url.parse(current)
        if https_only and not parsed.is_https():
            raise Error(current + ": not https")
        var response: type_of(client.send_buffered[_Rt, EmptyBody](build_get_request(Url.parse(current), HeaderMap()), reactor))
        try:
            response = client.send_buffered[_Rt, EmptyBody](build_get_request(parsed^, HeaderMap()), reactor)
        except e:
            raise Error(String(e))
        var status = Int(response.status)
        if _redirect(status):
            var location = response.headers.get("location")
            if not location:
                raise Error("answered " + String(status) + " without a Location header")
            current = resolve_url(current, location.value())
            continue
        if status < 200 or status > 299:
            raise Error("answered " + String(status))
        return response.body.take_bytes()
    raise Error("too many redirects")


struct Net(Download):
    """`Download` over komira's HTTP client: HTTPS to the public web roots, redirects followed, no proxy."""

    var _https_only: Bool

    def __init__(out self, https_only: Bool):
        """A client; `https_only` is true outside tests."""
        self._https_only = https_only

    def get(mut self, url: String, limit: Int) raises -> List[UInt8]:
        """The body of `url`, which must answer 2xx and hold at most `limit` bytes."""
        tls_init()
        var connector = _Tls(KernelTcpConnector.new(), TlsTrust.bundled(), None, False)
        return get_with(connector^, url, limit, self._https_only)
