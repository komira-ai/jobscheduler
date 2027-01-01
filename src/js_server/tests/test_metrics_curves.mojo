# =============================================================================
# test_metrics_curves.mojo: the curve and memory-shadow families of a scrape,
# each written from a view built by hand, and the per-host booked gauges.
#
# Ported from crates/js-lease-server/src/metrics/tests.rs:
# `a_refusal_is_written_with_its_host_and_reason_labels`,
# `a_curve_view_is_written_as_its_classes_and_each_hosts_peak` and
# `the_curve_families_are_written_only_when_there_is_a_view`;
# memory_shadow_tests.rs `a_memory_shadow_view_is_written_as_its_verdicts_and_
# each_hosts_reading_and_charge`; and booked_tests.rs `a_curve_hosts_booked_is_
# its_sum_now_with_the_flat_bookings_and_the_maximum_beside_it`, `the_
# prediction_records_are_written_by_host_resource_offset_and_definition`, `a_
# hosts_booked_is_read_from_the_views_sum_now_and_the_allocations_stay_its_flat_
# bookings` and `each_curve_hosts_cpu_terms_are_written_by_source_and_offset`.
#
# Not ported here: the Rust tests that read the views off a running server
# (`a_scrape_reads_the_memory_shadow_view_of_a_placer_in_shadow`, `a_scrape_
# reads_the_curve_view_of_a_placer_at_on_and_none_otherwise`, `get_metrics_at_
# on_answers_the_curve_classes_and_each_curve_hosts_peak`) are in
# test_metrics_placer.mojo, over the scrape's functions and not a listener.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer import CurveView, MemoryShadowView, SumView
from js_placer.curves import (
    ClassChecks,
    HostErrors,
    HostMemoryShadow,
    MemoryClassChecks,
    RecordDefinition,
    RecordResource,
    TermSource,
)
from js_sched.ordered import OrderedMap
from js_server.metrics_render import render
from js_server.metrics_snapshot import HostSeen, Snapshot, bookings, split_of
from js_server_metrics import Recorder
from js_server_passes.limits import JobLimits
from js_server_passes.testing import booked_share, placed, spec
from js_server_passes.testing_rig import PassRig
from js_types import HostId

comptime GIB = UInt64(1) << 30


def _lines_of(text: String, name: String) -> List[String]:
    """The sample lines of the family `name` of `text`, after its HELP and TYPE
    lines."""
    var out = List[String]()
    var inside = False
    for line in text.split("\n"):
        var one = String(line)
        if one.startswith("# TYPE " + name + " "):
            inside = True
            continue
        if inside:
            if one.startswith("#") or one.byte_length() == 0:
                break
            out.append(one)
    return out^


def _assert_lines(text: String, name: String, want: List[String]) raises:
    var got = _lines_of(text, name)
    assert_equal(len(got), len(want), name + ": " + String(len(got)) + " lines")
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _plain(curves: Optional[CurveView], memory: Optional[MemoryShadowView]) -> Snapshot:
    var seen = Snapshot()
    seen.curves = curves.copy()
    seen.memory = memory.copy()
    return seen^


def _seen(
    name: String, cpu: UInt64, memory: UInt64, flat_cpu: UInt64, flat_memory: UInt64, cpu_sum: Optional[SumView], memory_sum: Optional[SumView]
) raises -> HostSeen:
    """A host of 8 cores and 16 GiB booked `cpu` and `memory`, with flat
    bookings and sums."""
    var seen = HostSeen(_host(name))
    seen.cpu = split_of(8_000, cpu)
    seen.memory = split_of(16 * GIB, memory)
    seen.cpu_flat = flat_cpu
    seen.memory_flat = flat_memory
    seen.cpu_sum = cpu_sum
    seen.memory_sum = memory_sum
    return seen^


def test_a_refusal_is_written_with_its_host_and_reason_labels() raises:
    """A refusal the recorder was told is one line of the counter, labelled
    with its host and its reason."""
    var recorder = Recorder()
    recorder.placement_refused("h", "cpu")
    var text = render(Snapshot(), recorder)
    assert_true("\njs_placement_refusals_total{host=\"h\",reason=\"cpu\"} 1\n" in text, text)


