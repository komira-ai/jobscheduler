# =============================================================================
# test_sizes_profile_named.mojo: the classes in use (a job queued, placed or
# running names them, `Classes.name`): they are never evicted at the budget,
# never released, and kept when they alone are over the budget, which is counted
# and logged once for each crossing.
#
# Ported from crates/js-sched-placer/src/sizes_profile_named_tests.rs
# All six tests of that file are here, and one more, the last, for the
# difference below that the sizes pass their log to their classes.
#
# Differences from the Rust code:
#   - `classes.keys()` answers a list, `classes.get` a copy, and `classes.bytes()`
#     is `byte_count()`.
#   - `retain_named` takes the list of the jobs to keep where Rust takes a
#     closure: `|job| job.to_string() == "j2"` is `[j2]`, `|_| false` is `[]`, and
#     `|job| job.to_string() != "j3"` is the jobs but `j3`.
#   - The `WARN` line of a crossing of the budget is said through the `PlaceLog`
#     in the field `log` of `Classes` (silent until a caller sets it), where Rust
#     writes it to the `tracing` subscriber; the test reads it from the capturing
#     log it sets there. The line has no target in the text.
#   - The last test, which Rust has no counterpart of, reads the same line from
#     the log of a `JobSizes` whose profiles are named by `name_in_use`: the
#     sizes hand their log to the profiles they keep.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.log import PlaceLog
from js_placer.sizes_base import key_of
from js_placer.sizes_budget_on import name_in_use, profile_memory, set_profile_budget
from js_placer.sizes_class import ClassProfile, Curves
from js_placer.sizes_profile_bound import Classes, MILLIS_PER_DAY, ProfileBudget, class_bytes
from js_placer.testing import Tables
from js_placer.testing_curves import queued_of
from js_placer.testing_profile import sizes_with
from js_sizing import Basis, Cfg, Instance, Key, PlatformClass, Shape
from js_types import JobId

# The farm time the tests release at: day 20,000 since the epoch.
comptime NOW_MS: UInt64 = 20_000 * MILLIS_PER_DAY


# The key of the class of hash `n`.
def _key(n: UInt64) -> Key:
    return Key(
        Instance("kbf"),
        PlatformClass("linux/x86_64"),
        Basis.Cgroup,
        Shape(n),
        Optional[Cfg](),
    )


# A class that has learned nothing and whose last run ended at `ended_ms`.
def _ended(ended_ms: UInt64) -> ClassProfile:
    var class_ = ClassProfile.new()
    class_.last_ended_ms = ended_ms
    return class_^


# The bytes a class of no run holds (every key of `_key` holds as many).
def _one() -> Int:
    return class_bytes(_key(0), _ended(0))


# The budget of a server whose memory limit gives `bytes` to the profiles, keeping the classes
# whose last run ended within `keep_days` days.
def _budget_of(bytes: Int, keep_days: UInt64) -> ProfileBudget:
    return ProfileBudget.of_memory_limit(UInt64(bytes) * 4, keep_days)


# The job of the name `name`.
def _job(name: String) raises -> JobId:
    return JobId.parse(name)


def _jobs(*names: String) raises -> List[JobId]:
    var out = List[JobId]()
    for i in range(len(names)):
        out.append(_job(names[i]))
    return out^


def _keys(*hashes: UInt64) -> List[Key]:
    var out = List[Key]()
    for i in range(len(hashes)):
        out.append(_key(hashes[i]))
    return out^


# The hashes of the classes `classes` holds, in key order.
def _held(classes: Classes) -> List[UInt64]:
    var out = List[UInt64]()
    var keys = classes.keys()
    for i in range(len(keys)):
        out.append(keys[i].shape().value)
    return out^


def _assert_held(classes: Classes, *want: UInt64) raises:
    var held = _held(classes)
    assert_equal(len(held), len(want))
    for i in range(len(want)):
        assert_equal(held[i], want[i])


