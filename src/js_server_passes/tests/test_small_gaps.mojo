# =============================================================================
# test_small_gaps.mojo: the small behaviours of the passes no other test
# reaches: the names of the start admissions and of the settlements, the
# comparisons of what a pass or a listing decided, the whole-node rules of the
# pool, a pass that fails for a reason that is not the store's, a start whose
# log sink fails the agent's check, a host that reports no claim, a job whose
# attempt was cancelled, and a host silent while holding the allocation of a
# job whose row is gone.
#
# New tests, over the behaviour of crates/js-lease-server/src/sched/
# host_starts.rs (`Admit`), job_loss.rs (`Settlement`, `lose_silent`,
# `lose_on_absent`), orphans.rs (`Judged`), job_pass.rs (`Passed`,
# `whole_rules`, the failure of a pass), job_start.rs (`start_of`), admit.rs
# (`registered`, `reports`) and job_alloc.rs (`history`) as the Rust tests of
# those files assert them.
#
# Differences from the Rust tests: a corrupt row is a job row the store holds
# cut short; a sink of live logs is a `LogGrants` of the test's own.
# =============================================================================

from clock import ManualClock
from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    AttemptOutcome,
    AttemptRecord,
    EndReason,
    Isolation,
    JobId,
    JobRecord,
    JobState,
    Retention,
)
from js_jobs._log import LogSink as ServerLog
from js_jobs._ordered import OrderedMap
from js_jobs.keys import job as job_key
from js_registry import NodeSession, PoolConfig, Registry, SequentialSessions
from js_registry.testing import TestPlacer, pool_shape, provider_id
from js_state import Cond, StoreTime, Txn
from js_types import HostId, JobNetwork, Requirements, ResourceClass, Resources, TextMap
from js_usage import OutcomeState
from js_whole import WholeNodeConfig
from js_wire import LogSink, Phase, StopReason

from js_server_passes.alloc import Freed, free_allocation, lose_on_absent
from js_server_passes.host_starts import Admit
from js_server_passes.job_pass import Passed
from js_server_passes.limits import JobLimits
from js_server_passes.loss_more import Settlement, lose_silent
from js_server_passes.metrics import PassMetrics
from js_server_passes.orphans import Judged
from js_server_passes.start import LogGrants, start_of
from js_server_passes.testing import booked_share, exited, placed, run, secs, spec, tables
from js_server_passes.testing_alloc import history_rows
from js_server_passes.testing_loss import LIMIT_NS, at, at_default, expect_states, hello
from js_server_passes.testing_rig import PassRig, Server
from js_server_passes.testing_rows import (
    Admitting,
    Launch,
    clocked_tables,
    join,
    peer_of,
    pool_registry,
)
from js_server_passes.testing_start import allow_list, context, records
from js_server_passes.whole_host import _placed_whole


def test_a_start_admission_is_written_as_its_name() raises:
    """The admissions of a host by its start streak write as `Open`,
    `HeldBack` and `Probe`."""
    assert_equal(String(Admit.Open), "Open")
    assert_equal(String(Admit.HeldBack), "HeldBack")
    assert_equal(String(Admit.Probe), "Probe")


def test_a_settlement_is_written_as_its_kind() raises:
    """A settlement writes `Present`, `NothingHeld`, or `Lost` with how many
    jobs it lost."""
    assert_equal(String(Settlement.present()), "Present")
    assert_equal(String(Settlement.nothing_held()), "NothingHeld")
    var ids = List[JobId]()
    ids.append(JobId.parse("job-a"))
    ids.append(JobId.parse("job-b"))
    assert_equal(String(Settlement.lost(ids^)), "Lost(2)")


def _stops(job: String, reason: StopReason) -> OrderedMap[String, StopReason]:
    var out = OrderedMap[String, StopReason]()
    _ = out.insert(job.copy(), reason)
    return out^


def test_what_a_listing_decided_differs_by_its_guard_its_stops_and_their_reasons() raises:
    """Two decisions are the same only when they hold the same guard and the
    same stops with the same reasons."""
    var guarded = Judged(OrderedMap[String, StopReason](), True)
    assert_true(not Judged().same_as(guarded), "the guard")
    assert_true(not Judged(_stops("job-a", StopReason.Ended), False).same_as(Judged()), "the count")
    assert_true(
        not Judged(_stops("job-a", StopReason.Ended), False).same_as(
            Judged(_stops("job-a", StopReason.Replaced), False)
        ),
        "the reason",
    )
    assert_true(
        not Judged(_stops("job-a", StopReason.Ended), False).same_as(
            Judged(_stops("job-b", StopReason.Ended), False)
        ),
        "the job",
    )
    assert_true(
        Judged(_stops("job-a", StopReason.Ended), False).same_as(
            Judged(_stops("job-a", StopReason.Ended), False)
        ),
        "the same",
    )


