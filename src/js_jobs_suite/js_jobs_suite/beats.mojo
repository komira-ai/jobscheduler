# =============================================================================
# beats.mojo: the two updates the suite gives `JobStore.beat_node`: one that
# keeps the row's state and one that counts the beats applied to the row.
#
# The port of `counted` and `count_of` of crates/js-jobs/src/suite/nodes.rs and
# of the closure `|row| row.state.clone()` that the checks of nodes, retire,
# silence and guarded pass (and that their hooks run on a second writer).
#
# Differences from the Rust code:
# - A Rust closure is one of the two structs below, which are `NodeUpdate`s;
#   `CountedBeat` also keeps how many times it was called, as the `tally`
#   closure of nodes.rs keeps its count.
# - The job `beats` of `counted` is `JobId.parse("beats")`, which cannot fail.
# =============================================================================

from std.os import abort

from js_types import JobId

from js_jobs.node import NodeRecord, NodeRow, NodeState
from js_jobs.store.nodes import NodeUpdate


def _beats_job() -> JobId:
    """The job id under which `CountedBeat` counts beats."""
    try:
        return JobId.parse("beats")
    except:
        abort("beats: the id `beats` is not a job id")


struct KeepState(NodeUpdate, Copyable, Movable):
    """An update that leaves the row's state as it is
    (`|row| row.state.clone()`)."""

    def __init__(out self):
        """The update."""
        pass

    def update(mut self, record: NodeRecord) -> NodeState:
        """The state of `record`, unchanged."""
        return record.state.copy()


struct CountedBeat(NodeUpdate, Copyable, Movable):
    """An update that counts, under the job `beats`, the beats applied to the
    row: a beat decided on a row that is not the latest would count one too
    few (`counted` of nodes.rs). `calls` is how many times it was asked."""

    # How many times `update` was called (Rust's `tally` counter).
    var calls: UInt32

    def __init__(out self):
        """The update, with no call counted yet."""
        self.calls = 0

    def update(mut self, record: NodeRecord) -> NodeState:
        """The state of `record` with one more beat counted under `beats`."""
        self.calls += 1
        var state = record.state.copy()
        var id = _beats_job()
        var seen = UInt32(0)
        var had = state.missing_in_a_row.get(id)
        if had:
            seen = had.value()
        _ = state.missing_in_a_row.insert(id^, seen + 1)
        return state^


def count_of(row: NodeRow) -> UInt32:
    """How many beats `CountedBeat` counted on `row`; 0 when it counted none
    (`count_of` of nodes.rs)."""
    var found = row.record.state.missing_in_a_row.get(_beats_job())
    if found:
        return found.value()
    return 0
