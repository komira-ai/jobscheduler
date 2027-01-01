# =============================================================================
# test_loss.mojo: the first way a job becomes lost (the provider reads its host
# absent) over the job tables on a manual clock, and the brake on mass absence.
#
# The port of the tests of crates/js-lease-server/src/job_loss_tests.rs and
# job_loss_brake_tests.rs that run `lose_absent` and `brakes`:
# `only_an_absent_host_loses_its_jobs_and_frees_its_allocations`,
# `a_row_that_comes_back_between_the_read_and_the_write_ends_nothing`,
# `a_job_with_no_policy_the_farm_loses_is_requeued_as_the_same_job` (both
# halves), and the five tests of the brake. The tests of `lose_unlisted`,
# `lose_silent` and `settle_absent` are in test_loss_unlisted.mojo,
# test_loss_silent.mojo and test_loss_settle.mojo.
# `a_pass_tells_the_metrics_each_job_it_loses_or_retries` is new: Rust's tests
# read the loss counters through the agent routes.
#
# Differences from the Rust tests: a provider is a value built with the
# readings of the test (a pass that needs other readings is given another);
# the sink is a `PassMetrics`, whose `brake_passes` and `brake_hosts` are the
# two numbers of Rust's `Recorder::absent_brakes`; a clock moves by
# nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationStep,
    Booked,
    EndReason,
    JobEnd,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    JobStore,
    Needs,
    NodeHello,
    Output,
    RandomIds,
    Retention,
    StartFailure,
)
from js_jobs._ordered import OrderedMap
from js_jobs_suite.fixtures import full_spec, host
from js_jobs_suite.harness import Rig, rig
from js_jobs_suite.shared import Shared
from js_state import Fake, Flaw
from js_state_conformance import FakeBackend
from js_types import HostId, Resources, RetryPolicy
from js_wire import Phase

from js_server_passes.loss import (
    AbsentPass,
    HostObserver,
    RowRead,
    Seen,
    brakes,
    lose_absent,
)
from js_server_passes.loss_more import lose_unlisted
from js_server_passes.metrics import PassMetrics, RetryOutcome
from js_server_passes.testing import outcomes

comptime _Rig = Rig[FakeBackend]


def _new() raises -> _Rig:
    """A job store over a fresh fake on a manual clock, with a store wrapper
    that can fail a commit or a read."""
    return rig(FakeBackend(Flaw.NONE))


def _policy(max_attempts: UInt32) -> RetryPolicy:
    """A policy of `max_attempts` attempts with the default waits."""
    return RetryPolicy(
        max_attempts=max_attempts,
        initial_backoff_ns=Optional[UInt64](),
        max_backoff_ns=Optional[UInt64](),
    )


def _spec(retry: Optional[RetryPolicy]) -> JobSpec:
    """A job that runs `run --fast` under `retry`, declaring no port, so any
    number of them share a host."""
    var spec = full_spec()
    spec.ports.clear()
    spec.host_ports.clear()
    spec.retry = retry.copy()
    return spec^


def _sized(retry: Optional[RetryPolicy]) raises -> JobSpec:
    """`_spec` with its memory and CPU left to the history."""
    var spec = _spec(retry)
    spec.needs = Needs.shape(Resources.new(0, 0, 0, Optional[String]()))
    return spec^


def _booked(memory: UInt64) -> Booked:
    """A share of the host that books `memory` bytes."""
    return Booked.shape(1500, memory, UInt64(2) << 30, 0, 0)


def _placed(
    r: _Rig, name: String, on: String, spec: JobSpec, booked: Booked
) raises -> JobRecord:
    """Records the job `name` with `spec` and places it on `on` with `booked`;
    its record."""
    var id = r.queue_spec(name, spec)
    _ = r.jobs.place(id, host(on), booked)
    return r.jobs.get_job(id).value().copy()