def test_a_curve_view_is_written_as_its_classes_and_each_hosts_peak() raises:
    """The curve families of a view: the classes by state (3 and 5, so a swap
    shows), the four CPU checks and the six memory checks each with its own
    count in label order, and each host's peak in host order, the peaks the last
    family of the scrape."""
    var view = CurveView()
    view.curve_classes = 3
    view.flat_classes = 5
    view.checks.scored = 7
    view.checks.shaped = 2
    view.checks.calibrated = 6
    view.checks.usable = 4
    view.checks.all = 1
    view.memory_curve_classes = 7
    view.memory_flat_classes = 11
    view.memory_checks.scored = 9
    view.memory_checks.shaped = 8
    view.memory_checks.held_out = 6
    view.memory_checks.exact_peak = 5
    view.memory_checks.series_whole = 4
    view.memory_checks.spread = 3
    view.memory_checks.all = 2
    view.host_peaks.insert(_host("host-b"), 0)
    view.host_peaks.insert(_host("host-a"), 12_250)
    var text = render(_plain(Optional[CurveView](view^), Optional[MemoryShadowView]()), Recorder())
    var classes = String("# TYPE js_curve_classes gauge\njs_curve_classes{state=\"curve\"} 3\njs_curve_classes{state=\"flat\"} 5\n")
    assert_true(classes in text, text)
    var checks = String(
        "# TYPE js_curve_class_checks gauge\n"
        'js_curve_class_checks{check="all"} 1\n'
        'js_curve_class_checks{check="calibrated"} 6\n'
        'js_curve_class_checks{check="scored"} 7\n'
        'js_curve_class_checks{check="shaped"} 2\n'
        'js_curve_class_checks{check="usable"} 4\n'
    )
    assert_true(checks in text, text)
    var memory = String(
        "# TYPE js_memory_curve_classes gauge\n"
        'js_memory_curve_classes{state="curve"} 7\n'
        'js_memory_curve_classes{state="flat"} 11\n'
    )
    assert_true(memory in text, text)
    var memory_checks = String(
        "# TYPE js_memory_curve_class_checks gauge\n"
        'js_memory_curve_class_checks{check="all"} 2\n'
        'js_memory_curve_class_checks{check="exact_peak"} 5\n'
        'js_memory_curve_class_checks{check="held_out"} 6\n'
        'js_memory_curve_class_checks{check="scored"} 9\n'
        'js_memory_curve_class_checks{check="series_whole"} 4\n'
        'js_memory_curve_class_checks{check="shaped"} 8\n'
        'js_memory_curve_class_checks{check="spread"} 3\n'
    )
    assert_true(memory_checks in text, text)
    var peaks = String(
        "# TYPE js_host_cpu_booked_peak_millicores gauge\n"
        'js_host_cpu_booked_peak_millicores{host="host-a"} 12250\n'
        'js_host_cpu_booked_peak_millicores{host="host-b"} 0\n'
    )
    assert_true(peaks in text, text)
    assert_true(text.endswith(peaks), "the peaks are the last family:\n" + text)


def test_the_curve_families_are_written_only_when_there_is_a_view() raises:
    """A scrape with no curve view writes neither curve family; one with an
    empty view writes both with their zero lines and no host line."""
    var text = render(Snapshot(), Recorder())
    assert_false("js_curve_classes" in text, text)
    assert_false("js_host_cpu_booked_peak_millicores" in text, text)
    var empty = render(_plain(Optional[CurveView](CurveView()), Optional[MemoryShadowView]()), Recorder())
    assert_true("js_curve_classes{state=\"curve\"} 0\njs_curve_classes{state=\"flat\"} 0\n" in empty, empty)
    assert_true("js_curve_class_checks{check=\"all\"} 0\n" in empty, empty)
    assert_true("js_memory_curve_class_checks{check=\"all\"} 0\n" in empty, empty)
    assert_true(
        "js_memory_curve_classes{state=\"curve\"} 0\njs_memory_curve_classes{state=\"flat\"} 0\n" in empty, empty
    )
    assert_true("# TYPE js_host_cpu_booked_peak_millicores gauge\n" in empty, empty)
    assert_false("js_host_cpu_booked_peak_millicores{" in empty, empty)


