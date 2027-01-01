# =============================================================================
# test_metrics_placement.mojo: the families of the placement by load in a
# scrape, each written from a telemetry built by hand.
#
# Ported from crates/js-lease-server/src/metrics/telemetry_tests.rs, case for
# case (`a_scrape_reads_the_telemetry_of_the_placer` is in test_metrics_scrape.mojo,
# which has the registry and the placer). The text of the known telemetry is
# read from placement.prom, which the package does not copy: the test's data is
# the file of crates/js-lease-server.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer import RatioHistogram, RunFit, Telemetry
from js_server.metrics_snapshot import HostSeen, split_of
from js_server.metrics_testing import known_telemetry, section, seen_host
from js_types import HostMark

comptime _PLACEMENT = "golden/placement.prom"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _lines(text: String, prefix: String) -> List[String]:
    """The lines of `text` that start with `prefix`."""
    var out = List[String]()
    for line in text.split("\n"):
        if String(line).startswith(prefix):
            out.append(String(line))
    return out^


def _types(text: String) -> Int:
    return len(_lines(text, "# TYPE "))


def test_a_telemetry_is_written_as_every_placement_family() raises:
    """The placement families of a telemetry built by hand and five hosts are
    the text of placement.prom byte for byte: every family's HELP and TYPE, the
    counters of admission, the gauges of the two hosts charged, the pressure,
    OOM count and swap of the hosts that reported them (a 0 written as 0), the
    agent version, start and memory, the ratio histograms and every status of
    both resources."""
    var hosts = List[HostSeen]()
    var a = seen_host("host-a", 0, 0, Optional[HostMark](), Optional[UInt64](4_500_000), Optional[UInt64](3))
    a.host_swap_used_bytes = Optional[UInt64](UInt64(2) << 30)
    a.agent_version = Optional[String]("0.1.0")
    a.agent_start_secs = Optional[UInt64](1_700_000_000)
    a.agent_rss_bytes = Optional[UInt64](UInt64(50) << 20)
    hosts.append(a^)
    var b = seen_host("host-b", 100, 0, Optional[HostMark](), Optional[UInt64](0), Optional[UInt64](0))
    b.host_swap_used_bytes = Optional[UInt64](0)
    b.agent_version = Optional[String]("0.2.0")
    b.agent_start_secs = Optional[UInt64](0)
    b.agent_rss_bytes = Optional[UInt64](0)
    hosts.append(b^)
    hosts.append(seen_host("host-c", 0, 1, Optional[HostMark](), Optional[UInt64](), Optional[UInt64]()))
    hosts.append(seen_host("host-d", 0, 0, Optional[HostMark](HostMark.Draining), Optional[UInt64](), Optional[UInt64]()))
    hosts.append(seen_host("host-e", 0, 0, Optional[HostMark](), Optional[UInt64](), Optional[UInt64]()))
    var text = section(hosts^, Optional[Telemetry](known_telemetry()))
    assert_equal(text, _read(_PLACEMENT))


def test_with_no_telemetry_each_placement_family_is_its_header_alone() raises:
    """With no telemetry every placement family is its HELP and TYPE lines
    alone, except the count of hosts kept empty, which reads the hosts and is 0
    for none."""
    var text = section(List[HostSeen](), Optional[Telemetry]())
    assert_equal(_types(text), _types(_read(_PLACEMENT)))
    var series = List[String]()
    for line in text.split("\n"):
        var one = String(line)
        if one.byte_length() > 0 and not one.startswith("#"):
            series.append(one)
    assert_equal(len(series), 1)
    assert_equal(series[0], "js_hosts_kept_empty 0")


def test_a_ratio_histogram_is_written_cumulative_with_its_sum_and_count() raises:
    """The observations 0, 250, 251, 5000 and 5001 of a ratio fall in the
    first, first, second, ninth and last bucket, the buckets add up, the sum is
    10.502 and the count 5."""
    var held = RatioHistogram()
    for value in [0, 250, 251, 5000, 5001]:
        held.observe(UInt64(value))
    var telemetry = Telemetry()
    telemetry.fit = RunFit()
    telemetry.fit.memory_peak_over_booked = held^
    var text = section(List[HostSeen](), Optional[Telemetry](telemetry^))
    var name = "js_run_memory_peak_over_booked"
    var got = _lines(text, name)
    var want = List[String]()
    var les = ["0.25", "0.5", "0.75", "1", "1.25", "1.5", "2", "3", "5", "+Inf"]
    var counts = [2, 3, 3, 3, 3, 3, 3, 3, 4, 5]
    for i in range(10):
        want.append(String(name) + '_bucket{le="' + String(les[i]) + '"} ' + String(counts[i]))
    want.append(String(name) + "_sum 10.502")
    want.append(String(name) + "_count 5")
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_the_sum_of_a_ratio_histogram_is_written_as_an_exact_decimal() raises:
    """A sum kept in thousandths is written as an exact decimal: 0 as 0, 1000
    as 1, 2500 as 2.5, 1 as 0.001, 1250 as 1.25 and 12000 as 12."""
    var sums = [0, 1000, 2500, 1, 1250, 12000]
    var texts = ["0", "1", "2.5", "0.001", "1.25", "12"]
    for i in range(len(sums)):
        var telemetry = Telemetry()
        telemetry.fit = RunFit()
        telemetry.fit.cpu_mean_over_booked.sum_permille = UInt64(sums[i])
        var written = section(List[HostSeen](), Optional[Telemetry](telemetry^))
        var line = "\njs_run_cpu_mean_over_booked_sum " + String(texts[i]) + "\n"
        assert_true(line in written, String(sums[i]))


