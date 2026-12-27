# =============================================================================
# common_nodes.mojo: the helpers of the node checks that other check files use.
#
# The port of the `pub(super)` items of crates/js-jobs/src/suite/nodes.rs:
# `kind`, `row_of` and `applied_row` (node_swap.rs uses `applied_row`). The
# beat updates `counted` and `count_of` of the same file are in beats.mojo
# (`CountedBeat`, `KeepState`, `count_of`), which hooks.mojo shares.
#
# Differences from the Rust code: `kind` answers a `String`; `applied_row`
# names the kind of the beat it was given in its message, where Rust writes the
# beat's `Debug` form.
# =============================================================================

from js_jobs.node import Beat, NodeRow


def kind(beat: Beat) -> String:
    """The answer a beat is, by name: `applied`, `superseded`, `stale-epoch` or
    `no-session`."""
    if beat.is_applied():
        return "applied"
    if beat.is_superseded():
        return "superseded"
    if beat.is_stale_epoch():
        return "stale-epoch"
    return "no-session"


def row_of(beat: Beat) -> Optional[NodeRow]:
    """The row a beat answered with, whatever the answer; none for a
    `no-session` answer of a host with no row."""
    return beat.row()


def applied_row(beat: Beat) raises -> NodeRow:
    """The row of a beat that must have been applied. Raises
    `the beat was not applied: <kind>` otherwise."""
    if not beat.is_applied():
        raise Error("the beat was not applied: " + kind(beat))
    var row = beat.row()
    if row is None:
        raise Error("a row")
    return row.take()