def _assert_held_at(classes: Classes, label: String, *want: UInt64) raises:
    var held = _held(classes)
    assert_equal(len(held), len(want), label)
    for i in range(len(want)):
        assert_equal(held[i], want[i], label)


def _assert_lines(log: PlaceLog, want: List[String], label: String) raises:
    var lines = log.taken()
    assert_equal(len(lines), len(want), label)
    for i in range(len(want)):
        assert_equal(lines[i], want[i], label)


def _no_lines(log: PlaceLog, label: String) raises:
    _assert_lines(log, List[String](), label)


# Asserts that at the budget a class a job names is not evicted whenever its last run ended,
# and that the classes no job names go, the one whose last run ended earliest first: a budget of
# three classes, the classes 1 and 2 named by one job and 3 by none; a fourth class that ended
# before every other's goes as it is put, then a fifth that ended last takes 3 with it, the
# earliest of those no job names. Catches an eviction that drops a class a job names because its
# last run ended earliest, and an index that still holds a class once a job names it.
def test_at_the_budget_the_classes_no_job_names_go_and_none_a_job_names() raises:
    var classes = Classes()
    classes.set_budget(_budget_of(3 * _one(), 90))
    classes.name(_job("j1"), _keys(1, 2))
    classes.put(_key(1), _ended(10))
    classes.put(_key(2), _ended(20))
    classes.put(_key(3), _ended(30))
    _assert_held(classes, 1, 2, 3)
    classes.put(_key(4), _ended(5))
    _assert_held_at(classes, "4 ended before every other", 1, 2, 3)
    classes.put(_key(5), _ended(40))
    _assert_held_at(classes, "3 ended earliest of those unnamed", 1, 2, 5)
    assert_equal(classes.memory().evicted, UInt64(2))
    assert_false(classes.memory().over_budget)


# Asserts that a class named after it was held leaves the index of the classes that may go, and
# goes back into it when no job names it any more: the class 1 held and named by a job is kept
# when a budget below one class is set, and goes at once when the job is let go;
# a job named twice names its classes once; a class named by two jobs stays in use until both
# are let go. Catches a class that stays in use after its jobs ended, one that goes while a job
# still names it, and a job counted twice.
def test_a_class_goes_back_among_those_that_may_go_when_the_last_job_naming_it_is_let_go() raises:
    var classes = Classes()
    classes.put(_key(1), _ended(10))
    classes.put(_key(2), _ended(20))
    classes.name(_job("j1"), _keys(1, 1))
    classes.name(_job("j1"), _keys(2))
    classes.name(_job("j2"), _keys(1))
    assert_true(classes.is_named(_job("j1")))
    classes.set_budget(_budget_of(_one() - 1, 90))
    _assert_held_at(classes, "2 went, 1 is named", 1)
    classes.retain_named(_jobs("j2"))
    _assert_held_at(classes, "j2 still names 1", 1)
    classes.retain_named(List[JobId]())
    assert_false(classes.is_named(_job("j2")))
    _assert_held_at(classes, "no job names 1 now")
    assert_equal(classes.memory().evicted, UInt64(2))
    classes.retain_named(List[JobId]())


