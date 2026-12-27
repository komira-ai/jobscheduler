# =============================================================================
# test_class.mojo: a job's priority class: its names, its row byte, and how
# class and age order the queue.
#
# The ported tests of crates/js-jobs/src/class_tests.rs, under their Rust
# names. Differences from the Rust code: an `Ordering` is -1, 0 or 1 (`Less`,
# `Equal`, `Greater`); a span is nanoseconds, so `rank_at` is compared with
# `secs_ns(...)`; the `Debug` text of a class is `String(class)`; `queue_key`
# and `rank_at` are functions of the record. The last test builds each job
# of its sweep once and reuses it, which does not change what it orders.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId, JobId

from js_jobs._ordered import OrderedMap
from js_jobs._time import secs_ns
from js_jobs.attempt import AttemptTrail
from js_jobs.class_ import (
    CLASS_STEP_NS,
    JobClass,
    MAX_AGE_NS,
    job_classes,
)
from js_jobs.codec.core import Carried
from js_jobs.codec.fixtures import full_spec
from js_jobs.ids import ClientName
from js_jobs.queue import QueueTrail
from js_jobs.queue_key import queue_key, queue_order_at, rank_at
from js_jobs.record_rows import JobRecord
from js_jobs.result import JobResult
from js_jobs.states import Exclusion, JobState, LostCause
from js_jobs.store.queue import queue_order


def at(secs: UInt64) -> StoreTime:
    """The time `secs` seconds after the store clock's origin."""
    return StoreTime(secs_ns(secs))


def job(id: String, class_: JobClass, secs: UInt64) raises -> JobRecord:
    """A queued job `id` of `class_` and priority 0 submitted at `secs`
    seconds."""
    return JobRecord(
        id=JobId.parse(id),
        spec=full_spec(),
        priority=Int32(0),
        state=JobState.Queued,
        submitted_at=at(secs),
        placed_at=Optional[StoreTime](),
        started_at=Optional[StoreTime](),
        ended_at=Optional[StoreTime](),
        host=Optional[HostId](),
        cancel_requested=False,
        cancel_requested_at=Optional[StoreTime](),
        result=Optional[JobResult](),
        start_failure_detail=Optional[String](),
        lost_cause=Optional[LostCause](),
        retention_ends=Optional[StoreTime](),
        deadline_floor=Optional[StoreTime](),
        client=Optional[ClientName](),
        failed_prepares=UInt32(0),
        prepare_bars=OrderedMap[HostId, Exclusion](),
        held_refusals=List[HostId](),
        capacity_refusals=List[HostId](),
        input_refusals=List[HostId](),
        queue=QueueTrail(),
        attempt=AttemptTrail(),
        retry_memory_bytes=Optional[UInt64](),
        class_=class_,
        carried=Carried(),
    )


def _cmp(a: UInt64, b: UInt64) -> Int:
    if a < b:
        return -1
    if a > b:
        return 1
    return 0


def test_each_class_is_named_as_the_configuration_names_it() raises:
    """Each class has its configuration name, parses back from it, and no other
    text parses.
    Catches a class written or read under another name, a name that parses to
    the wrong class, and a text no class has read as one."""
    var want: List[String] = [
        "default",
        "pr-check",
        "target",
        "release",
        "merge-queue",
    ]
    var all = job_classes()
    assert_equal(len(all), 5)
    for i in range(5):
        assert_equal(all[i].as_str(), want[i])
        var parsed = JobClass.parse(all[i].as_str())
        assert_true(Bool(parsed) and parsed.value() == all[i])
    var others: List[String] = [
        "",
        "Release",
        "pr_check",
        "Target",
        "batch",
        "merge_queue",
        "MergeQueue",
        "merge-queue ",
    ]
    for i in range(len(others)):
        assert_true(not Bool(JobClass.parse(others[i])), others[i])
    assert_true(JobClass() == JobClass.Default)
    assert_equal(String(JobClass.PrCheck), String("PrCheck"))
    assert_equal(String(JobClass.MergeQueue), String("MergeQueue"))


