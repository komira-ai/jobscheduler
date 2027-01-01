# =============================================================================
# test_walk_end.mojo: where the last walk ended and when a pass resumes it.
#
# Covers js_placer/walk_end.mojo, the data of crates/js-sched-placer/src/jobs_resume.rs
# (`WalkEnd`, `Resume`). The Rust tests of jobs_resume_tests.rs place jobs through a
# `SchedPlacer` and are not ported here. The walker is any value: the tests use a
# `JobId` for it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobRecord, Needs
from js_placer import OpenHost
from js_placer.testing import Tables, at, host, spec_of
from js_placer.walk_end import Matched, Resume, WINDOW_MS, WalkEnd
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId, Resources


def _job(name: String) raises -> JobId:
    return JobId.parse(name)


def _hosts(*names: String) raises -> List[HostId]:
    var out = List[HostId]()
    for name in names:
        out.append(host(name))
    return out^


# A queued job `name` that books a share of a host (one core, 1 GiB) or the whole host.
def _queued(tables: Tables, name: String, whole: Bool) raises -> JobRecord:
    if whole:
        return tables.submit_with(name, spec_of(Needs.whole_host(), 600))
    return tables.submit_with(name, spec_of(Needs.shape(_shape()), 600))


def _shape() raises -> Resources:
    return Resources.new(1000, 1 << 30, 0, Optional[String]())


def _open(*names: String) raises -> OrderedMap[HostId, OpenHost]:
    var out = OrderedMap[HostId, OpenHost]()
    for name in names:
        out.insert(host(name), OpenHost())
    return out^


# Behaviour: a walk of no job yet has every host open once, none held and no waiter, and began at
# the time it was made. Catches a host missing from the open set, one listed twice, and a
# held host at the start.
def test_a_walk_of_no_job_yet_holds_nothing() raises:
    var end = WalkEnd[JobId].start(_hosts("b", "a", "b"), at(7_000))
    assert_equal(len(end.open), 2)
    assert_equal(end.open[0], host("a"))
    assert_equal(end.open[1], host("b"))
    assert_equal(len(end.held), 0)
    assert_equal(len(end.waiters), 0)
    assert_equal(len(end.holders), 0)
    assert_equal(end.began().as_millis(), UInt64(7_000))


# Behaviour: a walk is within the window of the walk of the whole queue for less than
# `WINDOW_MS` after it, and not at or past it; a time before it is within. Catches an edge off by one
# and a subtraction that wraps for an earlier time.
def test_a_walk_resumes_only_within_the_window() raises:
    var end = WalkEnd[JobId].start(_hosts("a"), at(10_000))
    assert_true(end.within_window(at(10_000)))
    assert_true(end.within_window(at(10_000 + WINDOW_MS - 1)))
    assert_false(end.within_window(at(10_000 + WINDOW_MS)))
    assert_true(end.within_window(at(1)))


# Behaviour: the end of a walk keeps the jobs that waited, each as the walk offered it with when it
# ends, renumbered from zero, and the holders of the hosts still held; a holder of a host no longer
# held is let go. Catches a waiter kept under another job's end and a holder kept for a host that is
# not held.
def test_the_end_of_a_walk_keeps_its_waiters_and_the_holders_of_held_hosts() raises:
    var walkers = List[JobId]()
    walkers.append(_job("w0"))
    walkers.append(_job("w1"))
    walkers.append(_job("w2"))
    var ends = List[Optional[UInt64]]()
    ends.append(Optional[UInt64](10))
    ends.append(Optional[UInt64]())
    ends.append(Optional[UInt64](30))
    var waited = List[Int]()
    waited.append(2)
    waited.append(0)
    var held = OrderedMap[HostId, UInt64]()
    held.insert(host("a"), 500)
    var holders = OrderedMap[HostId, JobId]()
    holders.insert(host("a"), _job("w2"))
    holders.insert(host("b"), _job("w0"))
    var end = WalkEnd[JobId].of(at(1_000), _hosts("c"), held, waited, walkers, ends, holders)
    assert_equal(len(end.waiters), 2)
    assert_equal(end.waiters[0].walker, _job("w2"))
    assert_equal(end.waiters[0].end.value(), UInt64(30))
    assert_equal(end.waiters[1].walker, _job("w0"))
    assert_equal(end.waiters[1].end.value(), UInt64(10))
    assert_equal(len(end.waited), 2)
    assert_equal(end.waited[0], 0)
    assert_equal(end.waited[1], 1)
    assert_equal(len(end.holders), 1)
    assert_equal(end.holders.get(host("a")).value(), _job("w2"))
    assert_equal(end.held.get(host("a")).value(), UInt64(500))
    assert_equal(end.began().as_millis(), UInt64(1_000))


