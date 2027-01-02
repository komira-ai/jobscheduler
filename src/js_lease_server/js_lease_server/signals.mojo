# =============================================================================
# signals.mojo: the signals the program stops and reloads on.
#
# The port of the signal handling of crates/js-lease-server/src/program.rs:
# SIGTERM and SIGINT stop the server, SIGHUP asks it to reload its
# certificate. `SystemSignals` reads komira's flags (`shutdown_requested`,
# `sighup_received`); `ScriptedSignals` answers from a count of polls, for tests.
#
# Difference from the Rust code: komira never clears the SIGHUP flag, so a
# reload is asked for once per process.
# =============================================================================

from async_rt.reactor.graceful_shutdown import (
    ignore_sigpipe,
    install_sighup_handler,
    install_sigterm_handler,
    shutdown_requested,
    sighup_received,
)


trait SignalSource(Movable):
    """Where the program learns it was signalled."""

    def install(mut self):
        """Installs the handlers, before any address is printed, so a signal
        sent once the address is known is handled."""
        ...

    def stop_requested(mut self) -> Bool:
        """Whether SIGTERM or SIGINT arrived."""
        ...

    def hangup_seen(mut self) -> Bool:
        """Whether SIGHUP arrived."""
        ...


struct SystemSignals(SignalSource):
    """The signals of the running process."""

    def __init__(out self):
        pass

    def install(mut self):
        """Ignores SIGPIPE and installs the handlers of SIGTERM, SIGINT and
        SIGHUP."""
        _ = ignore_sigpipe()
        _ = install_sigterm_handler()
        _ = install_sighup_handler()

    def stop_requested(mut self) -> Bool:
        """Whether SIGTERM or SIGINT arrived."""
        return shutdown_requested()

    def hangup_seen(mut self) -> Bool:
        """Whether SIGHUP arrived."""
        return sighup_received()


struct ScriptedSignals(SignalSource):
    """Signals a test scripts: a stop after so many polls, and a hangup from
    the first poll on when asked."""

    var stop_after: Int
    """The poll of `stop_requested` that answers True; every later one too."""
    var hangup: Bool
    """Whether `hangup_seen` answers True."""
    var polls: Int
    """How many times `stop_requested` was asked."""
    var installed: Bool
    """Whether `install` was called."""

    def __init__(out self, stop_after: Int, hangup: Bool = False):
        self.stop_after = stop_after
        self.hangup = hangup
        self.polls = 0
        self.installed = False

    def install(mut self):
        """Notes that the handlers were installed."""
        self.installed = True

    def stop_requested(mut self) -> Bool:
        """Counts the poll; True from the `stop_after`-th on."""
        self.polls += 1
        return self.polls > self.stop_after

    def hangup_seen(mut self) -> Bool:
        """Whether the script has a hangup."""
        return self.hangup