def test_a_host_with_no_measurement_has_no_measured_series() raises:
    """A host with no measurement has no measured-CPU or working-set series,
    its other gauges are still written, and the fallback gauge reads 1 for it
    and 0 for a host charged by its measurement."""
    var text = section(List[HostSeen](), Optional[Telemetry](known_telemetry()))
    var measured = _lines(text, "js_host_cpu_measured_millicores{")
    assert_equal(len(measured), 1)
    assert_equal(measured[0], 'js_host_cpu_measured_millicores{host="host-a"} 2500')
    var working = _lines(text, "js_host_memory_working_set_bytes{")
    assert_equal(len(working), 1)
    assert_equal(working[0], 'js_host_memory_working_set_bytes{host="host-a"} 4294967296')
    var predicted = _lines(text, "js_host_cpu_predicted_millicores{")
    assert_equal(len(predicted), 2)
    assert_equal(predicted[0], 'js_host_cpu_predicted_millicores{host="host-a"} 3000')
    assert_equal(predicted[1], 'js_host_cpu_predicted_millicores{host="host-b"} 0')
    var fallback = _lines(text, "js_host_load_fallback{")
    assert_equal(fallback[0], 'js_host_load_fallback{host="host-a"} 0')
    assert_equal(fallback[1], 'js_host_load_fallback{host="host-b"} 1')


def test_the_hosts_kept_empty_are_the_live_ones_with_no_mark_and_nothing_booked() raises:
    """Of six hosts, one with CPU booked, one with memory booked, one marked
    and one not live, two are kept empty."""
    var hosts = List[HostSeen]()
    var none = Optional[UInt64]()
    hosts.append(seen_host("host-a", 0, 0, Optional[HostMark](), none, none))
    hosts.append(seen_host("host-b", 100, 0, Optional[HostMark](), none, none))
    hosts.append(seen_host("host-c", 0, 1, Optional[HostMark](), none, none))
    hosts.append(seen_host("host-d", 0, 0, Optional[HostMark](HostMark.Releasing), none, none))
    hosts.append(seen_host("host-e", 0, 0, Optional[HostMark](), none, none))
    var lost = seen_host("host-f", 0, 0, Optional[HostMark](), none, none)
    lost.live = False
    hosts.append(lost^)
    var text = section(hosts^, Optional[Telemetry]())
    assert_true("\njs_hosts_kept_empty 2\n" in text, text)


def test_a_curve_host_with_no_job_booked_is_kept_empty_whatever_its_sum_is() raises:
    """A host judged by curve with no job on it is kept empty although its sum
    is above 0, and one with flat CPU booked is not."""
    var none = Optional[UInt64]()
    var idle = seen_host("host-a", 0, 0, Optional[HostMark](), none, none)
    idle.cpu = split_of(8000, 700)
    idle.memory = split_of(UInt64(1) << 30, 900)
    var busy = seen_host("host-b", 0, 0, Optional[HostMark](), none, none)
    busy.cpu_flat = 100
    var hosts = List[HostSeen]()
    hosts.append(idle^)
    hosts.append(busy^)
    var text = section(hosts^, Optional[Telemetry]())
    assert_true("\njs_hosts_kept_empty 1\n" in text, text)


def main() raises:
    test_a_telemetry_is_written_as_every_placement_family()
    test_with_no_telemetry_each_placement_family_is_its_header_alone()
    test_a_ratio_histogram_is_written_cumulative_with_its_sum_and_count()
    test_the_sum_of_a_ratio_histogram_is_written_as_an_exact_decimal()
    test_a_host_with_no_measurement_has_no_measured_series()
    test_the_hosts_kept_empty_are_the_live_ones_with_no_mark_and_nothing_booked()
    test_a_curve_host_with_no_job_booked_is_kept_empty_whatever_its_sum_is()
    print("test_metrics_placement: PASS")
