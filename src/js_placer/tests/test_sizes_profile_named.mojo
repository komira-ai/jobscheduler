# =============================================================================
# test_sizes_profile_named.mojo: the classes in use (a job queued, placed or
# running names them, `Classes.name`): they are never evicted at the budget,
# never released, and kept when they alone are over the budget, which is counted
# and logged once for each crossing.
#
# Ported from crates/js-sched-placer/src/sizes_profile_named_tests.rs
# All six tests of that file are here:
# at_the_budget_the_classes_no_job_names_go_and_none_a_job_names,
# a_class_goes_back_among_those_that_may_go_when_the_last_job_naming_it_is_let_go,
# classes_a_job_names_are_kept_over_the_budget_and_each_crossing_is_counted_and_logged_once,
# with_a_budget_of_nothing_every_class_a_job_names_is_kept,
# the_release_never_lets_go_a_class_a_job_names and
# a_copy_and_a_load_keep_the_classes_a_job_names.
#
# Differences from the Rust code:
#   - `classes.retain_named(predicate)` is `retain_named(keep)`, which takes the
#     list of the jobs to keep: `|job| job == "j2"` is `[j2]`, `|_| false` is
#     the empty list and `|job| job != "j3"` is `[j1, j2]`.
#   - `capture()` is a `PlaceLog.capturing()` given to `classes.log`.
#   - The loop over the two classes of the test of a budget of nothing is a
#     function called once for each.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobId
from js_placer.log import PlaceLog
from js_placer.sizes_class import ClassProfile
from js_placer.sizes_profile_bound import Classes, MILLIS_PER_DAY, ProfileBudget, class_bytes
from js_sizing import Basis, Cfg, Instance, Key, PlatformClass, Shape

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


# The hashes of the classes `classes` holds, in key order.
def _held(classes: Classes) -> List[UInt64]:
    var out = List[UInt64]()
    var keys = classes.keys()
    for i in range(len(keys)):
        out.append(keys[i].shape().value)
    return out^


def _assert_held(classes: Classes, want: List[UInt64], at: String) raises:
    var held = _held(classes)
    assert_equal(len(held), len(want), at)
    for i in range(len(want)):
        assert_equal(held[i], want[i], at)


def _keys(*hashes: UInt64) -> List[Key]:
    var out = List[Key]()
    for h in hashes:
        out.append(_key(h))
    return out^


def _hashes(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v)
    return out^


def _jobs(*names: String) raises -> List[JobId]:
    var out = List[JobId]()
    for n in names:
        out.append(JobId.parse(n))
    return out^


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
    _assert_held(classes, _hashes(1, 2, 3), "")
    classes.put(_key(4), _ended(5))
    _assert_held(classes, _hashes(1, 2, 3), "4 ended before every other")
    classes.put(_key(5), _ended(40))
    _assert_held(classes, _hashes(1, 2, 5), "3 ended earliest of those unnamed")
    assert_equal(classes.memory().evicted, 2)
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
    _assert_held(classes, _hashes(1), "2 went, 1 is named")
    classes.retain_named(_jobs("j2"))
    _assert_held(classes, _hashes(1), "j2 still names 1")
    classes.retain_named(List[JobId]())
    assert_false(classes.is_named(_job("j2")))
    _assert_held(classes, List[UInt64](), "no job names 1 now")
    assert_equal(classes.memory().evicted, 2)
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
    var lines = PlaceLog.capturing()
    var classes = Classes()
    classes.log = lines.copy()
    classes.set_budget(_budget_of(2 * _one(), 90))
    classes.name(_job("j1"), _keys(1))
    classes.name(_job("j2"), _keys(2))
    classes.put(_key(1), _ended(10))
    classes.put(_key(2), _ended(20))
    assert_equal(len(lines.taken()), 0)
    assert_false(classes.memory().over_budget)
    classes.name(_job("j3"), _keys(3))
    classes.put(_key(3), _ended(30))
    var over = (
        String(" WARN the class profiles hold more than their budget, every class left is one a job names, so none is let go held_bytes=")
        + String(3 * _one())
        + " budget_bytes="
        + String(2 * _one())
        + " classes_in_use=3"
    )
    var taken = lines.taken()
    assert_equal(len(taken), 1)
    assert_equal(taken[0], over)
    var memory = classes.memory()
    _assert_held(classes, _hashes(1, 2, 3), "")
    assert_true(memory.over_budget)
    assert_equal(memory.over_budget_total, 1)
    assert_equal(memory.released, 0)
    assert_equal(memory.evicted, 0)
    # A class no job names goes as it is put; the profiles stay over, with nothing logged.
    classes.put(_key(4), _ended(40))
    _assert_held(classes, _hashes(1, 2, 3), "")
    memory = classes.memory()
    assert_true(memory.over_budget)
    assert_equal(memory.over_budget_total, 1)
    assert_equal(memory.evicted, 1)
    assert_equal(len(lines.taken()), 0)
    # The job of the third class ends: it goes, and the profiles are under the budget.
    classes.retain_named(_jobs("j1", "j2"))
    _assert_held(classes, _hashes(1, 2), "")
    memory = classes.memory()
    assert_false(memory.over_budget)
    assert_equal(memory.over_budget_total, 1)
    assert_equal(memory.evicted, 2)
    # Over it again is a second crossing.
    classes.name(_job("j4"), _keys(5))
    classes.put(_key(5), _ended(50))
    assert_equal(classes.memory().over_budget_total, 2)
    assert_equal(len(lines.taken()), 1)


