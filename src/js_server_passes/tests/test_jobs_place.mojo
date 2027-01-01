# =============================================================================
# test_jobs_place.mojo: the queued jobs placed by the engine: queue order, a
# queue that needs no presentation, the commit before the start, host
# isolation and its taint, a restart between the placement and the start, and
# what frees a booking. Every clock is manual; nothing sleeps.
#
# The port of the first nine tests of crates/js-lease-server/src/sched/
# jobs_tests.rs: queue_order_is_binding_when_a_host_frees,
# a_queued_job_needs_no_re_presentation,
# placement_and_allocation_are_one_commit,
# a_host_isolation_job_is_placed_only_on_a_host_that_runs_host_jobs,
# a_host_isolation_job_leaves_its_host_to_no_later_job_of_the_pass,
# a_taint_is_told_only_for_a_committed_host_isolation_placement,
# a_crash_between_placement_and_the_host_call_resolves_by_observation,
# only_absent_frees_an_allocation and
# a_large_share_job_among_a_steady_small_stream_is_documented_not_starved_by_design.
# The other seven are in test_jobs_place_more.mojo.
#
# Differences from the Rust tests: the placer's pass is `testing_place.pass_of`;
# `Recorder` reads the job tables through a second job store over the same
# store; the evidence of `only_absent_frees_an_allocation` is a number; a
# `Duration` is a number of nanoseconds.
#
# Catches: a walk that lets a later job take a host the front one waits for, or
# that places the later job first; an engine that drops a job not presented
# within a grace, or that puts it back behind later arrivals; the allocation
# written in a second transaction, a start before the commit, and a failed
# commit that keeps its room booked; a host job placed on any host, and a host
# job that waits for a host it can never use and holds the contained jobs
# behind it back; a walk that lets a later job take the host a host job has
# just tainted; a taint told for every placement, one told before the commit,
# and one told for a placement that did not land; a booking forgotten at a
# restart and a placement made twice; a free on unknown or on silence, in the
# table or in the engine; a mark or a preemption for a share job.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationStep, JobId, JobState, RandomIds
from js_placer.pass_sinks import JobStarts, NoStarts
from js_placer.placer_passes import place_jobs, waiting
from js_placer.placer_passes import placer_booked_on
from js_types import HostId
from js_wire import HeldJob, HeldState

