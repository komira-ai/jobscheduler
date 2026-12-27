# =============================================================================
# lifecycle.mojo: the per-job state machine of the host agent over the
# `Runtime`, `CheckHook` and `Clock` seams. It reads only the clock it is
# given and never sleeps; every call returns once the runtime answered.
#
# The port of `Lifecycle` (crates/js-agent/src/lifecycle/machine/mod.rs and its
# modules `per_job.rs`, `cleanup.rs`, `adopt.rs`, `held.rs`, `owed.rs`,
# `exclusive.rs`, `silence.rs`). What it does, in the order Rust does it:
#
# - `apply` takes a heartbeat reply: the commands the wire's check refused are
#   reported `Invalid`; the reply's whole-node lease is followed; each accepted
#   `JobStart` is started and each `JobStop` stopped, in order; then the result
#   verdicts drop the results they name (all but `unknown`), the retired ids
#   the server recorded leave the list, the taint report's acknowledgement is
#   taken, and the jobs that are freed and acknowledged leave the listing,
#   retiring their fences.
# - A start for a job the agent holds does nothing; one whose fence (the job
#   with its allocation) is retired is skipped; one the listing has no room for
#   is skipped; one the admission refuses is held as a `failed_to_start` result
#   until acknowledged. A host start taints the host when it is admitted,
#   whatever its end.
# - `step` writes a taint marker not yet on disk, polls every running job
#   (its wall time, a stop asked, its exit, its result with its usage), and
#   cleans every ended job: container, then scratch, then the post-job checks,
#   and only then the slot. A failed removal taints the host and keeps the
#   slot; a check that finds something taints the host and quarantines it.
# - `restart.adopt` makes a lifecycle at the agent's start over what the
#   runtime and the state root hold: the containers keyed by job are taken
#   over (any other is stopped and removed), the taint marker is read and
#   reported again, the owed checks of an earlier process are run, and the
#   unacknowledged results are held again.
#
# Differences from Rust: see each module's header. In short, the runtime's
# create is one synchronous call (no waiting starts, so the silence bound only
# refuses starts here), and the providers, quota, VM, run files, job file
# system, logs, telemetry and self-clearing taint are not in this step. The
# hook's `idle` (a fresh baseline taken before a start on an idle host) comes
# with the integrity checks of step J20, so a start here never calls one.
# =============================================================================

from clock import Clock

from js_wire import (
    Ack,
    HeartbeatReply,
    HeldJob,
    Isolation,
    JobResultAck,
    JobSpec,
    JobStartSpec,
    Limits,
    Outcome,
    StartKind,
    StopReason,
    Taint,
)
from js_wire.refusal import NO_CAPACITY

from .adopt import run_labels
from .admit import Given, Standing, admit
from .checks import CheckHook
from .codes import (
    CODE_CONTAINER_REMOVE_FAILED,
    CODE_HELD_FAILED,
    CODE_HOST_STOP,
    CODE_LOGS_FAILED,
    CODE_OWED_FAILED,
    CODE_POLL_FAILED,
    CODE_SCRATCH_FAILED,
    CODE_START_FAILED,
    CODE_STOP_FAILED,
    CODE_TAINT_WRITE_FAILED,
    DETAIL_RUNTIME_FAILED,
    DETAIL_SCRATCH_FAILED,
    DETAIL_TAINT_FAILED,
)
from .config import Config
from .contact import Contact, Watch
from .event import Event, SKIP_FENCE_RETIRED, SKIP_FULL
from .exclusive import Hold, Quiet
from .job import (
    Booking,
    Cause,
    Ending,
    Job,
    Stage,
    cause_detail,
    check_taint,
    cleanup_taint,
    host_taint,
    outcome,
)
from .listing import listable
from .retired import Retired
from .runtime import Exit, Refusal, ResolvedMount, RunHandle, RunSpec, Runtime, RuntimeError, Status
from .slots import SLOTS, Slots
from .state_root import HeldRecord
from .taint import TaintState

comptime RETIRED_LISTED: Int = 96
"""The most stopped-and-unheld job ids a heartbeat lists in `retired_jobs`."""


@fieldwise_init
struct Stuck(Copyable, Movable):
    """A container of an earlier process that could not be taken over nor
    removed: it stays on the host and keeps what it booked."""

    # Its run id, when its label names a valid one.
    var run_id: Optional[String]
    # The container.
    var handle: RunHandle
    # What it booked: its labels' booking, or the whole offer.
    var booking: Booking
    # Its slot, when its label names one.
    var slot: Optional[UInt32]


