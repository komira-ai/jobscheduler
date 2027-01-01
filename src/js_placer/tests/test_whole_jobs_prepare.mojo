# =============================================================================
# test_whole_jobs_prepare.mojo: how a failed whole-host prepare ends, and the
# pure helpers of the whole-host pass (bars, exclusions, marks, steps).
#
# The port of the tests a_failed_prepare_counts_and_excludes_the_host_as_its_cause_says and
# a_failed_prepare_adds_to_the_count_and_keeps_the_stronger_bar of
# crates/js-sched-placer/src/whole_jobs_tests.rs, which need no engine. The other tests of that
# file are in test_whole_jobs_pass.mojo and test_whole_jobs_grants.mojo, and those of
# whole_jobs_taint_tests.rs in test_whole_jobs_taint.mojo: they drive the engine's `whole_jobs`
# pass through an `Engine` and its scheduler.
#
# Further tests: the helpers of the pass as behaviour of their own.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Exclusion, FailedPrepare, JobRecord, MarkRecord, Needs
from js_jobs._ordered import OrderedMap as JobMap
from js_jobs._ordered import map_eq
from js_placer.testing import Tables, at, host, spec_of, store
from js_placer.map import worker
from js_placer.whole_jobs import (
    PrepareCause,
    WholeJobStep,
    bar_of,
    bar_of_exclusion,
    barred_hosts,
    bars_of,
    bars_of_exclusions,
    exclusion_of_bar,
    exclusions_of,
    failed_prepare,
    mark_step,
    reading,
    stronger,
    unmark,
)
from js_registry import Exclusion as Barred
from js_sched.whole.bar import Bar, WorkerBars
from js_state import StoreTime
from js_types import HostId, QueueCode, Timestamp
from js_types.sched import WorkerId
from js_whole import WholeNodeConfig
from js_wire import RefusalReason


# The settings of the rig: a dedicated pool of four hosts, a drain after 10 s and a
# deadline of 60 s.
def _settings() -> WholeNodeConfig:
    var settings = WholeNodeConfig.dedicated(Optional[UInt64](4))
    settings.drain_after_ms = 10_000
    settings.drain_deadline_ms = Optional[UInt64](60_000)
    return settings^


# The queued whole-host job `name`.
def _whole(tables: Tables, name: String) raises -> JobRecord:
    return tables.submit_with(name, spec_of(Needs.whole_host(), 600))


# The failed prepare of `job` on `a` at 1000 s, for `cause`, under the test's settings.
def _fail(job: JobRecord, cause: PrepareCause) raises -> Tuple[FailedPrepare, Bool]:
    return failed_prepare(job, host("a"), cause, _settings(), store(1_000_000))


# The bars `host` alone keeps, as the table holds them.
def _only(name: String, exclusion: Exclusion) raises -> JobMap[HostId, Exclusion]:
    var bars = JobMap[HostId, Exclusion]()
    _ = bars.insert(host(name), exclusion)
    return bars^


# Behaviour: a failed prepare is counted and excludes the host as its cause says (the rows of the
# registry's table: a refusal that is not-quiet, noise-over-bound or setup-failed, and a timeout,
# for `reserve_backoff`; unsupported for life), a host-unsafe refusal bars nothing and taints the
# host instead, and the taint is reported. The back-off ends 300 s after the failure. Catches a
# failed prepare not counted, a cause that excludes the host for the wrong time, a host-unsafe
# refusal that bars the host instead of tainting it, and a taint not reported.
def test_a_failed_prepare_counts_and_excludes_the_host_as_its_cause_says() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    var backoff = _only("a", Exclusion.until(store(1_300_000)))
    var backed_off = List[PrepareCause]()
    backed_off.append(PrepareCause.Refused(RefusalReason.NotQuiet))
    backed_off.append(PrepareCause.Refused(RefusalReason.NoiseOverBound))
    backed_off.append(PrepareCause.Refused(RefusalReason.SetupFailed))
    backed_off.append(PrepareCause.Timeout())
    for cause in backed_off:
        var result = _fail(job, cause)
        assert_equal(result[0].failed_prepares, UInt32(1))
        assert_true(map_eq(result[0].prepare_bars, backoff))
        assert_true(not result[0].terminal and not result[1])
    var unsupported = _fail(job, PrepareCause.Refused(RefusalReason.Unsupported))
    assert_true(map_eq(unsupported[0].prepare_bars, _only("a", Exclusion.for_life())))
    assert_false(unsupported[1])
    var unsafe_host = _fail(job, PrepareCause.Refused(RefusalReason.HostUnsafe))
    assert_equal(unsafe_host[0].failed_prepares, UInt32(1))
    assert_true(unsafe_host[0].prepare_bars.is_empty())
    assert_true(unsafe_host[1] and not unsafe_host[0].terminal)


