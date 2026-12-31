# =============================================================================
# harness.mojo: driving a scheduler in process, as the single-node server does.
#
# The port of crates/js-sched/src/harness.rs: `feed`.
#
# The tests and the estimator replay drive the real `Scheduler` with events and
# carry out its effects. This is the one loop they share: feed an event, feed
# back every `Commit` it asks for as `Committed` (the control log is in process
# and appends at once), and hand the other effects to the caller.
#
# Differences from the Rust code:
# - `feed` calls the free function `apply` of `scheduler.machine`.
# =============================================================================

from js_sched.input import Event, Input
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_types.sched import Effect, FarmTime


def feed(mut sched: Scheduler, now: FarmTime, var event: Event) -> List[Effect]:
    """Feeds `event` at `now`, then every commit it asks for (and those they ask
    for), and returns the other effects in the order the scheduler emitted them."""
    var pending = apply(sched, Input.new(now, event^))
    var out = List[Effect]()
    while len(pending) > 0:
        var more = List[Effect]()
        for effect in pending:
            if effect.is_commit():
                var again = apply(
                    sched,
                    Input.new(now, Event.Committed(effect.record.value().copy())),
                )
                for e in again:
                    more.append(e.copy())
            else:
                out.append(effect.copy())
        pending = more^
    return out^