def test_a_memory_shadow_view_is_written_as_its_verdicts_and_each_hosts_reading_and_charge() raises:
    """The memory shadow's families of a view: the placements by verdict (5, 8
    and 4), the milliseconds the sooner ones would have gained (9000), and per
    host in host order its last reading and charge, left out for a host with
    none, and whether the last walk refused it for want of swap (1 and 0); the
    deleted projection's families are not written, and a scrape with no view
    writes none of them."""
    var seen = HostMemoryShadow()
    seen.measured_bytes = Optional[UInt64](UInt64(5) << 30)
    seen.remaining_bytes = Optional[UInt64](UInt64(2) << 30)
    seen.no_swap = True
    var view = MemoryShadowView()
    view.remaining_same = 5
    view.remaining_sooner = 8
    view.remaining_later = 4
    view.remaining_sooner_ms = 9_000
    view.hosts.insert(_host("host-b"), HostMemoryShadow())
    view.hosts.insert(_host("host-a"), seen^)
    var none = render(Snapshot(), Recorder())
    for absent in [
        "js_host_memory_measured_bytes",
        "js_memory_remaining_max",
        "js_host_memory_remaining_max",
        "js_host_memory_no_swap",
    ]:
        assert_false(String(absent) in none, String(absent))
    var text = render(_plain(Optional[CurveView](), Optional[MemoryShadowView](view^)), Recorder())
    var wanted = List[String]()
    wanted.append(
        "# TYPE js_memory_remaining_max_placements_total counter\n"
        'js_memory_remaining_max_placements_total{verdict="same"} 5\n'
        'js_memory_remaining_max_placements_total{verdict="sooner"} 8\n'
        'js_memory_remaining_max_placements_total{verdict="later"} 4\n'
    )
    wanted.append(
        "# TYPE js_memory_remaining_max_sooner_milliseconds_total counter\n"
        "js_memory_remaining_max_sooner_milliseconds_total 9000\n"
    )
    wanted.append(
        '# TYPE js_host_memory_measured_bytes gauge\njs_host_memory_measured_bytes{host="host-a"} 5368709120\n# HELP'
    )
    wanted.append(
        '# TYPE js_host_memory_remaining_max_bytes gauge\njs_host_memory_remaining_max_bytes{host="host-a"} 2147483648\n# HELP'
    )
    wanted.append(
        "# TYPE js_host_memory_no_swap gauge\n"
        'js_host_memory_no_swap{host="host-a"} 1\n'
        'js_host_memory_no_swap{host="host-b"} 0\n'
    )
    for i in range(len(wanted)):
        assert_true(wanted[i] in text, wanted[i] + "\n" + text)
    for absent in [
        'js_host_memory_measured_bytes{host="host-b"}',
        'js_host_memory_remaining_max_bytes{host="host-b"}',
        "js_memory_curve_placements_total",
        "js_memory_curve_sooner_milliseconds_total",
        "js_memory_curve_on_admitted_shadow_refused_total",
        "js_host_memory_projected_bytes",
        "js_host_memory_projection_checks_total",
        "js_host_memory_projection_low_total",
        "js_host_memory_projection_short_bytes_total",
        "js_host_memory_remaining_max_checks_total",
        "js_host_memory_remaining_max_low_total",
        "js_host_memory_remaining_max_short_bytes_total",
        "js_host_memory_held",
        "js_job_memory_held",
    ]:
        assert_false(String(absent) in text, String(absent) + "\n" + text)
    assert_true(text.endswith('js_host_memory_no_swap{host="host-a"} 1\njs_host_memory_no_swap{host="host-b"} 0\n'), text)


