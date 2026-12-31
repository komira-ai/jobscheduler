# =============================================================================
# test_recorder.mojo: what the recorder keeps of a host's memory sum and what its
# readings later show: a host of 256 GiB held to 20 GiB by the room, walked in
# mode `shadow` at farm times the tests set, and read as its agent reports its
# memory. A prediction met by a reading at most `FRESH_MS` after its moment is
# recorded, a later one is dropped.
#
# Covers js_placer/engine_predict.mojo (`record_heard`, `record_placed`),
# engine_record.mojo and record_book.mojo; the first seven tests of
# crates/js-sched-placer/src/recorder_tests.rs. The others are in
# test_recorder_more.mojo.
#
# Needs `walk_jobs` (engine_walk) and the curve and memory walks it begins.
#
# Differences from the Rust tests:
#
#   - A pair of figures is read back as `(ended0, survivor)` by `pairs_of` and
#     compared field by field.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationRecord, Booked, JobRecord, Needs
from js_placer.curves import Errors, HostErrors, RecordResource, record_offsets_ms
from js_placer.engine import Engine
from js_placer.engine_predict import room_add
from js_placer.engine_walk import walk_jobs
from js_placer.memory_shadow_book import FRESH_MS
from js_placer.record_book import spacing_ms
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_recorder import (
    GIB,
    NOW_MS,
    READ,
    engine_in,
    found,
    hear,
    is_untouched,
    keeper,
    met,
    met_one,
    no_jobs,
    one_job,
    pairs_of,
    recorded,
    walk,
)
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources
from js_types.sched.usage import NodeLoad

# What a host holding only a `keeper` and a reading of `READ` is predicted to hold at each of the
# offsets: the reading now, 20 thousandths of it at 60 s (the host term fades to 2% by then) and
# nothing from 62 s on.
def _predicted(offset: Int) -> UInt64:
    if offset == 0:
        return READ
    if offset == 1:
        return 100_000_000
    return 0


# An engine that has walked at `NOW_MS` over host `a`, heard 1 s before at a reading of `READ`,
# holding only a `keeper`.
def _walked() raises -> Engine:
    var engine = engine_in(Curves.Shadow)
    keeper(engine)
    hear(engine, READ, NOW_MS - 1_000)
    _ = walk(engine, no_jobs(), NOW_MS)
    return engine^


def _memory_pairs(errors: HostErrors, offset: Int) -> Tuple[Errors, Errors]:
    return pairs_of(errors, RecordResource.Memory, offset)


def _assert_pairs(errors: HostErrors, offset: Int, want: Errors) raises:
    """Both definitions of memory at `offset` hold `want`."""
    var got = _memory_pairs(errors, offset)
    assert_true(got[0] == want)
    assert_true(got[1] == want)