# A job that already holds `earlier` on `a` and a bar for life on `other`, failing its prepare on
# `a` by a timeout: the bars it keeps are `kept` on `a` and the bar for life on `other`.
def _check_kept(mut job: JobRecord, earlier: Exclusion, kept: Exclusion) raises:
    job.prepare_bars = JobMap[HostId, Exclusion]()
    _ = job.prepare_bars.insert(host("a"), earlier)
    _ = job.prepare_bars.insert(host("other"), Exclusion.for_life())
    var failed = _fail(job, PrepareCause.Timeout())
    var expected = JobMap[HostId, Exclusion]()
    _ = expected.insert(host("a"), kept)
    _ = expected.insert(host("other"), Exclusion.for_life())
    assert_true(map_eq(failed[0].prepare_bars, expected))


# Behaviour: the count is added to, not restarted; with two failures behind it the next ends the job
# (the count reaches `max_replace`, 3), and with `max_replace` 1 the first does; a bar for life and a
# later bar are kept over the back-off, a back-off is replaced by the hard bar, and the bars on
# other hosts stay. Catches a count that restarts, a job that never becomes terminal or does so a
# failure early or late, and the bars of earlier failures lost or the weaker of two bars on a host
# kept.
def test_a_failed_prepare_adds_to_the_count_and_keeps_the_stronger_bar() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    job.failed_prepares = 2
    var last = _fail(job, PrepareCause.Timeout())
    assert_equal(last[0].failed_prepares, UInt32(3))
    assert_true(last[0].terminal)
    job.failed_prepares = 0
    var one = _settings()
    one.max_replace = 1
    var only = failed_prepare(job, host("a"), PrepareCause.Timeout(), one, store(1_000_000))
    assert_true(only[0].terminal)
    var backoff = Exclusion.until(store(1_300_000))
    var later = Exclusion.until(store(2_000_000))
    var sooner = Exclusion.until(store(1_000_001))
    _check_kept(job, Exclusion.for_life(), Exclusion.for_life())
    _check_kept(job, later, later)
    _check_kept(job, sooner, backoff)
    _check_kept(job, Exclusion.backoff(store(5_000_000)), backoff)


# Behaviour: a failed prepare that does not end the job carries the requeue note of the host, and
# one that ends it carries none; the count saturates at its largest value. Catches a terminal
# failure that rewrites the job's queue status, and a requeue that says nothing.
def test_a_failed_prepare_that_is_not_terminal_carries_its_requeue_note() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    var requeued = _fail(job, PrepareCause.Timeout())
    assert_false(requeued[0].terminal)
    assert_true(Bool(requeued[0].queue))
    assert_true(requeued[0].queue.value().code != QueueCode.Unspecified)
    job.failed_prepares = 2
    var ended = _fail(job, PrepareCause.Timeout())
    assert_true(ended[0].terminal)
    assert_false(Bool(ended[0].queue))
    job.failed_prepares = UInt32.MAX
    var saturated = _fail(job, PrepareCause.Timeout())
    assert_equal(saturated[0].failed_prepares, UInt32.MAX)


# Behaviour: a back-off that would end past the largest time ends at the largest time, not at a
# small one. Catches a wrap of the back-off's end.
def test_a_backoff_past_the_end_of_time_saturates() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    var settings = _settings()
    settings.reserve_backoff_ms = UInt64.MAX
    var failed = failed_prepare(job, host("a"), PrepareCause.Timeout(), settings, store(1_000_000))
    var kept = failed[0].prepare_bars.get(host("a"))
    assert_true(Bool(kept))
    assert_true(kept.value().is_until())
    assert_true(kept.value() == Exclusion.until(StoreTime(UInt64.MAX)))


