# Ported from crates/js-sched-placer/src/jobs_retry_tests.rs (the ten tests of `placeable`).
#
# Not ported, because each places jobs through a pass of the placer (the file's `Farm`, `Sink` and
# `SchedPlacer`) and the Mojo `js_sched` has no `Scheduler`:
# a_retried_job_is_placed_only_after_its_backoff_and_its_allocation_clear,
# a_retried_job_whose_backoff_has_ended_waits_for_its_live_allocation and
# a_host_of_an_earlier_attempt_is_chosen_only_when_it_reports_start_fence.
# A Rust `matches!(placeable(..), Cow::Borrowed(_))` is `not placeable(..).changed`.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationRecord,
    Attempt,
    AttemptOutcome,
    AttemptRecord,
    Booked,
    EndReason,
    Exclusion,
    JobClass,
    JobId,
    JobRecord,
    JobSpec,
    Needs,
    NewJob,
)
from js_jobs._ordered import OrderedMap as JobsMap
from js_placer import OpenHost, placeable
from js_placer.testing import Tables, at, host, spec_of, store
from js_sched.ordered import OrderedMap
from js_state import StoreTime
from js_types import HostId, Resources, RetryPolicy
from js_types.sched import FarmTime

# The wait, in milliseconds, a retry in these tests gives the next attempt.
comptime BACKOFF_MS: UInt64 = 10_000

# When the 15-minute bar of a retry placed at store time zero ends, in milliseconds.
comptime BAR_END_MS: UInt64 = 15 * 60 * 1000

comptime GIB: UInt64 = 1 << 30


# The id `name`.
def _id(name: String) raises -> JobId:
    return JobId.parse(name)


# What one core and 1 GiB book.
def _booking() -> Booked:
    return Booked.shape(1000, GIB, 0, 0, 0)


def _names(*words: String) -> List[String]:
    var all = List[String]()
    for word in words:
        all.append(word.copy())
    return all^


# The spec of a share job that may run `max_attempts` attempts.
def _retrying(max_attempts: UInt32) raises -> JobSpec:
    var resources = Resources.new(1000, GIB, 0, None)
    var spec = spec_of(Needs.shape(resources^), 600)
    spec.retry = Optional[RetryPolicy](RetryPolicy(max_attempts, None, None))
    return spec^


# Records the queued job `name`, which may run three attempts.
def _queue(mut tables: Tables, name: String) raises -> JobRecord:
    var new = NewJob(
        id=Optional[JobId](_id(name)),
        spec=_retrying(3),
        priority=0,
        client=None,
    )
    var inserted = tables.jobs.insert_queued(new)
    return inserted.record.copy()


# The end of an attempt whose host was lost.
def _lost() -> AttemptRecord:
    return AttemptRecord(
        outcome=AttemptOutcome.HostLost,
        exit_code=None,
        reason=None,
        start_failure=None,
        start_failure_detail=None,
        usage=None,
    )


# Places the queued job `name` on `on`, ends that attempt as lost and queues the next one for
# `not_before_ms`: the job as the retry leaves it, its allocation releasing.
def _retry_on(mut tables: Tables, name: String, on: String, not_before_ms: UInt64) raises -> JobRecord:
    _ = tables.jobs.place(_id(name), host(on), _booking())
    return tables.jobs.retry_txn(_id(name), _lost(), store(not_before_ms))


# Frees the allocation of `name`, as its host's confirmation does.
def _free(mut tables: Tables, name: String) raises:
    _ = tables.jobs.free(_id(name), EndReason.HostAbsent)


# The live allocations of the tables.
def _live(tables: Tables) raises -> List[AllocationRecord]:
    return tables.jobs.live_allocations()


# The open hosts named, none of them reporting `start-fence`.
def _open_plain(names: List[String]) raises -> OrderedMap[HostId, OpenHost]:
    return _open_fenced(names, List[String]())


# The open hosts named, each of `fenced` reporting `start-fence`.
def _open_fenced(names: List[String], fenced: List[String]) raises -> OrderedMap[HostId, OpenHost]:
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        var offered = OpenHost()
        for one in fenced:
            if one == name:
                offered.start_fence = True
        open.insert(host(name), offered^)
    return open^


# What `placeable` offers of `queued`, as a list of its own.
def _offered_of(
    queued: List[JobRecord],
    live: List[AllocationRecord],
    open: OrderedMap[HostId, OpenHost],
    now: FarmTime,
) -> List[JobRecord]:
    return placeable(queued, live, open, now).jobs.copy()


