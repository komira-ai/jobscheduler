# =============================================================================
# testing_agent.mojo: an agent that speaks the per-job messages, for the tests
# of the heartbeat's per-job half and of the job pass.
#
# The port of `FakeAgent` of crates/js-lease-server/src/agent_api_job_rig.rs
# and of the `starts`, `stops` and `Rig::heartbeat` helpers of its sibling
# files. It acts as the agent does: a start is taken once per job id and held
# as `starting`; a stop of a held job ends it `killed`; a stop of a job it does
# not hold retires the id, listed until the server acknowledges it, and fences
# the id, so a start of the job that arrives later is not run; an acknowledged
# result is dropped with its container at once, and its fence (the job id with
# the allocation id) is kept, so a start of that allocation that arrives later
# is not run, while a start of the job under another allocation (the job placed
# here again after a requeue) is. It makes a container only when told to run a
# job.
#
# A reply that names an allocation (`exclusive`) makes it prepare: its phase is
# `preparing` until a test has it report the host ready (`report_ready`) or
# refused (`refuse`), and the report is repeated in every heartbeat until a
# reply stops naming the allocation; the agent is then `restoring` until the
# test has it serve again (`serve_again`).
#
# Differences from the Rust code:
# - Only the parts the tests of this package use are here: the agent that
#   uploads live logs (`uploading`, `log_state`, `grant`, `stale`) and the
#   ends that carry usage, series, host memory and log reports (`end_naming`,
#   `end_for_host_memory`, `report`, `report_series`, `end_with_logs`) come
#   with the tests that use them.
# - A job it holds is kept by id in an ordered map, so its listing is in id
#   order as Rust's `BTreeMap` lists it.
# =============================================================================

from js_jobs._ordered import OrderedMap, OrderedSet
from js_wire import (
    Command,
    ExclusiveRefusal,
    Heartbeat,
    HeartbeatReply,
    HeldJob,
    HeldState,
    JobResult,
    JobStartSpec,
    Outcome,
    Phase,
    RefusalReason,
)

from .testing_per_job import result


struct Held(Copyable, Movable):
    """A job a `FakeAgent` holds."""

    var allocation_id: String
    """The allocation the job runs under."""
    var state: HeldState
    """Where the job is."""
    var result: Optional[JobResult]
    """The result of the job once it has ended."""

    def __init__(
        out self,
        var allocation_id: String,
        state: HeldState,
        var result: Optional[JobResult],
    ):
        """A held job."""
        self.allocation_id = allocation_id^
        self.state = state
        self.result = result^


def _fence(job_id: String, allocation_id: String) -> String:
    """The key of an answered result: the job id with the allocation id."""
    return job_id + "\n" + allocation_id