# Behaviour: the hosts a job's bars keep it off at a time: each barred until after the time and
# each barred for life, and no back-off. Catches a back-off that keeps a share's job off a host, a
# bar that ended still held, and one that ends exactly at the time still held.
def test_barred_hosts_are_those_barred_until_after_now_and_for_life() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    _ = job.prepare_bars.insert(host("a"), Exclusion.until(store(2_000)))
    _ = job.prepare_bars.insert(host("b"), Exclusion.until(store(1_000)))
    _ = job.prepare_bars.insert(host("c"), Exclusion.for_life())
    _ = job.prepare_bars.insert(host("d"), Exclusion.backoff(store(9_000)))
    _ = job.prepare_bars.insert(host("e"), Exclusion.until(store(500)))
    var barred = barred_hosts(job, at(1_000))
    assert_equal(len(barred), 2)
    assert_equal(barred[0], host("a"))
    assert_equal(barred[1], host("c"))
    assert_equal(len(barred_hosts(job, at(0))), 4)
    assert_equal(len(barred_hosts(job, at(5_000))), 1)


# Behaviour: of two bars on one worker the stronger stays: a hard bar over a back-off, then the one
# that ends later, a bar for life over every other, and on equal strength the new bar. Catches a
# weaker bar kept, and a back-off that outlasts a hard bar.
def test_the_stronger_of_two_bars_stays() raises:
    var backoff = Bar.Backoff(at(9_000))
    var until = Bar.Until(at(2_000))
    assert_true(stronger(Optional[Bar](), backoff) == backoff)
    assert_true(stronger(Optional[Bar](backoff), until) == until)
    assert_true(stronger(Optional[Bar](until), backoff) == until)
    assert_true(stronger(Optional[Bar](Bar.Until(at(3_000))), until) == Bar.Until(at(3_000)))
    assert_true(stronger(Optional[Bar](until), Bar.Until(at(3_000))) == Bar.Until(at(3_000)))
    assert_true(stronger(Optional[Bar](Bar.ForLife), Bar.Until(at(1_000_000))) == Bar.ForLife)
    assert_true(stronger(Optional[Bar](Bar.Backoff(at(5_000))), Bar.Backoff(at(1_000))) == Bar.Backoff(at(5_000)))
    assert_true(stronger(Optional[Bar](Bar.Backoff(at(1_000))), Bar.Backoff(at(1_000))) == Bar.Backoff(at(1_000)))


# Behaviour: the registry's exclusion becomes the hard bar of the scheduler, with the time kept in
# milliseconds. Catches an until read as a back-off.
def test_a_registry_exclusion_becomes_a_hard_bar() raises:
    assert_true(bar_of(Barred.Until(Timestamp.from_millis(4_000))) == Bar.Until(at(4_000)))
    assert_true(bar_of(Barred.ForLife()) == Bar.ForLife)


# Behaviour: the table's exclusion and the scheduler's bar convert to each other without losing a
# kind or a time. Catches a kind that changes on the way, and a time that moves.
def test_an_exclusion_and_a_bar_convert_to_each_other() raises:
    var kinds = List[Exclusion]()
    kinds.append(Exclusion.backoff(store(7_000)))
    kinds.append(Exclusion.until(store(8_000)))
    kinds.append(Exclusion.for_life())
    for kind in kinds:
        assert_true(exclusion_of_bar(bar_of_exclusion(kind)) == kind)
    assert_true(bar_of_exclusion(Exclusion.backoff(store(7_000))) == Bar.Backoff(at(7_000)))
    assert_true(bar_of_exclusion(Exclusion.until(store(8_000))) == Bar.Until(at(8_000)))
    assert_true(bar_of_exclusion(Exclusion.for_life()) == Bar.ForLife)


