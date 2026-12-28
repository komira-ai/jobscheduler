# =============================================================================
# contact.mojo: when the server was last heard from, written by the session's
# thread and read by the lifecycle's, and the silence bound measured from it.
#
# The port of `Contact` (crates/js-agent/src/lifecycle/silence.rs) and of the
# intake bound of lifecycle/machine/silence.rs (`Watch`): past `--silence-stop`
# of silence the agent starts nothing new; it keeps what runs.
#
# Differences from Rust: the stamp is a `UInt64` under komira's `SpinMutex`
# where Rust uses an atomic with `fetch_max`; the rule is the same (an earlier
# stamp never moves it back, 0 means never). The job bound (the server's
# silence limit, which stops running jobs, with its `silence.json` record)
# arrives with the welcome the session of step J15 reads, and is ported there.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex


comptime DEFAULT_SILENCE_STOP_MS: UInt64 = 300_000
"""The default `--silence-stop`: past 300 s of silence the agent starts
nothing new."""


struct _StampCell(Movable):
    """The lock and the stamp it guards: the last time heard plus one, 0 for
    never."""

    var mutex: SpinMutex
    var stamp: UInt64

    def __init__(out self):
        self.mutex = SpinMutex()
        self.stamp = 0


struct Contact(Copyable, Movable):
    """When the server was last heard from. Copies share one stamp, so the
    session stamps it and the lifecycle reads it."""

    var _cell: ArcPointer[_StampCell]

    def __init__(out self):
        """A stamp that has heard nothing."""
        self._cell = ArcPointer[_StampCell](_StampCell())

    def heard(self, at_ms: UInt64):
        """The server was heard at `at_ms`; an earlier stamp than the one held
        changes nothing."""
        ref cell = self._cell[]
        var stamp = at_ms + 1 if at_ms < UInt64.MAX else UInt64.MAX
        cell.mutex.lock()
        if stamp > cell.stamp:
            cell.stamp = stamp
        cell.mutex.unlock()

    def last(self) -> Optional[UInt64]:
        """When the server was last heard, or none when never."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var stamp = cell.stamp
        cell.mutex.unlock()
        if stamp == 0:
            return None
        return stamp - 1


struct Watch(Copyable, Movable):
    """The silence bound the lifecycle watches: past `bound_ms` of silence it
    refuses every start (`silence-stop`)."""

    # The bound, in milliseconds.
    var bound_ms: UInt64
    # Where the silence is read from.
    var contact: Contact
    # When the watch was armed: the silence counts from here while the server
    # was never heard.
    var armed_ms: UInt64

    def __init__(out self, bound_ms: UInt64, var contact: Contact, armed_ms: UInt64):
        """A watch armed at `armed_ms`."""
        self.bound_ms = bound_ms
        self.contact = contact^
        self.armed_ms = armed_ms

    def silent(self, now_ms: UInt64) -> UInt64:
        """How long the server has not been heard at `now_ms`."""
        var since = self.armed_ms
        var last = self.contact.last()
        if last:
            since = last.value()
        return now_ms - since if now_ms > since else 0

    def silenced(self, now_ms: UInt64) -> Optional[UInt64]:
        """The silence at `now_ms` when it reached the bound; none before."""
        var silent = self.silent(now_ms)
        if silent >= self.bound_ms:
            return silent
        return None
