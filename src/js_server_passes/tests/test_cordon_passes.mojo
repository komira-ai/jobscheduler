# =============================================================================
# test_cordon_passes.mojo: a host's cordon kept by the job store (`cordons`):
# two servers over one store, where a cordon taken through one keeps the
# other's pass off the host; the holder rule through the server, with and
# without the job service; a job store that fails; the scaler's cordon; the
# tick's mirror; and the cordons put back at start. Every clock is manual;
# nothing sleeps.
#
# The port of crates/js-lease-server/src/sched/cordon_tests.rs: the six tests
# a_cordon_taken_through_one_server_keeps_every_servers_pass_off_the_host,
# a_dead_holders_cordon_is_not_extended_and_lapses_at_its_bound,
# without_the_job_service_the_registry_decides_by_the_same_rule,
# a_job_store_that_fails_answers_unsaved_and_changes_nothing,
# the_scalers_cordon_is_kept_by_the_job_store and
# the_cordons_a_binding_brought_back_are_written_into_the_job_store.
#
# Differences from the Rust tests: a server is the `testing_engine.Rig` over
# the store the test gives it, and a `CordonDesk` over the same tables and
# registry stands for `Agents`; the calls are not async; the store's clock and
# a server's clock are two manual clocks that a test moves together
# (`advance_both`); a Rust `Duration` is a number of nanoseconds; the binding
# store is not ported (see cordons.mojo), so a server without the job service
# keeps no file.
#
# Catches: a cordon that keeps only the server that took it from placing on
# the host, which is how a cordoned host was given new jobs; a requester that
# keeps a dead holder's cordon alive by asking again; a server without the job
# service that extends or lifts another holder's cordon, or whose tick lifts the
# cordons it holds; a cordon acknowledged without its row, and a failed read
# that lifts every cordon of the registry; a scaler's cordon that lives in the
# registry alone and is lifted by the next tick; a restart onto this release
# whose first tick lifts every cordon an earlier release kept, one that brings
# back a cordon lifted through another server, and a restore that overwrites
# the store's record.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import JobId, JobState, NewJob, RandomIds
from js_jobs_suite.shared import Shared
from js_placer.placer import SchedPlacer
from js_registry import SequentialSessions
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import CordonHolder, HostId, ProviderId, Resources
from js_types.cordon import Asker, Cordon
from js_jobs import Needs

from js_server_passes.cordons import (
    CordonDesk,
    CordonFault,
    cordon,
    cordon_now,
    mirror_cordons,
    restore_cordons,
    uncordon,
)
from js_server_passes.place import place_jobs
from js_server_passes.testing import spec
from js_server_passes.testing_engine import GIB, T0, Rig, config_of, hello_of, pool, rig_over
from js_server_passes.testing_rig import Tables, Under

comptime FLAG = "--job-listen"
comptime _MINUTE: UInt64 = 60_000_000_000
comptime _SECOND: UInt64 = 1_000_000_000

comptime Desk = CordonDesk[Under, RandomIds, SchedPlacer[ManualClock], SequentialSessions, ManualClock]


def _h1() raises -> HostId:
    return HostId.new("h1")


def _holder(name: String) raises -> CordonHolder:
    return CordonHolder.new(name)


def _store_on(clock: ManualClock) raises -> ArcPointer[Under]:
    """A store that can fail, on a clock the test moves."""
    var wrapped = Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(clock)))
    return ArcPointer[Under](wrapped^)


def _tables_over(store: ArcPointer[Under]) raises -> Tables:
    """Job tables of one server over `store`, as a second process opens them."""
    return Tables.new(store.copy(), RandomIds())


