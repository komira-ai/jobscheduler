# =============================================================================
# test_jobs.mojo: the pass over the job tables for the jobs that need the whole host, the commit of an ordinary job, and the wall limit of a job placed beside a whole-host job's mark.
#
# Covers js_placer/placer_passes.mojo and js_placer/engine_walk.mojo; the port of the first half of crates/js-sched-placer/src/jobs_tests.rs. The job tables are on the in-memory fake and the placer on a clock the test moves by hand.
#
# Differences from Rust:
#
#   - The recorder and the rig are `testing_jobs.Recorder` and `testing_jobs.Rig`.
#   - `backfilled` answers an `Optional[Optional[UInt64]]`: none when the job waits, else its wall limit in seconds (none when it keeps its own).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobRecord, JobState, MarkRecord, Needs
from js_placer.engine import Settings
from js_placer.engine_walk import walk_jobs
from js_placer.placer_passes import place_jobs
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host, store
from js_placer.testing_engine import engine_with, every, mark, run, settings, share, submit_needs, waiting, whole
from js_placer.testing_jobs import Recorder, Rig, same_ids
from js_sched import Backfill
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources
from js_whole import WholeNodeConfig


def _one(id: JobId) -> List[JobId]:
    var out = List[JobId]()
    out.append(id.copy())
    return out^


def _read(rig: Rig, id: JobId) raises -> JobRecord:
    return rig.tables.jobs.get_job(id).value().copy()


def test_a_whole_host_job_granted_a_quiet_host_is_committed_in_the_pass() raises:
    var rig = Rig.quiet()
    rig.at(400)
    var j = whole(rig.tables, "j")
    rig.at(1_000)
    var recorder = Recorder()
    assert_true(same_ids(rig.go(recorder), _one(j.id)))
    var job = _read(rig, j.id)
    assert_true(job.state == JobState.Placed)
    assert_true(job.host.value() == host("a"))
    var allocation = rig.tables.jobs.get_allocation(j.id).value().copy()
    assert_true(allocation.booked == Booked.whole_host())
    assert_true(allocation.prepare_deadline.value() == store(601_000))
    assert_false(Bool(allocation.wall_limit_secs))
    assert_false(Bool(rig.tables.jobs.get_mark(j.id)))
    var waits = recorder.waits()
    assert_equal(len(waits), 1)
    assert_equal(waits[0], 600_000_000)
    var started = recorder.started()
    assert_equal(len(started), 1)
    assert_true(started[0][0] == j.id and started[0][1] == host("a"))
    assert_equal(recorder.failures(), 0)
    var `guard` = rig.placer.engine()
    assert_true(`guard`.cell[].engine.holds_jobs_on(host("a")))
    assert_true(`guard`.cell[].engine.whole_jobs.is_empty())
    `guard`.release()


def test_the_marks_of_the_engine_are_written_to_the_table_once() raises:
    var rig = Rig.busy()
    var j = whole(rig.tables, "j")
    var recorder = Recorder()
    rig.at(20_000)
    assert_equal(len(rig.go(recorder)), 0)
    var marked = rig.tables.jobs.get_mark(j.id).value().copy()
    assert_true(marked.host == host("a"))
    assert_true(marked.made == store(20_000))
    assert_true(marked.deadline == store(80_000))
    var before = rig.tables.store[].commit_stats().txns
    _ = rig.go(recorder)
    assert_equal(rig.tables.store[].commit_stats().txns, before)
    for at_ms in [UInt64(80_000), UInt64(200_000)]:
        rig.at(at_ms)
        _ = rig.go(recorder)
        assert_equal(rig.tables.store[].commit_stats().txns, before)
        var kept = rig.tables.jobs.get_mark(j.id).value().copy()
        assert_true(kept == marked)


def test_a_stored_mark_waits_for_its_hello_until_the_time_it_stores() raises:
    var rig = Rig.busy()
    var j = whole(rig.tables, "j")
    var held = mark(j, "a", 5_000, 65_000, Optional[UInt64]())
    var stored = rig.tables.jobs.put_mark(held^)
    var cfg = Optional[WholeNodeConfig](settings())
    var recorder = Recorder()
    rig.at(10_000)
    _ = rig.pass_(cfg, List[String](), recorder)
    var wait = rig.tables.jobs.get_mark(j.id)
    assert_true(wait.value() == waiting(stored.copy(), 25_000))
    var `guard` = rig.placer.engine()
    assert_true(`guard`.cell[].engine.whole_jobs.is_empty())
    `guard`.release()
    rig.at(24_999)
    _ = rig.pass_(cfg, List[String](), recorder)
    assert_true(rig.tables.jobs.get_mark(j.id).value() == wait.value())
    rig.at(25_000)
    _ = rig.pass_(cfg, List[String](), recorder)
    var remade = rig.tables.jobs.get_mark(j.id).value().copy()
    assert_true(remade.made == store(25_000))
    assert_false(Bool(remade.hello_by))
    var heard = Rig.busy()
    var k = whole(heard.tables, "k")
    var held2 = mark(k, "a", 5_000, 65_000, Optional[UInt64]())
    var kept = heard.tables.jobs.put_mark(held2^)
    heard.at(12_000)
    var hello = List[String]()
    hello.append("a")
    _ = heard.pass_(cfg, hello, recorder)
    assert_true(heard.tables.jobs.get_mark(k.id).value() == kept)
    var guard2 = heard.placer.engine()
    assert_equal(len(guard2.cell[].engine.whole_jobs), 1)
    guard2.release()