def _contains(list: List[String], value: String) -> Bool:
    for item in list:
        if item == value:
            return True
    return False


def run_spec_of(start: JobStartSpec) -> JobSpec:
    """The run spec of a job start: the job id is the run id and the
    allocation the lease, the booked resources the limits."""
    var limits = Limits(start.booked.cpu_millis, start.booked.memory_bytes, start.booked.disk_bytes, None, start.wall_ms)
    return JobSpec(
        start.job_id.copy(),
        start.allocation_id.copy(),
        limits^,
        image=start.image.copy(),
        run=start.run.copy(),
        os=start.os,
        arch=start.arch,
        args=start.command.copy(),
        gpu_indices=start.booked.gpu_indices.copy(),
        files=start.files.copy(),
        isolation=start.isolation,
        network=start.network,
        ports=start.ports.copy(),
    )


def given_of(start: JobStartSpec) -> Given:
    """What a job start asks for beyond its run spec."""
    return Given(
        start.kind == StartKind.Vm,
        start.fuse,
        start.fuse_device,
        len(start.layers) > 0 or len(start.mounts) > 0,
        len(start.host_ports) > 0,
        Bool(start.xcode),
    )


struct Lifecycle[R: Runtime, H: CheckHook, C: Clock](Movable):
    """The host agent's jobs, from their start to their acknowledged end."""

    var config: Config
    var runtime: Self.R
    var checks: Self.H
    var clock: Self.C
    var jobs: List[Job]
    var stuck: List[Stuck]
    var retired: Retired
    var answered: List[String]
    var slots: Slots
    var taint: TaintState
    var exclusive_hold: Optional[Hold]
    var adopted_leases: List[String]
    var silence: Optional[Watch]
    # The job ids whose held-result record is on disk.
    var _written: List[String]
    # Whether the retired list changed since it was last written.
    var _retired_dirty: Bool
    # Whether the last write of a held record failed and was reported.
    var _held_told: Bool

    def __init__(out self, var config: Config, var runtime: Self.R, var checks: Self.H, var clock: Self.C):
        """A lifecycle holding nothing; `restart.adopt` is the constructor the
        agent uses."""
        self.taint = TaintState(config.state.copy())
        self.config = config^
        self.runtime = runtime^
        self.checks = checks^
        self.clock = clock^
        self.jobs = List[Job]()
        self.stuck = List[Stuck]()
        self.retired = Retired()
        self.answered = List[String]()
        self.slots = Slots(SLOTS)
        self.exclusive_hold = None
        self.adopted_leases = List[String]()
        self.silence = None
        self._written = List[String]()
        self._retired_dirty = False
        self._held_told = False

    # ---- reading ------------------------------------------------------------

    def now_ms(self) -> UInt64:
        """The lifecycle's clock, in milliseconds."""
        return self.clock.now_ns() // 1_000_000

    def held_jobs(self) -> List[HeldJob]:
        """Every job a heartbeat lists, in the order they were taken."""
        var out = List[HeldJob](capacity=len(self.jobs))
        for job in self.jobs:
            out.append(job.held_job())
        return out^

    def retired_jobs(self) -> List[String]:
        """The stopped jobs the agent did not hold, until the server records
        them, oldest first."""
        return self.answered.copy()

    def pending_taint(self) -> Optional[Taint]:
        """The taint a heartbeat reports: on disk and not acknowledged."""
        return self.taint.pending()

    def is_tainted(self) -> Bool:
        """Whether the host is tainted."""
        return self.taint.is_tainted()

    def taint_detail(self) -> Optional[String]:
        """What the finder of the taint said of it."""
        return self.taint.detail()

    def blocked(self) -> List[String]:
        """The runs a check blocked, whose slots stay quarantined."""
        var out = List[String]()
        for job in self.jobs:
            if job.stage == Stage.Blocked:
                out.append(job.run_id.copy())
        return out^

    def busy_slots(self) -> List[UInt32]:
        """The held slots, ascending."""
        return self.slots.held()

    def quarantined_slots(self) -> List[UInt32]:
        """The quarantined slots, ascending."""
        return self.slots.quarantined()

    def exclusive(self) -> Optional[String]:
        """The whole-node lease the host is held for."""
        if self.exclusive_hold:
            return self.exclusive_hold.value().lease.copy()
        return None

    def adopted(self) -> Bool:
        """Whether the host took over a run of its whole-node lease."""
        return Bool(self.exclusive_hold) and self.exclusive_hold.value().ready and _contains(self.adopted_leases, self.exclusive_hold.value().lease)

    # ---- the silence --------------------------------------------------------

    def stop_on_silence(mut self, bound_ms: UInt64, var contact: Contact):
        """Arms the silence bound: past `bound_ms` without the server heard on
        `contact` (counted from now while it was never heard), every start is
        refused `silence-stop`. What runs is kept."""
        self.silence = Watch(bound_ms, contact^, self.now_ms())

    def _silenced(self) -> Optional[UInt64]:
        if not self.silence:
            return None
        return self.silence.value().silenced(self.now_ms())

    # ---- replies ------------------------------------------------------------

    def apply(mut self, reply: HeartbeatReply) -> List[Event]:
        """Takes a whole heartbeat reply (see the header)."""
        return self._apply(reply, True)

    def apply_commands(mut self, reply: HeartbeatReply) -> List[Event]:
        """Takes the commands, verdicts and acknowledgements of a reply that is
        not a heartbeat's (the dispatch poll's): its whole-node lease is not
        followed."""
        return self._apply(reply, False)

    def _apply(mut self, reply: HeartbeatReply, whole: Bool) -> List[Event]:
        var events = List[Event]()
        var check = reply.validate()
        for refused in check.refused:
            events.append(Event.invalid(refused.index, String(refused.error.code)))
        if whole and not check.exclusive:
            self._follow(reply.exclusive)
        for index in check.commands:
            ref command = reply.commands[index]
            if command.is_job_start():
                self._start_job(command.start.value(), events)
            elif command.is_job_stop():
                self._stop_job(command.job_id, command.reason, events)
        if not check.job_acks:
            for ack in reply.job_acks:
                self._drop_result(ack)
        if not check.retired_acks:
            var kept = List[String]()
            for id in self.answered:
                if not _contains(reply.retired_acks, id):
                    kept.append(id.copy())
            self.answered = kept^
        self.taint.ack(reply.taint_ack)
        self._sweep()
        self._persist_held(events)
        return events^

    def start_spec(mut self, spec: JobSpec) -> List[Event]:
        """Starts a run spec, keyed by its run id with its lease as the
        allocation, as a job start is. The spec's own wire check is the
        caller's (it is not a command of a reply)."""
        var events = List[Event]()
        if self._may_start(spec.run_id, spec.lease_id, events):
            self._admit_and_start(spec, Given.nothing(), events)
        self._sweep()
        self._persist_held(events)
        return events^

    def _start_job(mut self, start: JobStartSpec, mut events: List[Event]):
        var spec = run_spec_of(start)
        if self._may_start(spec.run_id, spec.lease_id, events):
            self._admit_and_start(spec, given_of(start), events)

    def _held_index(self, run_id: String) -> Optional[Int]:
        for i in range(len(self.jobs)):
            if self.jobs[i].run_id == run_id:
                return i
        return None

    def _held_ids(self) -> List[String]:
        var ids = List[String](capacity=len(self.jobs))
        for job in self.jobs:
            ids.append(job.run_id.copy())
        return ids^

    def _may_start(self, run_id: String, lease_id: String, mut events: List[Event]) -> Bool:
        if self._held_index(run_id):
            return False
        if self.retired.fenced(run_id, lease_id):
            events.append(Event.skipped(run_id.copy(), SKIP_FENCE_RETIRED))
            return False
        if not listable(run_id, self._held_ids()):
            events.append(Event.skipped(run_id.copy(), SKIP_FULL))
            return False
        return True

    def _standing(self) -> Standing:
        var disk = UInt64(0)
        var gpus = List[UInt32]()
        for job in self.jobs:
            if job.stage == Stage.Freed:
                continue
            disk += job.booking.disk_bytes
            for gpu in job.booking.gpus:
                gpus.append(gpu)
        for stuck in self.stuck:
            disk += stuck.booking.disk_bytes
            for gpu in stuck.booking.gpus:
                gpus.append(gpu)
        return Standing(
            self.taint.is_tainted(),
            self._silenced(),
            self.exclusive_hold.copy(),
            self.config.allow_host_jobs,
            self.runtime.supports_gpus(),
            self.runtime.check_vm(String()),
            self.config.capacity.copy(),
            disk,
            gpus^,
            self.slots.has_room(),
        )

    def _refuse(mut self, spec: JobSpec, refusal: Refusal, mut events: List[Event]):
        var booking = Booking(spec.limits.cpu_millis, spec.limits.memory_bytes, 0, List[UInt32]())
        var job = Job(spec.run_id.copy(), spec.lease_id.copy(), booking^, None, 0, Stage.Freed, None, False)
        job.result = job.report(Ending(Outcome.FailedToStart, None), refusal.code.copy())
        self.jobs.append(job^)
        events.append(Event.refused(spec.run_id.copy(), refusal.code.copy(), refusal.why.copy()))

    def _admit_and_start(mut self, spec: JobSpec, given: Given, mut events: List[Event]):
        var resolved = List[ResolvedMount]()
        var refused = admit(spec, given, self._standing(), self.config.mounts, resolved)
        if refused:
            self._refuse(spec, refused.value(), events)
            return
        var host = spec.isolation == Isolation.Host
        if host:
            try:
                self.taint.seal(host_taint(spec.run_id), None, events)
            except e:
                self._refuse(spec, Refusal(String(DETAIL_TAINT_FAILED), e.message), events)
                return
        var taken = self.slots.take()
        if not taken:
            return self._refuse(spec, Refusal(String(NO_CAPACITY), "the job does not fit what is free"), events)
        var slot = taken.value()
        var disk = spec.limits.disk_bytes.value() if spec.limits.disk_bytes else UInt64(0)
        var booking = Booking(spec.limits.cpu_millis, spec.limits.memory_bytes, disk, spec.gpu_indices.copy())
        var job = Job(spec.run_id.copy(), spec.lease_id.copy(), booking.copy(), slot, 0, Stage.Scratch, None, host)
        var scratch: String
        try:
            scratch = self.config.scratch.create(spec.run_id)
        except e:
            job.result = job.report(Ending(Outcome.FailedToStart, None), String(DETAIL_SCRATCH_FAILED))
            job.note(String(CODE_SCRATCH_FAILED), String(e), events)
            events.append(Event.result_ready(spec.run_id.copy(), None))
            self.jobs.append(job^)
            return
        var labels = run_labels(spec.labels.copy(), spec.run_id, spec.lease_id, booking, slot, spec.limits.wall_ms, spec.isolation)
        var run = RunSpec(
            spec.run_id.copy(),
            spec.image.copy(),
            spec.args.copy(),
            spec.limits.cpu_millis,
            spec.limits.memory_bytes,
            spec.limits.pids,
            spec.gpu_indices.copy(),
            resolved^,
            scratch^,
            slot,
            spec.isolation,
            labels^,
        )
        try:
            var handle = self.runtime.create_and_start(run)
            job.handle = handle^
            job.stage = Stage.Running
            job.deadline_ms = self.now_ms() + spec.limits.wall_ms
            self.jobs.append(job^)
            events.append(Event.started(spec.run_id.copy()))
        except e:
            job.result = job.report(Ending(Outcome.FailedToStart, None), String(DETAIL_RUNTIME_FAILED))
            job.note(String(CODE_START_FAILED), e.message, events)
            events.append(Event.result_ready(spec.run_id.copy(), None))
            self.jobs.append(job^)

    def _stop_job(mut self, job_id: String, reason: Optional[StopReason], mut events: List[Event]):
        var first: Bool
        var held = self._held_index(job_id)
        if held:
            ref job = self.jobs[held.value()]
            var unasked = not job.cause
            var live = job.request_stop_for(Cause.Stopped)
            if self.retired.insert_with(job.run_id, job.lease_id):
                self._retired_dirty = True
            first = unasked and live
        else:
            first = self._answer_stop(job_id, reason)
        if reason and first:
            events.append(Event.stop_reasoned(job_id.copy(), reason.value()))

    def _answer_stop(mut self, job_id: String, reason: Optional[StopReason]) -> Bool:
        var replaced = Bool(reason) and reason.value() == StopReason.Replaced
        if not (replaced and self.retired.attempt_retired(job_id)):
            if self.retired.insert(job_id):
                self._retired_dirty = True
        if _contains(self.answered, job_id):
            return False
        self.answered.append(job_id.copy())
        if len(self.answered) > RETIRED_LISTED:
            _ = self.answered.pop(0)
        return True

    def _drop_result(mut self, ack: JobResultAck):
        if ack.ack == Ack.Unknown:
            return
        for i in range(len(self.jobs)):
            if self.jobs[i].run_id == ack.job_id:
                self.jobs[i].result = None

    def _sweep(mut self):
        var kept = List[Job](capacity=len(self.jobs))
        for job in self.jobs:
            if job.stage == Stage.Freed and not job.result:
                if self.retired.insert_with(job.run_id, job.lease_id):
                    self._retired_dirty = True
                continue
            kept.append(job.copy())
        self.jobs = kept^

    # ---- the whole-node lease -----------------------------------------------

    def _follow(mut self, lease: Optional[String]):
        var adopted = List[String]()
        if lease:
            adopted = self.adopted_leases.copy()
            self.adopted_leases = List[String]()
        if not lease and not self.exclusive_hold:
            return
        if lease and self.exclusive_hold and self.exclusive_hold.value().lease == lease.value():
            return
        if not lease:
            self.exclusive_hold = None
            return
        var taken_over = _contains(adopted, lease.value())
        self.exclusive_hold = Hold(lease.value().copy(), taken_over)

    def prepare(mut self, lease: String, mut events: List[Event]) -> Quiet:
        """Whether the host is quiet for its whole-node lease `lease`: busy for
        another lease or while anything is held, unsafe on a tainted host or a
        check that finds something, and ready, for good, once the post-job
        checks of the idle host pass."""
        if not self.exclusive_hold or self.exclusive_hold.value().lease != lease:
            return Quiet.busy()
        if self.exclusive_hold.value().ready:
            return Quiet.ready()
        if self.taint.is_tainted():
            return Quiet.unsafe("this host is tainted (" + self.taint.taint().value().reason + ")")
        if len(self.jobs) > 0:
            return Quiet.busy()
        var found = self.checks.run(lease)
        if found:
            var message = found.value().message()
            self._seal(check_taint(None, found.value()), message, events)
            events.append(Event.finding(String(), found.value().code.copy(), message.copy()))
            return Quiet.unsafe(message^)
        self.exclusive_hold.value().ready = True
        return Quiet.ready()

    # ---- the agent's own end ------------------------------------------------

    def stop_for_host(mut self) -> List[Event]:
        """Stops every live job because the agent is ending; each result says
        `host-stop`."""
        var events = List[Event]()
        for i in range(len(self.jobs)):
            var unasked = not self.jobs[i].cause
            if self.jobs[i].request_stop_for(Cause.Withdrawn) and unasked:
                self.jobs[i].note(
                    String(CODE_HOST_STOP),
                    "the agent is ending (a drain past its wait, or a wind-down): the job is stopped",
                    events,
                )
        return events^

    # ---- steps --------------------------------------------------------------

    def step(mut self) -> List[Event]:
        """One step: writes a taint not yet on disk, then supervises and cleans
        every job (see the header)."""
        var events = List[Event]()
        try:
            self.taint.persist()
        except:
            pass
        for i in range(len(self.jobs)):
            self._supervise(i, events)
            self._clean(i, events)
        self._sweep()
        self._persist_held(events)
        return events^

    def _seal(mut self, taint: Taint, detail: Optional[String], mut events: List[Event]):
        try:
            self.taint.seal(taint, detail, events)
        except e:
            var run = taint.run_id.value().copy() if taint.run_id else String()
            events.append(Event.finding(run^, String(CODE_TAINT_WRITE_FAILED), e.message))

    def _supervise(mut self, i: Int, mut events: List[Event]):
        if self.jobs[i].stage != Stage.Running or not self.jobs[i].handle:
            return
        var id = self.jobs[i].handle.value().copy()
        var seen = self._poll(i, id, events)
        if not seen:
            return
        if not seen.value().is_exited():
            if not self.jobs[i].cause and self.now_ms() >= self.jobs[i].deadline_ms:
                self.jobs[i].cause = Cause.TimedOut
            if self.jobs[i].cause and not self.jobs[i].stop_sent and not seen.value().is_gone():
                try:
                    self.runtime.stop(id, self.config.stop_grace_ms)
                    self.jobs[i].stop_sent = True
                    seen = self._poll(i, id, events)
                    if not seen:
                        return
                except e:
                    self.jobs[i].note(String(CODE_STOP_FAILED), e.message, events)
        if seen.value().is_running():
            return
        var exit = Optional[Exit]()
        if seen.value().is_exited():
            exit = seen.value().exit
        var cause = self.jobs[i].cause
        if exit and not self.jobs[i].stop_sent:
            cause = None
        if not self.jobs[i].result:
            var result = self.jobs[i].report(outcome(cause, exit), cause_detail(cause))
            if exit:
                try:
                    result.log_tail = self.runtime.log_tail(id)
                except e:
                    self.jobs[i].note(String(CODE_LOGS_FAILED), e.message, events)
                self.jobs[i].usage = self.runtime.usage(id)
            self.jobs[i].result = result^
            events.append(Event.result_ready(self.jobs[i].run_id.copy(), self.jobs[i].usage))
        self.jobs[i].stage = Stage.Removing

    def _poll(mut self, i: Int, id: RunHandle, mut events: List[Event]) -> Optional[Status]:
        try:
            return self.runtime.poll(id)
        except e:
            self.jobs[i].note(String(CODE_POLL_FAILED), e.message, events)
            return None

    def _clean(mut self, i: Int, mut events: List[Event]):
        while self.jobs[i].stage.cleaning():
            var run = self.jobs[i].run_id.copy()
            if not self.jobs[i].owed:
                try:
                    self.config.state.owe(run)
                    self.jobs[i].owed = True
                except e:
                    self.jobs[i].note(String(CODE_OWED_FAILED), e.message, events)
                    return
            if self.jobs[i].stage == Stage.Removing:
                if self.jobs[i].handle:
                    try:
                        self.runtime.remove(self.jobs[i].handle.value())
                    except e:
                        self._seal(cleanup_taint(run, CODE_CONTAINER_REMOVE_FAILED), None, events)
                        self.jobs[i].note(String(CODE_CONTAINER_REMOVE_FAILED), e.message, events)
                        return
                self.jobs[i].handle = None
                events.append(Event.container_removed(run.copy()))
                self.jobs[i].stage = Stage.Scratch
            elif self.jobs[i].stage == Stage.Scratch:
                try:
                    self.config.scratch.remove(run)
                except e:
                    self._seal(cleanup_taint(run, CODE_SCRATCH_FAILED), None, events)
                    self.jobs[i].note(String(CODE_SCRATCH_FAILED), String(e), events)
                    return
                events.append(Event.scratch_removed(run.copy()))
                self.jobs[i].stage = Stage.Checks
            else:
                self._check(i, run, events)
                return

    def _check(mut self, i: Int, run: String, mut events: List[Event]):
        var found = self.checks.run(run)
        if not found:
            try:
                self.taint.persist()
            except e:
                self.jobs[i].note(String(CODE_TAINT_WRITE_FAILED), e.message, events)
                return
            try:
                self.config.state.settle(run)
            except e:
                self.jobs[i].note(String(CODE_OWED_FAILED), e.message, events)
                return
            events.append(Event.checks_passed(run.copy()))
            self.jobs[i].stage = Stage.Freed
            if self.jobs[i].slot:
                self.slots.release(self.jobs[i].slot.value())
            events.append(Event.slot_freed(run.copy()))
            events.append(Event.cleaned(run.copy()))
            return
        var message = found.value().message()
        self._seal(check_taint(run, found.value()), message, events)
        self.jobs[i].note(found.value().code, message, events)
        self.jobs[i].stage = Stage.Blocked
        if self.jobs[i].slot:
            self.slots.quarantine(self.jobs[i].slot.value())
        try:
            self.taint.persist()
            self.config.state.settle(run)
        except:
            pass

    # ---- held results -------------------------------------------------------

    def _persist_held(mut self, mut events: List[Event]):
        """Writes the records of the results not yet on disk, and removes those
        of the results acknowledged, once the retired list that names their
        fences is on disk."""
        var failed = Optional[Tuple[String, String]]()
        var retired_on_disk = True
        if self._retired_dirty:
            try:
                self.config.state.write_retired(self.retired.fences())
                self._retired_dirty = False
            except e:
                retired_on_disk = False
                failed = (String(), "the retired list cannot be written: " + e.message)
        var holding = List[String]()
        for job in self.jobs:
            if not job.result:
                continue
            holding.append(job.run_id.copy())
            if _contains(self._written, job.run_id):
                continue
            try:
                self.config.state.write_held(HeldRecord(job.result.value().copy(), job.input_failure.copy(), job.host_memory))
                self._written.append(job.run_id.copy())
            except e:
                failed = (job.run_id.copy(), e.message)
        if retired_on_disk:
            var kept = List[String]()
            for id in self._written:
                if _contains(holding, id):
                    kept.append(id.copy())
                    continue
                try:
                    self.config.state.remove_held(id)
                except e:
                    kept.append(id.copy())
                    failed = (id.copy(), e.message)
            self._written = kept^
        if failed:
            if not self._held_told:
                self._held_told = True
                events.append(Event.finding(failed.value()[0].copy(), String(CODE_HELD_FAILED), failed.value()[1].copy()))
        else:
            self._held_told = False
