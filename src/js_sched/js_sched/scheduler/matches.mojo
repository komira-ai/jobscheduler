# =============================================================================
# matches.mojo: holding the platform matches of a placement round between rounds.
#
# The port of crates/js-sched/src/scheduler/matches.rs: `hold_matches`,
# `drop_matches`, `keep_matches` and `match_evaluations`.
#
# The bodies are complete; nothing in this module is a placeholder.
#
# Differences from the Rust code:
# - `hold_matches` the function and `Scheduler.hold_matches` the field share a
#   name; the function is imported from this module.
# =============================================================================

from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.servable.matches import Matches


def hold_matches(mut s: Scheduler):
    """From now on, until `drop_matches`, keeps the platform matches each
    placement round makes for the rounds after it: a later round over the same
    live workers, with no worker's capabilities written since (by `Event.WorkerUp`
    or `Event.Capacity`), matches only the requests no earlier round matched. The
    placements are the same as without it."""
    s.hold_matches = True


def drop_matches(mut s: Scheduler):
    """Stops keeping the platform matches between rounds and forgets those kept:
    each round matches afresh, as before `hold_matches`."""
    s.hold_matches = False
    s.matches.forget()


def keep_matches(mut s: Scheduler, var matches: Matches):
    """Takes `matches`, what a round left, for the next round if they are held,
    else forgets them (keeping the count of evaluations)."""
    s.matches = matches^
    if not s.hold_matches:
        s.matches.forget()


def match_evaluations(s: Scheduler) -> UInt64:
    """How many times a placement round matched a live worker against a platform
    request and lease kind, since the scheduler was made."""
    return s.matches.evaluations()
