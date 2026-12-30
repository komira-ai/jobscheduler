# =============================================================================
# js_job_service/statuses.mojo -- the callback statuses shown beside the jobs
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/read/statuses.rs: the
# completion callback status the job service shows on a job
# (`Job.callback_status`, docs/design/job-retry-and-completion-callback.md,
# section 5.5). It is not in the job's record: the store keeps it in the job's
# `callback/` row, so `GetJob`, `ListJobs` and `SubmitJob` read it beside the
# record, in one call of the tables for all the jobs of an answer, and only for
# the jobs that asked for a callback. A job without one reads nothing and shows
# no status. A job whose rows went between the read of its record and the read
# of its status (swept at its retention end) shows none either.
#
# The differences from the Rust code:
#
# - `Statuses` is an `OrderedMap[JobId, CallbackStatus]` (Rust's `BTreeMap`),
#   read in ascending id order.
# - `asking` takes a `List[JobRecord]` where Rust takes any iterator of
#   `&JobRecord`.
# - `read` takes the `JobStore` the service calls (Rust's `ServerJobs`), and
#   raises the store's `JobStoreError`.
# =============================================================================

from js_jobs import CallbackStatus, JobId, JobRecord, JobStore, JobStoreError
from js_jobs._ordered import OrderedMap
from js_jobs.ids import IdSource
from js_state import Store

comptime Statuses = OrderedMap[JobId, CallbackStatus]
"""The status of each job of an answer that has one, by its id."""


def asking(jobs: List[JobRecord]) -> List[JobId]:
    """The ids of the jobs of `jobs` that asked for a callback, in the order
    given: those whose status is read."""
    var asked = List[JobId]()
    for i in range(len(jobs)):
        if jobs[i].spec.callback:
            asked.append(jobs[i].id.copy())
    return asked^


def read[
    S: Store, I: IdSource
](tables: JobStore[S, I], asked: List[JobId]) raises JobStoreError -> Statuses:
    """The status of each job of `asked` from `tables`: a job whose rows are
    gone has none.

    Raises the store's error when a row cannot be read; a status read before
    it is not answered.
    """
    var statuses = Statuses()
    for i in range(len(asked)):
        try:
            var status = tables.callback_status(asked[i])
            if status:
                _ = statuses.insert(asked[i].copy(), status.value().copy())
        except error:
            if not error.is_not_found():
                raise error^
    return statuses^