def test_each_class_has_a_byte_of_its_own() raises:
    """Each class has its row byte (0, 1, 3, 2, 4 in the order of the type), a
    byte reads back as its class, and a byte no class has reads as none.
    Catches two classes sharing a byte, a byte that reads as another class, and
    a byte no class has read as one."""
    var all = job_classes()
    var codes: List[UInt8] = [0, 1, 3, 2, 4]
    for i in range(5):
        assert_equal(all[i].code(), codes[i])
        var back = JobClass.of_code(all[i].code())
        assert_true(Bool(back) and back.value() == all[i])
    assert_true(JobClass.of_code(3).value() == JobClass.Target)
    assert_true(JobClass.of_code(4).value() == JobClass.MergeQueue)
    assert_true(not Bool(JobClass.of_code(5)))
    assert_true(not Bool(JobClass.of_code(UInt8.MAX)))
    # The type orders by the declaration, not by the byte.
    assert_true(JobClass.Target < JobClass.Release)
    assert_true(JobClass.Default < JobClass.PrCheck)


def test_a_target_job_ranks_as_a_pull_request_check_does() raises:
    """A target job and a check job submitted together are in submit order, and
    a release job is a step ahead of either.
    Catches the target class ranked as the default (no step), as release (two
    steps), or ordered by the order the type has instead of by rank."""
    assert_equal(JobClass.Target.as_str(), String("target"))
    var check = job("m-check", JobClass.PrCheck, 1_000)
    var target = job("m-target", JobClass.Target, 1_000)
    assert_true(queue_key(check) == queue_key(target))
    assert_true(queue_key(target) == at(4_600))
    assert_equal(rank_at(target, at(600)), rank_at(check, at(600)))
    assert_equal(rank_at(target, at(1_600)), secs_ns(2_400))
    assert_equal(queue_order(check, target), -1, "by id")
    assert_equal(queue_order(target, check), 1, "by id")
    var sooner = job("z-target", JobClass.Target, 999)
    assert_equal(queue_order(sooner, check), -1, "by submit")
    var later = job("m-later", JobClass.Target, 5_000)
    var plain = job("a-plain", JobClass.Default, 3_199)
    assert_equal(queue_order(plain, later), -1)
    var plain_late = job("a-plain", JobClass.Default, 3_201)
    assert_equal(queue_order(later, plain_late), -1)
    var release = job("a-release", JobClass.Release, 2_799)
    assert_equal(queue_order(release, target), -1)
    var release_late = job("a-release", JobClass.Release, 2_801)
    assert_equal(queue_order(target, release_late), -1)


def test_a_class_goes_ahead_of_the_class_below_by_one_step_of_age_and_no_more() raises:
    """A class goes ahead of the class below only when submitted less than one
    step of age later, and is behind it when submitted more than a step later.
    Catches a class that does not move a job ahead (release behind an older
    pull-request check of less than a step), a class that moves it ahead for
    ever (an old check must outrank new release work once it has waited a step
    longer), a step of another size, and a tie not broken by the submit."""
    assert_equal(CLASS_STEP_NS, secs_ns(1_800))
    var check = job("z-check", JobClass.PrCheck, 1_000)
    var release_soon = job("a-release", JobClass.Release, 2_799)
    assert_equal(queue_order(release_soon, check), -1)
    var release_late = job("a-release", JobClass.Release, 2_801)
    assert_equal(queue_order(check, release_late), -1)
    var release_even = job("a-release", JobClass.Release, 2_800)
    assert_equal(queue_order(check, release_even), -1, "by submit")
    var plain = job("z-plain", JobClass.Default, 1_000)
    var release_two = job("a-release", JobClass.Release, 4_599)
    assert_equal(queue_order(release_two, plain), -1)
    var release_past = job("a-release", JobClass.Release, 4_601)
    assert_equal(queue_order(plain, release_past), -1)
    var older = job("z-old", JobClass.Release, 900)
    assert_equal(queue_order(older, release_soon), -1, "submit order")


