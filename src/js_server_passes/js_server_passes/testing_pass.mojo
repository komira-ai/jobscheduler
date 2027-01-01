# =============================================================================
# testing_pass.mojo: what the tests of the job pass share beside the rig.
#
# The port of the helpers of crates/js-lease-server/src/job_pass_tests.rs (and
# of the files it includes) that more than one test file uses: the limits
# `NEVER`, the `Provider` observer with settable readings, `pass` (one pass at
# the rig's clock), `started`, `needing`, `queue`, `delete_row`, `agent_beat`
# and the job service's three reads (`api`, `get_job`, `get_result`,
# `get_logs`, `refused`).
#
# Differences from the Rust code:
# - The job service of a rig does not read the hosts' silence
#   (`host_silent_since_ms` is never set; see js_job_service/read.mojo), so
#   `api` is the service over the tables and the clock alone.
# - `Provider` answers a read it is told to fail by raising, where Rust's
#   observer returns an `Err`.
# - A `Duration` is a `UInt64` of nanoseconds.
# =============================================================================

from std.testing import assert_true

from js_job_service.testing import ops
from js_jobs import AllocationStep, JobEnd, JobId, JobSpec, JobState, Needs, Output
from js_jobs._ordered import OrderedMap
from js_proto.job import Job, JobResult
from js_proto.service import GetJobRequest, GetLogsRequest, GetLogsResponse, LogStream, GetResultRequest
from js_state import Revision, StoreError, StoreTime, Txn
from js_types import HostId, Resources
from js_whole import WholeNodeConfig
from js_wire import DEFAULT_GRACE_MS

from .job_pass import Passed, run
from .limits import JobLimits
from .loss import HostObserver, RowRead, Seen
from .metrics import PassMetrics
from .testing import secs, spec
from .testing_agent import FakeAgent
from .testing_rig import PassRig

comptime SECOND: UInt64 = 1_000_000_000
"""One second, in nanoseconds."""
comptime MINUTE: UInt64 = 60 * SECOND
"""One minute, in nanoseconds."""
comptime HOUR: UInt64 = 3600 * SECOND
"""One hour, in nanoseconds."""
comptime DAY: UInt64 = 24 * HOUR
"""One day, in nanoseconds."""
comptime YEAR: UInt64 = 365 * DAY
"""One year, in nanoseconds."""


def grace_ns() -> UInt64:
    """The registry's grace: a host not heard for longer is silent."""
    return DEFAULT_GRACE_MS * 1_000_000


def never() -> JobLimits:
    """Limits long enough that no job of a test runs out of time or is lost to
    its host's silence."""
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = YEAR
    limits.start_timeout_ns = YEAR
    limits.silence_limit_ns = YEAR
    return limits^


struct Provider(HostObserver, Copyable, Movable):
    """A provider whose reading of each host the test sets: present unless set;
    a host it is told to fail is a read that fails."""

    var hosts: List[String]
    var readings: List[Seen]
    var failing: List[String]

    def __init__(out self):
        """A provider that reads every host present."""
        self.hosts = List[String]()
        self.readings = List[Seen]()
        self.failing = List[String]()

    def set(mut self, host: String, seen: Seen):
        """Reads `host` as `seen`."""
        self._forget_failure(host)
        for i in range(len(self.hosts)):
            if self.hosts[i] == host:
                self.readings[i] = seen
                return
        self.hosts.append(host.copy())
        self.readings.append(seen)

    def fail(mut self, host: String):
        """Makes the read of `host` fail."""
        self.failing.append(host.copy())

    def _forget_failure(mut self, host: String):
        var kept = List[String]()
        for i in range(len(self.failing)):
            if self.failing[i] != host:
                kept.append(self.failing[i].copy())
        self.failing = kept^

    def observe(self, host: HostId, row: RowRead) raises -> Seen:
        var name = String(host.as_str())
        for i in range(len(self.failing)):
            if self.failing[i] == name:
                raise Error("throttled")
        for i in range(len(self.hosts)):
            if self.hosts[i] == name:
                return self.readings[i]
        return Seen.Present


def now_of(rig: PassRig) raises -> StoreTime:
    """The store's reading of its clock."""
    return rig.jobs[].now()


def pass_over[
    O: HostObserver
](rig: PassRig, limits: JobLimits, observer: O) raises -> Passed:
    """One pass over the rig's tables at its clock, under `limits`, reading
    hosts from `observer`."""
    var now = rig.jobs[].now()
    return run(
        rig.jobs[],
        limits,
        WholeNodeConfig.dedicated(Optional[UInt64](UInt64(1))),
        observer,
        PassMetrics(),
        now,
        now,
    )