# Behaviour: the bars of a job are those of its row and of its mark, the stronger of two on one
# host, by worker; a job with neither has none. Catches a mark's bar dropped or weakened by the
# row's.
def test_bars_of_merges_the_bars_of_the_row_and_of_the_mark_by_strength() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    assert_equal(len(bars_of(job, Optional[MarkRecord]())), 0)
    _ = job.prepare_bars.insert(host("a"), Exclusion.backoff(store(5_000)))
    _ = job.prepare_bars.insert(host("b"), Exclusion.until(store(9_000)))
    var mark = MarkRecord.new(job.id.copy(), host("a"), store(1_000), store(2_000))
    _ = mark.exclusions.insert(host("a"), Exclusion.until(store(3_000)))
    _ = mark.exclusions.insert(host("b"), Exclusion.backoff(store(99_000)))
    _ = mark.exclusions.insert(host("c"), Exclusion.for_life())
    var bars = bars_of(job, Optional[MarkRecord](mark^))
    assert_equal(len(bars), 3)
    assert_true(bars.get(worker(host("a"))).value() == Bar.Until(at(3_000)))
    assert_true(bars.get(worker(host("b"))).value() == Bar.Until(at(9_000)))
    assert_true(bars.get(worker(host("c"))).value() == Bar.ForLife)
    var from_row = bars_of(job, Optional[MarkRecord]())
    assert_true(from_row.get(worker(host("a"))).value() == Bar.Backoff(at(5_000)))


# Behaviour: exclusions turn into bars by worker and back into exclusions by host, and a worker whose
# name is no host id is left out of the exclusions. Catches a worker kept under a wrong host.
def test_exclusions_and_bars_convert_by_host() raises:
    var exclusions = JobMap[HostId, Exclusion]()
    _ = exclusions.insert(host("a"), Exclusion.until(store(8_000)))
    _ = exclusions.insert(host("b"), Exclusion.for_life())
    var bars = bars_of_exclusions(exclusions)
    assert_equal(len(bars), 2)
    assert_true(map_eq(exclusions_of(bars), exclusions))
    bars.insert(WorkerId.new(""), Bar.ForLife)
    assert_true(map_eq(exclusions_of(bars), exclusions))


# A mark of `job` on `on`, made at 1 s and due at 5 s.
def _mark(job: JobRecord, on: String) raises -> MarkRecord:
    return MarkRecord.new(job.id.copy(), host(on), store(1_000), store(5_000))


# Behaviour: the write the round's mark calls for, given the stored one: the mark when it differs or
# none is stored, the delete of the stored one when the round holds none, and nothing when they agree
# at the millisecond the scheduler counts in. Catches a mark rewritten on every pass, one never
# rewritten, and a stray mark left.
def test_mark_step_writes_a_mark_only_when_it_differs_from_the_stored_one() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    var mark = _mark(job, "a")
    var none = Optional[MarkRecord]()
    assert_false(Bool(mark_step(job.id, none.copy(), none.copy())))
    var made = mark_step(job.id, Optional[MarkRecord](mark.copy()), none.copy())
    assert_true(made.value() == WholeJobStep.Mark(mark.copy()))
    var same = mark.copy()
    same.made = StoreTime(mark.made.ns + 999_999)
    assert_false(Bool(mark_step(job.id, Optional[MarkRecord](mark.copy()), Optional[MarkRecord](same^))))
    var moved = _mark(job, "b")
    var rewritten = mark_step(job.id, Optional[MarkRecord](moved.copy()), Optional[MarkRecord](mark.copy()))
    assert_true(rewritten.value() == WholeJobStep.Mark(moved^))
    var deleted = mark_step(job.id, none.copy(), Optional[MarkRecord](mark.copy()))
    assert_true(deleted.value() == unmark(job.id.copy()))
    var hello = mark.copy()
    hello.hello_by = Optional[StoreTime](store(9_000))
    var waited = mark_step(job.id, Optional[MarkRecord](mark.copy()), Optional[MarkRecord](hello^))
    assert_true(Bool(waited))


