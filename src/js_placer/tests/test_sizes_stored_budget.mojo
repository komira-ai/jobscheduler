# =============================================================================
# test_sizes_stored_budget.mojo: the learned sizes a start loads, held to the
# budget of the history that loads them: a start whose budget holds fewer classes
# than the store keeps evicts the classes whose last run ended earliest as it
# loads them, and its first write deletes their rows.
#
# Ported from crates/js-sched-placer/src/sizes_stored_budget_tests.rs
# The test a_start_holds_the_classes_it_loads_to_its_budget_and_deletes_the_rows_it_evicted.
#
# Differences from the Rust code:
#   - The placer (`SchedPlacer`, which waits for the scheduler port) is the
#     history (`JobSizes`) over the host `a`: `with_profile_budget` is
#     `set_profile_budget` before the load, `load_sizes` is the function of that
#     name, `telemetry().profiles` is `profile_memory`, and `pass` is
#     `sizes_pass`, which writes the sizes as a pass does.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesHead
from js_sizing import CPU_UNIT, HeldOut, Key, MEMORY_UNIT, Profile, SeriesWindow, StoredClass

from js_placer import Curves, JobSizes, load_sizes
from js_placer.sizes_budget import profile_memory, set_profile_budget
from js_placer.sizes_profile_bound import ProfileBudget
from js_placer.sizes_stored import CLASS, row_name
from js_placer.testing import Tables, at
from js_placer.testing_sizes import sizes_pass
from js_placer.testing_stored import HEAD, NOW_MS, put, row_key, row_names, secs, sizes_in, summary_row


# A class's row that learned no run, whose last run ended at `ended_ms`.
def _class_ended(ended_ms: UInt64) -> List[UInt8]:
    return StoredClass(
        Profile(CPU_UNIT),
        SeriesWindow(),
        Profile(MEMORY_UNIT),
        HeldOut(),
        ended_ms,
    ).encode()


# The bytes the profiles of `sizes` hold, its budget, and how many classes it evicted.
def _memory(sizes: JobSizes) -> Tuple[UInt64, Optional[UInt64], UInt64]:
    var memory = profile_memory(sizes).value()
    return Tuple(memory.held_bytes, memory.budget_bytes.copy(), memory.evicted)


# Asserts that a start loads the classes the store keeps into a history with no budget whole, and
# into one whose budget holds three of the four only the three whose last runs ended latest, the
# earliest evicted and counted as it loads, with the budget reported; and that the first pass of
# that start deletes the evicted class's row while the others stay. Catches loaded profiles that
# replace the history's with no budget (the start then holds whatever the store keeps), an
# eviction of another class than the earliest, and an evicted class whose row stays in the store
# for every later start to load again.
def test_a_start_holds_the_classes_it_loads_to_its_budget_and_deletes_the_rows_it_evicted() raises:
    var tables = Tables()
    var head = SizesHead(secs(1), JobsMap[JobId, Booked]())
    put(tables, HEAD, head.encode())
    var names: List[String] = ["c1", "c2", "c3", "c4"]
    var keys = List[Key]()
    for i in range(4):
        keys.append(summary_row(names[i])[0].copy())
    for at_ in range(4):
        put(tables, row_key(row_name(CLASS, keys[at_])), _class_ended(UInt64(at_ + 1)))
    tables.set_ms(10_000)
    var whole = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, whole)
    assert_true(Bool(loaded))
    assert_equal(loaded.value().classes, 4)
    var four = _memory(whole)
    assert_true(not Bool(four[1]))
    assert_equal(four[2], 0)
    var one = four[0] // 4

    var held = sizes_in(Curves.On)
    set_profile_budget(held, ProfileBudget.of_memory_limit(3 * one * 4, 90))
    var again = load_sizes(tables.jobs, held)
    assert_true(Bool(again))
    assert_equal(again.value().classes, 4)
    var got = _memory(held)
    assert_equal(got[0], 3 * one)
    assert_true(Bool(got[1]))
    assert_equal(got[1].value(), 3 * one)
    assert_equal(got[2], 1)
    _ = sizes_pass(tables, held, at(NOW_MS))
    var classes = List[String]()
    var rows = row_names(tables)
    for i in range(len(rows)):
        if rows[i].startswith(CLASS):
            classes.append(rows[i])
    var kept = List[String]()
    for i in range(1, 4):
        kept.append(row_name(CLASS, keys[i]))
    assert_equal(len(classes), 3)
    for i in range(3):
        assert_equal(classes[i], kept[i])


def main() raises:
    test_a_start_holds_the_classes_it_loads_to_its_budget_and_deletes_the_rows_it_evicted()
    print("test_sizes_stored_budget: PASS")
