# =============================================================================
# tie.mojo: the tie rule of a whole-machine mark picked again every round by
# the least tail (the scheduler's `hold_whole`): on the same tail the mark
# stays where it is.
#
# The port of crates/js-sched/src/scheduler/whole/tie.rs. `kept_first`,
# visible to the Rust `whole` module only, is public here: Mojo has no such
# privacy, and the scheduler of a later step calls it.
# =============================================================================

from js_types.sched import WorkerId
from js_whole.cost import DrainCost


def kept_first(
    var drain: List[DrainCost], kept: Optional[WorkerId]
) -> List[DrainCost]:
    """`drain` with the worker `kept` (a whole-machine mark's) moved ahead of
    every worker whose tail is the same as its own (the wait the order ranks
    by: a worker whose tail is unknown for backfill but counted at the ceiling
    ties on that wait), so that a mark picked again by the least tail stays
    where it is on a tie instead of moving to a worker with fewer leases, an
    earlier provider or a lower name. A worker with a shorter tail stays ahead
    of it. `drain` is in drain cost order; a `kept` it does not list (a worker
    gone) changes nothing."""
    if not kept:
        return drain^
    var name = kept.value().as_str()
    var at = -1
    for i in range(len(drain)):
        if drain[i].id == name:
            at = i
            break
    if at < 0:
        return drain^
    var own = drain[at].wait_ms
    var first = 0
    while first < at and drain[first].wait_ms != own:
        first += 1
    var cost = drain.pop(at)
    drain.insert(first, cost^)
    return drain^