def test_a_curve_hosts_booked_is_its_sum_now_with_the_flat_bookings_and_the_maximum_beside_it() raises:
    """Booked and free of a curve host are its sum's, its flat bookings keep
    their own families, and the maximum and its offset (in seconds, 2.5 for
    2500 ms) are written in host order for a host with a sum only; free does
    not wrap below 0."""
    var hosts = List[HostSeen]()
    var a_cpu = SumView()
    a_cpu.now = 3_500
    a_cpu.max = 12_250
    a_cpu.max_offset_ms = 2_500
    var a_memory = SumView()
    a_memory.now = 6 * GIB
    a_memory.max = 9 * GIB
    a_memory.max_offset_ms = 60_000
    hosts.append(_seen("host-a", 3_500, 6 * GIB, 9_000, 7 * GIB, Optional[SumView](a_cpu), Optional[SumView](a_memory)))
    hosts.append(_seen("host-b", 100, GIB, 100, GIB, Optional[SumView](), Optional[SumView]()))
    var c_cpu = SumView()
    c_cpu.now = 9_000
    c_cpu.max = 9_000
    hosts.append(_seen("host-c", 9_000, GIB, 0, GIB, Optional[SumView](c_cpu), Optional[SumView]()))
    var seen = Snapshot()
    seen.hosts = hosts^
    var text = render(seen, Recorder())

    def expect(text: String, name: String, *lines: String) raises:
        var want = List[String]()
        for line in lines:
            want.append(line)
        _assert_lines(text, name, want)

    expect(
        text,
        "js_host_cpu_booked_millicores",
        'js_host_cpu_booked_millicores{host="host-a"} 3500',
        'js_host_cpu_booked_millicores{host="host-b"} 100',
        'js_host_cpu_booked_millicores{host="host-c"} 9000',
    )
    expect(
        text,
        "js_host_cpu_free_millicores",
        'js_host_cpu_free_millicores{host="host-a"} 4500',
        'js_host_cpu_free_millicores{host="host-b"} 7900',
        'js_host_cpu_free_millicores{host="host-c"} 0',
    )
    expect(
        text,
        "js_host_memory_booked_bytes",
        'js_host_memory_booked_bytes{host="host-a"} 6442450944',
        'js_host_memory_booked_bytes{host="host-b"} 1073741824',
        'js_host_memory_booked_bytes{host="host-c"} 1073741824',
    )
    expect(
        text,
        "js_host_cpu_booked_flat_millicores",
        'js_host_cpu_booked_flat_millicores{host="host-a"} 9000',
        'js_host_cpu_booked_flat_millicores{host="host-b"} 100',
        'js_host_cpu_booked_flat_millicores{host="host-c"} 0',
    )
    expect(
        text,
        "js_host_memory_booked_flat_bytes",
        'js_host_memory_booked_flat_bytes{host="host-a"} 7516192768',
        'js_host_memory_booked_flat_bytes{host="host-b"} 1073741824',
        'js_host_memory_booked_flat_bytes{host="host-c"} 1073741824',
    )
    expect(
        text,
        "js_host_cpu_booked_max_millicores",
        'js_host_cpu_booked_max_millicores{host="host-a"} 12250',
        'js_host_cpu_booked_max_millicores{host="host-c"} 9000',
    )
    expect(
        text,
        "js_host_cpu_booked_max_offset_seconds",
        'js_host_cpu_booked_max_offset_seconds{host="host-a"} 2.5',
        'js_host_cpu_booked_max_offset_seconds{host="host-c"} 0',
    )
    expect(text, "js_host_memory_booked_max_bytes", 'js_host_memory_booked_max_bytes{host="host-a"} 9663676416')
    expect(
        text, "js_host_memory_booked_max_offset_seconds", 'js_host_memory_booked_max_offset_seconds{host="host-a"} 60'
    )


