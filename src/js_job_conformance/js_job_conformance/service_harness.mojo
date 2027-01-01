# =============================================================================
# js_job_conformance/service_harness.mojo -- the real job service, with hooks
# =============================================================================
#
# The port of `Real` of crates/js-lease-server/src/job_api/conformance_tests.rs:
# the `JobService` over job tables on a `Fake` store, one manual clock that the
# store stamps ends and retention with and the service reads when it decides a
# result has expired, retention `Retention.MIN_NS`, and one client
# `conformance` (role client) whose token the harness presents on every call
# (`call` resolves the caller through `identify`, as the Rust `Presenting`
# wrapper and bearer layer do). The service is built as a server builds it: its
# submit takes a retry policy and a completion callback, through a fixed
# admission that admits every job and a ceiling of one hour.
#
# The hooks make the moves only the server itself makes, on the job store:
#
#   - Place: refused before the job's `retry_not_before`; else the store's
#     `place` on host `conformance-host` booking `BOOKED`.
#   - Start, Run: the store's `transition`; Exit: `end_job` (an ended job is
#     refused: the store answers a repeated end without an error).
#   - HostLost: the job pass's own loss (`lose_absent` with an observer that
#     reads every host absent), for a job that is placed, starting or running.
#   - StartFailed: `end_or_retry` of a start timeout, then, for a retried
#     attempt, `free_allocation` as the host's confirmation frees it.
#   - DeliverCallback: a due callback is claimed (instance
#     `conformance-deliverer`) and answered delivered.
#
# Differences from the Rust `Real`: a hook's own failed write or read raises (the
# Rust hooks panic); the passes count into a `PassMetrics` nobody reads; the
# free of a retried attempt writes no usage history row (js_server_passes says
# why).
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_config.clients import Client, ClientClass, Clients, Role
from js_jobs import (
    Booked,
    InstanceId,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    Output,
    RandomIds,
    Retention,
    StartFailure,
)
from js_server_passes import (
    Freed,
    HostObserver,
    PassMetrics,
    RowRead,
    Seen,
    end_or_retry,
    free_allocation,
    lose_absent,
)
from js_state import Fake, Flaw
from js_types import CallbackAnswer, HostId

from js_job_service.caller import Caller, identify
from js_job_service.dispatch import SERVICE_PATH
from js_job_service.service import JobService
from js_job_service.status import CallStatus
from js_job_service.submit import SubmitCtx
from js_job_service.testing import CEILING_NS, START_NS, Fixed, client_of

from js_job_conformance.harness import JobHarness, Step

comptime TOKEN = "conformance-token-0123456789abcdefgh"
"""The token of the client the harness calls as."""

comptime CLIENT = "conformance"
"""The name the service gives that token."""

comptime HOST = "conformance-host"
"""The host every placed job is booked on."""

comptime DELIVERER = "conformance-deliverer"
"""The name the harness claims callbacks as."""


def booked() -> Booked:
    """What `Step.Place` books: a share of a host with no GPU (BOOKED of
    agent_api_job_rig.rs)."""
    return Booked.shape(1500, UInt64(1) << 30, UInt64(2) << 30, 0, 0)


struct Gone(HostObserver, Copyable, Movable):
    """The provider that reads every host absent: what a host that is lost is
    to the job pass."""

    def __init__(out self):
        pass

    def observe(self, host: HostId, row: RowRead) raises -> Seen:
        return Seen.Absent