struct FakeAgent(Copyable, Movable):
    """An agent that speaks the per-job messages (the file header)."""

    var host: String
    """The host it runs on."""
    var held: OrderedMap[String, Held]
    """The jobs it holds, by id."""
    var retired: OrderedSet[String]
    """The job ids it retired on a stop for a job it did not hold."""
    var fenced: OrderedSet[String]
    """The job ids it will not start."""
    var answered: OrderedSet[String]
    """The fences of the results it was answered."""
    var launched: List[String]
    """The jobs it made a container for, in order."""
    var phase: Phase
    """The phase its heartbeats report."""
    var tainted: Optional[Bool]
    """Whether its beats say it holds a taint (none: nothing)."""
    var exclusive: Optional[String]
    """The allocation the last reply named for it to prepare for or keep."""
    var ready: Optional[String]
    """The allocation it reports ready."""
    var refused: Optional[ExclusiveRefusal]
    """The refusal it reports."""

    def __init__(out self, host: String):
        """The agent of `host`, holding nothing."""
        self.host = host.copy()
        self.held = OrderedMap[String, Held]()
        self.retired = OrderedSet[String]()
        self.fenced = OrderedSet[String]()
        self.answered = OrderedSet[String]()
        self.launched = List[String]()
        self.phase = Phase.Serving
        self.tainted = None
        self.exclusive = None
        self.ready = None
        self.refused = None

    def listing(self) -> List[HeldJob]:
        """The job listing of its next heartbeat."""
        var out = List[HeldJob]()
        var ids = self.held.keys()
        for i in range(len(ids)):
            var job = self.held.get(ids[i]).value().copy()
            out.append(HeldJob(ids[i].copy(), job.state, job.result.copy(), None))
        return out^

    def holds(self, id: String) -> Bool:
        """Whether it holds the job `id`."""
        return self.held.contains(id)

    def report_ready(mut self) raises:
        """Reports the host ready for the allocation the last reply named, and
        serving."""
        if not self.exclusive:
            raise Error("no reply named an allocation")
        self.ready = self.exclusive.copy()
        self.phase = Phase.Serving

    def refuse(mut self, code: RefusalReason) raises:
        """Refuses the allocation the last reply named with `code`, still
        preparing."""
        if not self.exclusive:
            raise Error("no reply named an allocation")
        self.refused = Optional[ExclusiveRefusal](
            ExclusiveRefusal(self.exclusive.value().copy(), code, String())
        )
        self.phase = Phase.Preparing

    def serve_again(mut self):
        """Serves again, as an agent does once it has restored the host."""
        self.phase = Phase.Serving

    def take(mut self, reply: HeartbeatReply):
        """Acts on `reply`: its starts, its stops and its acknowledgements, and
        the allocation it names for the host to prepare for (the phase
        `preparing`) or no longer names (the phase `restoring`, with what it
        reported dropped)."""
        if reply.exclusive:
            var named = reply.exclusive.value().copy()
            if not self.exclusive or self.exclusive.value() != named:
                self.exclusive = Optional[String](named^)
                self.phase = Phase.Preparing
        elif self.exclusive:
            self.exclusive = None
            self.ready = None
            self.refused = None
            self.phase = Phase.Restoring
        for command in reply.commands:
            if not command.is_job_start():
                continue
            ref spec = command.start.value()
            var fence = _fence(spec.job_id, spec.allocation_id)
            if self.fenced.contains(spec.job_id) or self.answered.contains(fence):
                continue
            if not self.held.contains(spec.job_id):
                _ = self.held.insert(
                    spec.job_id.copy(),
                    Held(spec.allocation_id.copy(), HeldState.Starting, None),
                )
        for command in reply.commands:
            if not command.is_job_stop():
                continue
            var job_id = command.job_id.copy()
            var found = self.held.get(job_id)
            if found:
                var job = found.take()
                job.state = HeldState.ExitedUnacked
                if not job.result:
                    job.result = Optional[JobResult](
                        result(job_id, job.allocation_id, Outcome.Killed, None)
                    )
                _ = self.held.insert(job_id^, job^)
            else:
                _ = self.fenced.insert(job_id.copy())
                _ = self.retired.insert(job_id^)
        for ack in reply.job_acks:
            var gone = self.held.remove(ack.job_id)
            if gone:
                _ = self.answered.insert(_fence(ack.job_id, gone.value().allocation_id))
        for id in reply.retired_acks:
            _ = self.retired.remove(id)

    def hold(mut self, id: String, allocation_id: String, state: HeldState):
        """Lists `id` as held under `allocation_id` in `state`, whatever the
        server said: a job it kept across a restart or a partition."""
        _ = self.held.insert(id.copy(), Held(allocation_id.copy(), state, None))

    def run(mut self, id: String):
        """Makes the container of the held job `id`: it runs."""
        var job = self.held.get(id).value().copy()
        job.state = HeldState.Running
        _ = self.held.insert(id.copy(), job^)
        self.launched.append(id.copy())

    def end(mut self, id: String, outcome: Outcome, exit_code: Optional[Int32]):
        """The held job `id` ends with `outcome` and `exit_code`."""
        var job = self.held.get(id).value().copy()
        job.state = HeldState.ExitedUnacked
        job.result = Optional[JobResult](
            result(id, job.allocation_id, outcome, exit_code)
        )
        _ = self.held.insert(id.copy(), job^)

    def end_naming(
        mut self,
        id: String,
        outcome: Outcome,
        exit_code: Optional[Int32],
        detail: Optional[String],
    ):
        """The held job `id` ends with `outcome` and `exit_code`, its result
        giving the refusal code `detail`."""
        self.end(id, outcome, exit_code)
        var job = self.held.get(id).value().copy()
        var ended = job.result.value().copy()
        ended.detail = detail.copy()
        job.result = Optional[JobResult](ended^)
        _ = self.held.insert(id.copy(), job^)

    def end_for_host_memory(mut self, id: String, outcome: Outcome, exit_code: Optional[Int32]):
        """The held job `id` ends with `outcome` and `exit_code`, its result
        saying the kernel ended it for its host's memory."""
        self.end(id, outcome, exit_code)
        var job = self.held.get(id).value().copy()
        var ended = job.result.value().copy()
        ended.host_memory = True
        job.result = Optional[JobResult](ended^)
        _ = self.held.insert(id.copy(), job^)

    def heartbeat(
        self, epoch: UInt64, session: String, seq: Optional[UInt64]
    ) -> Heartbeat:
        """The next heartbeat of this agent's host in the session
        (`epoch`, `session`), with the sequence `seq`."""
        var beat = Heartbeat(self.host.copy(), epoch, session.copy(), self.phase)
        beat.seq = seq
        beat.tainted = self.tainted
        beat.exclusive_ready = self.ready.copy()
        beat.exclusive_refused = self.refused.copy()
        beat.jobs = self.listing()
        beat.retired_jobs = self.retired.keys()
        return beat^


def starts(reply: HeartbeatReply) -> List[JobStartSpec]:
    """The job starts of `reply`."""
    var out = List[JobStartSpec]()
    for command in reply.commands:
        if command.is_job_start():
            out.append(command.start.value().copy())
    return out^


def stops(reply: HeartbeatReply) -> List[String]:
    """The job ids `reply` says to stop."""
    var out = List[String]()
    for command in reply.commands:
        if command.is_job_stop():
            out.append(command.job_id.copy())
    return out^
