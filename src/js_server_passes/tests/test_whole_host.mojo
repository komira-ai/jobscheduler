# =============================================================================
# test_whole_host.mojo: the prepare of a whole-host job alone: what a
# heartbeat's report and the tick do to a placed whole-host job, over the job
# tables on a manual clock.
#
# The port of the tests of crates/js-lease-server/src/job_whole_tests.rs:
# a_ready_report_starts_a_placed_job_from_an_untainted_host,
# a_ready_report_from_a_host_a_row_holds_tainted_starts_nothing,
# a_beat_with_nothing_to_report_changes_nothing,
# the_first_listing_restarts_the_prepare_clock,
# a_refusal_requeues_the_job_and_bars_the_host_as_its_code_says,
# the_last_allowed_failed_prepare_ends_the_job_failed_to_start,
# a_cancel_waits_for_the_agent_to_leave_preparing,
# a_failed_commit_is_the_beats_error, a_prepare_fails_at_its_deadline_and_not_
# before, a_cancelled_job_at_its_deadline_is_cancelled_and_freed,
# timeouts_end_the_job_after_max_replace and a_job_that_moved_since_the_read_
# is_left_for_the_next_pass.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# registry's taint is a `HostTaints` that records the hosts it is asked to
# taint; the racing writer is a `Hook` of the rig's store; the metrics are a
# `PassMetrics`; the failed commit is told by the injected failure's text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationRecord,
    AllocationStep,
    Booked,
    EndReason,
    Exclusion,
    JobId,
    JobRecord,
    JobState,
    Needs,
    NewJob,
    Placement,
    StartFailure,
)
from js_jobs.keys import binding as binding_key
from js_jobs.keys import taint as taint_key
from js_jobs_suite.hooks import Hook
from js_jobs_suite.interfere import INJECTED
from js_state import StoreTime
from js_types import HostId
from js_whole import WholeNodeConfig
from js_wire import ExclusiveRefusal, Phase, RefusalReason

from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import Tables, booked_share, placed, secs, spec, tables
from js_server_passes.whole_host import Beat, HostTaints, expire_prepares, serve

comptime _PREPARE: UInt64 = 600 * 1_000_000_000


struct _Taints(HostTaints, Movable):
    """The registry's taint: records each host it is asked to taint and
    answers that it changed."""

    var hosts: List[HostId]

    def __init__(out self):
        self.hosts = List[HostId]()

    def taint(mut self, host: HostId) -> Bool:
        self.hosts.append(host.copy())
        return True


def _fixture() raises -> Tables:
    """Job tables on a clock at an hour past its origin."""
    var r = tables()
    r.clock.advance_ns(secs(3600))
    return r^


def _host() raises -> HostId:
    return HostId.new("host-a")


def _rules() -> WholeNodeConfig:
    """A pool that allows two failed prepares, with the default timeout and
    back-off."""
    var rules = WholeNodeConfig.dedicated(Optional[UInt64](1))
    rules.max_replace = 2
    rules.prepare_timeout_ms = 600_000
    return rules^


def _queue(r: Tables, text: String) raises -> JobId:
    """Records the whole-host job `text`, queued."""
    var id = JobId.parse(text)
    var job_spec = spec(None)
    job_spec.needs = Needs.whole_host()
    _ = r.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=job_spec^,
            priority=0,
            client=None,
        )
    )
    return id^


def _place_again(r: Tables, id: JobId) raises:
    """Places the queued whole-host job `id` on `host-a`."""
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](_PREPARE)
    placement.wall_limit_secs = None
    _ = r.jobs.place_with(id, _host(), Booked.whole_host(), placement^)


def _place(r: Tables, text: String) raises -> JobId:
    """Records the whole-host job `text` and places it on `host-a` with the
    prepare timeout."""
    var id = _queue(r, text)
    _place_again(r, id)
    return id^


def _job(r: Tables, id: JobId) raises -> JobRecord:
    return r.jobs.get_job(id).value().copy()


