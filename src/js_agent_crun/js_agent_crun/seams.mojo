# =============================================================================
# seams.mojo: the wall clock of the crun runtime, as a trait, so that a test
# gives a stand-in and the agent gives the system's.
#
# The port of what `crates/js-agent/src/crun/settings.rs` keeps as `Hooks`
# (`now_ms`). The supervisors are `hosts.Processes`.
# =============================================================================

from clock import Clock, now_unix_ms


trait WallClock(Deinitable, Movable):
    """The wall clock, in milliseconds since the Unix epoch."""

    def now_ms(self) -> UInt64:
        """The time now."""
        ...


struct SystemWallClock(Copyable, Deinitable, Movable, WallClock):
    """The machine's wall clock (komira's `now_unix_ms`)."""

    def __init__(out self):
        pass

    def now_ms(self) -> UInt64:
        """The time now; zero if the clock reads before the epoch."""
        var ms = now_unix_ms()
        if ms < 0:
            return 0
        return UInt64(ms)