def test_what_a_pass_changed_differs_by_each_list() raises:
    """Two passes are the same only when each of their lists holds the same
    jobs in the same order."""
    var none = Passed()
    var lost = Passed()
    lost.lost.append(JobId.parse("job-a"))
    var other = Passed()
    other.lost.append(JobId.parse("job-b"))
    assert_true(not (none == lost), "the length")
    assert_true(not (lost == other), "the job")
    var same = Passed()
    same.lost.append(JobId.parse("job-a"))
    assert_true(lost == same, "the same")


def test_the_whole_node_rules_of_the_server_are_its_pools_or_one_dedicated_host() raises:
    """A server whose pool holds no whole-node settings runs whole-host jobs on
    a dedicated pool of one host; one whose pool does holds the pool's."""
    var plain = PassRig.clocked(JobLimits.default())
    assert_equal(plain.server.whole_rules().max_whole_node.value(), UInt64(1))
    var clock = ManualClock(1_000_000_000)
    var registry = Registry[TestPlacer, SequentialSessions, ManualClock](
        PoolConfig.new(
            provider_id("whole"), ResourceClass.whole_node(), pool_shape(), 4
        ).with_whole_node(WholeNodeConfig.dedicated(Optional[UInt64](UInt64(2)))),
        clock.copy(),
        SequentialSessions(),
        TestPlacer(),
    )
    var server = Server(plain.jobs.copy(), registry^, clock.copy(), JobLimits.default(), ServerLog.capturing())
    assert_equal(server.whole_rules().max_whole_node.value(), UInt64(2))


def test_a_pass_that_fails_for_a_reason_that_is_not_the_stores_has_no_kind_to_say() raises:
    """A pass over a job row this build cannot read fails for a reason that is
    not the store's: it is warned, counted, and says no failure kind to the
    tick's health; the next tick passes again."""
    var rig = PassRig.clocked(JobLimits.default())
    var id = rig.queue("job-q", spec(None))
    var cut = List[UInt8]()
    cut.append(1)
    cut.append(0)
    var inner = rig.store[].inner()
    _ = inner[].txn(Txn().put(job_key(id), cut^, Cond.any()))
    var seen = rig.server.job_pass()
    assert_true(not seen, "no kind of store failure")
    var text = rig.server.log.text()
    assert_true("the job pass failed; the next tick passes again" in text, text)


def test_a_whole_host_allocation_whose_job_row_is_gone_has_no_prepare() raises:
    """A whole-host allocation whose job's record is gone names no job a
    prepare is for."""
    var made = records()
    assert_true(not _placed_whole(made[1], Optional[JobRecord]()))


struct _Grant(LogGrants, Copyable, Movable):
    """A server with a sink of live logs: the one it is given."""

    var sink: LogSink

    def __init__(out self, var sink: LogSink):
        self.sink = sink^

    def sink_for(self, host: String, job_id: String, attempt: UInt32) -> Optional[LogSink]:
        return Optional[LogSink](self.sink.copy())


def _sink(endpoint: String) -> LogSink:
    return LogSink(
        endpoint=endpoint.copy(),
        region=String("us-east-1"),
        bucket=String("logs"),
        prefix=String("farm/job-a/"),
        path_style=False,
    )


def test_a_sink_that_fails_the_agents_check_is_left_out_of_the_start() raises:
    """A start carries the sink of live logs the server gives when it passes
    the check the agent makes of it, and none when it fails: the start itself
    is still sent."""
    var made = records()
    var good = start_of(made[0], made[1], context(allow_list()), _Grant(_sink("https://logs.example.test")))
    assert_true(Bool(good.log_sink), "a sink that passes")
    assert_equal(good.log_sink.value().bucket, "logs")
    var bad = start_of(made[0], made[1], context(allow_list()), _Grant(_sink("ftp://logs.example.test")))
    assert_true(not bad.log_sink, "a sink that fails")
    assert_equal(bad.job_id, "job-a")


