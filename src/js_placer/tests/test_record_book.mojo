# =============================================================================
# test_record_book.mojo: the predictions of a host's sum waiting for the reading
# they are compared with.
#
# Covers js_placer/record_book.mojo, the data of crates/js-sched-placer/src/recorder.rs
# (`Waiting`, `slot`, `spacing_ms`, `RecordBook`). The tests of recorder_tests.rs,
# recorder_cpu_tests.rs and predict_tests.rs walk an `Engine` and are not ported here.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.curves import HostErrors, RecordDefinition, RecordResource
from js_placer.memory_shadow_book import FRESH_MS
from js_placer.record_book import (
    Known,
    OFFSETS,
    Predicted,
    RecordBook,
    Waiting,
    slot,
    spacing_ms,
)
from js_placer.testing import host
from js_types import JobId


def _row(a: UInt64, b: UInt64, c: UInt64, d: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(a)
    out.append(b)
    out.append(c)
    out.append(d)
    return out^


def _all() -> List[Bool]:
    var out = List[Bool]()
    for _ in range(OFFSETS):
        out.append(True)
    return out^


# Behaviour: the CPU's four offsets take the first four slots and the memory's the next four.
# Catches two resources kept in one queue.
def test_each_resource_and_offset_has_its_own_slot() raises:
    assert_equal(slot(RecordResource.Cpu, 0), 0)
    assert_equal(slot(RecordResource.Cpu, 3), 3)
    assert_equal(slot(RecordResource.Memory, 0), 4)
    assert_equal(slot(RecordResource.Memory, 3), 7)


# Behaviour: an offset waits the larger of the fresh window and a sixteenth of how far ahead it is
# between two predictions: 15 s for now and 60 s, 18.75 s for 300 s and 56.25 s for 900 s. Catches
# a spacing that ignores either bound.
def test_an_offset_waits_a_sixteenth_of_its_distance_or_the_fresh_window() raises:
    assert_equal(spacing_ms(0), FRESH_MS)
    assert_equal(spacing_ms(1), FRESH_MS)
    assert_equal(spacing_ms(2), UInt64(18_750))
    assert_equal(spacing_ms(3), UInt64(56_250))


# Behaviour: a host that kept nothing is due at every offset of both resources; after a walk keeps
# the predictions, an offset is due again only once its spacing has passed (a resource's own
# slots only). Catches a prediction kept at every walk, one never kept again, and the CPU's slots
# read for memory.
def test_an_offset_is_due_again_only_after_its_spacing() raises:
    var waiting = Waiting()
    assert_true(waiting.is_empty())
    var due = waiting.due(RecordResource.Cpu, 1_000)
    assert_equal(len(due), OFFSETS)
    for i in range(OFFSETS):
        assert_true(due[i])
    waiting.keep(RecordResource.Cpu, 1_000, _all(), _row(1, 2, 3, 4), _row(5, 6, 7, 8))
    assert_false(waiting.is_empty())
    var soon = waiting.due(RecordResource.Cpu, 1_000 + 15_000 - 1)
    for i in range(OFFSETS):
        assert_false(soon[i])
    var later = waiting.due(RecordResource.Cpu, 1_000 + 15_000)
    assert_true(later[0] and later[1])
    assert_false(later[2] or later[3])
    var rest = waiting.due(RecordResource.Cpu, 1_000 + 56_250)
    for i in range(OFFSETS):
        assert_true(rest[i])
    var memory = waiting.due(RecordResource.Memory, 1_000)
    for i in range(OFFSETS):
        assert_true(memory[i])


# Behaviour: only the offsets named due keep a prediction, for the walk's time plus the offset, with
# what each definition predicted there. Catches an offset kept that was not due and a moment for
# the walk's own time.
def test_a_walk_keeps_a_prediction_at_each_due_offset_for_its_moment() raises:
    var waiting = Waiting()
    var due = List[Bool]()
    due.append(True)
    due.append(False)
    due.append(True)
    due.append(False)
    waiting.keep(RecordResource.Memory, 2_000, due, _row(10, 11, 12, 13), _row(20, 21, 22, 23))
    assert_equal(len(waiting.queues[slot(RecordResource.Memory, 0)]), 1)
    assert_equal(len(waiting.queues[slot(RecordResource.Memory, 1)]), 0)
    assert_equal(len(waiting.queues[slot(RecordResource.Memory, 2)]), 1)
    assert_equal(len(waiting.queues[slot(RecordResource.Cpu, 0)]), 0)
    assert_true(waiting.queues[slot(RecordResource.Memory, 0)][0] == Predicted(2_000, 10, 20))
    assert_true(waiting.queues[slot(RecordResource.Memory, 2)][0] == Predicted(302_000, 12, 22))


# Behaviour: a reading at or after a prediction's moment takes it: within the fresh window it is
# recorded for both definitions as what was read less what was predicted, and later it is dropped
# unrecorded; a prediction for a later moment waits. Catches a prediction met early, one recorded
# too late, and a definition's figure swapped for the other's.
def test_a_reading_takes_the_predictions_it_is_at_or_after_the_moment_of() raises:
    var waiting = Waiting()
    waiting.keep(RecordResource.Cpu, 1_000, _all(), _row(100, 200, 300, 400), _row(110, 210, 310, 410))
    var errors = HostErrors()
    waiting.meet(RecordResource.Cpu, 150, 999, errors)
    assert_equal(errors.of(RecordResource.Cpu, 0, RecordDefinition.Ended0).pairs, UInt64(0))
    waiting.meet(RecordResource.Cpu, 150, 1_000, errors)
    var ended0 = errors.of(RecordResource.Cpu, 0, RecordDefinition.Ended0)
    var survivor = errors.of(RecordResource.Cpu, 0, RecordDefinition.Survivor)
    assert_equal(ended0.pairs, UInt64(1))
    assert_equal(ended0.signed, Int128(50))
    assert_equal(survivor.signed, Int128(40))
    assert_equal(len(waiting.queues[slot(RecordResource.Cpu, 0)]), 0)
    assert_equal(len(waiting.queues[slot(RecordResource.Cpu, 1)]), 1)
    waiting.meet(RecordResource.Cpu, 150, 61_000 + FRESH_MS + 1, errors)
    assert_equal(errors.of(RecordResource.Cpu, 1, RecordDefinition.Ended0).pairs, UInt64(0))
    assert_equal(len(waiting.queues[slot(RecordResource.Cpu, 1)]), 0)
    waiting.meet(RecordResource.Memory, 150, 61_000, errors)
    assert_equal(errors.of(RecordResource.Memory, 0, RecordDefinition.Ended0).pairs, UInt64(0))


# Behaviour: a reading exactly the fresh window after the moment is still recorded. Catches an edge
# off by one.
def test_a_reading_exactly_the_fresh_window_late_is_still_recorded() raises:
    var waiting = Waiting()
    waiting.keep(RecordResource.Cpu, 0, _all(), _row(7, 0, 0, 0), _row(9, 0, 0, 0))
    var errors = HostErrors()
    waiting.meet(RecordResource.Cpu, 10, FRESH_MS, errors)
    assert_equal(errors.of(RecordResource.Cpu, 0, RecordDefinition.Ended0).pairs, UInt64(1))


# Behaviour: a prediction a reading heard now could only meet too late is dropped, and the others
# stay; a host that heard nothing for long keeps none of its early ones. Catches a prediction kept
# for ever and one dropped while it could still be met.
def test_a_prediction_that_could_only_be_met_too_late_expires() raises:
    var waiting = Waiting()
    waiting.keep(RecordResource.Cpu, 0, _all(), _row(1, 1, 1, 1), _row(1, 1, 1, 1))
    waiting.expire(FRESH_MS)
    assert_equal(len(waiting.queues[slot(RecordResource.Cpu, 0)]), 1)
    waiting.expire(FRESH_MS + 1)
    assert_equal(len(waiting.queues[slot(RecordResource.Cpu, 0)]), 0)
    assert_equal(len(waiting.queues[slot(RecordResource.Cpu, 1)]), 1)
    waiting.expire(900_000 + FRESH_MS + 1)
    assert_true(waiting.is_empty())


# Behaviour: the book starts with no host and no record, and keeps a host's known jobs with its
# waiting predictions. Catches a book that starts with a record.
def test_a_book_starts_empty_and_keeps_what_a_host_knew() raises:
    var book = RecordBook()
    assert_equal(len(book.hosts), 0)
    assert_equal(len(book.view), 0)
    var knew = List[JobId]()
    knew.append(JobId.parse("j"))
    book.hosts.insert(host("a"), Known(knew^, Waiting()))
    assert_equal(len(book.hosts.get(host("a")).value().knew), 1)
    assert_true(book.hosts.get(host("a")).value().waiting.is_empty())


def main() raises:
    test_each_resource_and_offset_has_its_own_slot()
    test_an_offset_waits_a_sixteenth_of_its_distance_or_the_fresh_window()
    test_an_offset_is_due_again_only_after_its_spacing()
    test_a_walk_keeps_a_prediction_at_each_due_offset_for_its_moment()
    test_a_reading_takes_the_predictions_it_is_at_or_after_the_moment_of()
    test_a_reading_exactly_the_fresh_window_late_is_still_recorded()
    test_a_prediction_that_could_only_be_met_too_late_expires()
    test_a_book_starts_empty_and_keeps_what_a_host_knew()
    print("test_record_book: PASS")