def _server(store: Optional[ArcPointer[Under]], store_clock: ManualClock) raises -> Rig:
    """The agent side of a server under `--placement js-sched` with `h1`
    registered (8 cores and 16 GiB booked), holding job tables over `store`
    when there is one (a store of its own, that the server alone reads,
    otherwise)."""
    var flags = List[String]()
    flags.append("--placement")
    flags.append("js-sched")
    var config = config_of(pool(1, 8000, ""), flags)
    var under: ArcPointer[Under]
    var clock = store_clock.copy()
    if store:
        under = store.value().copy()
    else:
        clock = ManualClock()
        under = _store_on(clock)
    var jobs = ArcPointer[Tables](_tables_over(under))
    var built = rig_over(config, Optional[List[ProviderId]](), ManualClock(T0 * 1_000_000), under^, clock^, jobs^)
    built.hello(hello_of("h1", 16_000, 32 * GIB))
    return built^


def _desk(r: Rig, with_jobs: Bool) -> Desk:
    """What the cordons read of the server `r`: its job tables when `with_jobs`,
    its registry and its log."""
    var jobs = Optional[ArcPointer[Tables]]()
    if with_jobs:
        jobs = Optional[ArcPointer[Tables]](r.jobs.copy())
    return Desk(jobs, r.agents.server.registry.copy(), r.agents.server.log)


def _queue(jobs: Tables, id: String) raises:
    """Queues `id`, one core and one GiB."""
    var job = spec(None)
    job.needs = Needs.shape(Resources.new(1000, GIB, 0, Optional[String]()))
    _ = jobs.insert_queued(NewJob(id=Optional[JobId](JobId.parse(id)), spec=job^, priority=0, client=None))


def _state(jobs: Tables, id: String) raises -> JobState:
    return jobs.get_job(JobId.parse(id)).value().state


def _secs(ns: UInt64) -> UInt64:
    """`ns` in whole seconds, rounded up: a commit of the fake store moves its
    clock on by a few milliseconds, so what a write leaves is just under what
    it asked for."""
    var ms = ns // 1_000_000
    return (ms + 999) // 1000


def _cordon_on(r: Rig, holder: Optional[String], secs: Optional[UInt64]) raises:
    """Asserts the holder of `h1`'s cordon and its time left in whole seconds
    (rounded up), as the registry of `r` holds it: no cordon for none of both."""
    var own = r.agents.server.registry.own_host(_h1()).value().copy()
    if not secs:
        assert_false(Bool(own.cordon_until))
        return
    assert_true(Bool(own.cordon_until))
    var left = (own.cordon_until.value().millis() - own.now.millis()) * 1_000_000
    assert_equal(_secs(left), secs.value())
    if holder:
        assert_true(Bool(own.cordon_holder))
        assert_equal(String(own.cordon_holder.value().as_str()), holder.value())
    else:
        assert_false(Bool(own.cordon_holder))


def _cordon_fault(desk: Desk, lease: UInt64, by: Asker) raises -> CordonFault:
    """The fault a cordon request of `h1` ends in; fails when it succeeds."""
    var h1 = _h1()
    try:
        _ = cordon(desk, h1, lease, by)
    except e:
        return e
    raise Error("the cordon was placed")


def test_a_cordon_taken_through_one_server_keeps_every_servers_pass_off_the_host() raises:
    var clock = ManualClock()
    var store = _store_on(clock)
    var a = _server(Optional[ArcPointer[Under]](store.copy()), clock)
    var b = _server(Optional[ArcPointer[Under]](store.copy()), clock)
    var desk_a = _desk(a, True)
    var desk_b = _desk(b, True)
    var ops = _holder("ops-1")
    var placed = cordon(desk_a, _h1(), 600 * _SECOND, Asker.Holder(ops.copy()))
    assert_true(placed.placed and not placed.held_by_other)
    _cordon_on(b, None, None)  # B's registry has not heard of it

    _queue(b.jobs[], "job-a")
    _ = place_jobs(b.agents)
    assert_true(_state(b.jobs[], "job-a") == JobState.Queued)
    mirror_cordons(desk_b)
    _cordon_on(b, Optional[String]("ops-1"), Optional[UInt64](600))

    var other = uncordon(desk_a, _h1(), Optional[CordonHolder](_holder("someone-else")))
    assert_true(not other.lifted and other.held_by_other)
    _ = place_jobs(b.agents)
    assert_true(_state(b.jobs[], "job-a") == JobState.Queued)

    var lifted = uncordon(desk_a, _h1(), Optional[CordonHolder](ops.copy()))
    assert_true(lifted.lifted and not lifted.held_by_other)
    _ = place_jobs(b.agents)
    assert_true(_state(b.jobs[], "job-a") == JobState.Queued, "until B's tick")
    mirror_cordons(desk_b)
    _cordon_on(b, None, None)
    _ = place_jobs(b.agents)
    assert_true(_state(b.jobs[], "job-a") == JobState.Placed)
    var allocation = b.jobs[].get_allocation(JobId.parse("job-a")).value().copy()
    assert_true(allocation.host == _h1())