# Behaviour: two marks read alike when their store times agree at the millisecond, their bars agree
# by worker and their hello waits agree; a different host, deadline, tail end or exclusion reads
# differently. Catches a field left out of the comparison.
def test_two_marks_read_alike_only_when_every_field_agrees() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    var base = _mark(job, "a")
    assert_true(reading(base) == reading(base))
    var host_b = _mark(job, "b")
    assert_false(reading(base) == reading(host_b))
    var deadline = base.copy()
    deadline.deadline = store(6_000)
    assert_false(reading(base) == reading(deadline))
    var tail = base.copy()
    tail.tail_end = Optional[StoreTime](store(7_000))
    assert_false(reading(base) == reading(tail))
    var bar = base.copy()
    _ = bar.exclusions.insert(host("c"), Exclusion.for_life())
    assert_false(reading(base) == reading(bar))
    var hello = base.copy()
    hello.hello_by = Optional[StoreTime](store(8_000))
    assert_false(reading(base) == reading(hello))
    assert_true(reading(base) != reading(hello))


# Behaviour: a step is the variant it was made as, names its job and host, and equals only an equal
# step. Catches steps of two variants that compare equal.
def test_a_step_is_the_variant_it_was_made_as() raises:
    var tables = Tables()
    var job = _whole(tables, "j")
    var commit = WholeJobStep.Commit(job.id.copy(), host("a"))
    assert_true(commit.is_commit() and not commit.is_mark() and not commit.is_unmark())
    assert_true(commit == WholeJobStep.Commit(job.id.copy(), host("a")))
    assert_true(commit != WholeJobStep.Commit(job.id.copy(), host("b")))
    assert_true(commit != unmark(job.id.copy()))
    assert_true(unmark(job.id.copy()).is_unmark())
    var wait = WholeJobStep.WaitForHello(job.id.copy(), host("a"), store(9_000))
    assert_true(wait.is_wait_for_hello())
    assert_true(wait != WholeJobStep.WaitForHello(job.id.copy(), host("a"), store(9_001)))
    assert_true(WholeJobStep.Mark(_mark(job, "a")).is_mark())
    assert_equal(String(commit), "Commit(j on a)")
    assert_equal(String(unmark(job.id.copy())), "Unmark(j)")
    assert_equal(String(WholeJobStep.Mark(_mark(job, "a"))), "Mark(j on a)")
    assert_true(String(wait).startswith("WaitForHello(j on a by "))


# Behaviour: a cause is a refusal with its code or a timeout. Catches a timeout equal to a refusal.
def test_a_prepare_cause_is_a_refusal_or_a_timeout() raises:
    assert_true(PrepareCause.Timeout().is_timeout())
    assert_false(PrepareCause.Refused(RefusalReason.NotQuiet).is_timeout())
    assert_true(PrepareCause.Refused(RefusalReason.NotQuiet) == PrepareCause.Refused(RefusalReason.NotQuiet))
    assert_true(PrepareCause.Refused(RefusalReason.NotQuiet) != PrepareCause.Refused(RefusalReason.Unsupported))
    assert_true(PrepareCause.Timeout() != PrepareCause.Refused(RefusalReason.NotQuiet))


def main() raises:
    test_a_failed_prepare_counts_and_excludes_the_host_as_its_cause_says()
    test_a_failed_prepare_adds_to_the_count_and_keeps_the_stronger_bar()
    test_a_failed_prepare_that_is_not_terminal_carries_its_requeue_note()
    test_a_backoff_past_the_end_of_time_saturates()
    test_barred_hosts_are_those_barred_until_after_now_and_for_life()
    test_the_stronger_of_two_bars_stays()
    test_a_registry_exclusion_becomes_a_hard_bar()
    test_an_exclusion_and_a_bar_convert_to_each_other()
    test_bars_of_merges_the_bars_of_the_row_and_of_the_mark_by_strength()
    test_exclusions_and_bars_convert_by_host()
    test_mark_step_writes_a_mark_only_when_it_differs_from_the_stored_one()
    test_two_marks_read_alike_only_when_every_field_agrees()
    test_a_step_is_the_variant_it_was_made_as()
    test_a_prepare_cause_is_a_refusal_or_a_timeout()
    print("test_whole_jobs_prepare: PASS")
