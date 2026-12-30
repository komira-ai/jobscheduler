# =============================================================================
# js_job_service/read.mojo -- the read calls: GetJob, ListJobs, GetResult, GetLogs
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/read.rs: the read calls
# served from the job tables. Every call reads the tables through `Tables`,
# which gives the reads they need (one job, one page of jobs, the callback
# statuses of jobs) and no write, so no read call changes any state.
#
# Answers:
#
#   | case                                          | gRPC                                   |
#   |-----------------------------------------------|----------------------------------------|
#   | a `job_id` that is not a job id               | INVALID_ARGUMENT `field: jobId`        |
#   | no row for the job (never submitted, swept)   | NOT_FOUND `unknown-job`                |
#   | GetResult or GetLogs past the retention end   | NOT_FOUND `expired`                    |
#   | GetResult of a job that has not ended         | FAILED_PRECONDITION `not-finished`     |
#   | a `page_token` no listing gave                | INVALID_ARGUMENT `field: pageToken`    |
#   | a read of the store that failed               | INTERNAL `internal`                    |
#   | a read the store was too busy to take         | UNAVAILABLE `store-unavailable`        |
#
# A job of another client, asked for by a caller of the role `client`, is
# answered as one with no row (`unknown-job`, before any other check of the
# job, marked hidden for the call's log line), and a listing of such a caller
# keeps its own jobs only. A reader or an operator reads and lists every job.
# A reader is shown a job's environment with every value empty (the names
# kept) and its callback with an empty URL.
#
# ListJobs reads the table in windows of `scan_window` rows, keeps the jobs
# that pass every filter, and reads the next window until the page is full, the
# table ends, or it has read `scan_bound` rows. A listing whose states are all
# states of a job that has not ended reads the jobs that have not ended
# through their index (`list_live_jobs`) in place of the table. The page token
# is the key of a row of the job table (`job/<id>`).
#
# Differences from the Rust code:
#
#   - There is no host silence (`host_silent_since_ms` is never set): the read
#     context has no registry to read it from (decision D-e), and
#     read/silence.rs is not ported.
#   - GetLogs with a stream is answered FAILED_PRECONDITION `no-log-sink`, the
#     Rust answer when no log store is configured (decision D-c); the checks
#     before it (the job's lookup, its retention end) are made first, as Rust
#     does. Without a stream the tails of the job's result are answered.
#   - A reader's redaction rebuilds the environment of the shown job with empty
#     values rather than clearing them in place.
# =============================================================================

from clock import Clock
from js_jobs import (
    ClientName,
    IdSource,
    JobId,
    JobRecord,
    JobState,
    LiveFilter,
    MAX_PAGE,
    keys,
    sweep,
)
from js_jobs._ordered import OrderedMap
from js_proto.job import CallbackStatus as ProtoCallbackStatus
from js_proto.job import Job, JobResult, JobState as ProtoJobState
from js_proto.service import (
    GetJobRequest,
    GetJobResponse,
    GetLogsRequest,
    GetLogsResponse,
    GetResultRequest,
    GetResultResponse,
    ListJobsRequest,
    ListJobsResponse,
    LogGap,
    LogStream,
)
from js_state import ResumeToken, Store

from js_job_service.caller import Caller
from js_job_service.status import CallStatus
from js_job_service.statuses import Statuses
from js_job_service.tables import Tables
from js_job_service.view import callback_status as view_callback_status
from js_job_service.view import job as view_job
from js_job_service.view import millis as view_millis
from js_job_service.view import result as view_result
from js_job_service.view import state as view_state

comptime DEFAULT_PAGE_SIZE: UInt32 = 100
"""The page size of a listing that asks for 0."""

comptime MAX_PAGE_SIZE: UInt32 = 1000
"""The largest page of a listing: a request for more is answered this many at
most."""

comptime SCAN_WINDOW: Int = MAX_PAGE
"""The most rows one read of the table returns while a listing is served: the
store's own page limit."""

comptime SCAN_BOUND: Int = 10_000
"""The most rows one ListJobs call reads: ten windows."""

comptime JOB_ID_FIELD = "jobId"
"""The field a bad job id is named by: `job_id`, by its JSON name."""

comptime PAGE_TOKEN_FIELD = "pageToken"
"""The field a bad page token is named by: `page_token`, by its JSON name."""

comptime NO_LOG_SINK = "no-log-sink"
"""The message of FAILED_PRECONDITION for a log stream when the service has no
log store."""


