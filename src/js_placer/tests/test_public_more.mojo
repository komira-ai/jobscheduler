# =============================================================================
# test_public_more.mojo: the public items of the package no other test calls: the offsets the
# curve view records, the words the curve and kind modes and a term source write, the saturating
# product, the figures of the predictions a host's sum met, the ledger's picture of the live
# allocations, and the views and settings of the curve mode and of the telemetry.
#
# Covers `term_offsets_ms`, `record_offsets_ms`, `TermSource.write_to`, `Curves.write_to`,
# `KindCurves.write_to`, `Errors`, `HostErrors` (`index`, `of`, `add`), `CurveSettings`,
# `HostMemoryShadow`, `MemoryShadowView`, `CurveView` of js_placer/curves.mojo,
# `HostLoad` and `Telemetry` of js_placer/telemetry.mojo, `Pictured` (`of`, `on`, `add`) of
# js_placer/room.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked
from js_placer import (
    ClassChecks,
    CurveChecks,
    CurveHosts,
    CurveSettings,
    CurveView,
    Curves,
    Errors,
    HostErrors,
    HostLoad,
    HostMemoryShadow,
    KindCurves,
    MemoryClassChecks,
    MemoryCurveHosts,
    MemoryShadowView,
    Pictured,
    RecordDefinition,
    RecordResource,
    RunFit,
    SumView,
    Telemetry,
    TermSource,
)
from js_placer.curves import TermTotals, record_offsets_ms, term_offsets_ms
from js_placer.testing import Tables, host
from js_sched import LoadCounters, LoadView
from js_sched.ordered import set_contains
from js_sizing import GIB
from js_types import HostId


# The hosts `a` and `b` as a list.
def _names(a: String, b: String) raises -> List[HostId]:
    var out = List[HostId]()
    out.append(host(a))
    out.append(host(b))
    return out^


