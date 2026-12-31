# =============================================================================
# test_hub_beats.mojo: what the hub does with a beat: how a clean run is handed to
# the sink after its grace, which results learn, what is counted for a load that is
# rejected, dropped or read in part, and the bounds on what is kept.
#
# The port of the beat tests of crates/js-usage/src/hub/tests.rs:
# a_clean_run_is_handed_over_after_its_grace_beats_with_its_late_minute,
# a_run_forgotten_by_the_key_source_during_its_grace_is_still_learned,
# the_grace_counts_the_beats_of_the_runs_own_host,
# an_unclean_result_discards_the_minutes_and_a_clean_one_starts_a_grace,
# a_run_that_cannot_be_learned_from_is_counted_by_reason,
# a_rejected_load_is_counted_and_a_load_with_dropped_records_is_still_read,
# the_callers_notes_join_the_counts, the_tail_sinks_counts_are_in_the_hubs,
# dropped_readings_are_tallied_by_host_and_minute_until_the_minute_is_over,
# minutes_are_kept_for_a_bounded_number_of_leases,
# a_host_files_minutes_only_for_leases_the_server_holds_for_it,
# a_panic_when_a_run_is_handed_over_leaves_the_hub_usable (re-expressed over a
# sink that raises, see below) and a_lease_untouched_for_a_day_is_forgotten.
#
# Not ported: a_panic_in_the_sink_leaves_the_hub_usable and
# a_panic_in_the_key_source_leaves_the_hub_usable. `observe` and `key_of` do not
# raise in the Mojo traits, and Mojo has no panic, so these calls cannot fail and
# the failure those tests guard against does not exist (see also the header of
# js_usage/hub.mojo and the README's differences from Rust).
#
# Catches: a run handed over at the acknowledgement (its last partial minute lost) or
# on the first beat of grace or twice; a late minute that begins a series of its own;
# a key asked for after the grace; a grace counted over every host's beats; a run
# learned from a killed job; minutes left on file after an unclean end; a silent skip
# of a run that cannot be learned from; a rejected load handed on; a note of the
# caller's that is lost or overwrites a count; a tail sink hidden from the server; a
# tally reported while readings can still join it; memory that grows with every lease
# a node ever ran; a host that moves another host's series or crowds the table with
# invented ids; a hub left broken by a sink that fails when a run is handed over; a
# lease that never ended staying for ever.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_state import Fake
from js_types import LeaseId
from js_usage import (
    AcceptedResult,
    BeatLoad,
    DropReason,
    Finish,
    GRACE_BEATS,
    HostMinute,
    LoadIn,
    MAX_TRACKS,
    MinuteIn,
    StoreTailSink,
    TRACK_IDLE_MINUTES,
    TailDelta,
    TailSinkCounters,
)
from js_usage.hub import Books, DropKey
from js_usage._ordered import OrderedMap, OrderedSet
from js_usage.hub_kit import (
    Anyone,
    FakeSink,
    Forgetting,
    Keys,
    Minute,
    Nobody,
    OnlyHostOneLeaseOne,
    T0,
    done,
    grace,
    hub_over,
    lease_of,
    minutes,
    quiet_beats,
    results,
    send,
    send_held,
    send_result,
    usage,
    whole,
)
from js_usage.key import ProfileKey
from js_usage.ring import RunMinute
from js_usage.testkit import Wrapped, fresh_fake, host


def _none() -> List[AcceptedResult]:
    return List[AcceptedResult]()


def _at(minute: UInt32, cores_milli: UInt32, ws_bytes: UInt64) -> RunMinute:
    return RunMinute(minute=minute, cores_milli=cores_milli, ws_bytes=ws_bytes)


def test_a_clean_run_is_handed_over_after_its_grace_beats_with_its_late_minute() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake, "run-1-1", "act.build")
    send(hub, "h1", whole(1, minutes(Minute(1, 0, 1000, 100), Minute(1, 1, 2000, 300))), _none())
    send_result(hub, "h1", "run-1-1", 1, Finish.Clean)
    send(hub, "h1", whole(2, minutes(Minute(1, 2, 500, 50), Minute(1, 1, 2500, 200))), _none())
    assert_equal(len(fs[].ended), 0)
    quiet_beats(hub, "h1", 1)
    assert_equal(len(fs[].ended), 1)
    assert_equal(fs[].ended[0].key.as_str(), "act.build")
    assert_true(fs[].ended[0].lease == lease_of(1))
    var series = List[RunMinute]()
    series.append(_at(0, 1000, 100))
    series.append(_at(1, 2500, 300))
    series.append(_at(2, 500, 50))
    assert_true(fs[].ended[0].series.minutes == series)
    assert_equal(fs[].ended[0].series.flags, UInt8(0))
    quiet_beats(hub, "h1", 3)
    assert_equal(len(fs[].ended), 1)
    assert_equal(hub.counters().runs_learned, UInt64(1))