def test_the_prediction_records_are_written_by_host_resource_offset_and_definition() raises:
    """The prediction families of a view holding one host's records: its CPU at
    60 s by `survivor` met two pairs (500 m above and 200 m below: signed 300,
    absolute 700) and its memory at 0 s by `ended0` one pair 2 GiB above; every
    other cell is 0 under its labels in host, resource, offset, definition
    order, in a gauge and two counters."""
    var errors = HostErrors()
    errors.add(RecordResource.Cpu, 1, RecordDefinition.Survivor, 1_500, 1_000)
    errors.add(RecordResource.Cpu, 1, RecordDefinition.Survivor, 800, 1_000)
    errors.add(RecordResource.Memory, 0, RecordDefinition.Ended0, 6 * GIB, 4 * GIB)
    var view = CurveView()
    view.predictions.insert(_host("host-a"), errors^)
    var text = render(_plain(Optional[CurveView](view^), Optional[MemoryShadowView]()), Recorder())
    var names = ["js_host_sum_prediction_error_signed_sum", "js_host_sum_prediction_error_abs_sum_total", "js_host_sum_predictions_total"]
    var kinds = ["gauge", "counter", "counter"]
    var cpu = ["300", "700", "2"]
    var memory = ["2147483648", "2147483648", "1"]
    for f in range(3):
        var name = String(names[f])
        assert_true("# TYPE " + name + " " + String(kinds[f]) + "\n" in text, text)
        var want = List[String]()
        for resource in ["cpu", "memory"]:
            for offset in ["0", "60", "300", "900"]:
                for definition in ["ended0", "survivor"]:
                    var shown = String("0")
                    if String(resource) == "cpu" and String(offset) == "60" and String(definition) == "survivor":
                        shown = String(cpu[f])
                    elif String(resource) == "memory" and String(offset) == "0" and String(definition) == "ended0":
                        shown = String(memory[f])
                    want.append(
                        name
                        + '{host="host-a",resource="'
                        + String(resource)
                        + '",offset_seconds="'
                        + String(offset)
                        + '",definition="'
                        + String(definition)
                        + '"} '
                        + shown
                    )
        _assert_lines(text, name, want)


def _shadow(a: HostId, b: HostId, judged: Optional[SumView]) -> MemoryShadowView:
    """A memory shadow view naming `a` (whose memory sum is `judged`) and `b`
    (whose is none)."""
    var view = MemoryShadowView()
    var one = HostMemoryShadow()
    one.judged = judged
    view.hosts.insert(a.copy(), one^)
    view.hosts.insert(b.copy(), HostMemoryShadow())
    return view^


def test_a_hosts_booked_is_read_from_the_views_sum_now_and_the_allocations_stay_its_flat_bookings() raises:
    """With a CPU sum now of 3500 m and a judged memory sum of 6 GiB in the
    views, a host of two 1500 m, 1 GiB jobs is booked by the sums (free 4500 m
    and 10 GiB) and keeps its flat bookings (3000 m, 2 GiB); with the CPU sum
    alone its memory is flat; for a host the views do not name, or no view,
    both are flat and no sum is kept."""
    var rig = PassRig.clocked(JobLimits.default())
    _ = placed(rig.jobs[], "one", "host-a", spec(None), booked_share())
    _ = placed(rig.jobs[], "two", "host-a", spec(None), booked_share())
    _ = placed(rig.jobs[], "three", "host-b", spec(None), booked_share())
    var live = rig.jobs[].live_allocations()
    var a = _host("host-a")
    var b = _host("host-b")
    var cpu = SumView()
    cpu.now = 3_500
    cpu.max = 5_000
    cpu.max_offset_ms = 4_000
    var memory = SumView()
    memory.now = 6 * GIB
    memory.max = 7 * GIB
    memory.max_offset_ms = 8_000
    var curves = CurveView()
    curves.host_sums.insert(a.copy(), cpu)

    var both = bookings(
        a, 8_000, 16 * GIB, live, Optional[CurveView](curves.copy()), Optional[MemoryShadowView](_shadow(a, b, Optional[SumView](memory)))
    )
    assert_true(both.cpu == split_of(8_000, 3_500))
    assert_equal(both.cpu.free, UInt64(4_500))
    assert_true(both.memory == split_of(16 * GIB, 6 * GIB))
    assert_equal(both.memory.free, 10 * GIB)
    assert_equal(both.cpu_flat, UInt64(3_000))
    assert_equal(both.memory_flat, 2 * GIB)
    assert_true(both.cpu_sum.value() == cpu)
    assert_true(both.memory_sum.value() == memory)

    var cpu_only = bookings(
        a, 8_000, 16 * GIB, live, Optional[CurveView](curves.copy()), Optional[MemoryShadowView](_shadow(a, b, Optional[SumView]()))
    )
    assert_true(cpu_only.cpu == split_of(8_000, 3_500))
    assert_true(cpu_only.memory == split_of(16 * GIB, 2 * GIB))
    assert_true(Bool(cpu_only.cpu_sum))
    assert_false(Bool(cpu_only.memory_sum))

    var not_named = bookings(
        b, 8_000, 16 * GIB, live, Optional[CurveView](curves.copy()), Optional[MemoryShadowView](_shadow(a, b, Optional[SumView](memory)))
    )
    assert_true(not_named.cpu == split_of(8_000, 1_500))
    assert_true(not_named.memory == split_of(16 * GIB, GIB))
    assert_equal(not_named.cpu_flat, UInt64(1_500))
    assert_equal(not_named.memory_flat, GIB)
    assert_false(Bool(not_named.cpu_sum))
    assert_false(Bool(not_named.memory_sum))

    var none = bookings(a, 8_000, 16 * GIB, live, Optional[CurveView](), Optional[MemoryShadowView]())
    assert_true(none.cpu == split_of(8_000, 3_000))
    assert_true(none.memory == split_of(16 * GIB, 2 * GIB))
    assert_false(Bool(none.cpu_sum))
    assert_false(Bool(none.memory_sum))