def test_a_mark_that_could_not_be_deleted_is_counted_and_the_pass_goes_on() raises:
    var rig = Rig.busy()
    var j = whole(rig.tables, "j")
    var held = waiting(mark(j, "a", 5_000, 65_000, Optional[UInt64]()), 15_000)
    _ = rig.tables.jobs.put_mark(held^)
    var cfg = Optional[WholeNodeConfig](settings())
    var recorder = Recorder()
    rig.at(15_000)
    rig.tables.store[].fail_next()
    _ = rig.pass_(cfg, List[String](), recorder)
    assert_equal(recorder.failures(), 1)
    var remade = rig.tables.jobs.get_mark(j.id).value().copy()
    assert_true(remade.made == store(15_000))


def test_a_commit_that_fails_leaves_the_job_queued_and_the_next_pass_places_it() raises:
    var rig = Rig.quiet()
    var j = whole(rig.tables, "j")
    rig.at(1_000)
    var recorder = Recorder()
    rig.tables.store[].fail_next()
    assert_equal(len(rig.go(recorder)), 0)
    assert_equal(recorder.failures(), 1)
    var job = _read(rig, j.id)
    assert_true(job.state == JobState.Queued)
    var `guard` = rig.placer.engine()
    assert_false(`guard`.cell[].engine.holds_jobs_on(host("a")))
    assert_equal(len(`guard`.cell[].engine.whole_jobs), 1)
    `guard`.release()
    rig.at(2_000)
    assert_true(same_ids(rig.go(recorder), _one(j.id)))


def test_a_mark_that_could_not_be_written_is_counted_and_written_by_the_next_pass() raises:
    var rig = Rig.busy()
    var j = whole(rig.tables, "j")
    rig.at(20_000)
    var recorder = Recorder()
    rig.tables.store[].fail_next()
    assert_equal(len(rig.go(recorder)), 0)
    assert_equal(recorder.failures(), 1)
    assert_false(Bool(rig.tables.jobs.get_mark(j.id)))
    _ = rig.go(recorder)
    assert_true(Bool(rig.tables.jobs.get_mark(j.id)))


def test_a_pass_without_whole_node_settings_places_no_whole_host_job_and_leaves_its_marks() raises:
    var rig = Rig.quiet()
    var j = whole(rig.tables, "j")
    var held = mark(j, "a", 5_000, 65_000, Optional[UInt64]())
    var stored = rig.tables.jobs.put_mark(held^)
    rig.at(20_000)
    rig.beat()
    var recorder = Recorder()
    var placed = place_jobs(rig.placer, rig.tables.jobs, rig.open(), recorder.copy(), recorder.copy())
    assert_equal(len(placed), 0)
    assert_true(rig.tables.jobs.get_mark(j.id).value() == stored)
    var `guard` = rig.placer.engine()
    assert_true(`guard`.cell[].engine.whole_jobs.is_empty())
    `guard`.release()
    assert_true(_read(rig, j.id).state == JobState.Queued)


def test_an_ordinary_job_is_still_placed_with_no_prepare_deadline_and_no_wall_cut() raises:
    var rig = Rig.quiet()
    var s = share(rig.tables, "s")
    var too_big = Resources.new(1000, UInt64(64) << 30, 0, Optional[String]())
    var big = submit_needs(rig.tables, "big", Needs.shape(too_big^), 600)
    rig.at(1_000)
    var recorder = Recorder()
    assert_true(same_ids(rig.go(recorder), _one(s.id)))
    var allocation = rig.tables.jobs.get_allocation(s.id).value().copy()
    assert_true(allocation.booked.is_shape())
    assert_false(Bool(allocation.prepare_deadline))
    assert_false(Bool(allocation.wall_limit_secs))
    assert_equal(len(recorder.started()), 1)
    assert_true(_read(rig, big.id).state == JobState.Queued)