def test_the_queue_key_is_the_submit_plus_a_step_per_class_below_merge_queue() raises:
    """The key is the submit plus a step for each class below merge-queue, and a
    higher priority goes first whatever the keys.
    Catches a key that does not count the class (every class at its submit),
    counts it the wrong way, or loses it near the clock's origin (a key taken off
    the submit would saturate at zero)."""
    assert_true(queue_key(job("m", JobClass.MergeQueue, 0)) == at(0))
    assert_true(queue_key(job("r", JobClass.Release, 0)) == at(1_800))
    assert_true(queue_key(job("p", JobClass.PrCheck, 0)) == at(3_600))
    assert_true(queue_key(job("t", JobClass.Target, 0)) == at(3_600))
    assert_true(queue_key(job("d", JobClass.Default, 0)) == at(5_400))
    assert_true(queue_key(job("d", JobClass.Default, 50)) == at(5_450))
    var higher = job("z", JobClass.Default, 5_000)
    higher.priority = Int32(1)
    var release = job("a", JobClass.Release, 0)
    assert_equal(queue_order(higher, release), -1, "priority first")


def test_the_rank_counts_the_age_up_to_an_hour_and_orders_the_queue_at_a_time() raises:
    """The rank counts the age up to an hour and the order at a time agrees with
    the tables' order while no job is past the cap: Slurm's `PriorityMaxAge`.
    Catches an age that is not capped (a job's rank growing past an hour of
    waiting), a cap of another size, a class not counted in the rank, and an
    order at a time that disagrees with the tables' order."""
    assert_equal(MAX_AGE_NS, secs_ns(3_600))
    var check = job("z-check", JobClass.PrCheck, 0)
    assert_equal(rank_at(check, at(0)), secs_ns(1_800))
    assert_equal(rank_at(check, at(600)), secs_ns(2_400))
    assert_equal(rank_at(check, at(3_600)), secs_ns(5_400))
    assert_equal(rank_at(check, at(90_000)), secs_ns(5_400), "capped")
    var release = job("a-release", JobClass.Release, 0)
    assert_equal(rank_at(release, at(90_000)), secs_ns(7_200))
    # Below the cap, the order at any time is the tables' order.
    var plain = job("a-plain", JobClass.Default, 0)
    var later_check = job("z-check", JobClass.PrCheck, 2_000)
    var nows: List[UInt64] = [2_000, 2_500, 3_600]
    for i in range(len(nows)):
        var ordered = queue_order_at(plain, later_check, at(nows[i]))
        assert_equal(ordered, queue_order(plain, later_check), String(nows[i]))
        assert_equal(ordered, -1, String(nows[i]))
    # Past it, both have waited the hour and the class decides.
    assert_equal(queue_order_at(later_check, plain, at(10_000)), -1)
    var twin = job("z-twin", JobClass.PrCheck, 2_000)
    assert_equal(queue_order_at(later_check, twin, at(10_000)), -1, "by id")
    var sooner = job("z-sooner", JobClass.PrCheck, 1_000)
    assert_equal(queue_order_at(sooner, twin, at(10_000)), -1, "by submit")
    var higher = plain.copy()
    higher.priority = Int32(1)
    assert_equal(queue_order_at(higher, release, at(90_000)), -1)
    assert_equal(queue_order_at(release, release, at(90_000)), 0)


# The time the merge-queue tests below look at the queue: a fresh merge-queue
# job is submitted then, and each other job `age` seconds before it.
comptime NOW: UInt64 = 20_000


def merge_queue() raises -> JobRecord:
    """A fresh merge-queue job, submitted at `NOW`, whose id sorts after every
    other job's here, so an order that falls through to the id would put it
    last."""
    return job("z-merge", JobClass.MergeQueue, NOW)


def aged(class_: JobClass, age: UInt64) raises -> JobRecord:
    """A job of `class_` that has waited `age` seconds at `NOW`, whose id sorts
    before the merge-queue job's."""
    return job("a-aged", class_, NOW - age)


def ahead_in_both(first: JobRecord, second: JobRecord, what: String) raises:
    """Asserts that `first` goes ahead of `second` in the tables' order and in
    the order at `NOW`, and that the two orders agree, both ways round."""
    assert_equal(queue_order(first, second), -1, what)
    assert_equal(queue_order(second, first), 1, what)
    assert_equal(queue_order_at(first, second, at(NOW)), -1, what + ": at")
    assert_equal(queue_order_at(second, first, at(NOW)), 1, what + ": at")