struct ReadCtx(Copyable, Movable):
    """The state of the read group: how a listing reads the table."""

    var scan_window: Int
    """The most rows one read of the table returns: `SCAN_WINDOW`."""
    var scan_bound: Int
    """The most rows one ListJobs call reads: `SCAN_BOUND`."""

    def __init__(out self):
        """The default context: windows of `SCAN_WINDOW`, a bound of
        `SCAN_BOUND`."""
        self.scan_window = SCAN_WINDOW
        self.scan_bound = SCAN_BOUND

    def __init__(out self, scan_window: Int, scan_bound: Int):
        """A context reading windows of `scan_window` rows, `scan_bound` rows
        at most per listing (each at least 1)."""
        self.scan_window = max(scan_window, 1)
        self.scan_bound = max(scan_bound, 1)


def invalid(field: String) -> CallStatus:
    """The answer to a request whose `field` (by its JSON name) is refused."""
    return CallStatus.invalid_argument("field: " + field)


def expired() -> CallStatus:
    """The answer to a result or logs past the retention end."""
    return CallStatus.not_found(String("expired"))


def not_finished() -> CallStatus:
    """The answer to the result of a job that has not ended."""
    return CallStatus.failed_precondition(String("not-finished"))


def parse_job_id(text: String) raises CallStatus -> JobId:
    """The job id `text` names; raises INVALID_ARGUMENT `field: jobId` when it
    is not one."""
    var parsed = Optional[JobId]()
    try:
        parsed = Optional[JobId](JobId.parse(text))
    except e:
        raise invalid(String(JOB_ID_FIELD))
    return parsed.take()


def read_job[
    S: Store, I: IdSource, K: Clock
](
    tables: Tables[S, I, K], text: String, caller: Caller
) raises CallStatus -> JobRecord:
    """The job `text` names, as `caller` may read it: refused when `text` is
    not a job id, `unknown-job` when there is no row for it, and the same
    answer, marked hidden, when the job is not the caller's to read."""
    var id = parse_job_id(text)
    var found = tables.get_job(id, False)
    if not found:
        raise CallStatus.unknown_job()
    var job = found.take()
    if not caller.reads(job):
        raise CallStatus.hidden_job()
    return job^


def unexpired[
    S: Store, I: IdSource, K: Clock
](tables: Tables[S, I, K], var job: JobRecord) raises CallStatus -> JobRecord:
    """`job`, unless it has ended and its retention end has passed at the
    store's clock, which stamped that end and by which every server's sweep
    deletes the job. The clock is read only for a job with a retention end; a
    failed reading answers as a failed read does, never the job or `expired`."""
    if not job.retention_ends:
        return job^
    var now = tables.now()
    var alone = List[JobRecord]()
    alone.append(job.copy())
    if len(sweep(alone, now)) == 0:
        return job^
    raise expired()


def shown(
    job: JobRecord, caller: Caller, statuses: Statuses
) -> Job:
    """`job` as the read calls show it to `caller`: its record, with its
    callback's status among `statuses`; for a caller that does not see secrets
    (a reader), every value of its environment empty, the names kept, and its
    callback's URL empty."""
    var out = view_job(job)
    var status = statuses.get(job.id)
    if status:
        out.callback_status = Optional[ProtoCallbackStatus](
            view_callback_status(status.value())
        )
    if not caller.sees_secrets() and out.spec:
        ref spec = out.spec.value()
        var cleared = Dict[String, String]()
        for entry in spec.env.items():
            cleared[entry.key] = String()
        spec.env = cleared^
        if spec.callback:
            spec.callback.value().url = String()
    return out^


def get_job[
    S: Store, I: IdSource, K: Clock
](
    tables: Tables[S, I, K], caller: Caller, request: GetJobRequest
) raises CallStatus -> GetJobResponse:
    """`GetJob`: the job's record, as long as its row exists."""
    var job = read_job(tables, request.job_id, caller)
    var alone = List[JobRecord]()
    alone.append(job.copy())
    var statuses = tables.statuses(alone)
    return GetJobResponse(job=Optional[Job](shown(job, caller, statuses)))


def get_result[
    S: Store, I: IdSource, K: Clock
](
    tables: Tables[S, I, K], caller: Caller, request: GetResultRequest
) raises CallStatus -> GetResultResponse:
    """`GetResult`: the stored result of an ended job, until its retention
    end."""
    var job = read_job(tables, request.job_id, caller)
    job = unexpired(tables, job^)
    if not job.state.is_ended():
        raise not_finished()
    return GetResultResponse(result=Optional[JobResult](view_result(job)))


def tails(job: JobRecord) -> GetLogsResponse:
    """The tails `GetLogs` answers for `job`: its result's, or none."""
    var answer = GetLogsResponse(
        state=view_state(job.state),
        stdout_tail=List[UInt8](),
        stderr_tail=List[UInt8](),
        truncated=False,
        data=List[UInt8](),
        offset=0,
        next_offset=0,
        gaps=List[LogGap](),
        eof=False,
        first_byte_at_ms=None,
    )
    if job.result:
        ref result = job.result.value()
        answer.stdout_tail = List[UInt8](result.stdout_tail.as_bytes())
        answer.stderr_tail = List[UInt8](result.stderr_tail.as_bytes())
        answer.truncated = result.truncated
    return answer^