def test_a_dead_holders_cordon_is_not_extended_and_lapses_at_its_bound() raises:
    var clock = ManualClock()
    var store = _store_on(clock)
    var a = _server(Optional[ArcPointer[Under]](store.copy()), clock)
    var desk = _desk(a, True)
    var first = cordon(desk, _h1(), _MINUTE, Asker.Holder(_holder("run-1")))
    assert_true(first.placed)

    a.advance_both(30_000)
    var five = 300 * _SECOND
    var next = cordon(desk, _h1(), five, Asker.Holder(_holder("run-2")))
    assert_true(not next.placed and next.held_by_other)
    var left = a.jobs[].cordons().get(_h1()).value().copy()
    assert_equal(_secs(left.until), UInt64(30))
    assert_equal(String(left.holder.value().as_str()), "run-1")
    _cordon_on(a, Optional[String]("run-1"), Optional[UInt64](30))

    a.advance_both(30_000)
    assert_equal(len(a.jobs[].cordons()), 0, "it lapsed")
    var own = cordon(desk, _h1(), five, Asker.Holder(_holder("run-2")))
    assert_true(own.placed and not own.held_by_other)
    _cordon_on(a, Optional[String]("run-2"), Optional[UInt64](300))

    var taken = cordon(desk, _h1(), _MINUTE, Asker.TakeOver(_holder("run-3")))
    assert_true(not taken.placed and not taken.held_by_other)
    _cordon_on(a, Optional[String]("run-3"), Optional[UInt64](300))


def test_without_the_job_service_the_registry_decides_by_the_same_rule() raises:
    var a = _server(None, ManualClock())
    var desk = _desk(a, False)
    var first = cordon(desk, _h1(), _MINUTE, Asker.Holder(_holder("run-1")))
    assert_true(first.placed)
    var five = 300 * _SECOND
    var next = cordon(desk, _h1(), five, Asker.Holder(_holder("run-2")))
    assert_true(next.held_by_other)
    _cordon_on(a, Optional[String]("run-1"), Optional[UInt64](60))

    var other = uncordon(desk, _h1(), Optional[CordonHolder](_holder("run-2")))
    assert_true(not other.lifted and other.held_by_other)
    mirror_cordons(desk)
    _cordon_on(a, Optional[String]("run-1"), Optional[UInt64](60))
    var own = uncordon(desk, _h1(), Optional[CordonHolder](_holder("run-1")))
    assert_true(own.lifted and not own.held_by_other)
    _cordon_on(a, None, None)
    var nothing = uncordon(desk, _h1(), None)
    assert_true(not nothing.lifted and not nothing.held_by_other)

    cordon_now(desk, _h1(), _MINUTE)
    _cordon_on(a, None, Optional[UInt64](60))
    var ghost = HostId.new("ghost")
    var refused = False
    try:
        cordon_now(desk, ghost, _MINUTE)
    except e:
        refused = e == CordonFault.NotHeld
    assert_true(refused)


