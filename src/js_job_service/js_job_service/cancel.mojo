# =============================================================================
# js_job_service/cancel.mojo -- the cancel call: CancelJob
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/cancel.rs (design section
# 5.3, "Cancel"). The group needs nothing but the job tables, so the call is
# served whatever the service's other contexts.
#
# A caller of the role `reader` never reaches this call: the service refuses
# its cancel PERMISSION_DENIED `read-only` before any job is read. The job is
# read first, and a caller of the role `client` may cancel only its own jobs: a
# job of another client is answered as one with no row (`unknown-job`, marked
# hidden), and nothing is committed. A job read as ended is answered as read: a
# cancel commits nothing for it, so a job swept and submitted again under its
# id after the read is never cancelled for the wrong client. Any other job is
# cancelled by one call of the tables, `JobStore.request_cancel`, in one
# transaction, made again on the row as it now stands for as long as it fails
# stale (`Tables.cancel`):
#
#   | the job                      | what is committed                       | the answer                               |
#   |------------------------------|-----------------------------------------|------------------------------------------|
#   | queued                       | cancelled at once, with its result      | the job, cancelled                       |
#   | placed, starting or running  | the cancel intent (`cancel_requested`)  | the job, in its state, with the intent   |
#   | ended                        | nothing                                 | the job, unchanged                       |
#   | its cancel already asked for | nothing: a second cancel is the first   | the job as the first left it             |
#   | no row                       | nothing                                 | NOT_FOUND `unknown-job`                  |
#
# A store that fails is INTERNAL `state-write-failed`, or UNAVAILABLE with it
# when the store was only too busy to take the call, and the job is as it was.
# A `job_id` that is not a job id is INVALID_ARGUMENT `field: jobId`.
# =============================================================================

from clock import Clock
from js_jobs import IdSource
from js_proto.job import Job
from js_proto.service import CancelJobRequest, CancelJobResponse
from js_state import Store

from js_job_service.caller import Caller
from js_job_service.read import parse_job_id
from js_job_service.status import CallStatus
from js_job_service.tables import Tables
from js_job_service.view import job as view_job


def cancel_job[
    S: Store, I: IdSource, K: Clock
](
    tables: Tables[S, I, K], caller: Caller, request: CancelJobRequest
) raises CallStatus -> CancelJobResponse:
    """`CancelJob`: the job read, `caller`'s right to it checked, the cancel
    committed, then the job as it now stands."""
    var id = parse_job_id(request.job_id)
    var found = tables.get_job(id, True)
    if not found:
        raise CallStatus.unknown_job()
    var job = found.take()
    if not caller.owns(job):
        raise CallStatus.hidden_job()
    if not job.state.is_ended():
        job = tables.cancel(id)
    return CancelJobResponse(job=Optional[Job](view_job(job)))