# Names a job of each of 20 classes, `base` and up, and puts the 20 classes, under `classes`.
def _name_twenty(mut classes: Classes, base: UInt64) raises:
    for n in range(20):
        classes.name(_job("j" + String(n)), _keys(base + UInt64(n)))
        classes.put(_key(base + UInt64(n)), _ended(UInt64(n)))
    assert_equal(classes.len(), 20)
    assert_equal(classes.memory().evicted, 0)
    assert_equal(classes.memory().released, 0)
    assert_equal(classes.release(NOW_MS), 0, "none is idle: all are named")


# Asserts that every class named by a job survives a budget of nothing: with the budget at one
# byte or none, classes each named by a job are all kept whatever is put or taught, and none is counted
# as evicted. Catches an eviction that empties profiles of classes the farm is waiting to run
# when the limit is tiny (a memory limit of 0 gives a budget of nothing, one of 4 bytes of one).
def test_with_a_budget_of_nothing_every_class_a_job_names_is_kept() raises:
    var classes = Classes()
    classes.set_budget(ProfileBudget.of_memory_limit(4, 90))
    assert_equal(classes.memory().budget_bytes.value(), UInt64(1))
    var tiny = Classes()
    tiny.set_budget(ProfileBudget.of_memory_limit(0, 90))
    _name_twenty(classes, 0)
    _name_twenty(tiny, 100)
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
    for at in range(95):
        classes.put(_key(UInt64(at)), _ended(NOW_MS - 31 * MILLIS_PER_DAY - UInt64(100 - at)))
    assert_equal(classes.release(NOW_MS), 15)
    assert_equal(classes.len(), 80)
    assert_true(Bool(classes.get(_key(0))), "named, though the oldest")
    assert_false(Bool(classes.get(_key(1))))
    assert_false(Bool(classes.get(_key(15))))
    assert_true(Bool(classes.get(_key(16))))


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
    _assert_held(copy, _hashes(1), "")
    var loaded = Classes()
    loaded.put(_key(1), _ended(5))
    loaded.put(_key(2), _ended(6))
    loaded.carry_from(copy)
    _assert_held(loaded, _hashes(1), "2 goes with the budget, 1 is named")
    assert_equal(loaded.memory().evicted, 1)


def main() raises:
    test_at_the_budget_the_classes_no_job_names_go_and_none_a_job_names()
    test_a_class_goes_back_among_those_that_may_go_when_the_last_job_naming_it_is_let_go()
    test_classes_a_job_names_are_kept_over_the_budget_and_each_crossing_is_counted_and_logged_once()
    test_with_a_budget_of_nothing_every_class_a_job_names_is_kept()
    test_the_release_never_lets_go_a_class_a_job_names()
    test_a_copy_and_a_load_keep_the_classes_a_job_names()
    print("test_sizes_profile_named: PASS")