# The two figures of a term total.
def _pair(first: UInt64, second: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(first)
    out.append(second)
    return out^


# The view of a host charged by its bookings, with a newest window of 3000 m.
def _view() -> LoadView:
    return LoadView(
        fallback=False,
        measured_cpu_millis=Optional[UInt32](3_000),
        measured_newest_cpu_millis=Optional[UInt32](3_000),
        measured_busy_cpu_millis=Optional[UInt32](2_500),
        working_set_bytes=Optional[UInt64](GIB),
        left_cpu_millis=4_000,
        left_memory_bytes=2 * GIB,
        predicted_cpu_millis=5_000,
        uncovered_cpu_millis=1_000,
        predicted_memory_bytes=3 * GIB,
        uncovered_memory_bytes=GIB,
        vm_cpu_millis=0,
        vm_memory_bytes=0,
        cold_this_window=2,
        implausible_lease_cpu=False,
        implausible_idle=True,
        unchecked_usec=7,
    )


# The allocation of the job `id`, placed on the host `on`.
def _hold(mut tables: Tables, id: String, on: String) raises -> AllocationRecord:
    return tables.hold(id, host(on), Booked.shape(1_000, GIB, 0, 0, 0))




# Asserts that the CPU terms of a curve host are added up now and 60 s ahead, and the
# predictions of its sum are kept now, 60 s, 300 s and 900 s ahead, in milliseconds. Catches an
# offset missing, misordered or in seconds.
def test_the_offsets_a_host_is_recorded_at_are_now_and_the_minutes_ahead() raises:
    var terms = term_offsets_ms()
    assert_equal(len(terms), 2)
    assert_equal(terms[0], UInt64(0))
    assert_equal(terms[1], UInt64(60_000))
    var records = record_offsets_ms()
    assert_equal(len(records), 4)
    assert_equal(records[0], UInt64(0))
    assert_equal(records[1], UInt64(60_000))
    assert_equal(records[2], UInt64(300_000))
    assert_equal(records[3], UInt64(900_000))


# Asserts that a term source, a curve mode and a kind mode are written as the words their
# formatting gives: the sources by their labels (`class`, `target`, `kind`, `flat`, `named`),
# the curve modes as the flag spells them (`off`, `shadow`, `on`) and the kind modes as Rust's
# `Debug` does (`Off`, `Shadow`, `On`). Catches a mode written as another, or in the other
# spelling.
def test_a_source_and_a_mode_are_written_as_their_words() raises:
    assert_equal(String(TermSource.Class), "class")
    assert_equal(String(TermSource.Target), "target")
    assert_equal(String(TermSource.Kind), "kind")
    assert_equal(String(TermSource.Flat), "flat")
    assert_equal(String(TermSource.Named), "named")
    assert_equal(String(Curves.Off), "off")
    assert_equal(String(Curves.Shadow), "shadow")
    assert_equal(String(Curves.On), "on")
    assert_equal(String(KindCurves.Off), "Off")
    assert_equal(String(KindCurves.Shadow), "Shadow")
    assert_equal(String(KindCurves.On), "On")


# Asserts that a count of errors starts at nothing and takes each pair with its sign and its
# distance: 10 read against 4 is +6 over 1 pair, then 3 against 8 makes the sum +1, the
# distance 11 and 2 pairs, and the largest number read against 0 adds its whole size to both.
# Catches a distance taken with the sign, a sign lost, and a pair not counted.
def test_errors_sum_what_was_read_beyond_what_was_predicted() raises:
    var errors = Errors()
    assert_equal(errors.signed, Int128(0))
    assert_equal(errors.absolute, UInt128(0))
    assert_equal(errors.pairs, UInt64(0))
    errors.add(10, 4)
    assert_equal(errors.signed, Int128(6))
    assert_equal(errors.absolute, UInt128(6))
    assert_equal(errors.pairs, UInt64(1))
    errors.add(3, 8)
    assert_equal(errors.signed, Int128(1))
    assert_equal(errors.absolute, UInt128(11))
    assert_equal(errors.pairs, UInt64(2))
    errors.add(UInt64.MAX, 0)
    assert_equal(errors.signed, Int128(1) + Int128(UInt64.MAX))
    assert_equal(errors.absolute, UInt128(11) + UInt128(UInt64.MAX))
    assert_equal(errors.pairs, UInt64(3))
    assert_true(errors == errors)
    assert_false(errors == Errors())


# Asserts that the figures of a host's sixteen counts are kept at the index its resource, offset
# and definition name: the CPU's eight at 0 to 7 (two for each offset, the first definition
# first) and the memory's at 8 to 15, and none for an offset that is not one of the four.
# Catches a resource, offset or definition read as another, and an offset past the last or
# below the first kept.
def test_the_figures_of_a_host_are_kept_at_the_index_the_resource_offset_and_definition_name() raises:
    var resources = RecordResource.all()
    var definitions = RecordDefinition.all()
    for r in range(len(resources)):
        for offset in range(4):
            for d in range(len(definitions)):
                var at = HostErrors.index(resources[r], offset, definitions[d])
                assert_true(Bool(at))
                assert_equal(at.value(), r * 8 + offset * 2 + d)
    assert_equal(HostErrors.index(RecordResource.Cpu, 0, RecordDefinition.Ended0).value(), 0)
    assert_equal(HostErrors.index(RecordResource.Cpu, 3, RecordDefinition.Survivor).value(), 7)
    assert_equal(HostErrors.index(RecordResource.Memory, 0, RecordDefinition.Ended0).value(), 8)
    assert_equal(HostErrors.index(RecordResource.Memory, 3, RecordDefinition.Survivor).value(), 15)
    assert_false(Bool(HostErrors.index(RecordResource.Cpu, 4, RecordDefinition.Ended0)))
    assert_false(Bool(HostErrors.index(RecordResource.Memory, 4, RecordDefinition.Survivor)))
    assert_false(Bool(HostErrors.index(RecordResource.Cpu, -1, RecordDefinition.Ended0)))


# Asserts that a pair counted for one resource, offset and definition is read back there and
# nowhere else, that a pair at an offset that is not one of the four is not counted, and that
# such an offset reads as nothing: two CPU pairs (10 against 4, 3 against 8) at the second
# offset by the second definition read +1, 11 and 2 pairs there, a memory pair of 100 against
# 100 reads 0, 0 and 1 pair at its own place, and the three pairs are all the sixteen counts
# hold. Catches a pair counted at the wrong place, a pair at a missing offset counted, and an
# offset past the last read as a count.
def test_a_pair_is_counted_where_it_was_added_and_nowhere_else() raises:
    var errors = HostErrors()
    var resources = RecordResource.all()
    var definitions = RecordDefinition.all()
    for r in range(len(resources)):
        for offset in range(4):
            for d in range(len(definitions)):
                assert_true(errors.of(resources[r], offset, definitions[d]) == Errors())
    errors.add(RecordResource.Cpu, 1, RecordDefinition.Survivor, 10, 4)
    errors.add(RecordResource.Cpu, 1, RecordDefinition.Survivor, 3, 8)
    errors.add(RecordResource.Memory, 1, RecordDefinition.Survivor, 100, 100)
    errors.add(RecordResource.Cpu, 4, RecordDefinition.Survivor, 1, 2)
    errors.add(RecordResource.Cpu, -1, RecordDefinition.Ended0, 1, 2)
    var cpu = errors.of(RecordResource.Cpu, 1, RecordDefinition.Survivor)
    assert_equal(cpu.signed, Int128(1))
    assert_equal(cpu.absolute, UInt128(11))
    assert_equal(cpu.pairs, UInt64(2))
    var memory = errors.of(RecordResource.Memory, 1, RecordDefinition.Survivor)
    assert_equal(memory.signed, Int128(0))
    assert_equal(memory.absolute, UInt128(0))
    assert_equal(memory.pairs, UInt64(1))
    assert_true(errors.of(RecordResource.Cpu, 1, RecordDefinition.Ended0) == Errors())
    assert_true(errors.of(RecordResource.Memory, 1, RecordDefinition.Ended0) == Errors())
    assert_true(errors.of(RecordResource.Cpu, 4, RecordDefinition.Survivor) == Errors())
    assert_true(errors.of(RecordResource.Cpu, -1, RecordDefinition.Ended0) == Errors())
    var pairs = UInt64(0)
    for r in range(len(resources)):
        for offset in range(4):
            for d in range(len(definitions)):
                pairs += errors.of(resources[r], offset, definitions[d]).pairs
    assert_equal(pairs, UInt64(3))


# Asserts that the settings of the curve mode start as the defaults say, every host booking CPU
# and memory by curve and the kinds' curves on, that settings built from named hosts and a kind
# mode hold what they were given, and that two settings are equal only when their hosts, kinds
# and memory hosts all are. Catches a default that names a host, a field dropped by the
# constructor, and an equality that ignores a field.
def test_the_settings_of_the_curve_mode_hold_their_hosts_kinds_and_memory_hosts() raises:
    var settings = CurveSettings()
    assert_equal(len(settings.hosts.hosts), 0)
    assert_true(settings.hosts.books(host("a")))
    assert_true(settings.kinds == KindCurves.On)
    assert_equal(len(settings.memory_hosts.hosts), 0)
    assert_true(settings.memory_hosts.books(host("zz")))
    var named = CurveSettings(
        CurveHosts.new(_names("b", "a")), KindCurves.Shadow, MemoryCurveHosts.new(_names("m2", "m1"))
    )
    assert_equal(len(named.hosts.hosts), 2)
    assert_true(named.hosts.books(host("a")))
    assert_false(named.hosts.books(host("c")))
    assert_true(named.kinds == KindCurves.Shadow)
    assert_true(named.memory_hosts.books(host("m1")))
    assert_false(named.memory_hosts.books(host("m3")))
    var same = CurveSettings(
        CurveHosts.new(_names("a", "b")), KindCurves.Shadow, MemoryCurveHosts.new(_names("m1", "m2"))
    )
    assert_true(named == same)
    assert_false(named != same)
    var other_kinds = CurveSettings(
        CurveHosts.new(_names("a", "b")), KindCurves.On, MemoryCurveHosts.new(_names("m1", "m2"))
    )
    assert_true(named != other_kinds)
    var other_hosts = CurveSettings(
        CurveHosts.new(_names("a", "c")), KindCurves.Shadow, MemoryCurveHosts.new(_names("m1", "m2"))
    )
    assert_true(named != other_hosts)
    var other_memory = CurveSettings(
        CurveHosts.new(_names("a", "b")), KindCurves.Shadow, MemoryCurveHosts.new(_names("m1", "m3"))
    )
    assert_true(named != other_memory)
    assert_true(settings != named)


# Asserts that a host's memory shadow starts with no reading, no sum and no refusal for want of
# swap, and holds what it is given: a reading of 5 bytes, a largest total of 7, a judged sum of
# (1, 2, 3) and a refusal. Catches a default that shows a reading and a field swapped for
# another.
def test_a_host_memory_shadow_starts_empty_and_holds_what_it_is_given() raises:
    var empty = HostMemoryShadow()
    assert_false(Bool(empty.measured_bytes))
    assert_false(Bool(empty.remaining_bytes))
    assert_false(Bool(empty.judged))
    assert_false(empty.no_swap)
    var given = HostMemoryShadow(
        Optional[UInt64](5), Optional[UInt64](7), Optional[SumView](SumView(1, 2, 3)), True
    )
    assert_equal(given.measured_bytes.value(), UInt64(5))
    assert_equal(given.remaining_bytes.value(), UInt64(7))
    assert_true(given.judged.value() == SumView(1, 2, 3))
    assert_true(given.no_swap)


# Asserts that the memory shadow of a view starts with no placement counted and no host, and
# keeps a host's shadow by host: after one host is put its shadow is read back and another host
# has none. Catches a count that starts above 0 and a host's figures kept for another host.
def test_the_memory_shadow_view_starts_empty_and_keeps_each_hosts_shadow() raises:
    var view = MemoryShadowView()
    assert_equal(view.remaining_same, UInt64(0))
    assert_equal(view.remaining_sooner, UInt64(0))
    assert_equal(view.remaining_later, UInt64(0))
    assert_equal(view.remaining_sooner_ms, UInt64(0))
    assert_equal(len(view.hosts), 0)
    var shadow = HostMemoryShadow()
    shadow.no_swap = True
    view.hosts.insert(host("a"), shadow^)
    view.remaining_sooner = 2
    view.remaining_sooner_ms = 900
    assert_equal(len(view.hosts), 1)
    assert_true(view.hosts.get(host("a")).value().no_swap)
    assert_false(Bool(view.hosts.get(host("b"))))
    assert_equal(view.remaining_sooner, UInt64(2))
    assert_equal(view.remaining_sooner_ms, UInt64(900))
    assert_equal(view.remaining_same, UInt64(0))


# Asserts that the curve view starts with no class counted, no check passed, no host and no
# prediction, and keeps what is put in it by host: a peak of 5000 m, a sum, the terms of the
# class source and the figures of a prediction, each read back for its own host only. Catches a
# default that counts, and a map kept under another host.
def test_the_curve_view_starts_empty_and_keeps_each_hosts_figures() raises:
    var view = CurveView()
    assert_equal(view.curve_classes, UInt64(0))
    assert_equal(view.flat_classes, UInt64(0))
    assert_true(view.checks == ClassChecks())
    assert_equal(len(view.host_peaks), 0)
    assert_equal(len(view.host_sums), 0)
    assert_equal(len(view.host_terms), 0)
    assert_equal(len(view.predictions), 0)
    assert_equal(view.memory_curve_classes, UInt64(0))
    assert_equal(view.memory_flat_classes, UInt64(0))
    assert_true(view.memory_checks == MemoryClassChecks())
    view.curve_classes = 4
    view.host_peaks.insert(host("a"), 5_000)
    view.host_sums.insert(host("a"), SumView(1_000, 5_000, 2_000))
    var totals = TermTotals()
    totals.insert(TermSource.Class, _pair(3, 4))
    view.host_terms.insert(host("a"), totals^)
    var errors = HostErrors()
    errors.add(RecordResource.Cpu, 0, RecordDefinition.Ended0, 9, 7)
    view.predictions.insert(host("a"), errors^)
    assert_equal(view.curve_classes, UInt64(4))
    assert_equal(view.host_peaks.get(host("a")).value(), UInt64(5_000))
    assert_true(view.host_sums.get(host("a")).value() == SumView(1_000, 5_000, 2_000))
    assert_true(view.host_terms.get(host("a")).value().get(TermSource.Class).value() == _pair(3, 4))
    var predicted = view.predictions.get(host("a")).value().of(
        RecordResource.Cpu, 0, RecordDefinition.Ended0
    )
    assert_equal(predicted.signed, Int128(2))
    assert_equal(predicted.pairs, UInt64(1))
    assert_false(Bool(view.host_peaks.get(host("b"))))
    assert_false(Bool(view.host_sums.get(host("b"))))
    assert_false(Bool(view.host_terms.get(host("b"))))
    assert_false(Bool(view.predictions.get(host("b"))))


# Asserts that the telemetry starts with no admission counted, no host, an empty fit and no
# check counted, and keeps a host's load as it was given: the CPU and memory it offers and how
# it is charged, for that host only. Catches a default that counts and a load kept under another
# host.
def test_the_telemetry_starts_empty_and_keeps_each_hosts_load() raises:
    var telemetry = Telemetry()
    assert_true(telemetry.counters == LoadCounters())
    assert_equal(len(telemetry.hosts), 0)
    assert_true(telemetry.fit == RunFit())
    assert_true(telemetry.checks == CurveChecks())
    telemetry.hosts.insert(host("a"), HostLoad(8_000, 16 * GIB, _view()))
    assert_equal(len(telemetry.hosts), 1)
    var load = telemetry.hosts.get(host("a")).value().copy()
    assert_equal(load.cpu_capacity_millis, UInt64(8_000))
    assert_equal(load.memory_capacity_bytes, 16 * GIB)
    assert_true(load.load == _view())
    assert_false(Bool(telemetry.hosts.get(host("b"))))


# Asserts that the picture of the live allocations holds each host's allocations as a sorted set:
# the empty picture holds none for any host; one made of three allocations (two on a, one on b)
# holds the two for a in order, the one for b, and none for c; adding an allocation of a puts it
# among a's in order, and adding one already there changes nothing. Catches an allocation kept
# for another host, a list out of order, and a repeated allocation.
def test_the_picture_of_the_live_allocations_holds_each_hosts_as_a_sorted_set() raises:
    var tables = Tables()
    var first = _hold(tables, "one", "a")
    var second = _hold(tables, "two", "a")
    var third = _hold(tables, "three", "b")
    var fourth = _hold(tables, "four", "a")
    assert_equal(len(Pictured().on(host("a"))), 0)
    var live = List[AllocationRecord]()
    live.append(first.copy())
    live.append(second.copy())
    live.append(third.copy())
    var picture = Pictured.of(live)
    var on_a = picture.on(host("a"))
    assert_equal(len(on_a), 2)
    assert_true(on_a[0] < on_a[1])
    assert_true(set_contains(on_a, first.allocation_id))
    assert_true(set_contains(on_a, second.allocation_id))
    var on_b = picture.on(host("b"))
    assert_equal(len(on_b), 1)
    assert_true(on_b[0] == third.allocation_id)
    assert_equal(len(picture.on(host("c"))), 0)
    picture.add(fourth)
    var more = picture.on(host("a"))
    assert_equal(len(more), 3)
    assert_true(more[0] < more[1])
    assert_true(more[1] < more[2])
    assert_true(set_contains(more, fourth.allocation_id))
    picture.add(fourth)
    picture.add(first)
    assert_equal(len(picture.on(host("a"))), 3)
    assert_equal(len(picture.on(host("b"))), 1)


def main() raises:
    test_the_offsets_a_host_is_recorded_at_are_now_and_the_minutes_ahead()
    test_a_source_and_a_mode_are_written_as_their_words()
    test_errors_sum_what_was_read_beyond_what_was_predicted()
    test_the_figures_of_a_host_are_kept_at_the_index_the_resource_offset_and_definition_name()
    test_a_pair_is_counted_where_it_was_added_and_nowhere_else()
    test_the_settings_of_the_curve_mode_hold_their_hosts_kinds_and_memory_hosts()
    test_a_host_memory_shadow_starts_empty_and_holds_what_it_is_given()
    test_the_memory_shadow_view_starts_empty_and_keeps_each_hosts_shadow()
    test_the_curve_view_starts_empty_and_keeps_each_hosts_figures()
    test_the_telemetry_starts_empty_and_keeps_each_hosts_load()
    test_the_picture_of_the_live_allocations_holds_each_hosts_as_a_sorted_set()
    print("test_public_more: PASS")