def _run(r: _Rig, id: JobId) raises -> JobRecord:
    """Moves the placed job `id` to running."""
    _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    return r.jobs.transition(id, JobState.Starting, JobState.Running)


def _on_h1(
    r: _Rig, name: String, retry: Optional[RetryPolicy]
) raises -> JobRecord:
    """The job `name` placed on `h1` under `retry`."""
    return _placed(r, name, "h1", _spec(retry), _booked(UInt64(1) << 30))


def _running(
    r: _Rig, name: String, retry: Optional[RetryPolicy]
) raises -> JobRecord:
    """The job `name` placed on `h1` under `retry` and running."""
    var job = _on_h1(r, name, retry)
    return _run(r, job.id)


def _reread(r: _Rig, id: JobId) raises -> JobRecord:
    """The record of the job `id`."""
    return r.jobs.get_job(id).value().copy()


def _exited(code: Int32) -> JobEnd:
    """An exit with `code`."""
    return JobEnd.exited(code, Output())


def _secs(n: UInt64) -> UInt64:
    """`n` seconds in nanoseconds."""
    return n * 1_000_000_000


struct _Provider(HostObserver, Copyable, Movable):
    """A provider whose reading of each host the test sets: `otherwise` for a
    host it does not name; a host named as failing is a read that fails."""

    var hosts: List[String]
    var readings: List[Seen]
    var failing: List[String]
    var otherwise: Seen

    def __init__(out self, otherwise: Seen):
        self.hosts = List[String]()
        self.readings = List[Seen]()
        self.failing = List[String]()
        self.otherwise = otherwise

    def read(mut self, name: String, seen: Seen):
        """Reads the host `name` as `seen`."""
        for i in range(len(self.hosts)):
            if self.hosts[i] == name:
                self.readings[i] = seen
                return
        self.hosts.append(name.copy())
        self.readings.append(seen)

    def fail(mut self, name: String):
        """Makes the read of the host `name` fail."""
        self.failing.append(name.copy())

    def observe(self, host: HostId, row: RowRead) raises -> Seen:
        var name = String(host.as_str())
        for i in range(len(self.failing)):
            if self.failing[i] == name:
                raise Error("failed")
        for i in range(len(self.hosts)):
            if self.hosts[i] == name:
                return self.readings[i]
        return self.otherwise