def _just(job: JobRecord) -> List[JobRecord]:
    var one = List[JobRecord]()
    one.append(job.copy())
    return one^


def _same_jobs(got: List[JobRecord], want: List[JobRecord]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if not (got[i] == want[i]):
            return False
    return True


def _assert_ids(got: List[JobRecord], want: List[String], note: String = "") raises:
    assert_equal(len(got), len(want), note)
    for i in range(len(got)):
        assert_equal(got[i].id.as_str(), want[i], note)


# The bars of `got` and `want` are the same hosts with the same bars.
def _same_bars(got: JobsMap[HostId, Exclusion], want: JobsMap[HostId, Exclusion]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if not (got.key_at(i) == want.key_at(i)):
            return False
        if not (got.value_at(i) == want.value_at(i)):
            return False
    return True


def _has_bar(bars: JobsMap[HostId, Exclusion], on: HostId, want: Exclusion) -> Bool:
    var got = bars.get(on)
    return Bool(got) and got.value() == want


# The 15-minute bar the retry that ended `attempt` put on its host: from the retry, on the
# store's clock (which the fake moves on with each commit, so it is read, not assumed).
def _retry_bar(attempt: Attempt) -> Exclusion:
    return Exclusion.until(attempt.ended_at.saturating_add(BAR_END_MS * 1_000_000))


# Asserts that a job never retried passes unchanged, with no bar added, and that a pass at
# any time offers it. Catches a filter that drops or edits a first attempt.
def test_a_job_never_retried_passes_unchanged() raises:
    var tables = Tables()
    var job = _queue(tables, "fresh")
    assert_false(Bool(job.attempt.retry_not_before()))
    var open = _open_plain(_names("a"))
    var queued = _just(job)
    assert_false(
        placeable(queued, List[AllocationRecord](), open, at(0)).changed,
        "a queue with no retried job is offered as it is, not copied",
    )
    assert_true(_same_jobs(_offered_of(queued, List[AllocationRecord](), open, at(0)), _just(job)))


# Asserts that a retried job is held back until its backoff ends: at one millisecond before
# `retry_not_before` it is not offered, at that time it is, and after it too. Catches a
# comparison that is off by one at the boundary, or one that ignores the backoff.
def test_a_retried_job_passes_from_the_time_its_backoff_ends() raises:
    var tables = Tables()
    _ = _queue(tables, "r")
    var job = _retry_on(tables, "r", "a", BACKOFF_MS)
    _free(tables, "r")
    assert_equal(len(_live(tables)), 0)
    var open = _open_plain(_names("b"))
    var jobs = _just(job)
    var none = List[AllocationRecord]()
    assert_equal(len(_offered_of(jobs, none, open, at(0))), 0)
    assert_equal(len(_offered_of(jobs, none, open, at(BACKOFF_MS - 1))), 0)
    _assert_ids(_offered_of(jobs, none, open, at(BACKOFF_MS)), _names("r"), "at the instant the backoff ends")
    _assert_ids(_offered_of(jobs, none, open, at(BACKOFF_MS + 1)), _names("r"))


# Asserts that a retried job whose backoff has ended is still held back while its previous
# allocation is live (releasing, as a retry leaves it), and is offered once the allocation is
# freed, so it is not in the live list. Catches a job offered while it holds an allocation,
# which the store's placement refuses on every pass.
def test_a_retried_job_with_a_releasing_allocation_is_held_back_until_it_is_freed() raises:
    var tables = Tables()
    _ = _queue(tables, "r")
    var job = _retry_on(tables, "r", "a", 0)
    var open = _open_plain(_names("b"))
    var jobs = _just(job)
    var releasing = _live(tables)
    assert_equal(len(releasing), 1)
    assert_equal(len(_offered_of(jobs, releasing, open, at(BACKOFF_MS))), 0)
    _free(tables, "r")
    _assert_ids(_offered_of(jobs, _live(tables), open, at(BACKOFF_MS)), _names("r"))


# Asserts that a queued job whose allocation is booked is held back, and that the allocation
# of another job holds nothing back. Catches a hold keyed on anything but the job's id.
def test_a_job_with_a_booked_allocation_is_held_back_and_another_jobs_allocation_holds_nothing() raises:
    var tables = Tables()
    var job = _queue(tables, "j")
    var other = _queue(tables, "other")
    var placed = tables.jobs.place(_id("j"), host("a"), _booking())
    var booked = placed[1].copy()
    var open = _open_plain(_names("b"))
    var rows = List[AllocationRecord]()
    rows.append(booked^)
    assert_equal(len(_offered_of(_just(job), rows, open, at(0))), 0)
    assert_true(_same_jobs(_offered_of(_just(other), rows, open, at(0)), _just(other)))


# Asserts that the jobs offered keep the order they were queued in, with the held-back ones
# left out of it. Catches a pass that reorders the queue or drops a job behind a held one.
def test_the_order_of_the_queue_is_kept_around_a_held_back_job() raises:
    var tables = Tables()
    var first = _queue(tables, "first")
    _ = _queue(tables, "second")
    var third = _queue(tables, "third")
    var second = _retry_on(tables, "second", "a", BACKOFF_MS)
    _free(tables, "second")
    var open = _open_plain(_names("b"))
    var jobs = List[JobRecord]()
    jobs.append(first^)
    jobs.append(second^)
    jobs.append(third^)
    var rows = _live(tables)
    _assert_ids(_offered_of(jobs, rows, open, at(1)), _names("first", "third"))
    _assert_ids(_offered_of(jobs, rows, open, at(BACKOFF_MS)), _names("first", "second", "third"))


# Asserts that a host of an earlier attempt that is not open, or is open and does not report
# `start-fence`, is barred for life on the offered job in place of the 15-minute bar its row
# holds, and that the job it was offered from is not changed. Catches a host whose agent may
# drop the later attempt's start being left open to the job.
def test_a_host_of_an_earlier_attempt_without_start_fence_is_barred_for_life() raises:
    var tables = Tables()
    _ = _queue(tables, "r")
    var job = _retry_on(tables, "r", "a", 0)
    _free(tables, "r")
    var until = _retry_bar(job.attempt.history()[0])
    assert_true(_has_bar(job.prepare_bars, host("a"), until))
    var barred = JobsMap[HostId, Exclusion]()
    _ = barred.insert(host("a"), Exclusion.for_life())
    var opens = List[List[String]]()
    opens.append(_names())
    opens.append(_names("a"))
    opens.append(_names("a", "b"))
    for names in opens:
        var open = _open_plain(names)
        var offered = _offered_of(_just(job), List[AllocationRecord](), open, at(0))
        assert_equal(len(offered), 1)
        assert_true(_same_bars(offered[0].prepare_bars, barred), "an open set of " + String(len(names)))
    assert_true(_has_bar(job.prepare_bars, host("a"), until))


# Asserts that a host of an earlier attempt that reports `start-fence` is not barred for
# life: the job keeps the 15-minute bar its row holds on it. Catches a fence ignored, which
# would keep a job off its only capable host for ever.
def test_a_host_of_an_earlier_attempt_with_start_fence_keeps_only_its_own_bar() raises:
    var tables = Tables()
    _ = _queue(tables, "r")
    var job = _retry_on(tables, "r", "a", 0)
    _free(tables, "r")
    var open = _open_fenced(_names("a"), _names("a"))
    var offered = _offered_of(_just(job), List[AllocationRecord](), open, at(0))
    assert_true(_same_jobs(offered, _just(job)))


# Asserts that, for a job with attempts on two hosts, only the host that does not report
# `start-fence` is barred for life, the other keeps its own bar, and a bar on a host that held
# no attempt is kept as it was. Catches bars applied to every host or to the wrong ones, and
# bars of the row that the offer drops.
def test_bars_are_made_per_host_and_the_bars_of_other_hosts_are_kept() raises:
    var tables = Tables()
    _ = _queue(tables, "r")
    _ = _retry_on(tables, "r", "a", 0)
    _free(tables, "r")
    var job = _retry_on(tables, "r", "b", 0)
    _free(tables, "r")
    var tried = job.attempt.hosts()
    assert_equal(len(tried), 2)
    assert_true(tried.key_at(0) == host("a"))
    assert_true(tried.key_at(1) == host("b"))
    var elsewhere = Exclusion.until(store(5))
    _ = job.prepare_bars.insert(host("z"), elsewhere)
    var open = _open_fenced(_names("a", "b", "z"), _names("a"))
    var offered = _offered_of(_just(job), List[AllocationRecord](), open, at(0))
    var want = job.prepare_bars.copy()
    _ = want.insert(host("b"), Exclusion.for_life())
    assert_equal(len(offered), 1)
    assert_true(_same_bars(offered[0].prepare_bars, want))
    assert_true(_has_bar(want, host("z"), elsewhere))
    assert_true(_has_bar(want, host("a"), _retry_bar(job.attempt.history()[0])))


# The queued job `name` of `class_`, submitted at `at_ms` on the store's clock of `tables`.
def _classed(mut tables: Tables, name: String, class_: JobClass, at_ms: UInt64) raises -> JobRecord:
    tables.set_ms(at_ms)
    var resources = Resources.new(1000, GIB, 0, None)
    var new = NewJob(
        id=Optional[JobId](_id(name)),
        spec=spec_of(Needs.shape(resources^), 600),
        priority=0,
        client=None,
    )
    var inserted = tables.jobs.insert_queued_classed(new, class_, None)
    return inserted.record.copy()


# Asserts that a queue holding a job older than `MAX_AGE` is offered in the order at the pass's
# time, where the class decides among jobs that have all waited that long: a default-class job
# submitted at 0 is ahead of a pull-request check submitted 2000 s later while neither has
# waited an hour (the tables' order, offered as it is), and behind it once both have. Catches a
# pass that walks the tables' order whatever the jobs' age, so that a job of a lower class that
# has waited past the cap keeps a higher class's job behind it for ever.
def test_a_queue_past_the_age_cap_is_ordered_at_the_pass() raises:
    var tables = Tables()
    var plain = _classed(tables, "plain", JobClass.Default, 0)
    var check = _classed(tables, "check", JobClass.PrCheck, 2_000_000)
    var queued = List[JobRecord]()
    queued.append(plain^)
    queued.append(check^)
    var open = _open_plain(_names("a"))
    var none = List[AllocationRecord]()
    var early = at(2_500_000)
    assert_false(placeable(queued, none, open, early).changed)
    _assert_ids(_offered_of(queued, none, open, early), _names("plain", "check"))
    var late = at(10_000_000)
    _assert_ids(_offered_of(queued, none, open, late), _names("check", "plain"))


# Asserts the order a pass offers a fresh merge-queue job in among aged work, the queue holding
# a default-class job of two hours (past the cap, so the pass orders the queue at its time):
# release work that waited 31 minutes first (91 minutes of rank against the merge-queue job's
# 90); then a pull-request check of an hour, which ties with the merge-queue job at 90 and goes
# first by its earlier submit; then the merge-queue job; then a check of 59 minutes and release
# work of 29 (89 each, by submit); and the default-class job of two hours last (60, its age
# capped). Catches a pass that puts the merge-queue job behind a default job that waited past
# the cap, ahead of release work that waited the step, or ahead of a check it ties with.
def test_a_pass_offers_a_fresh_merge_queue_job_by_its_rank_among_aged_work() raises:
    var tables = Tables()
    var minute: UInt64 = 60_000
    var queued = List[JobRecord]()
    queued.append(_classed(tables, "plain", JobClass.Default, 0))
    queued.append(_classed(tables, "check-60", JobClass.PrCheck, 60 * minute))
    queued.append(_classed(tables, "check-59", JobClass.PrCheck, 61 * minute))
    queued.append(_classed(tables, "release-31", JobClass.Release, 89 * minute))
    queued.append(_classed(tables, "release-29", JobClass.Release, 91 * minute))
    queued.append(_classed(tables, "merge", JobClass.MergeQueue, 120 * minute))
    var open = _open_plain(_names("a"))
    _assert_ids(
        _offered_of(queued, List[AllocationRecord](), open, at(120 * minute)),
        _names("release-31", "check-60", "merge", "check-59", "release-29", "plain"),
    )


def main() raises:
    test_a_job_never_retried_passes_unchanged()
    test_a_retried_job_passes_from_the_time_its_backoff_ends()
    test_a_retried_job_with_a_releasing_allocation_is_held_back_until_it_is_freed()
    test_a_job_with_a_booked_allocation_is_held_back_and_another_jobs_allocation_holds_nothing()
    test_the_order_of_the_queue_is_kept_around_a_held_back_job()
    test_a_host_of_an_earlier_attempt_without_start_fence_is_barred_for_life()
    test_a_host_of_an_earlier_attempt_with_start_fence_keeps_only_its_own_bar()
    test_bars_are_made_per_host_and_the_bars_of_other_hosts_are_kept()
    test_a_queue_past_the_age_cap_is_ordered_at_the_pass()
    test_a_pass_offers_a_fresh_merge_queue_job_by_its_rank_among_aged_work()
    print("test_jobs_retry: PASS")