def _reads(*reads: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for read in reads:
        out.append(read)
    return out^


# Behaviour: each offset's prediction is met by the first reading at or after its moment, and
# recorded only within `FRESH_MS` of it: a host whose only job is a `keeper` and a reading of
# 5 000 000 000 bytes walks at `NOW_MS`, predicting that now and 100 000 000 (2%) 60 s ahead, and
# nothing at 300 and 900 s; a reading of 6 000 000 000 70 s on is 70 s after the moment of the
# first (dropped, nothing recorded), 10 s after that of the second (recorded: 5 900 000 000 above,
# by both definitions), and before the others; one of 8 000 000 000 at 315 s is 15 s after the
# moment of the third and is recorded (8 000 000 000 above 0), the boundary being inclusive; one of
# 4 000 000 000 15.001 s after the moment of the fourth is dropped. Each prediction is taken once: a
# second reading after the moment meets nothing.
def test_a_reading_meets_the_predictions_whose_moment_it_is_at_or_after_within_fifteen_seconds() raises:
    var engine = _walked()
    assert_true(is_untouched(recorded(engine)))
    hear(engine, 6_000_000_000, NOW_MS + 70_000)
    var first = recorded(engine)
    _assert_pairs(first, 0, Errors())
    var one = met(_reads(6_000_000_000), _predicted(1))
    _assert_pairs(first, 1, one)
    assert_equal(one.pairs, 1)
    assert_true(one.signed == 5_900_000_000)
    assert_true(one.absolute == 5_900_000_000)
    _assert_pairs(first, 2, Errors())
    hear(engine, 8_000_000_000, NOW_MS + 300_000 + FRESH_MS)
    hear(engine, 9_000_000_000, NOW_MS + 300_000 + FRESH_MS + 1_000)
    var third = recorded(engine)
    _assert_pairs(third, 2, met(_reads(8_000_000_000), 0))
    _assert_pairs(third, 1, one)
    hear(engine, 4_000_000_000, NOW_MS + 900_000 + FRESH_MS + 1)
    var last = recorded(engine)
    _assert_pairs(last, 3, Errors())
    _assert_pairs(last, 2, met(_reads(8_000_000_000), 0))


# Behaviour: a reading before a prediction's moment meets nothing and leaves it waiting: a reading
# of 7 000 000 000 30 s after the walk meets the prediction for now (30 s late, dropped) and not
# the one for 60 s ahead, which a reading of 9 000 000 000 at 61 s then meets, 1 s after its
# moment, recorded 8 900 000 000 above its 100 000 000.
def test_a_reading_before_a_predictions_moment_leaves_it_waiting() raises:
    var engine = _walked()
    hear(engine, 7_000_000_000, NOW_MS + 30_000)
    assert_true(is_untouched(recorded(engine)))
    hear(engine, 9_000_000_000, NOW_MS + 61_000)
    var figures = met(_reads(9_000_000_000), _predicted(1))
    _assert_pairs(recorded(engine), 1, figures)
    assert_true(figures.signed == 8_900_000_000)


# Behaviour: a walk keeps a prediction at an offset only once the last it kept there is its spacing
# old (the larger of 15 s and a sixteenth of the offset): walks at 0, 10 s and 20 s keep, for 60 s
# ahead, one at 0 and one at 20 s (moments 60 s and 80 s) and none at 10 s; a reading of
# 6 000 000 000 at 72 s meets the first alone (recorded), and one of 7 000 000 000 at 95 s meets
# the second (15 s late, recorded), so the offset has two pairs. The spacing is 15 s for the
# offsets now and 60 s, 18.75 s for 300 s and 56.25 s for 900 s.
def test_a_walk_keeps_a_prediction_only_when_the_last_at_the_offset_is_its_spacing_old() raises:
    var spacings = List[UInt64]()
    for offset in range(len(record_offsets_ms())):
        spacings.append(spacing_ms(offset))
    assert_equal(len(spacings), 4)
    assert_equal(spacings[0], 15_000)
    assert_equal(spacings[1], 15_000)
    assert_equal(spacings[2], 18_750)
    assert_equal(spacings[3], 56_250)
    var engine = _walked()
    hear(engine, READ, NOW_MS + 9_000)
    _ = walk(engine, no_jobs(), NOW_MS + 10_000)
    hear(engine, READ, NOW_MS + 19_000)
    _ = walk(engine, no_jobs(), NOW_MS + 20_000)
    hear(engine, 6_000_000_000, NOW_MS + 72_000)
    _assert_pairs(recorded(engine), 1, met(_reads(6_000_000_000), _predicted(1)))
    hear(engine, 7_000_000_000, NOW_MS + 95_000)
    var both = met(_reads(6_000_000_000, 7_000_000_000), _predicted(1))
    _assert_pairs(recorded(engine), 1, both)
    assert_equal(both.pairs, 2)
    assert_true(both.signed == 12_800_000_000)


# Behaviour: a placement on a host drops what it waits for: a job placed by the walk 1 s after the
# one that kept the predictions (a named job of 10 GiB, which the room of 20 GiB takes) means a
# reading of 6 000 000 000 2 s after the first walk (the moment of the prediction for now) meets
# nothing, where the same reading with no placement is recorded, 1 000 000 000 above.
def test_a_placement_on_the_host_drops_its_waiting_predictions() raises:
    var tables = Tables()
    var needs = Needs.shape(Resources.new(1_000, 10 * GIB, 0, Optional[String]()))
    var waiting = tables.submit_with("named-job", spec_of(needs^, 600))
    var id = waiting.id.copy()
    var engine = _walked()
    var placed = walk(engine, one_job(waiting^), NOW_MS + 1_000)
    assert_equal(len(placed), 1)
    assert_true(placed.get(id).value() == host("a"))
    hear(engine, 6_000_000_000, NOW_MS + 2_000)
    assert_true(is_untouched(recorded(engine)))
    var control = _walked()
    _ = walk(control, no_jobs(), NOW_MS + 1_000)
    hear(control, 6_000_000_000, NOW_MS + 2_000)
    var one = met(_reads(6_000_000_000), READ)
    _assert_pairs(recorded(control), 0, one)
    assert_true(one.signed == 1_000_000_000)


# Behaviour: a job the walks find on a host that its predictions did not know drops them: a job
# found on `a` by the walk 20 s after the one that kept the predictions means a reading of
# 6 000 000 000 at 72 s, which meets the prediction for 60 s ahead of the first walk when no job
# appeared (recorded), meets nothing; the walk that found it kept its own predictions, and the next
# walk, at 40 s, finds the same job and keeps its own again, so that a reading at 100 s is the
# moment of the second's prediction for 60 s ahead (the first's, for 80 s, is 20 s late and
# dropped): one pair.
def test_a_job_found_on_the_host_that_its_predictions_did_not_know_drops_them() raises:
    var control = _walked()
    _ = walk(control, no_jobs(), NOW_MS + 20_000)
    hear(control, 6_000_000_000, NOW_MS + 72_000)
    var one = met(_reads(6_000_000_000), _predicted(1))
    _assert_pairs(recorded(control), 1, one)

    var engine = _walked()
    found(engine, "another-servers", Optional[JobRecord](), 3_000)
    _ = walk(engine, no_jobs(), NOW_MS + 20_000)
    hear(engine, 6_000_000_000, NOW_MS + 72_000)
    assert_true(is_untouched(recorded(engine)))
    _ = walk(engine, no_jobs(), NOW_MS + 40_000)
    hear(engine, 7_000_000_000, NOW_MS + 100_000)
    var kept = _memory_pairs(recorded(engine), 1)
    assert_equal(kept[0].pairs, 1)
    assert_equal(kept[1].pairs, 1)


# Behaviour: a commit on the host outside the walk, of a whole-host job, drops what it waits for,
# and so does a walk that does not offer the host: with a prediction for now waiting
# (5 000 000 000 bytes), a reading of 6 000 000 000 2 s later meets nothing after either, where the
# same reading with neither is recorded, 1 000 000 000 above.
def test_a_whole_host_commit_and_a_walk_that_does_not_offer_the_host_drop_its_predictions() raises:
    var control = _walked()
    _ = walk(control, no_jobs(), NOW_MS + 1_000)
    hear(control, 6_000_000_000, NOW_MS + 2_000)
    _assert_pairs(recorded(control), 0, met(_reads(6_000_000_000), READ))

    var whole = _walked()
    room_add(whole, host("a"), Booked.whole_host())
    hear(whole, 6_000_000_000, NOW_MS + 2_000)
    assert_true(is_untouched(recorded(whole)))

    var away = _walked()
    away.set_room(Room.of(OrderedMap[HostId, OpenHost](), List[AllocationRecord]()))
    _ = walk_jobs(away, no_jobs(), OrderedMap[HostId, OpenHost](), at(NOW_MS + 1_000))
    hear(away, 6_000_000_000, NOW_MS + 2_000)
    assert_true(is_untouched(recorded(away)))


# Behaviour: a host with no reading has no predictions to meet: a walk over a host nothing has been
# heard from keeps none, so a reading 70 s on has nothing to be compared with and the host has no
# record.
def test_a_host_with_no_reading_keeps_no_predictions() raises:
    var engine = engine_in(Curves.Shadow)
    _ = walk(engine, no_jobs(), NOW_MS)
    hear(engine, 6 * GIB, NOW_MS + 70_000)
    assert_true(is_untouched(recorded(engine)))


def main() raises:
    test_a_reading_meets_the_predictions_whose_moment_it_is_at_or_after_within_fifteen_seconds()
    test_a_reading_before_a_predictions_moment_leaves_it_waiting()
    test_a_walk_keeps_a_prediction_only_when_the_last_at_the_offset_is_its_spacing_old()
    test_a_placement_on_the_host_drops_its_waiting_predictions()
    test_a_job_found_on_the_host_that_its_predictions_did_not_know_drops_them()
    test_a_whole_host_commit_and_a_walk_that_does_not_offer_the_host_drop_its_predictions()
    test_a_host_with_no_reading_keeps_no_predictions()
    print("test_recorder: PASS")