def test_a_fresh_merge_queue_job_goes_ahead_of_every_default_job() raises:
    """A fresh merge-queue job goes ahead of every default job, also one aged
    past the cap at a pass's time.
    Catches the merge-queue class ranked at or below release (a default job that
    waited long enough would then pass it, or a release job submitted with it
    would), a class with no step over the default, and a fresh merge-queue job
    that a default job aged past the cap still passes: three steps over the
    default is 90 minutes, and a default job counts at most 60."""
    var fresh = merge_queue()
    assert_equal(rank_at(fresh, at(NOW)), secs_ns(5_400))
    var ages: List[UInt64] = [0, 1_800, 3_540]
    for i in range(len(ages)):
        ahead_in_both(
            fresh,
            aged(JobClass.Default, ages[i]),
            "default aged " + String(ages[i]),
        )
    # Two hours is past the cap: only the order at a time counts the age as the
    # placer does.
    var old = aged(JobClass.Default, 7_200)
    assert_equal(rank_at(old, at(NOW)), MAX_AGE_NS)
    assert_equal(queue_order_at(fresh, old, at(NOW)), -1)
    assert_equal(queue_order_at(old, fresh, at(NOW)), 1)


def test_a_fresh_merge_queue_job_goes_ahead_of_a_check_under_an_hour_and_ties_with_one_of_an_hour() raises:
    """A fresh merge-queue job goes ahead of a check or target job that waited
    under an hour, and ties with a check of an hour.
    Catches a fresh merge-queue job behind a pull-request check or target job
    that waited under an hour (merge-queue at one step over pr-check instead of
    two), and a check of an hour that does not tie with it at 90 minutes (and
    then go first by its earlier submit, whatever the ids say)."""
    var fresh = merge_queue()
    var classes: List[JobClass] = [JobClass.PrCheck, JobClass.Target]
    var ages: List[UInt64] = [0, 3_540]
    for c in range(len(classes)):
        for a in range(len(ages)):
            ahead_in_both(
                fresh,
                aged(classes[c], ages[a]),
                String(classes[c]) + " aged " + String(ages[a]),
            )
    var hour = aged(JobClass.PrCheck, 3_600)
    assert_true(queue_key(hour) == queue_key(fresh), "a tie in the tables")
    assert_equal(
        rank_at(hour, at(NOW)), rank_at(fresh, at(NOW)), "a tie at a time"
    )
    ahead_in_both(hour, fresh, "a check of an hour, by its earlier submit")
    # Past the hour the check's age is capped: still a tie at a time, still the
    # earlier submit.
    var longer = aged(JobClass.PrCheck, 9_000)
    assert_equal(rank_at(longer, at(NOW)), rank_at(fresh, at(NOW)))
    assert_equal(queue_order_at(longer, fresh, at(NOW)), -1)
    assert_equal(queue_order(longer, fresh), -1)


def test_release_work_that_waited_over_half_an_hour_goes_ahead_of_a_fresh_merge_queue_job() raises:
    """Release work that waited over half an hour goes ahead of a fresh
    merge-queue job; younger release work does not.
    Catches release work waiting for ever behind merge-queue work (merge-queue
    ranked more than one step over release), and release work going ahead of a
    fresh merge-queue job without having waited the step (merge-queue ranked at
    release's rank or below)."""
    var fresh = merge_queue()
    ahead_in_both(
        aged(JobClass.Release, 1_860), fresh, "release aged 31 minutes"
    )
    ahead_in_both(
        fresh, aged(JobClass.Release, 1_740), "release aged 29 minutes"
    )
    ahead_in_both(
        fresh, aged(JobClass.Release, 0), "release submitted with it"
    )
    var even = aged(JobClass.Release, 1_800)
    assert_true(queue_key(even) == queue_key(fresh))
    ahead_in_both(
        even, fresh, "release aged 30 minutes, by its earlier submit"
    )


