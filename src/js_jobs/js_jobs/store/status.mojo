# =============================================================================
# status.mojo: the queue status of a queued job (`docs/design/queue-status.md`,
# section 5): the notes the placement engine decided for it, applied in one
# transaction (`note_queue`). A placement and a requeue apply theirs in their
# own transactions (`place_with`, `fail_prepare_with`).
#
# The port of crates/js-jobs/src/store/status.rs.
#
# Differences from the Rust code:
#   - `JobStore::note_queue` is the free function `note_queue` over a `_Core`
#     (the `JobStore` method forwards to it).
#   - `job_row` is the one of store/jobs.mojo (a tuple of the record and its version).
#   - `notes` is a `List[QueueNote]`.
# =============================================================================

from js_state import Cond, Store, Txn
from js_types import JobId, QueueNote

from ..error import JobStoreError
from ..ids import IdSource
from ..record_rows import JobRecord
from ..states import JobState
from ._io import commit, now
from .core import _Core
from .index import put_job
from .jobs import job_row


def note_queue[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, notes: List[QueueNote]
) raises JobStoreError -> Optional[JobRecord]:
    """Applies `notes`, in order, to the queue status of the queued job `id` at
    the store's time now (`QueueTrail.apply_all`), in one transaction at the
    version read. Writes nothing, and answers `None`, when the job is not
    queued (it was placed, cancelled or ended in between) or the notes change
    nothing; otherwise the job as written. Raises `NotFound`, `Stale` when the
    row changed before the commit, and as any read and write."""
    var row = job_row(core, id)
    if not (row[0].state == JobState.Queued):
        return None
    var at = now(core)
    var noted = row[0].copy()
    if not noted.queue.apply_all(notes, at):
        return None
    var txn = put_job(
        Txn(),
        Optional[JobRecord](row[0].copy()),
        noted,
        Cond.version(row[1]),
    )
    _ = commit(core, id, txn^)
    return Optional[JobRecord](noted^)