def test_a_run_forgotten_by_the_key_source_during_its_grace_is_still_learned() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = hub_over(fake, Forgetting(ProfileKey.parse("act.build")))
    send(hub, "h1", whole(1, minutes(Minute(1, 0, 1000, 100))), _none())
    send_result(hub, "h1", "run-1-1", 1, Finish.Clean)
    quiet_beats(hub, "h1", grace())
    assert_equal(len(fs[].ended), 1)
    assert_equal(fs[].ended[0].key.as_str(), "act.build")
    assert_equal(hub.counters().runs_without_key, UInt64(0))


def test_the_grace_counts_the_beats_of_the_runs_own_host() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake, "run-1-1", "k")
    send(hub, "h1", whole(1, minutes(Minute(1, 0, 1, 1))), _none())
    send_result(hub, "h1", "run-1-1", 1, Finish.Clean)
    quiet_beats(hub, "h2", 5)
    assert_equal(len(fs[].ended), 0)
    quiet_beats(hub, "h1", grace())
    assert_equal(len(fs[].ended), 1)


def test_an_unclean_result_discards_the_minutes_and_a_clean_one_starts_a_grace() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake, "run-a", "ka", "run-b", "kb", "run-a2", "ka")
    var both = minutes(Minute(1, 0, 1, 1), Minute(2, 0, 1, 1))
    send(hub, "h1", whole(1, both), _none())
    send(
        hub,
        "h1",
        BeatLoad.absent(),
        results(done("run-a", 1, Finish.Unclean), done("run-b", 2, Finish.Clean)),
    )
    quiet_beats(hub, "h1", grace() + 3)
    assert_equal(len(fs[].ended), 1)
    assert_true(fs[].ended[0].lease == lease_of(2))
    assert_equal(hub.counters().runs_without_series, UInt64(0))
    send_result(hub, "h1", "run-a2", 1, Finish.Clean)
    assert_equal(hub.counters().runs_without_series, UInt64(1))


def test_a_run_that_cannot_be_learned_from_is_counted_by_reason() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    send(hub, "h1", whole(1, minutes(Minute(5, 0, 1, 1))), _none())
    send(
        hub,
        "h1",
        BeatLoad.absent(),
        results(done("run-1", 5, Finish.Clean), done("run-3", 9, Finish.Clean)),
    )
    quiet_beats(hub, "h1", 3)
    var counts = hub.counters()
    assert_equal(counts.runs_without_key, UInt64(1))
    assert_equal(counts.runs_without_series, UInt64(1))
    assert_equal(counts.runs_learned, UInt64(0))
    assert_equal(len(fs[].ended), 0)


def test_a_rejected_load_is_counted_and_a_load_with_dropped_records_is_still_read() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    send(hub, "h1", BeatLoad.rejected(), _none())
    assert_equal(len(fs[].observed), 0)
    assert_equal(hub.counters().loads_rejected, UInt64(1))
    send(hub, "h1", BeatLoad.read(_load_of(2), 3), _none())
    assert_equal(len(fs[].observed), 1)
    assert_equal(fs[].observed[0].host, "h1")
    assert_equal(fs[].observed[0].epoch, UInt64(3))
    assert_equal(fs[].observed[0].seq, UInt64(2))
    var counts = hub.counters()
    assert_equal(counts.records_dropped, UInt64(3))
    assert_equal(counts.loads_rejected, UInt64(1))


def _load_of(seq: UInt64) -> LoadIn:
    """A load with no minutes."""
    return whole(seq, List[Minute]()).load.copy()