def _wanted() raises -> Requirements:
    """What a job of a core and a half and a GiB, on a container, needs."""
    return Requirements(
        resources=Resources.new(1500, UInt64(1) << 30, 0, Optional[String]()),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def test_a_host_the_registry_holds_with_no_claim_cannot_run_a_job_on_the_machine_itself() raises:
    """A host the registry took from another server's row that announced no
    claim is not offered a job that runs on the host itself, whatever it
    reports; a host that claims `host-jobs` is."""
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    var jobs = peer_of(rig)
    var node = NodeSession(
        epoch=1,
        session=None,
        pool=String("burst"),
        claim=None,
        labels=TextMap(),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silent_for=0,
        binding=None,
    )
    _ = registry.adopt(HostId.new("host-n"), node^)
    assert_equal(len(registry.hosts()), 1)
    assert_true(not registry.hosts()[0].claim, "the host announced no claim")
    var admission = Admitting(Launch(), registry.copy(), jobs.copy(), ServerLog())
    assert_true(not admission.can_ever_serve(_wanted(), Isolation.Host))
    join(registry, rig.jobs, "host-b", host_jobs=True)
    assert_true(admission.can_ever_serve(_wanted(), Isolation.Host))


def test_an_attempt_the_host_cancelled_is_recorded_as_cancelled_in_the_history_row() raises:
    """The usage row of an allocation whose job was queued again after an
    attempt that was cancelled says the attempt ended cancelled."""
    var r = tables()
    var job = placed(r.jobs, "job-c", "host-a", spec(None), booked_share())[0].copy()
    _ = run(r.jobs, job.id)
    var cancelled = AttemptRecord(
        outcome=AttemptOutcome.Cancelled,
        exit_code=Optional[Int32](),
        reason=None,
        start_failure=None,
        start_failure_detail=Optional[String](),
        usage=None,
    )
    _ = r.jobs.retry_txn(job.id, cancelled^, r.jobs.now())
    _ = free_allocation(r.jobs, job.id, Freed.ProviderAbsent)
    var rows = history_rows(r)
    assert_equal(len(rows), 1)
    assert_true(rows[0].end.value().state == OutcomeState.Cancelled)


def test_a_host_silent_while_holding_a_job_whose_row_is_gone_loses_only_the_jobs_it_has() raises:
    """A host silent for its limit that holds the allocation of a job the
    retention sweep deleted loses the jobs whose rows remain and leaves that
    allocation alone."""
    var r = tables()
    r.clock.advance_ns(secs(3600))
    _ = hello(r.jobs, "host-a")
    var swept = at_default(r, "job-swept", "host-a", JobState.Running)
    _ = r.jobs.end_job(swept, exited(0))
    r.clock.advance_ns(Retention.DEFAULT.window_ns())
    _ = r.jobs.tick()
    assert_true(not r.jobs.get_job(swept))
    var live = at_default(r, "job-live", "host-a", JobState.Running)
    r.clock.advance_ns(LIMIT_NS)
    var lost = lose_silent(r.jobs, StoreTime.ZERO, r.jobs.now(), PassMetrics())
    assert_equal(len(lost), 1)
    assert_true(lost[0] == live)
    assert_true(r.jobs.get_allocation(swept).value().step == AllocationStep.Releasing)


def test_a_job_lost_with_its_host_absent_has_its_allocation_freed_for_the_absence() raises:
    """A job the provider reading its host absent ends lost has its allocation
    freed for `HostAbsent`."""
    var r = tables()
    var id = at(r, "job-lost", "host-a", JobState.Running)
    var lost = lose_on_absent(r.jobs, id)
    assert_true(Bool(lost))
    expect_states(
        r.jobs, id, JobState.Lost, AllocationStep.Freed, Optional[EndReason](EndReason.HostAbsent), "lost"
    )


def main() raises:
    test_a_start_admission_is_written_as_its_name()
    test_a_settlement_is_written_as_its_kind()
    test_what_a_listing_decided_differs_by_its_guard_its_stops_and_their_reasons()
    test_what_a_pass_changed_differs_by_each_list()
    test_the_whole_node_rules_of_the_server_are_its_pools_or_one_dedicated_host()
    test_a_pass_that_fails_for_a_reason_that_is_not_the_stores_has_no_kind_to_say()
    test_a_whole_host_allocation_whose_job_row_is_gone_has_no_prepare()
    test_a_sink_that_fails_the_agents_check_is_left_out_of_the_start()
    test_a_host_the_registry_holds_with_no_claim_cannot_run_a_job_on_the_machine_itself()
    test_an_attempt_the_host_cancelled_is_recorded_as_cancelled_in_the_history_row()
    test_a_host_silent_while_holding_a_job_whose_row_is_gone_loses_only_the_jobs_it_has()
    test_a_job_lost_with_its_host_absent_has_its_allocation_freed_for_the_absence()
    print("test_small_gaps: PASS")