# Behaviour: a walk of the jobs behind goes on from the waiters first, offered no host, then the new
# jobs with their hosts and ends, indexed after the waiters. Catches a waiter offered a host and
# new jobs numbered from zero.
def test_a_walk_of_the_jobs_behind_goes_on_after_the_waiters() raises:
    var walkers = List[JobId]()
    walkers.append(_job("w0"))
    var ends = List[Optional[UInt64]]()
    ends.append(Optional[UInt64](10))
    var waited = List[Int]()
    waited.append(0)
    var held = OrderedMap[HostId, UInt64]()
    held.insert(host("a"), 500)
    var holders = OrderedMap[HostId, JobId]()
    holders.insert(host("a"), _job("w0"))
    var end = WalkEnd[JobId].of(at(1_000), _hosts("b"), held, waited, walkers, ends, holders)
    var new_walkers = List[JobId]()
    new_walkers.append(_job("n0"))
    new_walkers.append(_job("n1"))
    var usable = List[List[HostId]]()
    usable.append(_hosts("a", "b"))
    usable.append(_hosts("b"))
    var new_ends = List[Optional[UInt64]]()
    new_ends.append(Optional[UInt64](7))
    new_ends.append(Optional[UInt64]())
    var behind = end^.behind(new_walkers^, usable^, new_ends^)
    assert_equal(len(behind.walkers), 3)
    assert_equal(behind.walkers[0], _job("w0"))
    assert_equal(behind.walkers[2], _job("n1"))
    assert_equal(len(behind.usable[0]), 0)
    assert_equal(len(behind.usable[1]), 2)
    assert_equal(len(behind.usable[2]), 1)
    assert_equal(behind.ends[0].value(), UInt64(10))
    assert_equal(behind.ends[1].value(), UInt64(7))
    assert_false(Bool(behind.ends[2]))
    assert_equal(behind.open[0], host("b"))
    assert_equal(behind.held.get(host("a")).value(), UInt64(500))
    assert_equal(behind.waited[0], 0)
    assert_equal(behind.holders.get(host("a")).value(), _job("w0"))


# A resume of the queue `ready` on the hosts `open`, whose walk of the whole queue ran at 1000 ms.
def _resume(ready: List[JobRecord], open: OrderedMap[HostId, OpenHost]) -> Resume[JobId]:
    return Resume[JobId](ready, open, WalkEnd[JobId].start(List[HostId](), at(1_000)))


# Behaviour: a walk resumes when the jobs it was given are the first of the queue now, in order, on the
# same hosts, within the window, and every job behind them books a share; it answers how many were
# walked. Catches a prefix not compared, a reordered queue taken for the same and a whole-host job
# behind taken for a share.
def test_a_walk_resumes_when_the_jobs_it_was_given_are_still_the_first() raises:
    var tables = Tables()
    var first = _queued(tables, "j1", False)
    var second = _queued(tables, "j2", False)
    var third = _queued(tables, "j3", False)
    var given = List[JobRecord]()
    given.append(first.copy())
    given.append(second.copy())
    var now = List[JobRecord]()
    now.append(first.copy())
    now.append(second.copy())
    now.append(third.copy())
    var matched = _resume(given, _open("a")).matching(_open("a"), at(1_500), now)
    assert_true(Bool(matched))
    assert_equal(matched.value().ahead, 2)
    var same = _resume(given, _open("a")).matching(_open("a"), at(1_500), given)
    assert_equal(same.value().ahead, 2)
    var reordered = List[JobRecord]()
    reordered.append(second.copy())
    reordered.append(first.copy())
    reordered.append(third.copy())
    assert_false(Bool(_resume(given, _open("a")).matching(_open("a"), at(1_500), reordered)))
    var shorter = List[JobRecord]()
    shorter.append(first.copy())
    assert_false(Bool(_resume(given, _open("a")).matching(_open("a"), at(1_500), shorter)))


# Behaviour: a walk does not resume for a whole-host job behind the jobs it was given, for other hosts
# offered, for another offer on the same host, or past the window. Catches each condition left out.
def test_a_walk_does_not_resume_when_anything_it_was_walked_on_changed() raises:
    var tables = Tables()
    var first = _queued(tables, "j1", False)
    var whole = _queued(tables, "j2", True)
    var given = List[JobRecord]()
    given.append(first.copy())
    var now = List[JobRecord]()
    now.append(first.copy())
    now.append(whole.copy())
    assert_false(Bool(_resume(given, _open("a")).matching(_open("a"), at(1_500), now)))
    var shares = List[JobRecord]()
    shares.append(first.copy())
    assert_true(Bool(_resume(given, _open("a")).matching(_open("a"), at(1_500), shares)))
    assert_false(Bool(_resume(given, _open("a")).matching(_open("a", "b"), at(1_500), shares)))
    var other = _open("a")
    other.value_mut(0).host_jobs = True
    assert_false(Bool(_resume(given, _open("a")).matching(other, at(1_500), shares)))
    assert_false(Bool(_resume(given, _open("a")).matching(_open("a"), at(1_000 + WINDOW_MS), shares)))


def main() raises:
    test_a_walk_of_no_job_yet_holds_nothing()
    test_a_walk_resumes_only_within_the_window()
    test_the_end_of_a_walk_keeps_its_waiters_and_the_holders_of_held_hosts()
    test_a_walk_of_the_jobs_behind_goes_on_after_the_waiters()
    test_a_walk_resumes_when_the_jobs_it_was_given_are_still_the_first()
    test_a_walk_does_not_resume_when_anything_it_was_walked_on_changed()
    print("test_walk_end: PASS")