def _allocation(r: Tables, id: JobId) raises -> AllocationRecord:
    return r.jobs.get_allocation(id).value().copy()


def _commits(r: Tables) -> UInt64:
    return r.store[].commit_stats().txns


def _quiet(host: HostId) -> Beat:
    """A beat that is preparing and reports nothing."""
    return Beat(
        host=host.copy(),
        phase=Phase.Preparing,
        ready=Optional[String](),
        refused=Optional[ExclusiveRefusal](),
        first=False,
        tainted=False,
    )


def _ready(host: HostId, lease: String) -> Beat:
    var beat = _quiet(host)
    beat.ready = Optional[String](lease)
    return beat^


def _refused(host: HostId, lease: String, code: RefusalReason) -> Beat:
    var beat = _quiet(host)
    beat.refused = Optional[ExclusiveRefusal](
        ExclusiveRefusal(lease_id=lease, code=code, detail=String())
    )
    return beat^


def _lease(r: Tables, id: JobId) raises -> String:
    """The id of the allocation of `id`, as the agent reports it."""
    return String(_allocation(r, id).allocation_id)


def _serve(r: Tables, beat: Beat, mut taints: _Taints) raises -> Bool:
    """What the heartbeat `beat` does, with the registry's taint recorded in
    `taints`."""
    return serve(r.jobs, beat, _rules(), taints, PassMetrics())


def _serve_untainted(r: Tables, beat: Beat) raises -> Bool:
    var taints = _Taints()
    return _serve(r, beat, taints)


def _expire(r: Tables) raises -> List[JobId]:
    """The tick at the clock's time."""
    return expire_prepares(r.jobs, _rules(), r.jobs.now(), PassMetrics())


def _expect(found: List[JobId], expected: List[JobId], what: String) raises:
    assert_equal(len(found), len(expected), what)
    for i in range(len(found)):
        assert_true(found[i] == expected[i], what)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def test_a_ready_report_starts_a_placed_job_from_an_untainted_host() raises:
    """A ready report naming another allocation's lease, and one from a host
    the registry holds tainted, write nothing; the report naming the job's
    allocation moves it to starting in one commit, and the same report again
    writes nothing more."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var host = _host()
    var ready = _lease(r, id)
    var before = _commits(r)

    assert_false(_serve_untainted(r, _ready(host, "another-allocation")))
    var tainted = _ready(host, ready)
    tainted.tainted = True
    assert_false(_serve_untainted(r, tainted))
    assert_equal(_commits(r), before)
    assert_true(_job(r, id).state == JobState.Placed)

    var beat = _ready(host, ready)
    beat.phase = Phase.Serving
    assert_false(_serve_untainted(r, beat))
    assert_equal(_commits(r), before + 1)
    assert_true(_job(r, id).state == JobState.Starting)
    assert_true(_allocation(r, id).step == AllocationStep.Booked)
    assert_false(_serve_untainted(r, beat))
    assert_equal(_commits(r), before + 1)


def test_a_ready_report_from_a_host_a_row_holds_tainted_starts_nothing() raises:
    """A ready report from a beat the registry calls untainted writes nothing
    and leaves the job placed while the host's binding holds a taint, then
    while a `taint/<host>` row does; once neither row holds one the same
    report starts the job."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var host = _host()
    var beat = _ready(host, _lease(r, id))
    var binding = binding_key(host)
    var taint_row = taint_key(host)
    var tainted_binding = String('{"version":1,"taint_reason":"residue"}')
    var clean_binding = String('{"version":1,"taint_reason":null}')
    for round in range(2):
        var key = binding.copy()
        if round == 0:
            r.put_raw(binding, _bytes(tainted_binding))
        else:
            key = taint_row.copy()
            r.put_raw(taint_row, _bytes("a host job"))
        var before = _commits(r)
        assert_false(_serve_untainted(r, beat), key)
        assert_equal(_commits(r), before, key)
        assert_true(_job(r, id).state == JobState.Placed, key)
        r.put_raw(binding, _bytes(clean_binding))
    r.delete_raw(taint_row)
    assert_false(_serve_untainted(r, beat))
    assert_true(_job(r, id).state == JobState.Starting)


