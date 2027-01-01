# =============================================================================
# test_sizes_stored_budget.mojo: the learned sizes a start loads, held to the
# budget of the placer that loads them: a start whose budget holds fewer classes
# than the store keeps evicts the classes whose last run ended earliest as it
# loads them, and its first write deletes their rows.
#
# Ported from crates/js-sched-placer/src/sizes_stored_budget_tests.rs
# The one test of that file is here.
#
# Differences from the Rust code:
#   - A server is a `JobSizes`: `placer_in(Curves::On)` is `sizes_in(Curves.On)`,
#     `placer.with_profile_budget(budget)` is `set_profile_budget(sizes, budget)`,
#     `placer.telemetry().profiles` is `profile_memory(sizes)` and
#     `placer.load_sizes(&tables.jobs)` is `load_sizes(tables.jobs, sizes)`.
#   - The pass of `pass(&held, &tables)` is the part of it that reaches the
#     sizes: the release of the profiles (`release_profiles`) and `sizes_pass`
#     over no job, which teaches the freed runs and writes the sizes.
#   - The rows the pass leaves are compared as a set of names, not in the order
#     the store lists them.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesHead
from js_placer.sizes_budget_on import profile_memory, release_profiles, set_profile_budget
from js_placer.sizes_class import Curves
from js_placer.sizes_profile_bound import ProfileBudget
from js_placer.sizes_stored import CLASS, row_name
from js_placer.sizes_stored_on import load_sizes
from js_placer.testing import Tables, at
from js_placer.testing_sizes import sizes_pass
from js_placer.testing_stored import (
    HEAD,
    NOW_MS,
    put,
    row_key,
    row_names,
    secs,
    sizes_in,
    summary_row,
)
from js_sizing import CPU_UNIT, HeldOut, Key, MEMORY_UNIT, Profile, SeriesWindow, StoredClass
from js_types import JobId


# A class's row that learned no run, whose last run ended at `ended_ms`.
def _class_ended(ended_ms: UInt64) -> List[UInt8]:
    return StoredClass(
        Profile(CPU_UNIT),
        SeriesWindow(),
        Profile(MEMORY_UNIT),
        HeldOut(),
        ended_ms,
    ).encode()


# Asserts that a start loads the classes the store keeps into a placer with no budget whole, and
# into one whose budget holds three of the four only the three whose last runs ended latest, the
# earliest evicted and counted as it loads, with the budget reported; and that the first pass of
# that start deletes the evicted class's row while the others stay. Catches loaded profiles that
# replace the placer's with no budget (the start then holds whatever the store keeps), an
# eviction of another class than the earliest, and an evicted class whose row stays in the store
# for every later start to load again.
def test_a_start_holds_the_classes_it_loads_to_its_budget_and_deletes_the_rows_it_evicted() raises:
    var tables = Tables()
    var head = SizesHead(secs(1), JobsMap[JobId, Booked]())
    put(tables, HEAD, head.encode())
    var names = List[String]()
    names.append("c1")
    names.append("c2")
    names.append("c3")
    names.append("c4")
    var keys = List[Key]()
    for i in range(len(names)):
        keys.append(summary_row(names[i])[0].copy())
    for i in range(len(keys)):
        put(tables, row_key(row_name(CLASS, keys[i])), _class_ended(UInt64(i + 1)))
    tables.set_ms(10_000)

    var whole = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, whole)
    assert_true(Bool(loaded), "the store has a head")
    assert_equal(loaded.value().classes, 4)
    var four = profile_memory(whole)
    assert_true(Bool(four), "the sizes keep profiles")
    assert_true(not Bool(four.value().budget_bytes), "no budget")
    assert_equal(four.value().evicted, UInt64(0))
    var one = four.value().held_bytes // 4

    var held = sizes_in(Curves.On)
    set_profile_budget(held, ProfileBudget.of_memory_limit(3 * one * 4, 90))
    var loaded_held = load_sizes(tables.jobs, held)
    assert_true(Bool(loaded_held), "the store has a head")
    assert_equal(loaded_held.value().classes, 4)
    var memory = profile_memory(held)
    assert_true(Bool(memory), "the sizes keep profiles")
    assert_equal(memory.value().held_bytes, 3 * one)
    assert_true(Bool(memory.value().budget_bytes), "the budget is reported")
    assert_equal(memory.value().budget_bytes.value(), 3 * one)
    assert_equal(memory.value().evicted, UInt64(1))
    release_profiles(held, at(NOW_MS))
    _ = sizes_pass(tables, held, at(NOW_MS))
    var classes = List[String]()
    var rows = row_names(tables)
    for i in range(len(rows)):
        if rows[i].startswith(CLASS):
            classes.append(rows[i].copy())
    assert_equal(len(classes), 3)
    for i in range(1, len(keys)):
        var kept = row_name(CLASS, keys[i])
        var found = False
        for j in range(len(classes)):
            if classes[j] == kept:
                found = True
        assert_true(found, "the row of " + names[i] + " stays")


def main() raises:
    test_a_start_holds_the_classes_it_loads_to_its_budget_and_deletes_the_rows_it_evicted()
    print("test_sizes_stored_budget: PASS")
