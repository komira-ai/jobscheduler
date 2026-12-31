# =============================================================================
# test_walk_notes.mojo: what the last walk held and backfilled.
#
# Covers js_placer/walk_notes.mojo, the data of crates/js-sched-placer/src/last_walk.rs.
# The Rust test a_placer_that_has_not_walked_held_nothing_and_summed_no_host reads a
# `SchedPlacer` (its `last_walk` and `memory_terms`) and is not ported here; its
# `last_walk` half is test_a_placer_that_has_not_walked_held_nothing below, on the
# `Notes` the placer reads.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.testing import host
from js_placer.walk_notes import Backfilled, Hold, LastWalk, Notes
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId


def _job(name: String) raises -> JobId:
    return JobId.parse(name)


# Behaviour: notes that have seen no walk hold nothing and backfilled nothing, and equal an empty
# last walk. Catches a last walk that starts with a host held.
def test_a_placer_that_has_not_walked_held_nothing() raises:
    var notes = Notes()
    assert_true(notes.last_walk() == LastWalk())
    assert_equal(len(notes.last_walk().held), 0)
    assert_equal(len(notes.last_walk().backfilled), 0)


# Behaviour: a job placed on a host held for a job ahead of it is noted, and a placement that names no
# held host (or no job it was held for) is not. Catches a placement noted on an unheld host.
def test_a_backfilled_job_is_noted_only_with_its_held_host_and_job() raises:
    var notes = Notes()
    notes.note_backfilled(_job("b"), Optional[HostId](host("a")), Optional[JobId](_job("w")))
    notes.note_backfilled(_job("c"), Optional[HostId](), Optional[JobId]())
    notes.note_backfilled(_job("d"), Optional[HostId](host("a")), Optional[JobId]())
    notes.note_backfilled(_job("e"), Optional[HostId](), Optional[JobId](_job("w")))
    assert_equal(len(notes.walking), 1)
    assert_true(notes.walking[0] == Backfilled(_job("b"), host("a"), _job("w")))
    assert_equal(len(notes.last_walk().backfilled), 0)


# Behaviour: the end of a walk makes it the last walk: each held host with the job it is held for
# and its start, and the jobs backfilled since the last end, in the order placed; a host held
# whose holder is not given is left out, and the next walk starts with nothing backfilled. Catches a
# backfill carried into the next walk, and a start given to the wrong host.
def test_the_end_of_a_walk_becomes_the_last_walk_and_clears_the_jobs_walking() raises:
    var notes = Notes()
    notes.note_backfilled(_job("b"), Optional[HostId](host("a")), Optional[JobId](_job("w")))
    notes.note_backfilled(_job("c"), Optional[HostId](host("x")), Optional[JobId](_job("v")))
    var held = OrderedMap[HostId, UInt64]()
    held.insert(host("a"), 40_000)
    held.insert(host("x"), 90_000)
    held.insert(host("y"), 5)
    var holders = OrderedMap[HostId, JobId]()
    holders.insert(host("a"), _job("w"))
    holders.insert(host("x"), _job("v"))
    notes.note_walk_end(held, holders)
    var last = notes.last_walk()
    assert_equal(len(last.held), 2)
    assert_true(last.held.get(host("a")).value() == Hold(_job("w"), 40_000))
    assert_true(last.held.get(host("x")).value() == Hold(_job("v"), 90_000))
    assert_false(Bool(last.held.get(host("y"))))
    assert_equal(len(last.backfilled), 2)
    assert_true(last.backfilled[0] == Backfilled(_job("b"), host("a"), _job("w")))
    assert_true(last.backfilled[1] == Backfilled(_job("c"), host("x"), _job("v")))
    assert_equal(len(notes.walking), 0)
    notes.note_walk_end(OrderedMap[HostId, UInt64](), OrderedMap[HostId, JobId]())
    assert_true(notes.last_walk() == LastWalk())


# Behaviour: two last walks are equal only when every held host and every backfilled job agree.
# Catches an equality that ignores the start or the job a host is held for.
def test_two_last_walks_are_equal_only_when_every_field_agrees() raises:
    var a = LastWalk()
    var b = LastWalk()
    assert_true(a == b)
    a.held.insert(host("a"), Hold(_job("w"), 1))
    assert_true(a != b)
    b.held.insert(host("a"), Hold(_job("w"), 2))
    assert_true(a != b)
    b.held.insert(host("a"), Hold(_job("w"), 1))
    assert_true(a == b)
    a.backfilled.append(Backfilled(_job("b"), host("a"), _job("w")))
    assert_true(a != b)
    b.backfilled.append(Backfilled(_job("b"), host("a"), _job("z")))
    assert_true(a != b)
    assert_equal(String(Hold(_job("w"), 1)), "Hold { job: w, start_ms: 1 }")
    assert_equal(String(Backfilled(_job("b"), host("a"), _job("w"))), "Backfilled { job: b, host: a, held_for: w }")


def main() raises:
    test_a_placer_that_has_not_walked_held_nothing()
    test_a_backfilled_job_is_noted_only_with_its_held_host_and_job()
    test_the_end_of_a_walk_becomes_the_last_walk_and_clears_the_jobs_walking()
    test_two_last_walks_are_equal_only_when_every_field_agrees()
    print("test_walk_notes: PASS")