def test_a_beat_with_nothing_to_report_changes_nothing() raises:
    """A quiet beat, a first listing of a host whose job is another's share,
    and a first listing of a host whose whole-host job already starts write
    nothing."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var share = placed(r.jobs, "job-s", "host-b", spec(None), booked_share())
    var host_a = _host()
    var host_b = HostId.new("host-b")
    var before = _commits(r)

    var ready_share = String(share[1].allocation_id)
    assert_false(_serve_untainted(r, _quiet(host_a)))
    var other = _ready(host_b, ready_share)
    other.first = True
    assert_false(_serve_untainted(r, other))
    assert_equal(_commits(r), before)
    assert_true(_job(r, id).state == JobState.Placed)

    _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    var started = _commits(r)
    var first = _quiet(host_a)
    first.first = True
    assert_false(_serve_untainted(r, first))
    assert_equal(_commits(r), started)
    assert_true(_job(r, id).state == JobState.Starting)


def test_the_first_listing_restarts_the_prepare_clock() raises:
    """A hello moves the allocation's prepare deadline to the store's now plus
    the prepare timeout in one commit, takes a ready report of the same beat
    for none, and leaves the job placed and its allocation booked."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var placed_deadline = _allocation(r, id).prepare_deadline.copy()
    var placed_at = _job(r, id).placed_at.value()
    assert_true(
        placed_deadline.value() == placed_at.saturating_add(_PREPARE)
    )
    r.clock.advance_ns(secs(100))
    var host = _host()
    var before = _commits(r)

    var hello = _ready(host, _lease(r, id))
    hello.first = True
    var hello_at = r.jobs.now()
    assert_false(_serve_untainted(r, hello))
    assert_equal(_commits(r), before + 1)
    var restarted = _allocation(r, id)
    assert_true(
        restarted.prepare_deadline.value() == hello_at.saturating_add(_PREPARE)
    )
    assert_true(restarted.prepare_deadline.value() != placed_deadline.value())
    assert_true(_job(r, id).state == JobState.Placed)
    assert_true(restarted.step == AllocationStep.Booked)


def test_a_refusal_requeues_the_job_and_bars_the_host_as_its_code_says() raises:
    """A refusal is acted on at once: one commit puts the job back in the
    queue with one failed prepare counted and frees its allocation as failed;
    the host is barred for the codes that bar (for life when it is
    unsupported), and the registry is asked to taint it for the code that
    taints and for no other."""
    var host = _host()
    var codes = List[RefusalReason]()
    codes.append(RefusalReason.NotQuiet)
    codes.append(RefusalReason.Unsupported)
    codes.append(RefusalReason.HostUnsafe)
    var tainting = List[Bool]()
    tainting.append(False)
    tainting.append(False)
    tainting.append(True)
    var bars = List[Bool]()
    bars.append(True)
    bars.append(True)
    bars.append(False)
    for k in range(len(codes)):
        var r = _fixture()
        var id = _place(r, "job-w")
        var beat = _refused(host, _lease(r, id), codes[k])
        var taints = _Taints()
        var before = _commits(r)
        assert_equal(_serve(r, beat, taints), tainting[k], String(codes[k]))
        assert_equal(_commits(r), before + 1)
        var job = _job(r, id)
        assert_true(job.state == JobState.Queued)
        assert_equal(job.failed_prepares, UInt32(1))
        assert_equal(job.prepare_bars.contains(host), bars[k], String(codes[k]))
        if tainting[k]:
            assert_equal(len(taints.hosts), 1)
            assert_true(taints.hosts[0] == host)
        else:
            assert_equal(len(taints.hosts), 0)
        var freed = _allocation(r, id)
        assert_true(freed.step == AllocationStep.Freed)
        assert_true(freed.end_reason.value() == EndReason.FailedPrepare)
        if codes[k] == RefusalReason.Unsupported:
            assert_true(job.prepare_bars.get(host).value() == Exclusion.for_life())


