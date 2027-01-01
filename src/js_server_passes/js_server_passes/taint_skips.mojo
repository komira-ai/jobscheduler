# =============================================================================
# taint_skips.mojo: the log line of a live host the pass over the queued jobs
# skips for the taint the server holds for it.
#
# The port of crates/js-lease-server/src/sched/taint_skips.rs: `TaintSkips`
# and `TaintSkips::note`.
#
# A tainted host is offered to no job, and the pass says nothing about a host
# it does not offer, so an operator whose job stays queued could not tell from
# the journal that the host is closed or why. The pass hands the live tainted
# hosts it read to `TaintSkips.note`, which says each once for its taint: again
# only when the host's taint changed, or when the host left the set (it was
# cleared, or lost) and came back tainted. A pass runs on every tick and every
# heartbeat, so a line per pass would drown the journal.
#
# Differences from the Rust code:
# - The warning goes to a `PlaceLog` (js_placer.log), the sink a test reads
#   back, in place of the `tracing` subscriber. Its fields are `host`,
#   `reason`, and, when the taint has them, `check` and `run_id`; a field the
#   taint lacks is left out, as `tracing` leaves out a `None`.
# - `note` takes a `mut self` and an `OrderedMap` of the tainted hosts (Rust
#   takes any iterator of pairs, and locks a mutex to remember what it said).
# =============================================================================

from js_jobs._ordered import OrderedMap
from js_placer.log import LogField, LogLevel, PlaceLog, quoted
from js_types import HostId
from js_wire import Taint

# The target of the line, as the Rust module path names it.
comptime _TARGET: String = "js_lease_server::sched::taint_skips"

# What the line says, before the fields.
comptime MESSAGE: String = "a live host is skipped by placement for the taint the server holds"


def _text_eq(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both none or hold the same text."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()


def _same_taint(a: Taint, b: Taint) -> Bool:
    """Whether two taints agree in the reason, the check and the run id."""
    return (
        a.reason == b.reason
        and _text_eq(a.check, b.check)
        and _text_eq(a.run_id, b.run_id)
    )


struct TaintSkips(Movable):
    """The taint of each host the pass has said it skips, as it said it."""

    var _logged: OrderedMap[HostId, Taint]
    var _log: PlaceLog

    def __init__(out self, log: PlaceLog):
        """A record that has said nothing, which says its lines to `log`."""
        self._logged = OrderedMap[HostId, Taint]()
        self._log = log.copy()

    def note(mut self, tainted: OrderedMap[HostId, Taint]):
        """Says, as a warning with the host, the reason, the check and the run
        id, each host of `tainted` (the live hosts a pass read that hold a
        taint, with the taint) whose taint is not the one said for it, and
        remembers it; forgets every host said before that is not in
        `tainted`, so a taint the host holds after it left the set is said
        again."""
        var kept = OrderedMap[HostId, Taint]()
        for i in range(len(self._logged)):
            var host = self._logged.key_at(i)
            if tainted.contains(host):
                _ = kept.insert(host.copy(), self._logged.value_at(i))
        self._logged = kept^
        for i in range(len(tainted)):
            var host = tainted.key_at(i)
            var taint = tainted.value_at(i)
            var said = self._logged.get(host)
            if said and _same_taint(said.value(), taint):
                continue
            var fields = List[LogField]()
            fields.append(LogField("host", host.as_str()))
            fields.append(LogField("reason", quoted(taint.reason)))
            if taint.check:
                fields.append(LogField("check", quoted(taint.check.value())))
            if taint.run_id:
                fields.append(LogField("run_id", quoted(taint.run_id.value())))
            self._log.say(LogLevel.Warn, _TARGET, MESSAGE, fields)
            _ = self._logged.insert(host.copy(), taint^)
