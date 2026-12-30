# =============================================================================
# default.mojo: the default mode: the host uses the network it already has.
#
# The port of `default.rs` of `crates/js-lease-server/src/network`. The mode adds
# no boot step and no secret; its `check` confirms that the URL the service
# advertises is `http` or `https` with a host and, for `https`, that the
# certificate files the service needs can be opened.
# =============================================================================

from js_elastic import BootStep, HostName
from js_types import debug_quoted

from .address import has_http_host
from .error import NetworkError
from .mode import Contribution, LaunchCtx, NetworkMode


struct DefaultMode(NetworkMode):
    """The mode that adds nothing to a launch: the host reaches the service
    over the same LAN, a VPC, or a VPN its image joins on its own."""

    var _advertise_url: String
    var _tls_files: List[String]

    def __init__(out self, var advertise_url: String, var tls_files: List[String]):
        """The mode for a service that tells hosts to dial `advertise_url`.
        `tls_files` are the certificate files the service itself needs when
        that URL is `https`."""
        self._advertise_url = advertise_url^
        self._tls_files = tls_files^

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        """No step and no secret."""
        return Contribution.empty()

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        """No step."""
        return List[BootStep]()

    def check(self) raises NetworkError:
        """Confirms that the advertised URL is `http` or `https` with a host
        and, for `https`, that each certificate file opens; the first that
        does not is named."""
        if not has_http_host(self._advertise_url):
            raise NetworkError.misconfigured(
                String(
                    "advertise_url ",
                    debug_quoted(self._advertise_url),
                    " must be an http or https URL with a host",
                )
            )
        if self._advertise_url.startswith("https://"):
            for path in self._tls_files:
                try:
                    with open(path, "r"):
                        pass
                except e:
                    raise NetworkError.misconfigured(String(path, ": ", e))

    def forget(self, host: HostName) raises NetworkError:
        """Nothing to clean up."""
        pass