def key_before_merge_queue(class_: JobClass, submit: UInt64) -> UInt64:
    """The key the queue ordered a job of one of the four classes before
    merge-queue by: its submit plus a step for each class below release."""
    var below = UInt64(0)
    if class_ == JobClass.Release:
        below = 0
    elif class_ == JobClass.PrCheck or class_ == JobClass.Target:
        below = 1
    else:
        below = 2
    return submit + 1_800 * below


def test_the_queue_key_never_underflows_and_keeps_the_order_of_the_four_older_classes() raises:
    """The key of every class is at or after its submit and at most three steps
    after it; and of every two jobs of the four classes there were before
    merge-queue, submitted up to two hours apart, the one first before is first
    now, in the tables and at a time below the cap.
    Catches a key that underflows for a class (the key of every class at the
    clock's origin is computed, which a subtraction below zero would break), a
    key that runs backwards from the submit, and a change in the order of the
    four classes that were there before merge-queue."""
    var all = job_classes()
    var submits_edge: List[UInt64] = [0, 1, 1_799, 1_800, 86_400]
    for c in range(len(all)):
        for s in range(len(submits_edge)):
            var key = queue_key(job("k", all[c], submits_edge[s]))
            var what = String(all[c]) + " at " + String(submits_edge[s])
            assert_true(key >= at(submits_edge[s]), what)
            assert_true(key <= at(submits_edge[s] + 3 * 1_800), what)
    var older: List[JobClass] = [
        JobClass.Default,
        JobClass.PrCheck,
        JobClass.Target,
        JobClass.Release,
    ]
    var submits = List[UInt64]()
    for step in range(25):
        submits.append(UInt64(step) * 300)
    # The jobs of the sweep, built once: `a_jobs[c * 25 + s]` is of class `c`
    # submitted at `submits[s]`.
    var a_jobs = List[JobRecord]()
    var b_jobs = List[JobRecord]()
    for c in range(len(older)):
        for s in range(len(submits)):
            a_jobs.append(job("a-one", older[c], submits[s]))
            b_jobs.append(job("b-two", older[c], submits[s]))
    for ac in range(len(older)):
        for bc in range(len(older)):
            for sa in range(len(submits)):
                for sb in range(len(submits)):
                    var a_at = submits[sa]
                    var b_at = submits[sb]
                    ref a = a_jobs[ac * 25 + sa]
                    ref b = b_jobs[bc * 25 + sb]
                    var before = _cmp(
                        key_before_merge_queue(older[ac], a_at),
                        key_before_merge_queue(older[bc], b_at),
                    )
                    if before == 0:
                        before = _cmp(a_at, b_at)
                    if before == 0:
                        before = -1
                    var what = (
                        String(older[ac])
                        + " at "
                        + String(a_at)
                        + ", "
                        + String(older[bc])
                        + " at "
                        + String(b_at)
                    )
                    assert_equal(queue_order(a, b), before, what)
                    # At a time when neither has waited past the cap, the order
                    # at a time is it too.
                    var apart = a_at - b_at if a_at > b_at else b_at - a_at
                    if apart <= 3_600:
                        var now = at(a_at if a_at > b_at else b_at)
                        assert_equal(
                            queue_order_at(a, b, now), before, what + ": at"
                        )


def main() raises:
    test_each_class_is_named_as_the_configuration_names_it()
    test_each_class_has_a_byte_of_its_own()
    test_a_target_job_ranks_as_a_pull_request_check_does()
    test_a_class_goes_ahead_of_the_class_below_by_one_step_of_age_and_no_more()
    test_the_queue_key_is_the_submit_plus_a_step_per_class_below_merge_queue()
    test_the_rank_counts_the_age_up_to_an_hour_and_orders_the_queue_at_a_time()
    test_a_fresh_merge_queue_job_goes_ahead_of_every_default_job()
    test_a_fresh_merge_queue_job_goes_ahead_of_a_check_under_an_hour_and_ties_with_one_of_an_hour()
    test_release_work_that_waited_over_half_an_hour_goes_ahead_of_a_fresh_merge_queue_job()
    test_the_queue_key_never_underflows_and_keeps_the_order_of_the_four_older_classes()
    print("test_class: PASS")