def _hello() -> NodeHello:
    """What a hello of a host in the pool `burst` announces."""
    return NodeHello(
        session=None,
        pool=String("burst"),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


struct _Returning(HostObserver, Movable):
    """A provider that reads every host absent and, as it reads one, writes the
    host's row as a hello does: a host whose row comes back between the pass's
    read of it and the first write of its settlement."""

    var other: JobStore[Shared[Fake], RandomIds]

    def __init__(out self, var other: JobStore[Shared[Fake], RandomIds]):
        self.other = other^

    def observe(self, host: HostId, row: RowRead) raises -> Seen:
        _ = self.other.hello_node(host, _hello())
        return Seen.Absent


def _one() -> Optional[RetryPolicy]:
    """A retry policy of one attempt: the opt-out of the farm's default
    requeue, so the loss of the job ends it."""
    return Optional[RetryPolicy](_policy(1))


def _at(
    r: _Rig,
    text: String,
    on: String,
    state: JobState,
    retry: Optional[RetryPolicy],
) raises -> JobId:
    """The job `text` under `retry` placed on `on`, then moved to `state`
    (placed, starting or running)."""
    var id = r.queue_spec(text, _spec(retry))
    _ = r.jobs.place(id, host(on), _booked(UInt64(1) << 30))
    if state != JobState.Placed:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    if state == JobState.Running:
        _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
    return id^


def _step(r: _Rig, id: JobId) raises -> AllocationStep:
    """The step of the allocation of the job `id`."""
    return r.jobs.get_allocation(id).value().step


def _state(r: _Rig, id: JobId) raises -> JobState:
    """The state of the job `id`."""
    return r.jobs.get_job(id).value().state


def _reason(r: _Rig, id: JobId) raises -> Optional[EndReason]:
    """The reason the allocation of the job `id` was freed for."""
    return r.jobs.get_allocation(id).value().end_reason


def _expect(
    r: _Rig,
    id: JobId,
    state: JobState,
    step: AllocationStep,
    reason: Optional[EndReason],
) raises:
    """The job `id` is in `state` with its allocation at `step`, freed for
    `reason`."""
    assert_equal(_state(r, id), state, String(id.as_str()))
    assert_equal(_step(r, id), step, String(id.as_str()))
    var found = _reason(r, id)
    assert_equal(Bool(found), Bool(reason), String(id.as_str()))
    if reason:
        assert_true(found.value() == reason.value(), String(id.as_str()))


def _same(a: List[JobId], b: List[JobId]) raises:
    """`a` and `b` are the same ids in the same order."""
    assert_equal(len(a), len(b))
    for i in range(len(a)):
        assert_true(a[i] == b[i], String(a[i].as_str()))


def test_only_an_absent_host_loses_its_jobs_and_frees_its_allocations() raises:
    """Only an absent host loses its jobs and frees its allocations. Catches a
    free on an unknown or failed read, or on a host merely present; a free of a
    host that was not read absent; a cancel intent turned into a cancel; an
    ended job's end replaced; and an allocation left booked under a job whose
    row is gone."""
    var r = _new()
    r.clock.advance_ns(_secs(3600))
    var running = _at(r, "job-run", "host-a", JobState.Running, _one())
    var cancelled = _at(r, "job-cancel", "host-a", JobState.Running, _one())
    _ = r.jobs.request_cancel(cancelled)
    var swept = _at(r, "job-swept", "host-a", JobState.Running, _one())
    _ = r.jobs.end_job(swept, _exited(0))
    r.clock.advance_ns(Retention.DEFAULT.window_ns())
    var gone = r.jobs.tick()
    assert_equal(len(gone), 1)
    assert_true(gone[0] == swept)
    var timed_out = _at(r, "job-timeout", "host-a", JobState.Starting, _one())
    _ = r.jobs.end_job(
        timed_out, JobEnd.failed_to_start(StartFailure.StartTimeout)
    )
    var elsewhere = _at(r, "job-b", "host-b", JobState.Running, _one())

    for which in range(3):
        var provider = _Provider(Seen.Unknown)
        provider.read("host-b", Seen.Present)
        if which == 0:
            provider.read("host-a", Seen.Present)
        elif which == 1:
            provider.read("host-a", Seen.Unknown)
        else:
            provider.fail("host-a")
        var pass_ = lose_absent(r.jobs, provider, PassMetrics())
        assert_equal(len(pass_.lost), 0)
        assert_equal(len(pass_.braked), 0)
        assert_equal(_step(r, running), AllocationStep.Booked)

    var provider = _Provider(Seen.Unknown)
    provider.read("host-a", Seen.Absent)
    var lost = lose_absent(r.jobs, provider, PassMetrics()).lost.copy()
    var want = List[JobId]()
    want.append(cancelled.copy())
    want.append(running.copy())
    _same(lost, want)
    var freed = Optional[EndReason](EndReason.HostAbsent)
    _expect(r, running, JobState.Lost, AllocationStep.Freed, freed)
    _expect(r, cancelled, JobState.Lost, AllocationStep.Freed, freed)
    assert_true(r.jobs.get_job(cancelled).value().cancel_requested)
    _expect(
        r,
        timed_out,
        JobState.failed_to_start(StartFailure.StartTimeout),
        AllocationStep.Freed,
        freed,
    )
    assert_true(r.jobs.get_job(swept) is None)
    assert_equal(_step(r, swept), AllocationStep.Freed)
    _expect(
        r,
        elsewhere,
        JobState.Running,
        AllocationStep.Booked,
        Optional[EndReason](),
    )
    assert_equal(len(lose_absent(r.jobs, provider, PassMetrics()).lost), 0)


def test_a_row_that_comes_back_between_the_read_and_the_write_ends_nothing() raises:
    """A settlement whose host's row came back after the pass read it absent
    loses nothing: each commit checks the row still as read, so the first
    conflicts and nothing of the host is lost, freed or written. With the row
    there and still read absent, the settlement is held to the row's version and
    loses the jobs. Catches a settlement that loses the jobs of a returned host,
    and one whose commits check nothing."""
    var r = _new()
    r.clock.advance_ns(_secs(3600))
    var running = _at(r, "job-run", "host-a", JobState.Running, _one())
    var placed = _at(r, "job-placed", "host-a", JobState.Placed, _one())
    var before_running = _reread(r, running)
    var before_placed = _reread(r, placed)
    var alloc_running = r.jobs.get_allocation(running).value().copy()
    var alloc_placed = r.jobs.get_allocation(placed).value().copy()

    var returning = _Returning(r.other())
    var lost = lose_absent(r.jobs, returning, PassMetrics()).lost.copy()
    assert_equal(len(lost), 0)
    assert_true(_reread(r, running) == before_running, "a job was written")
    assert_true(_reread(r, placed) == before_placed, "a job was written")
    assert_true(
        r.jobs.get_allocation(running).value() == alloc_running,
        "an allocation was written",
    )
    assert_true(
        r.jobs.get_allocation(placed).value() == alloc_placed,
        "an allocation was written",
    )
    _expect(
        r, running, JobState.Running, AllocationStep.Booked, Optional[EndReason]()
    )
    _expect(
        r, placed, JobState.Placed, AllocationStep.Booked, Optional[EndReason]()
    )

    var provider = _Provider(Seen.Unknown)
    provider.read("host-a", Seen.Absent)
    var again = lose_absent(r.jobs, provider, PassMetrics()).lost.copy()
    var want = List[JobId]()
    want.append(placed.copy())
    want.append(running.copy())
    _same(again, want)


def test_a_job_with_no_policy_the_farm_loses_is_requeued_as_the_same_job() raises:
    """A job with no retry policy whose host the provider reads absent is
    requeued as the same job (its lost attempt in its history, placeable at
    once) and not made lost, and its allocation is no longer booked. Catches
    the loss of the farm's own fault ending a job that did nothing wrong."""
    var r = _new()
    r.clock.advance_ns(_secs(3600))
    var absent = _at(r, "job-absent", "host-a", JobState.Running, Optional[RetryPolicy]())
    var provider = _Provider(Seen.Unknown)
    provider.read("host-a", Seen.Absent)
    assert_equal(len(lose_absent(r.jobs, provider, PassMetrics()).lost), 0)
    var unlisted = _at(r, "job-unlisted", "host-b", JobState.Running, Optional[RetryPolicy]())
    var lost = lose_unlisted(r.jobs, host("host-b"), List[String](), PassMetrics())
    assert_equal(len(lost), 0)
    var ids = List[JobId]()
    ids.append(absent.copy())
    ids.append(unlisted.copy())
    for i in range(len(ids)):
        var job = _reread(r, ids[i])
        assert_equal(job.state, JobState.Queued, String(ids[i].as_str()))
        var history = job.attempt.history()
        assert_equal(len(history), 1, String(ids[i].as_str()))
        assert_true(history[0].retried, String(ids[i].as_str()))
        assert_true(_step(r, ids[i]) != AllocationStep.Booked, String(ids[i].as_str()))


def test_a_pass_tells_the_metrics_each_job_it_loses_or_retries() raises:
    """Of the two jobs of an absent host, the one whose policy leaves no
    attempt is lost and told as lost and as exhausted, and the one the farm
    requeues is told as a retry for a lost host and not as lost. Catches a loss
    left uncounted, a retry counted as a loss, and an exhausted policy left
    uncounted."""
    var r = _new()
    r.clock.advance_ns(_secs(3600))
    var spent = _at(r, "job-spent", "host-a", JobState.Running, _one())
    var requeued = _at(
        r, "job-requeued", "host-a", JobState.Running, Optional[RetryPolicy]()
    )
    var provider = _Provider(Seen.Unknown)
    provider.read("host-a", Seen.Absent)
    var metrics = PassMetrics()
    var settled = lose_absent(r.jobs, provider, metrics)
    assert_equal(len(settled.lost), 1)
    assert_true(settled.lost[0] == spent)
    assert_equal(_state(r, requeued), JobState.Queued)
    assert_equal(metrics.lost(), 1)
    assert_equal(metrics.exhausted(), 1)
    assert_true(metrics.retried() == outcomes(RetryOutcome.HostLost, 1))
    assert_equal(metrics.brake_passes(), 0)


def _expect_brakes(absent: Int, holding: Int, held: Bool) raises:
    """The brake holds `absent` of `holding` hosts exactly when `held`."""
    assert_equal(
        brakes(absent, holding), held, String(absent) + " of " + String(holding)
    )


def test_the_brake_holds_more_than_one_host_and_more_than_half() raises:
    """One absent host is never held, whatever the farm (a farm of one host is
    never held); two or more are held only when they are more than half of the
    hosts that hold an allocation: of two hosts both, of ten six, never five.
    Catches a rule that holds one host, one that holds exactly half, and one
    that lets most hosts through."""
    _expect_brakes(0, 0, False)
    _expect_brakes(0, 10, False)
    _expect_brakes(1, 1, False)
    _expect_brakes(1, 2, False)
    _expect_brakes(1, 10, False)
    _expect_brakes(2, 2, True)
    _expect_brakes(2, 3, True)
    _expect_brakes(2, 4, False)
    _expect_brakes(3, 4, True)
    _expect_brakes(5, 10, False)
    _expect_brakes(6, 10, True)
    _expect_brakes(10, 10, True)


struct _Farm(Movable):
    """`count` hosts, `host-0` to `host-<count - 1>`, each holding one placed
    job named after it."""

    var hosts: List[HostId]
    var ids: List[JobId]

    def __init__(out self):
        self.hosts = List[HostId]()
        self.ids = List[JobId]()


def _farm(r: _Rig, count: Int) raises -> _Farm:
    """The hosts and jobs of a farm of `count` hosts over the tables of `r`."""
    var farm = _Farm()
    for at in range(count):
        var name = "host-" + String(at)
        var id = r.queue_spec("job-" + String(at), _spec(_one()))
        _ = r.jobs.place(id, host(name), _booked(UInt64(1) << 30))
        farm.hosts.append(host(name))
        farm.ids.append(id^)
    return farm^


def _lost_of(r: _Rig, ids: List[JobId]) raises -> List[JobId]:
    """The jobs of `ids` that are lost with their allocation freed for the
    host's absence; every other is placed with its allocation booked."""
    var lost = List[JobId]()
    for i in range(len(ids)):
        var job = r.jobs.get_job(ids[i]).value().copy()
        var allocation = r.jobs.get_allocation(ids[i]).value().copy()
        if job.state == JobState.Lost:
            assert_equal(allocation.step, AllocationStep.Freed)
            assert_true(allocation.end_reason.value() == EndReason.HostAbsent)
            lost.append(ids[i].copy())
        else:
            assert_equal(job.state, JobState.Placed, String(ids[i].as_str()))
            assert_equal(
                allocation.step, AllocationStep.Booked, String(ids[i].as_str())
            )
    return lost^


def _hosts_are(found: List[HostId], hosts: List[HostId], count: Int) raises:
    """`found` is the first `count` of `hosts`, in order."""
    assert_equal(len(found), count)
    for i in range(count):
        assert_true(found[i] == hosts[i], String(found[i].as_str()))


def test_ten_of_ten_absent_ends_nothing_and_counts_the_pass() raises:
    """Ten hosts hold allocations and every row reads absent: nothing is ended
    or freed, the ten hosts are named as held, the pass is counted and the
    gauge is ten; a second pass holds them again and is counted again. Catches
    a brake that ends some hosts before it counts, one that counts nothing,
    and one that holds only the first pass."""
    var r = _new()
    var farm = _farm(r, 10)
    var provider = _Provider(Seen.Absent)
    var metrics = PassMetrics()
    var held = lose_absent(r.jobs, provider, metrics)
    assert_equal(len(held.lost), 0)
    _hosts_are(held.braked, farm.hosts, 10)
    assert_equal(len(_lost_of(r, farm.ids)), 0)
    assert_equal(metrics.brake_passes(), 1)
    assert_equal(metrics.brake_hosts(), 10)
    var again = lose_absent(r.jobs, provider, metrics)
    assert_true(again == held)
    assert_equal(metrics.brake_passes(), 2)
    assert_equal(metrics.brake_hosts(), 10)
    assert_equal(metrics.lost(), 0)
    assert_equal(len(_lost_of(r, farm.ids)), 0)


def test_one_of_ten_absent_is_ended_once() raises:
    """One of ten hosts reads absent: its job is lost and its allocation freed,
    once; the other nine keep theirs, and the brake does not show. The next pass
    finds nothing to settle. Catches a brake that holds a single absent host
    among many (the case the settlement exists for), and one that settles a
    host twice."""
    var r = _new()
    var farm = _farm(r, 10)
    var provider = _Provider(Seen.Present)
    provider.read("host-3", Seen.Absent)
    var metrics = PassMetrics()
    var settled = lose_absent(r.jobs, provider, metrics)
    assert_equal(len(settled.lost), 1)
    assert_true(settled.lost[0] == farm.ids[3])
    assert_equal(len(settled.braked), 0)
    var lost = _lost_of(r, farm.ids)
    assert_equal(len(lost), 1)
    assert_true(lost[0] == farm.ids[3])
    assert_equal(metrics.brake_passes(), 0)
    assert_equal(metrics.brake_hosts(), 0)
    assert_true(lose_absent(r.jobs, provider, metrics) == AbsentPass())
    assert_equal(len(_lost_of(r, farm.ids)), 1)


def test_six_of_ten_absent_are_held_until_five_rows_come_back() raises:
    """Six of ten hosts read absent: nothing is ended and the six are held.
    Then the rows of five of them come back: one of ten is absent, so the next
    pass ends that host's job, and the gauge goes back to 0 while the counter
    keeps the one held pass. Catches a brake that does not release when rows
    come back, one whose gauge stays set after it released, and a release that
    ends the hosts whose rows came back."""
    var r = _new()
    var farm = _farm(r, 10)
    var provider = _Provider(Seen.Present)
    for i in range(6):
        provider.read("host-" + String(i), Seen.Absent)
    var metrics = PassMetrics()
    var settled = lose_absent(r.jobs, provider, metrics)
    assert_equal(len(settled.lost), 0)
    _hosts_are(settled.braked, farm.hosts, 6)
    assert_equal(len(_lost_of(r, farm.ids)), 0)
    assert_equal(metrics.brake_passes(), 1)
    assert_equal(metrics.brake_hosts(), 6)

    for i in range(5):
        provider.read("host-" + String(i), Seen.Present)
    settled = lose_absent(r.jobs, provider, metrics)
    assert_equal(len(settled.lost), 1)
    assert_true(settled.lost[0] == farm.ids[5])
    assert_equal(len(settled.braked), 0)
    var lost = _lost_of(r, farm.ids)
    assert_equal(len(lost), 1)
    assert_true(lost[0] == farm.ids[5])
    assert_equal(metrics.brake_passes(), 1)
    assert_equal(metrics.brake_hosts(), 0)


def test_hosts_read_unknown_count_among_the_hosts_but_not_the_absent() raises:
    """A host whose read failed, or that the provider cannot say of, holds an
    allocation and is counted among the hosts, but not among the absent ones:
    two absent of four (two unknown) is exactly half and is settled; three
    absent of four is held. Catches a rule that leaves the hosts read unknown
    out of the count, which would hold a farm that is mostly healthy."""
    var r = _new()
    var farm = _farm(r, 4)
    var provider = _Provider(Seen.Present)
    provider.read("host-0", Seen.Absent)
    provider.read("host-1", Seen.Absent)
    provider.read("host-2", Seen.Unknown)
    provider.fail("host-3")
    var settled = lose_absent(r.jobs, provider, PassMetrics())
    assert_equal(len(settled.lost), 2)
    assert_true(settled.lost[0] == farm.ids[0])
    assert_true(settled.lost[1] == farm.ids[1])
    assert_equal(len(settled.braked), 0)

    var second = _new()
    var again = _farm(second, 4)
    provider.read("host-0", Seen.Absent)
    provider.read("host-1", Seen.Absent)
    provider.read("host-2", Seen.Absent)
    var held = lose_absent(second.jobs, provider, PassMetrics())
    _hosts_are(held.braked, again.hosts, 3)
    assert_equal(len(_lost_of(second, again.ids)), 0)


def test_a_failed_commit_ends_the_pass_with_its_error_and_the_next_pass_settles() raises:
    """A commit that fails for a cause other than the host's row having moved
    ends the pass with that error, and what was not committed stays as it was;
    the next pass reads the host again and loses its job. Catches a failed
    commit swallowed as a moved row."""
    var r = _new()
    r.clock.advance_ns(_secs(3600))
    var running = _at(r, "job-run", "host-a", JobState.Running, _one())
    var provider = _Provider(Seen.Unknown)
    provider.read("host-a", Seen.Absent)
    r.store[].fail_after(0)
    var failed = False
    try:
        _ = lose_absent(r.jobs, provider, PassMetrics())
    except e:
        failed = not e.is_node_moved()
    assert_true(failed, "the failed commit was not raised")
    assert_equal(_state(r, running), JobState.Running)
    var lost = lose_absent(r.jobs, provider, PassMetrics()).lost.copy()
    var want = List[JobId]()
    want.append(running.copy())
    _same(lost, want)


def test_a_reading_and_a_pass_write_as_their_texts() raises:
    """Each reading of a host is written as its name and a pass as how many
    jobs it lost and hosts it held, the texts a failed assertion shows."""
    assert_equal(String(Seen.Present), "Present")
    assert_equal(String(Seen.Absent), "Absent")
    assert_equal(String(Seen.Unknown), "Unknown")
    assert_equal(String(AbsentPass()), "AbsentPass { lost: 0, braked: 0 }")


def main() raises:
    test_only_an_absent_host_loses_its_jobs_and_frees_its_allocations()
    test_a_row_that_comes_back_between_the_read_and_the_write_ends_nothing()
    test_a_job_with_no_policy_the_farm_loses_is_requeued_as_the_same_job()
    test_a_pass_tells_the_metrics_each_job_it_loses_or_retries()
    test_the_brake_holds_more_than_one_host_and_more_than_half()
    test_ten_of_ten_absent_ends_nothing_and_counts_the_pass()
    test_one_of_ten_absent_is_ended_once()
    test_six_of_ten_absent_are_held_until_five_rows_come_back()
    test_hosts_read_unknown_count_among_the_hosts_but_not_the_absent()
    test_a_failed_commit_ends_the_pass_with_its_error_and_the_next_pass_settles()
    test_a_reading_and_a_pass_write_as_their_texts()
    print("test_loss: PASS")