def test_the_last_allowed_failed_prepare_ends_the_job_failed_to_start() raises:
    """With two prepares allowed, the first failed prepare requeues the job
    with its submit time, and the second ends it failed to start as
    `exclusive-not-ready`; the allocation is freed."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var host = _host()
    var submitted = _job(r, id).submitted_at
    for attempt in range(1, 3):
        var beat = _refused(host, _lease(r, id), RefusalReason.NotQuiet)
        assert_false(_serve_untainted(r, beat))
        var job = _job(r, id)
        assert_equal(job.failed_prepares, UInt32(attempt))
        assert_true(job.submitted_at == submitted)
        if attempt == 1:
            assert_true(job.state == JobState.Queued)
            _place_again(r, id)
        else:
            assert_true(
                job.state
                == JobState.failed_to_start(StartFailure.ExclusiveNotReady)
            )
    assert_true(_allocation(r, id).step == AllocationStep.Freed)


def test_a_cancel_waits_for_the_agent_to_leave_preparing() raises:
    """A cancelled job is left alone while the agent is preparing and reports
    nothing; once the agent has left `preparing` (serving, restoring, reporting
    the allocation ready, or refusing it), even in a hello's beat, one commit
    ends the job cancelled and frees its allocation."""
    var host = _host()
    for report in range(4):
        var r = _fixture()
        var id = _place(r, "job-w")
        _ = r.jobs.request_cancel(id)
        var waiting = _commits(r)
        assert_false(_serve_untainted(r, _quiet(host)))
        assert_equal(_commits(r), waiting, String(report))
        assert_true(_job(r, id).state == JobState.Placed)

        var leased = _lease(r, id)
        var beat = _quiet(host)
        if report == 0:
            beat.phase = Phase.Serving
        elif report == 1:
            beat.phase = Phase.Restoring
        elif report == 2:
            beat = _ready(host, leased)
        else:
            beat = _refused(host, leased, RefusalReason.NotQuiet)
        beat.first = True
        assert_false(_serve_untainted(r, beat))
        assert_equal(_commits(r), waiting + 1, String(report))
        var job = _job(r, id)
        assert_true(job.state == JobState.Cancelled)
        assert_true(job.cancel_requested)
        var freed = _allocation(r, id)
        assert_true(freed.step == AllocationStep.Freed)
        assert_true(freed.end_reason.value() == EndReason.Cancelled)


def test_a_failed_commit_is_the_beats_error() raises:
    """A failed commit is the beat's error, and the job and its allocation are
    as they were."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var ready = _lease(r, id)
    var before = _allocation(r, id)
    r.store[].fail_next()
    var failed = String()
    try:
        _ = _serve_untainted(r, _ready(_host(), ready))
    except e:
        failed = String(e)
    assert_true(String(INJECTED) in failed, failed)
    assert_true(_job(r, id).state == JobState.Placed)
    assert_true(_allocation(r, id) == before)