def test_a_job_store_that_fails_answers_unsaved_and_changes_nothing() raises:
    var clock = ManualClock()
    var store = _store_on(clock)
    var a = _server(Optional[ArcPointer[Under]](store.copy()), clock)
    var desk = _desk(a, True)
    store[].fail_next()
    assert_true(_cordon_fault(desk, _MINUTE, Asker.Unnamed()) == CordonFault.Unsaved)
    _cordon_on(a, None, None)
    assert_equal(len(a.jobs[].cordons()), 0)

    assert_true(cordon(desk, _h1(), _MINUTE, Asker.Unnamed()).placed)
    store[].fail_next()
    var lift_failed = False
    var h1 = _h1()
    try:
        _ = uncordon(desk, h1, None)
    except e:
        lift_failed = e == CordonFault.Unsaved
    assert_true(lift_failed)
    _cordon_on(a, None, Optional[UInt64](60))
    assert_equal(len(a.jobs[].cordons()), 1)

    var errors = desk.errors
    store[].fail_read_after(0)
    mirror_cordons(desk)
    assert_equal(desk.errors, errors + 1)
    _cordon_on(a, None, Optional[UInt64](60))


def test_the_scalers_cordon_is_kept_by_the_job_store() raises:
    var clock = ManualClock()
    var store = _store_on(clock)
    var a = _server(Optional[ArcPointer[Under]](store.copy()), clock)
    var desk = _desk(a, True)
    cordon_now(desk, _h1(), _MINUTE)
    var rows = a.jobs[].cordons()
    var row = rows.get(_h1()).value().copy()
    assert_equal(_secs(row.until), UInt64(60))
    assert_false(Bool(row.holder))
    mirror_cordons(desk)
    _cordon_on(a, None, Optional[UInt64](60))
    var ghost = HostId.new("ghost")
    var refused = False
    try:
        cordon_now(desk, ghost, _MINUTE)
    except e:
        refused = e == CordonFault.NotHeld
    assert_true(refused)
    assert_equal(len(a.jobs[].cordons()), 1)


def test_the_cordons_a_binding_brought_back_are_written_into_the_job_store() raises:
    var a = _server(None, ManualClock())
    var desk = _desk(a, False)
    _ = cordon(desk, _h1(), _MINUTE, Asker.Holder(_holder("old")))
    var clock = ManualClock()
    var store = _store_on(clock)
    var jobs = _tables_over(store)
    restore_cordons(jobs, a.agents.server.registry, String(FLAG))
    var written = jobs.cordons().get(_h1()).value().copy()
    assert_equal(_secs(written.until), UInt64(60))
    assert_equal(String(written.holder.value().as_str()), "old")
    _ = jobs.uncordon_host(_h1(), None)
    restore_cordons(jobs, a.agents.server.registry, String(FLAG))
    assert_equal(len(jobs.cordons()), 0, "a later start wrote it back")

    var other = _tables_over(_store_on(clock))
    var kept = Cordon[UInt64](until=5 * _SECOND, holder=Optional[CordonHolder](_holder("newer")))
    _ = other.restore_cordon(_h1(), kept)
    restore_cordons(other, a.agents.server.registry, String(FLAG))
    var left = other.cordons().get(_h1()).value().copy()
    assert_equal(_secs(left.until), UInt64(5))
    assert_equal(String(left.holder.value().as_str()), "newer")

    var failing = _store_on(clock)
    var broken = _tables_over(failing)
    failing[].fail_next()
    var said = String()
    try:
        restore_cordons(broken, a.agents.server.registry, String(FLAG))
    except e:
        said = String(e)
    assert_true("--job-listen" in said, said)


def main() raises:
    test_a_cordon_taken_through_one_server_keeps_every_servers_pass_off_the_host()
    test_a_dead_holders_cordon_is_not_extended_and_lapses_at_its_bound()
    test_without_the_job_service_the_registry_decides_by_the_same_rule()
    test_a_job_store_that_fails_answers_unsaved_and_changes_nothing()
    test_the_scalers_cordon_is_kept_by_the_job_store()
    test_the_cordons_a_binding_brought_back_are_written_into_the_job_store()
    print("test_cordon_passes: PASS")
