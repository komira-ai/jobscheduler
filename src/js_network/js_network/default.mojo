# =============================================================================
# default.mojo: the default mode, which adds nothing to a launch.
#
# The port of crates/js-lease-server/src/network/default.rs. What differs from
# the Rust crate: the URL is checked by hand (an `http` or `https` scheme and
# an authority that does not start with `:` or `@`, and no space, control
# character or `#`) where Rust asks hyper's `Uri` parser, and a certificate file is opened with Mojo's `open`, so
# the words of a failure to open it are Mojo's.
# =============================================================================

from js_elastic import BootStep, HostName
from js_types import debug_quoted

from .mode import Contribution, LaunchCtx, NetworkError, NetworkMode


struct DefaultMode(NetworkMode, Movable):
    """The mode that adds nothing to a launch: no boot step and no secret. The
    host reaches the service over the same LAN, a VPC, or a VPN its image joins
    on its own."""

    var advertise_url: String
    """The URL the service tells hosts to dial."""
    var tls_files: List[String]
    """The certificate files the service needs when that URL is `https`."""

    def __init__(out self, advertise_url: String, var tls_files: List[String]):
        """The mode for a service that tells hosts to dial `advertise_url`.
        `tls_files` are the certificate files the service itself needs when
        that URL is `https`."""
        self.advertise_url = advertise_url.copy()
        self.tls_files = tls_files^

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        """Nothing: no step and no secret."""
        return Contribution.empty()

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        """No step."""
        return List[BootStep]()

    def check(self) raises NetworkError:
        """Confirms that the advertised URL is `http` or `https` with a host,
        and, for `https`, that the certificate files can be opened.

        Raises `Misconfigured` naming the URL, or the first file that does not
        open."""
        var scheme = _scheme(self.advertise_url)
        if scheme < 0 or not _has_host(self.advertise_url, scheme):
            raise NetworkError.Misconfigured(
                "advertise_url " + debug_quoted(self.advertise_url) + " must be an http or https URL with a host"
            )
        if scheme == _HTTPS_PREFIX:
            for ref path in self.tls_files:
                try:
                    var file = open(path, "r")
                    file^.close()
                except e:
                    raise NetworkError.Misconfigured(path + ": " + String(e))

    def forget(self, host: HostName) raises NetworkError:
        """Nothing to clean up."""
        pass


comptime _HTTPS_PREFIX = 8
"""The length of `https://`."""
comptime _HTTP_PREFIX = 7
"""The length of `http://`."""


def _scheme(url: String) -> Int:
    """The length of the `https://` or `http://` the URL starts with, or -1 when
    it starts with neither."""
    if url.startswith("https://"):
        return _HTTPS_PREFIX
    if url.startswith("http://"):
        return _HTTP_PREFIX
    return -1


def _has_host(url: String, start: Int) -> Bool:
    """Whether the URL, whose scheme ends at byte `start`, holds an authority
    that does not start with `:` or `@` (so there is a host or a user to
    name), and no space, control character or `#`."""
    var bytes = url.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b <= UInt8(32) or b == UInt8(127) or b == UInt8(ord("#")):
            return False
    if start >= len(bytes):
        return False
    var first = bytes[start]
    return first != UInt8(ord("/")) and first != UInt8(ord("?")) and first != UInt8(ord(":")) and first != UInt8(ord("@"))