def get_logs[
    S: Store, I: IdSource, K: Clock
](
    tables: Tables[S, I, K], caller: Caller, request: GetLogsRequest
) raises CallStatus -> GetLogsResponse:
    """`GetLogs`: until the job's retention end, without a stream the job's
    state and its result's tails (empty while it has no result), and with one
    FAILED_PRECONDITION `no-log-sink`: the service has no log store."""
    var job = read_job(tables, request.job_id, caller)
    job = unexpired(tables, job^)
    var stream = request.stream.value
    if stream == LogStream.LOG_STREAM_STDOUT or stream == LogStream.LOG_STREAM_STDERR:
        raise CallStatus.failed_precondition(String(NO_LOG_SINK))
    return tails(job)


struct Filter(Copyable, Movable):
    """What a listing keeps: the filters of a ListJobs request."""

    var states: List[Int]
    """The states, as the values of the job service's enum; empty: every
    state."""
    var labels: List[Tuple[String, String]]
    """The labels every kept job carries with the same value."""
    var after: Optional[UInt64]
    """Kept: queued at or after this time, in milliseconds."""
    var before: Optional[UInt64]
    """Kept: queued before this time, in milliseconds."""
    var client: Optional[String]
    """Kept: submitted by the client of this name."""
    var owner: Optional[String]
    """Kept: submitted by this client, whatever the request asked: the caller's
    own name when it is a client, none for an operator or a reader."""

    def __init__(
        out self,
        var states: List[Int],
        var labels: List[Tuple[String, String]],
        after: Optional[UInt64],
        before: Optional[UInt64],
        client: Optional[String],
        owner: Optional[String],
    ):
        self.states = states^
        self.labels = labels^
        self.after = after.copy()
        self.before = before.copy()
        self.client = client.copy()
        self.owner = owner.copy()

    def keeps(self, job: JobRecord) -> Bool:
        """Whether `job` passes every filter."""
        var queued = view_millis(job.submitted_at)
        var state = view_state(job.state).value
        if len(self.states) > 0:
            var in_state = False
            for i in range(len(self.states)):
                if self.states[i] == state:
                    in_state = True
            if not in_state:
                return False
        for i in range(len(self.labels)):
            var got = job.spec.labels.get(self.labels[i][0])
            if not got or got.value() != self.labels[i][1]:
                return False
        if self.after and queued < self.after.value():
            return False
        if self.before and queued >= self.before.value():
            return False
        if self.client:
            if not job.client or job.client.value().as_str() != self.client.value():
                return False
        if self.owner:
            if not job.client or job.client.value().as_str() != self.owner.value():
                return False
        return True

    def is_live(self) -> Bool:
        """Whether every state asked for is one of a job that has not ended
        (queued, placed, starting or running), so the listing reads the jobs
        that have not ended in place of the table."""
        if len(self.states) == 0:
            return False
        for i in range(len(self.states)):
            var state = self.states[i]
            if (
                state != ProtoJobState.JOB_STATE_QUEUED
                and state != ProtoJobState.JOB_STATE_PLACED
                and state != ProtoJobState.JOB_STATE_STARTING
                and state != ProtoJobState.JOB_STATE_RUNNING
            ):
                return False
        return True

    def live_filter(self) -> LiveFilter:
        """What the read of the jobs that have not ended can rule out from a
        row's labels and client before it decodes the row: the labels, and the
        caller's own name when it is a client, else the client the request
        names when that is a client name. A request client that is not one
        matches no job, which `keeps` decides after the decode."""
        var labels = OrderedMap[String, String]()
        for i in range(len(self.labels)):
            _ = labels.insert(self.labels[i][0].copy(), self.labels[i][1].copy())
        var client = Optional[ClientName]()
        var named = self.owner.copy()
        if not named:
            named = self.client.copy()
        if named:
            try:
                client = Optional[ClientName](ClientName.parse(named.value()))
            except e:
                client = None
        return LiveFilter(labels^, client^)

    def scan_state(self) -> Optional[JobState]:
        """The one state the table's scan can filter by: the states ask for
        exactly one, and it is one ended state of the table. A state of a job
        that has not ended, asked for alone, is read through the index
        instead."""
        if len(self.states) != 1:
            return None
        var one = self.states[0]
        if one == ProtoJobState.JOB_STATE_SUCCEEDED:
            return Optional[JobState](JobState.Succeeded)
        if one == ProtoJobState.JOB_STATE_FAILED:
            return Optional[JobState](JobState.Failed)
        if one == ProtoJobState.JOB_STATE_CANCELLED:
            return Optional[JobState](JobState.Cancelled)
        if one == ProtoJobState.JOB_STATE_LOST:
            return Optional[JobState](JobState.Lost)
        return None