def _two(now: UInt64, ahead: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(now)
    out.append(ahead)
    return out^


def test_each_curve_hosts_cpu_terms_are_written_by_source_and_offset() raises:
    """`js_host_cpu_terms_millicores` has, for each curve host in host order, a
    line for each source a job is read from (class, target, kind, flat, named)
    at 0 and 60 s ahead with its own figure; a view with no host writes the
    family's HELP and TYPE and no line."""
    var terms = OrderedMap[TermSource, List[UInt64]]()
    terms.insert(TermSource.Named, _two(2_000, 1_999))
    terms.insert(TermSource.Kind, _two(87_500, 87_499))
    terms.insert(TermSource.Class, _two(4_000, 1_000))
    terms.insert(TermSource.Target, _two(10_000, 6_000))
    terms.insert(TermSource.Flat, _two(3_000, 2_999))
    var lighter = OrderedMap[TermSource, List[UInt64]]()
    lighter.insert(TermSource.Kind, _two(5, 6))
    var view = CurveView()
    view.host_terms.insert(_host("host-b"), lighter^)
    view.host_terms.insert(_host("host-a"), terms^)
    var text = render(_plain(Optional[CurveView](view^), Optional[MemoryShadowView]()), Recorder())
    var name = String("js_host_cpu_terms_millicores")

    def line(host: String, source: String, offset: String, total: String) -> String:
        return (
            String("js_host_cpu_terms_millicores{host=\"") + host + "\",source=\"" + source + "\",offset_seconds=\"" + offset + "\"} " + total
        )

    var want = List[String]()
    want.append(line("host-a", "class", "0", "4000"))
    want.append(line("host-a", "class", "60", "1000"))
    want.append(line("host-a", "target", "0", "10000"))
    want.append(line("host-a", "target", "60", "6000"))
    want.append(line("host-a", "kind", "0", "87500"))
    want.append(line("host-a", "kind", "60", "87499"))
    want.append(line("host-a", "flat", "0", "3000"))
    want.append(line("host-a", "flat", "60", "2999"))
    want.append(line("host-a", "named", "0", "2000"))
    want.append(line("host-a", "named", "60", "1999"))
    want.append(line("host-b", "kind", "0", "5"))
    want.append(line("host-b", "kind", "60", "6"))
    _assert_lines(text, name, want)
    var empty = render(_plain(Optional[CurveView](CurveView()), Optional[MemoryShadowView]()), Recorder())
    assert_true("# TYPE js_host_cpu_terms_millicores gauge\n" in empty, empty)
    assert_false("js_host_cpu_terms_millicores{" in empty, empty)


def main() raises:
    test_a_refusal_is_written_with_its_host_and_reason_labels()
    test_a_curve_view_is_written_as_its_classes_and_each_hosts_peak()
    test_the_curve_families_are_written_only_when_there_is_a_view()
    test_a_memory_shadow_view_is_written_as_its_verdicts_and_each_hosts_reading_and_charge()
    test_a_curve_hosts_booked_is_its_sum_now_with_the_flat_bookings_and_the_maximum_beside_it()
    test_the_prediction_records_are_written_by_host_resource_offset_and_definition()
    test_a_hosts_booked_is_read_from_the_views_sum_now_and_the_allocations_stay_its_flat_bookings()
    test_each_curve_hosts_cpu_terms_are_written_by_source_and_offset()
    print("test_metrics_curves: PASS")