# Asserts that when every class left is one a job names and they hold more than the budget,
# they are all kept, the classes put that no job names go, and the crossing of the budget is
# counted and logged once, not each time a class is put: a budget of two classes, the classes 1
# and 2 named, a third named crosses it, a class put that no job names goes at once and the
# profiles stay over, and when the third's job is let go the class goes and they are under it
# again; the next crossing is counted and logged again. Catches a named class dropped to meet the
# budget, a crossing logged for every class put while over, one that is not counted, and a
# gauge that does not say the profiles are over.
def test_classes_a_job_names_are_kept_over_the_budget_and_each_crossing_is_counted_and_logged_once() raises:
    var log = PlaceLog.capturing()
    var classes = Classes()
    classes.log = log.copy()
    classes.set_budget(_budget_of(2 * _one(), 90))
    classes.name(_job("j1"), _keys(1))
    classes.name(_job("j2"), _keys(2))
    classes.put(_key(1), _ended(10))
    classes.put(_key(2), _ended(20))
    _no_lines(log, "under the budget")
    assert_false(classes.memory().over_budget)
    classes.name(_job("j3"), _keys(3))
    classes.put(_key(3), _ended(30))
    var over = (
        String(" WARN the class profiles hold more than their budget, every class left is one a job")
        + " names, so none is let go held_bytes="
        + String(3 * _one())
        + " budget_bytes="
        + String(2 * _one())
        + " classes_in_use=3"
    )
    var want = List[String]()
    want.append(over)
    _assert_lines(log, want, "the crossing")
    var memory = classes.memory()
    _assert_held(classes, 1, 2, 3)
    assert_true(memory.over_budget)
    assert_equal(memory.over_budget_total, UInt64(1))
    assert_equal(memory.released, UInt64(0))
    assert_equal(memory.evicted, UInt64(0))
    # A class no job names goes as it is put; the profiles stay over, with nothing logged.
    classes.put(_key(4), _ended(40))
    _assert_held(classes, 1, 2, 3)
    memory = classes.memory()
    assert_true(memory.over_budget)
    assert_equal(memory.over_budget_total, UInt64(1))
    assert_equal(memory.evicted, UInt64(1))
    _no_lines(log, "over, a class put goes")
    # The job of the third class ends: it goes, and the profiles are under the budget.
    classes.retain_named(_jobs("j1", "j2"))
    _assert_held(classes, 1, 2)
    memory = classes.memory()
    assert_false(memory.over_budget)
    assert_equal(memory.over_budget_total, UInt64(1))
    assert_equal(memory.evicted, UInt64(2))
    # Over it again is a second crossing.
    classes.name(_job("j4"), _keys(5))
    classes.put(_key(5), _ended(50))
    assert_equal(classes.memory().over_budget_total, UInt64(2))
    assert_equal(len(log.taken()), 1)


# Asserts that every class named by a job survives a budget of nothing: with the budget at one
# byte or none, classes each named by a job are all kept whatever is put or taught, and none is counted
# as evicted. Catches an eviction that empties profiles of classes the farm is waiting to run
# when the limit is tiny (a memory limit of 0 gives a budget of nothing, one of 4 bytes of one).
def test_with_a_budget_of_nothing_every_class_a_job_names_is_kept() raises:
    var classes = Classes()
    classes.set_budget(ProfileBudget.of_memory_limit(4, 90))
    var budget = classes.memory().budget_bytes
    assert_true(Bool(budget) and budget.value() == 1)
    var tiny = Classes()
    tiny.set_budget(ProfileBudget.of_memory_limit(0, 90))
    for which in range(2):
        var base = UInt64(which * 100)
        for n in range(20):
            var hash = base + UInt64(n)
            if which == 0:
                classes.name(_job("j" + String(n)), _keys(hash))
                classes.put(_key(hash), _ended(UInt64(n)))
            else:
                tiny.name(_job("j" + String(n)), _keys(hash))
                tiny.put(_key(hash), _ended(UInt64(n)))
        if which == 0:
            assert_equal(classes.len(), 20)
            assert_equal(classes.memory().evicted, UInt64(0))
            assert_equal(classes.memory().released, UInt64(0))
            assert_equal(classes.release(NOW_MS), 0, "none is idle: all are named")
        else:
            assert_equal(tiny.len(), 20)
            assert_equal(tiny.memory().evicted, UInt64(0))
            assert_equal(tiny.memory().released, UInt64(0))
            assert_equal(tiny.release(NOW_MS), 0, "none is idle: all are named")
    assert_true(tiny.memory().over_budget)