def test_the_callers_notes_join_the_counts() raises:  # (ported)
    var fake = FakeSink()
    var hub = usage(fake)
    send(hub, "h1", BeatLoad.read(_load_of(1), 2), _none())
    hub.note_records_dropped(4)
    hub.note_fault()
    var counts = hub.counters()
    assert_equal(counts.records_dropped, UInt64(6))
    assert_equal(counts.faults, UInt64(1))
    assert_equal(counts.sink.minutes_deduped, UInt64(7))
    assert_true(counts.tail == TailSinkCounters.zero())
    assert_false(Bool(hub.curves()))
    assert_false(Bool(hub.tail()))


def _tail_edges() -> List[Int64]:
    var edges = List[Int64]()
    for e in [-300_000, -60_000, -10_000, 0, 10_000, 60_000, 300_000]:
        edges.append(Int64(e))
    return edges^


def test_the_tail_sinks_counts_are_in_the_hubs() raises:  # (ported)
    var store = ArcPointer[Wrapped[Fake]](Wrapped[Fake](fresh_fake()))
    store[].set_fail_batch(True)
    var tail = ArcPointer(StoreTailSink(store.copy(), _tail_edges()))
    var fake = FakeSink()
    var fs = fake.state()
    fs[].tail = Optional[ArcPointer[StoreTailSink[Wrapped[Fake]]]](tail.copy())
    var hub = usage(fake)
    assert_true(Bool(hub.tail()))
    var delta = TailDelta()
    delta.backfilled = 1
    hub.tail().value()[].add(delta)
    var failed = False
    try:
        _ = tail[].flush()
    except:
        failed = True
    assert_true(failed)
    var counts = hub.counters()
    assert_equal(counts.tail.writes_failed, UInt64(1))
    assert_equal(counts.sink.minutes_deduped, UInt64(7))


def test_dropped_readings_are_tallied_by_host_and_minute_until_the_minute_is_over() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    fs[].drop_with = Optional[DropReason](DropReason.NoBaseline)
    var hub = usage(fake)
    for seq in range(1, 3):
        send(hub, "h1", whole(UInt64(seq), List[Minute]()), _none())
    assert_equal(hub.counters().loads_dropped, UInt64(2))
    var state = hub.state()
    ref st = state[]
    assert_equal(len(st.books.take_drops(T0)), 0)
    var past = st.books.take_drops(T0 + 1)
    assert_equal(len(past), 1)
    var tally = past.get(DropKey(minute=T0, host=host("h1")))
    assert_true(Bool(tally))
    assert_equal(tally.value().get(DropReason.NoBaseline).value(), UInt32(2))
    assert_equal(len(st.books.drops), 0)


def _minute_in(n: UInt64) -> MinuteIn:
    return MinuteIn(
        lease=lease_of(n),
        minute=0,
        mean_cores_milli=1,
        peak_window_milli=1,
        working_set_max_bytes=1,
    )


def test_minutes_are_kept_for_a_bounded_number_of_leases() raises:  # (ported)
    var h1 = host("h1")
    var held = OrderedSet[LeaseId]()
    for n in range(MAX_TRACKS + 1):
        _ = held.insert(lease_of(UInt64(n)))
    var books = Books(T0)
    for n in range(MAX_TRACKS + 1):
        var one = List[MinuteIn]()
        one.append(_minute_in(UInt64(n)))
        books.add_minutes(h1, one, held, T0)
    assert_equal(len(books.running), MAX_TRACKS)
    assert_equal(books.counts.minutes_refused, UInt64(1))
    var again = List[MinuteIn]()
    again.append(_minute_in(0))
    books.add_minutes(h1, again, held, T0)
    assert_equal(books.counts.minutes_refused, UInt64(1))