from js_server_passes.alloc import Freed, free_allocation
from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import placed, secs, tables
from js_server_passes.testing_engine import GIB
from js_server_passes.testing_per_job import beat_context, listed, serve_beat, starts_of
from js_server_passes.testing_place import (
    NoMetrics,
    booked,
    clock,
    finish,
    host,
    on_the_machine,
    open,
    open_hosts,
    pass_of,
    placer_on,
    queue,
    queue_spec,
    run_to_exit,
    sized,
    state,
)
from js_server_passes.testing_rig import Tables, Under


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _is(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _ids(placed: List[JobId]) -> List[String]:
    var out = List[String]()
    for id in placed:
        out.append(String(id))
    return out^


def test_queue_order_is_binding_when_a_host_frees() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var fill = placed(t.jobs, "job-fill", "host-a", sized(8), booked(8))
    _ = queue(t.jobs, "job-a", 10, 0)
    _ = queue(t.jobs, "job-b", 8, 0)
    _is(pass_of(placer, t.jobs, _one("host-a")), List[String]())
    assert_true(state(t.jobs, "job-a") == JobState.Queued)
    assert_true(state(t.jobs, "job-b") == JobState.Queued)
    finish(t.jobs, fill[0].id)
    _is(pass_of(placer, t.jobs, _one("host-a")), _one("job-a"))
    assert_true(state(t.jobs, "job-b") == JobState.Queued)


def test_a_queued_job_needs_no_re_presentation() raises:
    var time = clock()
    var placer = placer_on(time, _one("host-a"))
    var t = tables()
    var fill = placed(t.jobs, "job-fill", "host-a", sized(8), booked(8))
    _ = queue(t.jobs, "job-z-first", 10, 0)
    _is(pass_of(placer, t.jobs, _one("host-a")), List[String]())
    var hour = secs(3600)
    time.advance_ns(hour)
    t.clock.advance_ns(hour)
    _ = queue(t.jobs, "job-a-later", 10, 0)
    _is(pass_of(placer, t.jobs, _one("host-a")), List[String]())
    finish(t.jobs, fill[0].id)
    _is(pass_of(placer, t.jobs, _one("host-a")), _one("job-z-first"))
    assert_true(state(t.jobs, "job-a-later") == JobState.Queued)


@fieldwise_init
struct _Seen(Copyable, Movable):
    """What a start saw of the store when it was handed on."""

    var job: String
    var host: String
    # The transactions committed by then.
    var commits: UInt64
    # The job's state and its allocation's step by then.
    var state: JobState
    var step: Optional[AllocationStep]


struct _Recorder(JobStarts, Copyable, Movable):
    """A `JobStarts` that records what the store held at each start."""

    var jobs: ArcPointer[Tables]
    var store: ArcPointer[Under]
    var seen: ArcPointer[List[_Seen]]
    # The (host, job) of each taint told, in order.
    var taints: ArcPointer[List[Tuple[String, String]]]

    def __init__(out self, store: ArcPointer[Under]) raises:
        self.store = store.copy()
        self.jobs = ArcPointer[Tables](Tables.new(store.copy(), RandomIds()))
        self.seen = ArcPointer[List[_Seen]](List[_Seen]())
        self.taints = ArcPointer[List[Tuple[String, String]]](List[Tuple[String, String]]())

    def placed(self, job: JobId, host: HostId):
        try:
            var record = self.jobs[].get_job(job).value().copy()
            var allocation = self.jobs[].get_allocation(job)
            var step = Optional[AllocationStep]()
            if allocation:
                step = Optional[AllocationStep](allocation.value().step)
            self.seen[].append(
                _Seen(String(job), String(host.as_str()), self.store[].commit_stats().txns, record.state, step)
            )
        except:
            pass

    def tainted(self, host: HostId, job: JobId):
        self.taints[].append((String(host.as_str()), String(job)))


def _host_of(jobs: Tables, id: String) raises -> String:
    return String(jobs.get_allocation(JobId.parse(id)).value().host.as_str())


def test_placement_and_allocation_are_one_commit() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var starts = _Recorder(t.store)
    _ = queue(t.jobs, "job-a", 4, 0)
    var before = t.store[].commit_stats().txns
    var first = place_jobs(placer, t.jobs, open(_one("host-a")), starts.copy(), NoMetrics())
    _is(_ids(first), _one("job-a"))
    assert_equal(t.store[].commit_stats().txns, before + 1)
    assert_equal(len(starts.seen[]), 1)
    assert_equal(starts.seen[][0].job, "job-a")
    assert_equal(starts.seen[][0].host, "host-a")
    assert_equal(starts.seen[][0].commits, before + 1)
    assert_true(starts.seen[][0].state == JobState.Placed)
    assert_true(starts.seen[][0].step.value() == AllocationStep.Booked)

    _ = queue(t.jobs, "job-b", 4, 0)
    t.store[].fail_next()
    var refused = place_jobs(placer, t.jobs, open(_one("host-a")), starts.copy(), NoMetrics())
    assert_equal(len(refused), 0)
    var b = JobId.parse("job-b")
    assert_true(state(t.jobs, "job-b") == JobState.Queued)
    assert_false(Bool(t.jobs.get_allocation(b)))
    assert_equal(len(starts.seen[]), 1)
    assert_equal(placer_booked_on(placer, "host-a").value().memory_bytes, 4 * GIB)
    var commits = t.store[].commit_stats().txns
    _is(pass_of(placer, t.jobs, _one("host-a")), _one("job-b"))
    assert_equal(placer_booked_on(placer, "host-a").value().memory_bytes, 8 * GIB)
    assert_equal(len(starts.seen[]), 1)
    assert_equal(t.store[].commit_stats().txns, commits + 1)


def test_a_host_isolation_job_is_placed_only_on_a_host_that_runs_host_jobs() raises:
    var placer = placer_on(clock(), _two("host-a", "host-b"))
    var t = tables()
    _ = queue_spec(t.jobs, "job-h", on_the_machine(4), 5)
    _ = queue(t.jobs, "job-c", 2, 0)
    var plain = open(_two("host-a", "host-b"))
    var first = place_jobs(placer, t.jobs, plain, NoStarts(), NoMetrics())
    _is(_ids(first), _one("job-c"))
    assert_true(state(t.jobs, "job-h") == JobState.Queued)

    var hosts = open(_one("host-a"))
    var runs = open_hosts(_one("host-b"), True)
    hosts.insert(host("host-b"), runs.get(host("host-b")).value().copy())
    var second = place_jobs(placer, t.jobs, hosts, NoStarts(), NoMetrics())
    _is(_ids(second), _one("job-h"))
    assert_equal(_host_of(t.jobs, "job-h"), "host-b")


def test_a_host_isolation_job_leaves_its_host_to_no_later_job_of_the_pass() raises:
    var placer = placer_on(clock(), _two("host-a", "host-b"))
    var t = tables()
    _ = queue_spec(t.jobs, "job-h", on_the_machine(4), 5)
    _ = queue(t.jobs, "job-c", 2, 0)
    var alone = open_hosts(_one("host-a"), True)
    var first = place_jobs(placer, t.jobs, alone, NoStarts(), NoMetrics())
    _is(_ids(first), _one("job-h"))
    assert_true(state(t.jobs, "job-c") == JobState.Queued)

    var other = placer_on(clock(), _two("host-a", "host-b"))
    var u = tables()
    _ = queue_spec(u.jobs, "job-h", on_the_machine(4), 5)
    _ = queue(u.jobs, "job-c", 2, 0)
    var both = open_hosts(_two("host-a", "host-b"), True)
    var second = place_jobs(other, u.jobs, both, NoStarts(), NoMetrics())
    assert_equal(len(second), 2)
    assert_true(_host_of(u.jobs, "job-h") != _host_of(u.jobs, "job-c"))


def test_a_taint_is_told_only_for_a_committed_host_isolation_placement() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var starts = _Recorder(t.store)
    var hosts = open_hosts(_one("host-a"), True)
    _ = queue(t.jobs, "job-c", 2, 5)
    _ = queue_spec(t.jobs, "job-h", on_the_machine(4), 0)
    var first = place_jobs(placer, t.jobs, hosts.copy(), starts.copy(), NoMetrics())
    assert_equal(len(first), 2)
    assert_equal(len(starts.taints[]), 1)
    assert_equal(starts.taints[][0][0], "host-a")
    assert_equal(starts.taints[][0][1], "job-h")
    assert_equal(len(starts.seen[]), 2)

    _ = queue_spec(t.jobs, "job-h2", on_the_machine(4), 0)
    t.store[].fail_next()
    var refused = place_jobs(placer, t.jobs, hosts.copy(), starts.copy(), NoMetrics())
    assert_equal(len(refused), 0)
    assert_true(state(t.jobs, "job-h2") == JobState.Queued)
    assert_equal(len(starts.taints[]), 1)
    assert_equal(len(starts.seen[]), 2)


def test_a_crash_between_placement_and_the_host_call_resolves_by_observation() raises:
    var t = tables()
    var time = clock()
    var first = placer_on(time, _one("host-a"))
    _ = queue(t.jobs, "job-a", 10, 0)
    _is(pass_of(first, t.jobs, _one("host-a")), _one("job-a"))
    var a = JobId.parse("job-a")
    var allocation = t.jobs.get_allocation(a).value().copy()

    var second = placer_on(time, _one("host-a"))
    _ = queue(t.jobs, "job-b", 10, 0)
    _is(pass_of(second, t.jobs, _one("host-a")), List[String]())
    assert_equal(placer_booked_on(second, "host-a").value().memory_bytes, 10 * GIB)
    assert_true(state(t.jobs, "job-a") == JobState.Placed)
    assert_true(t.jobs.get_allocation(a).value() == allocation)

    var context = beat_context(PassMetrics(), JobLimits.default(), None)
    var holds = List[HeldJob]()
    holds.append(listed("job-a", HeldState.Starting, None))
    var clean = serve_beat(t.jobs, context, List[HeldJob](), List[String](), 8)
    assert_equal(len(clean.commands), 1)
    assert_true(clean.commands[0].is_job_start())
    assert_equal(starts_of(clean.commands)[0].job_id, "job-a")
    var seen = serve_beat(t.jobs, context, holds, List[String](), 8)
    assert_equal(len(seen.commands), 0)
    assert_true(t.jobs.get_allocation(a).value().step == AllocationStep.Booked)
    _is(pass_of(second, t.jobs, _one("host-a")), List[String]())


def _evidence_frees(evidence: Int) -> Bool:
    """Whether the evidence frees: 0 the host confirmed the container gone, 1
    the provider read the host absent."""
    return evidence <= 1


def test_only_absent_frees_an_allocation() raises:
    # 0 host confirmed, 1 provider absent, 2 provider unknown, 3 host silent
    # past the engine's grace, 4 observation failed, 5 host still lists the job.
    for evidence in range(6):
        var time = clock()
        var placer = placer_on(time, _one("host-a"))
        var t = tables()
        var a = queue(t.jobs, "job-a", 10, 0)
        _is(pass_of(placer, t.jobs, _one("host-a")), _one("job-a"))
        run_to_exit(t.jobs, a)
        _ = queue(t.jobs, "job-b", 10, 0)
        if evidence == 0:
            _ = free_allocation(t.jobs, a, Freed.HostConfirmed)
        elif evidence == 1:
            _ = free_allocation(t.jobs, a, Freed.ProviderAbsent)
        elif evidence == 3:
            time.advance_ns(secs(600))
            _is(pass_of(placer, t.jobs, List[String]()), List[String]())
        elif evidence == 5:
            var context = beat_context(PassMetrics(), JobLimits.default(), None)
            var holds = List[HeldJob]()
            holds.append(listed("job-a", HeldState.ExitedUnacked, None))
            _ = serve_beat(t.jobs, context, holds, List[String](), 8)
        var placed_now = pass_of(placer, t.jobs, _one("host-a"))
        var step = t.jobs.get_allocation(a).value().step
        var freed = step == AllocationStep.Freed
        var frees = _evidence_frees(evidence)
        var took_b = len(placed_now) == 1 and placed_now[0] == "job-b"
        assert_true(took_b == frees and freed == frees, "evidence " + String(evidence))
        if not frees:
            assert_true(step == AllocationStep.Releasing, "evidence " + String(evidence))


def test_a_large_share_job_among_a_steady_small_stream_is_documented_not_starved_by_design() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    var running = List[JobId]()
    for n in range(3):
        var id = "job-run-" + String(n)
        running.append(placed(t.jobs, id, "host-a", sized(4), booked(4))[0].id.copy())
    _ = queue(t.jobs, "job-large", 10, 0)
    _ = queue(t.jobs, "job-small", 2, 0)
    for round in range(3):
        finish(t.jobs, running.pop(0))
        var urgent = queue(t.jobs, "job-urgent-" + String(round), 4, 5)
        _is(pass_of(placer, t.jobs, _one("host-a")), _one(String(urgent)))
        running.append(urgent^)
        assert_true(state(t.jobs, "job-large") == JobState.Queued, "round " + String(round))
        assert_true(state(t.jobs, "job-small") == JobState.Queued, "round " + String(round))
        assert_equal(waiting(placer), 0, "round " + String(round) + ": a hold for a queued job")
        var count = 0
        for row in t.jobs.live_allocations():
            if row.step == AllocationStep.Booked:
                count += 1
        assert_equal(count, 3, "round " + String(round) + ": a running job was stopped")
    for id in running:
        finish(t.jobs, id)
    _is(pass_of(placer, t.jobs, _one("host-a")), _two("job-large", "job-small"))


def main() raises:
    test_queue_order_is_binding_when_a_host_frees()
    test_a_queued_job_needs_no_re_presentation()
    test_placement_and_allocation_are_one_commit()
    test_a_host_isolation_job_is_placed_only_on_a_host_that_runs_host_jobs()
    test_a_host_isolation_job_leaves_its_host_to_no_later_job_of_the_pass()
    test_a_taint_is_told_only_for_a_committed_host_isolation_placement()
    test_a_crash_between_placement_and_the_host_call_resolves_by_observation()
    test_only_absent_frees_an_allocation()
    test_a_large_share_job_among_a_steady_small_stream_is_documented_not_starved_by_design()
    print("test_jobs_place: PASS")