def page_size(asked: UInt32) -> Int:
    """The page size a request for `asked` jobs gets."""
    if asked == 0:
        return Int(DEFAULT_PAGE_SIZE)
    return Int(min(asked, MAX_PAGE_SIZE))


def resume_of(token: String) raises CallStatus -> Optional[ResumeToken]:
    """The place a page token names: empty for the first page, else the key of
    a job row."""
    if token.byte_length() == 0:
        return None
    var prefix = String(keys.JOB)
    if not token.startswith(prefix):
        raise invalid(String(PAGE_TOKEN_FIELD))
    var id = Optional[JobId]()
    try:
        id = Optional[JobId](JobId.parse(String(token[byte = prefix.byte_length() :])))
    except e:
        raise invalid(String(PAGE_TOKEN_FIELD))
    return Optional[ResumeToken](ResumeToken.after(keys.job(id.value())))


def token_after(jobs: List[JobRecord]) -> Optional[ResumeToken]:
    """The page token that resumes after the last job of `jobs`; none when
    there is none."""
    if len(jobs) == 0:
        return None
    return Optional[ResumeToken](ResumeToken.after(keys.job(jobs[len(jobs) - 1].id)))


struct Listed(Movable):
    """The jobs a listing kept, and the token of the next page."""

    var jobs: List[JobRecord]
    var next: Optional[ResumeToken]

    def __init__(out self, var jobs: List[JobRecord], var next: Optional[ResumeToken]):
        self.jobs = jobs^
        self.next = next^


def list_filtered[
    S: Store, I: IdSource, K: Clock
](
    tables: Tables[S, I, K],
    ctx: ReadCtx,
    filter: Filter,
    var resume: Optional[ResumeToken],
    size: Int,
) raises CallStatus -> Listed:
    """Up to `size` jobs that `filter` keeps, from `resume` on, reading windows
    of the filter's source until the page is full, the source ends, or the
    context's bound of rows is read; with the token of the next page, or none
    when the source has ended."""
    var live = filter.is_live()
    var live_filter = filter.live_filter()
    var state = Optional[JobState]()
    if not live:
        state = filter.scan_state()
    var bound = ctx.scan_bound
    var read = 0
    var jobs = List[JobRecord]()
    while True:
        var window = ctx.scan_window
        if bound > read:
            window = min(ctx.scan_window, bound - read)
        var page = tables.list_window(live, state, live_filter, resume.copy(), window)
        for i in range(len(page.jobs)):
            if not filter.keeps(page.jobs[i]):
                continue
            if len(jobs) == size:
                var next = token_after(jobs)
                return Listed(jobs^, next^)
            jobs.append(page.jobs[i].copy())
        if not page.resume:
            return Listed(jobs^, None)
        var next = page.resume.take()
        read += window
        var cut = len(jobs) == size or read >= bound
        if cut:
            if not filter.owner:
                return Listed(jobs^, Optional[ResumeToken](next^))
            if len(jobs) > 0:
                var after = token_after(jobs)
                return Listed(jobs^, after^)
            # Nothing of the caller's yet: the token would name a row of
            # another client's, so the scan reads on past the bound.
        resume = Optional[ResumeToken](next^)


def list_jobs[
    S: Store, I: IdSource, K: Clock
](
    tables: Tables[S, I, K],
    ctx: ReadCtx,
    caller: Caller,
    request: ListJobsRequest,
) raises CallStatus -> ListJobsResponse:
    """`ListJobs`: a page of the jobs that pass the filters, in id order."""
    var resume = resume_of(request.page_token)
    var size = page_size(request.page_size)
    var states = List[Int]()
    for i in range(len(request.states)):
        states.append(request.states[i].value)
    var labels = List[Tuple[String, String]]()
    for entry in request.labels.items():
        labels.append((entry.key.copy(), entry.value.copy()))
    var filter = Filter(
        states^,
        labels^,
        request.queued_after_ms.copy(),
        request.queued_before_ms.copy(),
        request.client.copy(),
        caller.only_jobs_of(),
    )
    var listed = list_filtered(tables, ctx, filter, resume^, size)
    var statuses = tables.statuses(listed.jobs)
    var shown_jobs = List[Job]()
    for i in range(len(listed.jobs)):
        shown_jobs.append(shown(listed.jobs[i], caller, statuses))
    var token = String()
    if listed.next:
        token = listed.next.value().key()
    return ListJobsResponse(jobs=shown_jobs^, next_page_token=token^)
