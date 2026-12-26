# =============================================================================
# guard.mojo: the guarded views of a job store: every write one makes is
# conditional on a host's node row, either still being at the version given
# (`guarded`), so a beat's listing writes stop once a newer beat or hello of the
# host has been applied, or still being absent (`guarded_absent`), so the
# settlement of a removed host loses nothing once a hello of the host has
# written its row again.
#
# The port of crates/js-jobs/src/store/guard.rs. The state it works on lives in
# `core.mojo` (`Guard`, `_Core.guarded`, `_Core.guarded_absent`,
# `_Core.guard_txn`: a view is a copy of the core that shares the store and the
# `_Shared` cells) and in `_io.mojo` (`refuse_moved`, which every write goes
# through); this module gives the four functions of the Rust file their
# topic-module form, so `JobStore` forwards to them like to any other topic.
#
# Differences from the Rust code:
#   - `Guard` is defined in `core.mojo` (every topic module needs it and
#     `core.mojo` imports no other module of the store); import it from there.
#   - A view is a copy of the whole `_Core`: the store is shared by
#     `ArcPointer`, the shared state by the `ArcPointer[_Shared]`, so the view
#     and its parent count the same writes and share the same heads, sweeps
#     and recorder, as the cloned `Arc`s of Rust do.
# =============================================================================

from js_state import Conflict, Store, Txn, Version
from js_types import HostId

from ..error import JobStoreError
from ..ids import IdSource
from ._io import refuse_moved as _refuse_moved
from .core import _Core


def guarded[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, at: Version) -> _Core[S, I]:
    """A core over the same store, ids, schema and retention, and the same
    instance number and write count (so `written` readings of the two agree),
    whose every write also checks that the node row of `host` is at `at`. A
    write that finds the row moved (a newer hello or beat of the host was
    applied) is `JobStoreError.node_moved` and writes nothing; this covers
    `place_claimed` too, whose commit carries the check. Reads are not guarded.
    Guarding a view that is already guarded replaces its guard (Rust
    `JobStore::guarded`)."""
    return core.guarded(host, at)


def guarded_absent[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) -> _Core[S, I]:
    """A core as `guarded` makes one, whose every write checks instead that
    `host` has no node row: the view the job pass loses a removed host's
    allocations through. A write that finds a row there (a hello of the host
    wrote one since the pass read it absent) is `JobStoreError.node_moved` and
    writes nothing. Reads are not guarded (Rust `JobStore::guarded_absent`)."""
    return core.guarded_absent(host)


def guard_txn[S: Store, I: IdSource](core: _Core[S, I], var txn: Txn) -> Txn:
    """`txn` with the check of the guard's node row appended as its last
    operation, or `txn` itself for a core that is not guarded. For the store."""
    return core.guard_txn(txn^)


def refuse_moved[
    S: Store, I: IdSource
](core: _Core[S, I], conflict: Conflict) raises JobStoreError -> Conflict:
    """The `conflict` for a conflict the caller answers; `NodeMoved` when the
    guard's row has moved. A transaction that conflicts on several keys reports
    one of them, which need not be the guard's, so a guarded view that loses any
    write reads the node row again: a row no longer at the guard's version (or
    gone, or, for a view guarded on the row's absence, there) is the move,
    whatever key the store named. The row is read only when the conflict is on
    another key. For the store."""
    return _refuse_moved(core, conflict)