def test_a_host_files_minutes_only_for_leases_the_server_holds_for_it() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake, "run-1-1", "k")
    var invented = List[Minute]()
    for n in range(100, 100 + 2 * MAX_TRACKS):
        invented.append(Minute(UInt64(n), 0, 1, 1))
    send_held(hub, "h1", whole(1, invented), _none(), OnlyHostOneLeaseOne())
    var state = hub.state()
    ref st = state[]
    assert_equal(len(st.books.running), 0)
    assert_equal(hub.counters().minutes_unheld, UInt64(len(invented)))
    assert_equal(hub.counters().minutes_refused, UInt64(0))

    send_held(hub, "h1", whole(100, minutes(Minute(1, 0, 1000, 100))), _none(), OnlyHostOneLeaseOne())
    var theirs = minutes(Minute(1, 0, 9000, 900), Minute(1, 1, 9000, 900))
    send(hub, "h2", whole(1, theirs), _none())
    var before = hub.counters().minutes_unheld
    assert_equal(before, UInt64(len(invented) + 2))

    send_held(
        hub,
        "h1",
        BeatLoad.absent(),
        results(done("run-1-1", 1, Finish.Clean)),
        OnlyHostOneLeaseOne(),
    )
    send(hub, "h2", whole(2, theirs), _none())
    assert_equal(hub.counters().minutes_unheld, before + 2)
    quiet_beats(hub, "h1", grace())
    assert_equal(len(fs[].ended), 1)
    var only = List[RunMinute]()
    only.append(_at(0, 1000, 100))
    assert_true(fs[].ended[0].series.minutes == only)


def test_a_panic_when_a_run_is_handed_over_leaves_the_hub_usable() raises:  # (ported)
    # Re-expressed: Mojo has no panic to catch, so the sink raises a fault.
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake, "run-1-1", "k")
    send(hub, "h1", whole(1, minutes(Minute(1, 0, 1000, 100))), _none())
    send_result(hub, "h1", "run-1-1", 1, Finish.Clean)
    fs[].fail = True
    quiet_beats(hub, "h1", grace())
    assert_equal(hub.counters().runs_learned, UInt64(0))
    assert_equal(hub.counters().faults, UInt64(1))
    send(hub, "h1", whole(2, List[Minute]()), _none())
    assert_equal(len(fs[].observed), 2)


def test_a_lease_untouched_for_a_day_is_forgotten() raises:  # (ported)
    var fake = FakeSink()
    var hub = usage(fake, "run-1", "k")
    send(hub, "h1", whole(1, minutes(Minute(1, 0, 1, 1), Minute(2, 0, 1, 1))), _none())
    send_result(hub, "h1", "run-1", 2, Finish.Clean)
    var state = hub.state()
    ref st = state[]
    st.books.expire(T0 + TRACK_IDLE_MINUTES)
    assert_equal(len(st.books.running), 1)
    assert_equal(len(st.books.ending), 1)
    st.books.expire(T0 + TRACK_IDLE_MINUTES + 1)
    assert_equal(len(st.books.running), 0)
    assert_equal(len(st.books.ending), 0)


def test_the_helpers_of_the_beat_tests_answer_as_named() raises:
    """The lease holders answer for every lease, none, or one; a key source knows
    the runs it was given and no other."""
    assert_true(Anyone().holds(lease_of(9), host("h9")))
    assert_false(Nobody().holds(lease_of(1), host("h1")))
    var one = OnlyHostOneLeaseOne()
    assert_true(one.holds(lease_of(1), host("h1")))
    assert_false(one.holds(lease_of(2), host("h1")))
    assert_false(one.holds(lease_of(1), host("h2")))
    var keys = Keys().with_key("run", ProfileKey.parse("k"))
    assert_true(Bool(keys.key_of("run")))
    assert_false(Bool(keys.key_of("other")))
    assert_equal(Int(GRACE_BEATS), grace())


def main() raises:
    test_a_clean_run_is_handed_over_after_its_grace_beats_with_its_late_minute()
    test_a_run_forgotten_by_the_key_source_during_its_grace_is_still_learned()
    test_the_grace_counts_the_beats_of_the_runs_own_host()
    test_an_unclean_result_discards_the_minutes_and_a_clean_one_starts_a_grace()
    test_a_run_that_cannot_be_learned_from_is_counted_by_reason()
    test_a_rejected_load_is_counted_and_a_load_with_dropped_records_is_still_read()
    test_the_callers_notes_join_the_counts()
    test_the_tail_sinks_counts_are_in_the_hubs()
    test_dropped_readings_are_tallied_by_host_and_minute_until_the_minute_is_over()
    test_minutes_are_kept_for_a_bounded_number_of_leases()
    test_a_host_files_minutes_only_for_leases_the_server_holds_for_it()
    test_a_panic_when_a_run_is_handed_over_leaves_the_hub_usable()
    test_a_lease_untouched_for_a_day_is_forgotten()
    test_the_helpers_of_the_beat_tests_answer_as_named()
    print("test_hub_beats: PASS")