def started(mut rig: PassRig, mut agent: FakeAgent, id: String, run: Bool) raises -> JobId:
    """Places the job `id` on the host of `agent` and walks it through the
    agent's heartbeats to starting (the agent takes the start and lists it), or
    to running when `run`. The job asks for one attempt (`PassRig.place_once`),
    so the loss of its host or a start that times out ends it as these tests
    expect, where the farm would requeue a job with no policy."""
    var job = rig.place_once(id, agent.host)
    agent.take(rig.beat(agent))
    if run:
        agent.run(id)
    agent.take(rig.beat(agent))
    return job^


def agent_beat(mut rig: PassRig, mut agent: FakeAgent) raises:
    """A heartbeat of `agent` whose reply it takes."""
    agent.take(rig.beat(agent))


def needing(cpu_millis: UInt64) raises -> JobSpec:
    """`spec` needing `cpu_millis` of a host."""
    var job = spec(None)
    job.needs = Needs.shape(
        Resources.new(cpu_millis, UInt64(1) << 30, 0, Optional[String]())
    )
    return job^


def delete_row(rig: PassRig, host: HostId) raises:
    """Deletes the `node/` row of `host` at the version it stands at, as the
    scaler's removal of a host whose machine the cloud confirmed gone does."""
    var row = rig.jobs[].read_node(host).value().copy()
    assert_true(
        rig.jobs[].forget_node(host, row.version),
        "the row of " + String(host.as_str()) + " was not forgotten",
    )


def api_get_job(rig: PassRig, id: JobId) raises -> Job:
    """`GetJob` of the job `id` through the job service, as an operator."""
    var service = rig.service()
    return service.get_job(ops(), GetJobRequest(job_id=String(id.as_str()))).job.value().copy()


def api_get_result(rig: PassRig, id: JobId) raises -> JobResult:
    """`GetResult` of the job `id` through the job service, as an operator."""
    var service = rig.service()
    return service.get_result(ops(), GetResultRequest(job_id=String(id.as_str()))).result.value().copy()


def _logs_request(id: JobId) -> GetLogsRequest:
    return GetLogsRequest(
        String(id.as_str()),
        LogStream(LogStream.LOG_STREAM_UNSPECIFIED),
        None,
        None,
        None,
        None,
    )


def api_get_logs(rig: PassRig, id: JobId) raises -> GetLogsResponse:
    """`GetLogs` of the job `id` through the job service, as an operator."""
    var service = rig.service()
    return service.get_logs(ops(), _logs_request(id))


def refused_job(rig: PassRig, id: JobId) raises -> String:
    """The message of the refusal of `GetJob`; raises when it is answered."""
    var service = rig.service()
    try:
        _ = service.get_job(ops(), GetJobRequest(job_id=String(id.as_str())))
    except e:
        return e.message.copy()
    raise Error("GetJob was answered")


def refused_result(rig: PassRig, id: JobId) raises -> String:
    """The message of the refusal of `GetResult`; raises when it is answered."""
    var service = rig.service()
    try:
        _ = service.get_result(ops(), GetResultRequest(job_id=String(id.as_str())))
    except e:
        return e.message.copy()
    raise Error("GetResult was answered")


def refused_logs(rig: PassRig, id: JobId) raises -> String:
    """The message of the refusal of `GetLogs`; raises when it is answered."""
    var service = rig.service()
    try:
        _ = service.get_logs(ops(), _logs_request(id))
    except e:
        return e.message.copy()
    raise Error("GetLogs was answered")


def exited_with(stdout: String) -> JobEnd:
    """The end of a job that exited 0 with `stdout` as its output."""
    var out = Output()
    out.stdout = stdout.copy()
    return JobEnd.exited(0, out^)


def head_of(rig: PassRig) raises -> UInt64:
    """The head of the rig's store, read as the feed's trim reads it."""
    var outcome = rig.store[].txn(Txn())
    return outcome.commit().revision.n


def feed_after(rig: PassRig, after: UInt64) raises StoreError -> List[UInt64]:
    """The revisions of the rows the rig's store serves after `after`; raises
    the store's error (a stale cursor once the feed was trimmed past it)."""
    var page = rig.store[].changes(Revision(after), 1000)
    var out = List[UInt64]()
    for row in page.rows:
        out.append(row.revision.n)
    return out^


def trimming(keep: UInt64) raises -> PassRig:
    """A rig whose server keeps the newest `keep` changes of its job store's
    feed, trimming on each tick."""
    var rig = PassRig.clocked(never())
    rig.with_feed(keep)
    return rig^


def stale(rig: PassRig, after: UInt64) raises -> Bool:
    """Whether the feed served after `after` is refused as a stale cursor."""
    try:
        _ = feed_after(rig, after)
    except e:
        return e.is_stale_cursor()
    return False


def pass_lines(rig: PassRig, mut taken: Int) -> String:
    """The lines the server said since the last call, as one text (`taken` is
    how many lines were handed out before)."""
    var lines = rig.server.log.lines()
    var out = String()
    for i in range(taken, len(lines)):
        out += lines[i] + "\n"
    taken = len(lines)
    return out^
