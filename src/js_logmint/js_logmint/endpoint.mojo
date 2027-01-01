# =============================================================================
# endpoint.mojo: where the STS is.
#
# The port of `StsEndpoint` of crates/js-logmint/src/sts.rs and of the rules of `Endpoint::parse`
# (crates/js-logstore/src/credential.rs) it goes through: `Endpoint::parse(base_url, region, "sts", true)`, whose
# placeholder bucket passes the bucket rule, so the endpoint here has no bucket. The URL is `https://host[:port]`, or
# `http://` to a loopback address literal such as `http://127.0.0.1:9000`; a trailing `/` is allowed, nothing else after
# the authority. The loopback rule is js_alert's `is_loopback_authority`, which follows what Rust's `SocketAddr` and
# `IpAddr` accept.
# =============================================================================

from js_alert import is_loopback_authority

from ._rules import is_digit, is_lower
from .error import EndpointError

comptime MAX_ENDPOINT_LEN: Int = 512
"""The longest endpoint URL, in bytes."""


def _contains(bytes: Span[UInt8, _], want: StringLiteral) -> Bool:
    """Whether the one-byte `want` is among `bytes`."""
    var byte = want.as_bytes()[0]
    for i in range(len(bytes)):
        if bytes[i] == byte:
            return True
    return False


def _split_authority(rest: String) raises EndpointError -> String:
    """The authority of an endpoint URL, from the text after its scheme: `rest` without one trailing `/`, which holds no
    user, query, fragment or path, and whose host is not empty and holds no space, control character or `\\`."""
    var trimmed = rest.copy()
    if rest.endswith("/"):
        trimmed = String(rest[byte = 0 : rest.byte_length() - 1])
    var bytes = trimmed.as_bytes()
    if _contains(bytes, "@"):
        raise EndpointError.Userinfo
    if _contains(bytes, "?"):
        raise EndpointError.Query
    if _contains(bytes, "#"):
        raise EndpointError.Fragment
    if _contains(bytes, "/"):
        raise EndpointError.Path
    var odd = len(bytes) == 0
    for i in range(len(bytes)):
        var b = bytes[i]
        if b < UInt8(32) or b == UInt8(127) or b == UInt8(ord(" ")) or b == UInt8(ord("\\")):
            odd = True
    if odd:
        raise EndpointError.Host
    return trimmed^


struct StsEndpoint(Copyable, Equatable, Movable, Writable):
    """Where the STS is: `https://host[:port]`, or `http://` to a loopback address literal, with no path, query or user,
    and the region calls are signed for."""

    var _https: Bool
    var _authority: String
    var _region: String

    def __init__(out self, *, _https: Bool, var _authority: String, var _region: String):
        self._https = _https
        self._authority = _authority^
        self._region = _region^

    @staticmethod
    def parse(base_url: String, region: String) raises EndpointError -> StsEndpoint:
        """The STS at `base_url`, signed for `region` (1 to 64 bytes of `[a-z0-9-]`). Raises the `EndpointError` that
        names the first rule the arguments break."""
        if base_url.byte_length() > MAX_ENDPOINT_LEN:
            raise EndpointError.TooLong
        var https = base_url.startswith("https://")
        if not https and not base_url.startswith("http://"):
            raise EndpointError.Scheme
        var scheme_len = 8 if https else 7
        var authority = _split_authority(String(base_url[byte=scheme_len : base_url.byte_length()]))
        if not https and not is_loopback_authority(authority):
            raise EndpointError.PlainHttpNotLoopback
        var bytes = region.as_bytes()
        var region_ok = len(bytes) >= 1 and len(bytes) <= 64
        for i in range(len(bytes)):
            var b = bytes[i]
            if not (is_lower(b) or is_digit(b) or b == UInt8(ord("-"))):
                region_ok = False
        if not region_ok:
            raise EndpointError.Region
        return StsEndpoint(_https=https, _authority=authority^, _region=region.copy())

    def url(self) -> String:
        """The URL calls are POSTed to: the base URL and `/`."""
        if self._https:
            return "https://" + self._authority + "/"
        return "http://" + self._authority + "/"

    def host(self) -> String:
        """The host calls go to and are signed for: the URL's authority, with its port if it has one."""
        return self._authority.copy()

    def region(self) -> String:
        """The region calls are signed for."""
        return self._region.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same scheme, authority and region."""
        return self._https == other._https and self._authority == other._authority and self._region == other._region

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `StsEndpoint { url: .., region: .. }`."""
        writer.write("StsEndpoint { url: ", self.url(), ", region: ", self._region, " }")