def test_a_prepare_fails_at_its_deadline_and_not_before() raises:
    """A prepare fails at its deadline and not a second before: one commit
    requeues the job with one failed prepare, barring the host, and frees its
    allocation as failed; a job that already starts and one that shares a host
    are not touched, and the next tick finds nothing."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var started = _place(r, "job-s")
    _ = r.jobs.transition(started, JobState.Placed, JobState.Starting)
    var shared = placed(r.jobs, "job-p", "host-b", spec(None), booked_share())
    r.clock.advance_ns(_PREPARE - secs(1))
    assert_equal(len(_expire(r)), 0)
    r.clock.advance_ns(secs(1))
    var before = _commits(r)
    var one = List[JobId]()
    one.append(id.copy())
    _expect(_expire(r), one, "the deadline")
    assert_equal(_commits(r), before + 1)
    var job = _job(r, id)
    assert_true(job.state == JobState.Queued)
    assert_equal(job.failed_prepares, UInt32(1))
    assert_true(job.prepare_bars.contains(_host()))
    var freed = _allocation(r, id)
    assert_true(freed.step == AllocationStep.Freed)
    assert_true(freed.end_reason.value() == EndReason.FailedPrepare)
    assert_true(_job(r, started).state == JobState.Starting)
    assert_true(_job(r, shared[0].id).state == JobState.Placed)
    assert_equal(len(_expire(r)), 0)


def test_a_cancelled_job_at_its_deadline_is_cancelled_and_freed() raises:
    """A job the client cancelled, at its deadline, is cancelled and its host
    let go, with no failed prepare counted."""
    var r = _fixture()
    var id = _place(r, "job-w")
    _ = r.jobs.request_cancel(id)
    r.clock.advance_ns(_PREPARE)
    var one = List[JobId]()
    one.append(id.copy())
    _expect(_expire(r), one, "the deadline")
    var job = _job(r, id)
    assert_true(job.state == JobState.Cancelled)
    assert_equal(job.failed_prepares, UInt32(0))
    var freed = _allocation(r, id)
    assert_true(freed.step == AllocationStep.Freed)
    assert_true(freed.end_reason.value() == EndReason.Cancelled)


def test_timeouts_end_the_job_after_max_replace() raises:
    """The first timed-out prepare requeues the job and the second, the pool's
    `max_replace`, ends it failed to start as `exclusive-not-ready`."""
    var r = _fixture()
    var id = _place(r, "job-w")
    var one = List[JobId]()
    one.append(id.copy())
    r.clock.advance_ns(_PREPARE)
    _expect(_expire(r), one, "the first timeout")
    assert_true(_job(r, id).state == JobState.Queued)
    _place_again(r, id)
    r.clock.advance_ns(_PREPARE)
    _expect(_expire(r), one, "the second timeout")
    assert_true(
        _job(r, id).state
        == JobState.failed_to_start(StartFailure.ExclusiveNotReady)
    )


def test_a_job_that_moved_since_the_read_is_left_for_the_next_pass() raises:
    """A job a heartbeat moved to starting between the pass's read and its
    commit keeps that move and is not returned, and a commit that fails is the
    pass's error with the job as it was."""
    var r = _fixture()
    var id = _place(r, "job-w")
    r.clock.advance_ns(_PREPARE)
    r.store[].before_next(
        Hook.transition(id, JobState.Placed, JobState.Starting)
    )
    assert_equal(len(_expire(r)), 0)
    assert_true(_job(r, id).state == JobState.Starting)

    var other = _place(r, "job-x")
    r.clock.advance_ns(_PREPARE)
    r.store[].fail_next()
    var failed = String()
    try:
        _ = _expire(r)
    except e:
        failed = String(e)
    assert_true(String(INJECTED) in failed, failed)
    assert_true(_job(r, other).state == JobState.Placed)


def main() raises:
    test_a_ready_report_starts_a_placed_job_from_an_untainted_host()
    test_a_ready_report_from_a_host_a_row_holds_tainted_starts_nothing()
    test_a_beat_with_nothing_to_report_changes_nothing()
    test_the_first_listing_restarts_the_prepare_clock()
    test_a_refusal_requeues_the_job_and_bars_the_host_as_its_code_says()
    test_the_last_allowed_failed_prepare_ends_the_job_failed_to_start()
    test_a_cancel_waits_for_the_agent_to_leave_preparing()
    test_a_failed_commit_is_the_beats_error()
    test_a_prepare_fails_at_its_deadline_and_not_before()
    test_a_cancelled_job_at_its_deadline_is_cancelled_and_freed()
    test_timeouts_end_the_job_after_max_replace()
    test_a_job_that_moved_since_the_read_is_left_for_the_next_pass()