# Asserts that the background release lets go only the classes no job names: 95 classes under a
# budget of 100, past nine tenths, all idle past the keep window; the oldest one is named by a
# job. The release goes down to 80 classes, the 15 oldest of those unnamed, and the named class
# stays though it ended before all of them. Catches a release that lets go a class a job names
# because its last run ended earliest.
def test_the_release_never_lets_go_a_class_a_job_names() raises:
    var classes = Classes()
    classes.set_budget(_budget_of(100 * _one(), 30))
    classes.name(_job("j0"), _keys(0))
    for i in range(95):
        classes.put(
            _key(UInt64(i)), _ended(NOW_MS - 31 * MILLIS_PER_DAY - UInt64(100 - i))
        )
    assert_equal(classes.release(NOW_MS), 15)
    assert_equal(classes.len(), 80)
    assert_true(classes.contains(_key(0)), "named, though the oldest")
    assert_false(classes.contains(_key(1)))
    assert_false(classes.contains(_key(15)))
    assert_true(classes.contains(_key(16)))


# Asserts that a copy of the classes and the classes loaded in place of others keep the classes
# in use: a copy of classes with one named keeps it under a budget of nothing, and classes a load
# put in the place of those take the names with the budget, so the class a job names is not
# evicted by the load while one that no job names is. Catches a copy or a load that forgets
# which classes are in use, and one whose index still holds a class a job names.
def test_a_copy_and_a_load_keep_the_classes_a_job_names() raises:
    var classes = Classes()
    classes.name(_job("j1"), _keys(1))
    classes.put(_key(1), _ended(10))
    classes.set_budget(_budget_of(0, 90))
    var copy = classes.copy()
    assert_true(copy.is_named(_job("j1")))
    _assert_held(copy, 1)
    var loaded = Classes()
    loaded.put(_key(1), _ended(5))
    loaded.put(_key(2), _ended(6))
    loaded.carry_from(copy)
    _assert_held_at(loaded, "2 goes with the budget, 1 is named", 1)
    assert_equal(loaded.memory().evicted, UInt64(1))


# Asserts that sizes that keep profiles hand their log to them: a job named by `name_in_use` names
# its own class, and the class its own run teaches (put) is over a budget of one byte, so the
# crossing is said once, in the sizes' log, and the profiles report that they are over. Sizes that
# keep no profiles name nothing and say nothing. Catches profiles that cross their budget silently
# because the sizes' log never reached them.
def test_the_sizes_say_the_crossing_of_the_budget_through_their_log() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    set_profile_budget(sizes, ProfileBudget.of_memory_limit(4, 90))
    var job = queued_of(tables, "waiting", "build")
    name_in_use(sizes, job)
    _ = sizes.log.taken()
    sizes.profiles.value().insert(key_of(job), _ended(10))
    var lines = sizes.log.taken()
    assert_equal(len(lines), 1)
    assert_true(lines[0].startswith(" WARN the class profiles hold more than their budget"))
    assert_true(lines[0].endswith(" budget_bytes=1 classes_in_use=1"))
    var memory = profile_memory(sizes)
    assert_true(Bool(memory))
    assert_true(memory.value().over_budget)
    assert_equal(memory.value().over_budget_total, UInt64(1))
    var off = sizes_with(Curves.Off)
    name_in_use(off, job)
    _no_lines(off.log, "no profiles, nothing named")


def main() raises:
    test_at_the_budget_the_classes_no_job_names_go_and_none_a_job_names()
    test_a_class_goes_back_among_those_that_may_go_when_the_last_job_naming_it_is_let_go()
    test_classes_a_job_names_are_kept_over_the_budget_and_each_crossing_is_counted_and_logged_once()
    test_with_a_budget_of_nothing_every_class_a_job_names_is_kept()
    test_the_release_never_lets_go_a_class_a_job_names()
    test_a_copy_and_a_load_keep_the_classes_a_job_names()
    test_the_sizes_say_the_crossing_of_the_budget_through_their_log()
    print("test_sizes_profile_named: PASS")
