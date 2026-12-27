# =============================================================================
# ends.mojo: who a job store tells of the jobs its commits end: the server's
# metrics count each end by its state and reason, at the one place every end
# commits, so no path that ends a job is missed and none is counted twice.
#
# The port of crates/js-jobs/src/store/ends.rs. The cell and the recorder live
# in `core.mojo` (`EndRecorder`, `_Core.tell_ends`, `_Core.told_end`); this
# module gives the two functions of the Rust file their topic-module form.
#
# Differences from the Rust code:
#   - Rust's `EndTold`, an `Arc<dyn Fn(&JobRecord)>`, is `EndRecorder`
#     (`core.mojo`): a handle on a list of the jobs told, as the commits wrote
#     them, oldest first, which a caller reads with `told()` or drains with
#     `take_told()`. A recorder is told on the thread that committed, after the
#     commit, and cannot call back into the job store.
#   - The cell is set once and shared with every view, those made before the
#     call as well as after: a second `tell_ends` is ignored.
# =============================================================================

from js_state import Store

from ..ids import IdSource
from ..record_rows import JobRecord
from .core import EndRecorder, _Core


def tell_ends[S: Store, I: IdSource](core: _Core[S, I], told: EndRecorder):
    """From now on `told` is given each job a commit of this job store, or of a
    view of it (`guarded`), ends: once per end, after the commit that wrote it,
    with the record as written. The ends are those of `end_job`,
    `end_and_unmark`, `end_and_free_with` (and so `end_and_free`), the cancel of
    a queued job (`request_cancel`) and the last failed prepare of a whole-host
    job (`fail_prepare_with`), the only calls that end a job. A call that finds
    the job already ended, or whose commit fails, tells nothing. Set once, and
    shared with every view: a second `told` is ignored."""
    core.tell_ends(told)


def told_end[
    S: Store, I: IdSource
](core: _Core[S, I], fresh: Bool, job: JobRecord):
    """Tells the end of `job` to whom `tell_ends` named, when `fresh` says the
    commit just made ended it; nothing otherwise, or when no one was named. For
    the store."""
    core.told_end(fresh, job)