def test_a_host_isolation_job_is_told_as_a_taint_and_a_whole_host_one_waits() raises:
    var rig = Rig.quiet()
    var w = rig.host_job("w", Needs.whole_host())
    var resources = Resources.new(1000, UInt64(1) << 30, 0, Optional[String]())
    var h = rig.host_job("h", Needs.shape(resources^))
    rig.at(1_000)
    var recorder = Recorder()
    assert_true(same_ids(rig.go(recorder), _one(h.id)))
    var on = _read(rig, h.id).host.value().copy()
    var tainted = recorder.taints()
    assert_equal(len(tainted), 1)
    assert_true(tainted[0][0] == on and tainted[0][1] == h.id)
    var started = recorder.started()
    assert_equal(len(started), 1)
    assert_true(started[0][0] == h.id and started[0][1] == on)
    assert_true(_read(rig, w.id).state == JobState.Queued)
    assert_false(Bool(rig.tables.jobs.get_mark(w.id)))


def test_an_ordinary_commit_that_fails_leaves_the_job_queued() raises:
    var rig = Rig.quiet()
    var s = share(rig.tables, "s")
    rig.at(1_000)
    var recorder = Recorder()
    rig.tables.store[].fail_next()
    assert_equal(len(rig.go(recorder)), 0)
    assert_equal(recorder.failures(), 1)
    var `guard` = rig.placer.engine()
    assert_false(`guard`.cell[].engine.holds_jobs_on(host("a")))
    `guard`.release()
    rig.at(2_000)
    assert_true(same_ids(rig.go(recorder), _one(s.id)))


def _backfilled(wall_secs: UInt64) raises -> Optional[Optional[UInt64]]:
    # What `walk_jobs` does with a share job of `wall_secs` offered `b`, which a whole-host job marks with a tail ending at ten minutes: the job's wall limit there, or none when it waits.
    var tables = Tables()
    var w = whole(tables, "j")
    var resources = Resources.new(1000, UInt64(1) << 30, 0, Optional[String]())
    var share_job = submit_needs(tables, "bf", Needs.shape(resources.copy()), wall_secs)
    var cfg = Settings()
    cfg.backfill = Backfill.enforced(UInt64.MAX)
    var spec = List[Tuple[String, List[UInt64]]]()
    spec.append(("a", List[UInt64]()))
    spec.append(("b", List[UInt64]()))
    var e = engine_with(cfg^, every(spec))
    var busy_walls = List[Tuple[String, UInt64]]()
    busy_walls.append(("a", UInt64(3_600)))
    busy_walls.append(("b", UInt64(600)))
    for entry in busy_walls:
        var busy = submit_needs(tables, "busy-" + entry[0], Needs.shape(resources.copy()), entry[1])
        var open = OrderedMap[HostId, OpenHost]()
        open.insert(host(entry[0]), OpenHost())
        var queue = List[JobRecord]()
        queue.append(busy^)
        var walked = walk_jobs(e, queue, open, at(0))
        assert_equal(len(walked[0]), 1)
    var queued_whole = List[JobRecord]()
    queued_whole.append(w^)
    var steps = run(e, queued_whole, List[MarkRecord](), 20_000)
    assert_equal(len(steps), 1)
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("b"), OpenHost())
    var queue = List[JobRecord]()
    queue.append(share_job^)
    var walked = walk_jobs(e, queue, open, at(20_000))
    if len(walked[0]) > 0:
        assert_equal(len(walked[1]), 0)
        assert_true(walked[0][0].host == host("b"))
        return Optional[Optional[UInt64]](walked[0][0].placement.wall_limit_secs)
    assert_equal(len(walked[1]), 1)
    return Optional[Optional[UInt64]]()


def test_a_job_is_backfilled_on_a_marked_host_only_when_it_ends_within_the_tail() raises:
    var short = _backfilled(100)
    assert_true(Bool(short))
    assert_false(Bool(short.value()))
    assert_false(Bool(_backfilled(3_600)))


def main() raises:
    test_a_whole_host_job_granted_a_quiet_host_is_committed_in_the_pass()
    test_the_marks_of_the_engine_are_written_to_the_table_once()
    test_a_stored_mark_waits_for_its_hello_until_the_time_it_stores()
    test_a_mark_that_could_not_be_deleted_is_counted_and_the_pass_goes_on()
    test_a_commit_that_fails_leaves_the_job_queued_and_the_next_pass_places_it()
    test_a_mark_that_could_not_be_written_is_counted_and_written_by_the_next_pass()
    test_a_pass_without_whole_node_settings_places_no_whole_host_job_and_leaves_its_marks()
    test_an_ordinary_job_is_still_placed_with_no_prepare_deadline_and_no_wall_cut()
    test_a_host_isolation_job_is_told_as_a_taint_and_a_whole_host_one_waits()
    test_an_ordinary_commit_that_fails_leaves_the_job_queued()
    test_a_job_is_backfilled_on_a_marked_host_only_when_it_ends_within_the_tail()