struct ServiceHarness(JobHarness):
    """The real job service with its hooks."""

    var service: JobService[Fake, RandomIds, Fixed, ManualClock]
    var jobs: ArcPointer[JobStore[Fake, RandomIds]]
    var clock: ManualClock
    var clients: Clients

    def __init__(out self) raises:
        """A service over fresh tables, one clock, and one client."""
        var clock = ManualClock(START_NS)
        var store = ArcPointer[Fake](Fake.with_flaw(clock.copy(), Flaw.NONE))
        var tables = JobStore[Fake, RandomIds].new(store, RandomIds())
        var window = Retention.new(Retention.MIN_NS)
        var jobs = ArcPointer[JobStore[Fake, RandomIds]](
            tables^.with_retention(window)
        )
        var each = List[Client]()
        each.append(client_of(CLIENT, Role.Client, TOKEN))
        self.clients = Clients(each^, List[ClientClass](), List[String]())
        var ctx = SubmitCtx[Fixed](CEILING_NS, Fixed(True))
        self.service = JobService[Fake, RandomIds, Fixed, ManualClock](
            jobs, ManualClock(), Optional[SubmitCtx[Fixed]](ctx^)
        )
        self.jobs = jobs^
        self.clock = clock^

    @staticmethod
    def fresh() raises -> Self:
        return Self()

    def call(
        mut self, path: String, body: List[UInt8]
    ) raises CallStatus -> List[UInt8]:
        var who = identify(self.clients, TOKEN.as_bytes())
        return self.service.dispatch(who, path, body)

    def client_name(self) -> String:
        return String(CLIENT)

    def retention_ns(self) -> UInt64:
        return self.jobs[].retention().window_ns()

    def advance(mut self, by_ns: UInt64) raises:
        self.clock.advance_ns(by_ns)

    def sweep(mut self) raises:
        _ = self.jobs[].tick()

    def step(mut self, job: String, step: Step) raises -> Bool:
        """Every move is the store's to take or refuse: the harness reads the
        job's state only to name it as the move's start, so the store's own
        checks decide. An end of a job that has already ended is the one move
        the store answers without an error, so the harness refuses it."""
        var parsed = Optional[JobId]()
        try:
            parsed = Optional[JobId](JobId.parse(job))
        except:
            return False
        var id = parsed.take()
        var found = self.jobs[].get_job(id)
        if not found:
            return False
        ref record = found.value()
        var state = record.state.copy()
        if step.kind == Step.PLACE:
            var now = self.jobs[].now()
            var waits = record.attempt.retry_not_before()
            if waits and now < waits.value():
                return False
            var host = HostId.new(HOST)
            try:
                _ = self.jobs[].place(id, host^, booked())
                return True
            except:
                return False
        if step.kind == Step.START:
            return self._moved(id, state, JobState.Starting)
        if step.kind == Step.RUN:
            return self._moved(id, state, JobState.Running)
        if step.kind == Step.EXIT:
            if state.is_ended():
                return False
            try:
                _ = self.jobs[].end_job(id, JobEnd.exited(step.code, Output()))
                return True
            except:
                return False
        if step.kind == Step.HOST_LOST:
            return self._host_lost(state)
        if step.kind == Step.START_FAILED:
            return self._start_failed(record.copy(), state)
        return self._deliver(id)

    def _moved(self, id: JobId, state: JobState, next: JobState) -> Bool:
        """The store's `transition` from `state` to `next`; False when the
        store refuses it."""
        try:
            _ = self.jobs[].transition(id, state, next)
            return True
        except:
            return False

    def _host_lost(self, state: JobState) raises -> Bool:
        """Loses the host of a job that is placed, starting or running, as the
        job pass does when the provider reads the host absent: the job is
        retried or ends lost. The observer reads every host absent, so any
        other live job of the store is lost too; a scenario that took this
        step beside another live job would then disagree with the reference
        service, which loses only the one."""
        var live = (
            state == JobState.Placed
            or state == JobState.Starting
            or state == JobState.Running
        )
        if not live:
            return False
        _ = lose_absent(self.jobs[], Gone(), PassMetrics())
        return True

    def _start_failed(self, record: JobRecord, state: JobState) raises -> Bool:
        """Times out the start of a job that is placed or starting, as the
        expiry does: the job is retried, and then its allocation freed as its
        host's confirmation frees it, or ends failed to start."""
        if not (state == JobState.Placed or state == JobState.Starting):
            return False
        var end = JobEnd.failed_to_start(StartFailure.StartTimeout)
        var id = record.id.copy()
        var settled = end_or_retry(self.jobs[], record, end^, PassMetrics())
        if settled.is_retried():
            _ = free_allocation(self.jobs[], id, Freed.HostConfirmed)
        return True

    def _deliver(self, job: JobId) raises -> Bool:
        """One delivery try of the callback of `job`, answered 2xx: the due
        callback is claimed and answered delivered. False when the callback
        due is another job's, or none is."""
        var now = self.jobs[].now()
        var claims = self.jobs[].claim_callbacks(
            InstanceId(String(DELIVERER)), now, 1
        )
        for i in range(len(claims)):
            if claims[i].job == job:
                self.jobs[].answer_callback(
                    claims[i], CallbackAnswer.Delivered(), now
                )
                return True
        return False
