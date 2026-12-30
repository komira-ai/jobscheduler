# =============================================================================
# any_mode.mojo: the one type that stands for the mode a pool file chooses at
# run time.
#
# Rust holds an `Arc<dyn NetworkMode>`; Mojo has no dynamic dispatch, so an
# `AnyMode` holds the default mode or the Tailscale mode and forwards the four
# calls to it. A copy of it is the same mode: a Tailscale mode shares its kept
# token between copies.
# =============================================================================

from clock import Clock
from js_elastic import BootStep, HostName

from .default import DefaultMode
from .error import NetworkError
from .mode import Contribution, LaunchCtx, NetworkMode
from .tailscale import TailscaleMode


struct AnyMode[C: Clock & Copyable](NetworkMode):
    """A default mode or a Tailscale mode, and the four calls of either."""

    var _default: Optional[DefaultMode]
    var _tailscale: Optional[TailscaleMode[Self.C]]

    def __init__(out self, var default: Optional[DefaultMode], var tailscale: Optional[TailscaleMode[Self.C]]):
        self._default = default^
        self._tailscale = tailscale^

    @staticmethod
    def default(var mode: DefaultMode) -> Self:
        """The mode that is `mode`."""
        return Self(Optional[DefaultMode](mode^), Optional[TailscaleMode[Self.C]]())

    @staticmethod
    def tailscale(var mode: TailscaleMode[Self.C]) -> Self:
        """The mode that is `mode`."""
        return Self(Optional[DefaultMode](), Optional[TailscaleMode[Self.C]](mode^))

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        """`prepare` of the mode held."""
        if self._default:
            return self._default.value().prepare(launch)
        return self._tailscale.value().prepare(launch)

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        """`describe` of the mode held."""
        if self._default:
            return self._default.value().describe(launch)
        return self._tailscale.value().describe(launch)

    def check(self) raises NetworkError:
        """`check` of the mode held."""
        if self._default:
            self._default.value().check()
            return
        self._tailscale.value().check()

    def forget(self, host: HostName) raises NetworkError:
        """`forget` of the mode held."""
        if self._default:
            self._default.value().forget(host)
            return
        self._tailscale.value().forget(host)
