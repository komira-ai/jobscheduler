# =============================================================================
# taint.mojo: the host's taint as the lifecycle holds it: the first taint is
# kept, written to the marker before it is reported, reported in every
# heartbeat until the server acknowledges it, and kept after that: a tainted
# host refuses every start and frees no slot a check holds.
#
# The port of `TaintState` (crates/js-agent/src/lifecycle/taint.rs).
#
# Differences from Rust: the self-clearing taint (the re-checks of an idle
# host, the pin file and the server's acknowledgement of a cleared taint) is
# not ported in this step; a taint here stays until an operator removes the
# marker, as a host taint, which is never cleared, does in Rust.
# =============================================================================

from js_wire import Taint

from .event import Event
from .state_root import StateError, StateRoot


def taints_equal(a: Taint, b: Taint) -> Bool:
    """Whether two taints are the same in every field."""
    if a.reason != b.reason:
        return False
    if Bool(a.run_id) != Bool(b.run_id) or Bool(a.check) != Bool(b.check):
        return False
    if a.run_id and a.run_id.value() != b.run_id.value():
        return False
    if a.check and a.check.value() != b.check.value():
        return False
    return True


struct TaintState(Copyable, Movable):
    """The taint, whether it is on disk, and whether the server has
    acknowledged its report."""

    var _root: StateRoot
    var _taint: Optional[Taint]
    var _detail: Optional[String]
    var _persisted: Bool
    var _acked: Bool

    def __init__(out self, var root: StateRoot):
        """The taint the marker of `root` holds, reported again: a restart
        forgets the acknowledgement."""
        self._taint = root.read_taint()
        self._persisted = Bool(self._taint)
        self._root = root^
        self._detail = None
        self._acked = False

    def is_tainted(self) -> Bool:
        """Whether the host is tainted, on disk or not."""
        return Bool(self._taint)

    def taint(self) -> Optional[Taint]:
        """The taint, if any."""
        return self._taint.copy()

    def detail(self) -> Optional[String]:
        """What the first taint's finder said of it, kept in memory only."""
        return self._detail.copy()

    def pending(self) -> Optional[Taint]:
        """The taint a heartbeat reports: only once it is on disk, and until
        the server acknowledged it."""
        if self._persisted and not self._acked:
            return self._taint.copy()
        return None

    def ack(mut self, acked: Bool):
        """The server's acknowledgement of the report; one that arrives while
        no taint is on disk does nothing."""
        if acked and self._persisted:
            self._acked = True

    def seal(mut self, taint: Taint, detail: Optional[String], mut events: List[Event]) raises StateError:
        """Taints the host with `taint`, when it is not tainted yet (the first
        taint is kept), and writes the marker. A write that fails leaves the
        host tainted in memory and raises; it is tried again at each
        `persist`."""
        if not self._taint:
            self._taint = taint.copy()
            self._detail = detail.copy()
            try:
                self.persist()
            except e:
                events.append(Event.tainted(taint.copy(), detail))
                raise e^
            events.append(Event.tainted(taint.copy(), detail))
            return
        self.persist()

    def persist(mut self) raises StateError:
        """Writes the marker when the taint is not on disk yet."""
        if self._taint and not self._persisted:
            self._root.write_taint(self._taint.value())
            self._persisted = True
