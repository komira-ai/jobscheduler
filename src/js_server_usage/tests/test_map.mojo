# =============================================================================
# test_map.mojo: the wire load read as the plain values the usage seam takes.
#
# The port of the tests of crates/js-lease-server/src/usage_map.rs:
# the_registry_converter_and_the_usage_converter_agree,
# the_working_set_is_the_hosts_non_file_memory_when_the_agent_sends_it,
# every_field_crosses_and_the_ids_are_parsed,
# the_node_cpu_is_the_hosts_when_the_agent_sends_it,
# an_unparsable_id_drops_its_record_and_is_counted,
# a_lease_id_reads_as_the_table_prints_it,
# limits_round_cores_up_and_never_to_zero and
# a_host_id_is_read_as_the_registry_reads_it.
#
# Differences from the Rust tests: none in what is asserted. The registry's
# converter is `js_registry.node_load`; the usage seam's is `js_usage.node_load_of`.
#
# Catches: one converter gaining or changing a field the other does not; a
# placement that counts the cgroup's page cache when the host sent its non-file
# memory; a field copied from its neighbour or an id read with its term and
# sequence swapped; node rows that keep counting only the jobs' CPU; a bad id that
# fails the whole load, one kept under a guessed id, or a count that misses a
# list; a floor that gives a small host zero threads and a cast that wraps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import node_load
from js_types import HostId, LeaseId
from js_usage import ClockIn, MinuteIn, node_load_of
from js_wire import LeaseClock, LeaseMinute

from js_server_usage.map import host_of, lease_of, limits_of, load_in
from js_server_usage.testing import wire


def test_the_registry_converter_and_the_usage_converter_agree() raises:
    var load = wire()
    load.seq = UInt64.MAX
    load.host_cpu_usec = Optional[UInt64](88_000_000)
    load.active_file_bytes = 12_345
    load.host_cpu_pressure_some_usec = Optional[UInt64](67_890)
    load.host_swap_used_bytes = Optional[UInt64](54_321)
    load.nonjob_memory_bytes = Optional[UInt64](UInt64(3) << 30)
    load.actions_cpu_limited = False
    load.covered.append("5-6")
    load.clocks.append(LeaseClock(lease_id="5-6", started_mono_usec=2_000_000))
    load.minutes.append(
        LeaseMinute(
            lease_id="5-6",
            minute=63,
            cpu_mean_millis=7,
            cpu_peak_window_millis=9,
            ws_max_bytes=11,
        )
    )
    load.vet()
    var ours = node_load(load)
    assert_equal(ours.memory_active_file_bytes, UInt64(12_345))
    assert_equal(ours.cpu_pressure_some_total_usec, UInt64(67_890))
    assert_equal(ours.host_swap_used_bytes, UInt64(54_321))
    assert_equal(ours.nonjob_memory_bytes.value(), UInt64(3) << 30)
    var theirs = node_load_of(load_in(load).load)
    assert_false(Bool(theirs.nonjob_memory_bytes))
    ours.nonjob_memory_bytes = Optional[UInt64]()
    ours.memory_active_file_bytes = 0
    ours.cpu_pressure_some_total_usec = 0
    ours.host_swap_used_bytes = 0
    assert_true(ours == theirs)


def test_the_working_set_is_the_hosts_non_file_memory_when_the_agent_sends_it() raises:
    var load = wire()
    load.active_file_bytes = 777
    assert_equal(load_in(load).load.working_set_bytes, UInt64(1) << 30)
    load.host_nonfile_bytes = Optional[UInt64](UInt64(5) << 30)
    load.vet()
    assert_equal(load_in(load).load.working_set_bytes, UInt64(5) << 30)
    var ours = node_load(load)
    assert_equal(ours.memory_working_set_bytes, UInt64(5) << 30)
    assert_equal(ours.memory_active_file_bytes, UInt64(0))
    assert_true(ours == node_load_of(load_in(load).load))


def test_every_field_crosses_and_the_ids_are_parsed() raises:
    var mapped = load_in(wire())
    assert_equal(mapped.unparsable, UInt64(0))
    var load = mapped.load.copy()
    assert_equal(load.seq, UInt64(7))
    assert_equal(load.mono_usec, UInt64(6_000_000))
    assert_equal(load.cpu_usage_usec, UInt64(5_000_000))
    assert_equal(load.working_set_bytes, UInt64(1) << 30)
    assert_true(load.actions_cpu_limited)
    assert_equal(len(load.covered), 1)
    assert_true(load.covered[0] == LeaseId.new(3, 4))
    assert_equal(len(load.clocks), 1)
    assert_true(
        load.clocks[0]
        == ClockIn(lease=LeaseId.new(3, 4), started_mono_usec=1_000_000)
    )
    assert_equal(len(load.minutes), 1)
    assert_true(
        load.minutes[0]
        == MinuteIn(
            lease=LeaseId.new(3, 4),
            minute=2,
            mean_cores_milli=1500,
            peak_window_milli=2500,
            working_set_max_bytes=UInt64(1) << 29,
        )
    )
    assert_true(mapped == load_in(wire()))


def test_the_node_cpu_is_the_hosts_when_the_agent_sends_it() raises:
    var load = wire()
    assert_equal(load_in(load).load.cpu_usage_usec, UInt64(5_000_000))
    load.host_cpu_usec = Optional[UInt64](42_000_000)
    assert_equal(load_in(load).load.cpu_usage_usec, UInt64(42_000_000))


def test_an_unparsable_id_drops_its_record_and_is_counted() raises:
    var load = wire()
    var bad = List[String]()
    bad.append("")
    bad.append("3")
    bad.append("3-")
    bad.append("-4")
    bad.append("03-4")
    bad.append("3-04")
    bad.append("a-b")
    bad.append("3.4")
    bad.append("3-4-5")
    bad.append("+3-4")
    for i in range(len(bad)):
        load.covered.append(bad[i])
    load.clocks.append(LeaseClock(lease_id="x", started_mono_usec=1))
    load.minutes.append(
        LeaseMinute(
            lease_id="y",
            minute=0,
            cpu_mean_millis=0,
            cpu_peak_window_millis=0,
            ws_max_bytes=0,
        )
    )
    var mapped = load_in(load)
    assert_equal(mapped.unparsable, UInt64(12))
    assert_equal(len(mapped.load.covered), 1)
    assert_true(mapped.load.covered[0] == LeaseId.new(3, 4))
    assert_equal(len(mapped.load.clocks), 1)
    assert_equal(len(mapped.load.minutes), 1)


def test_a_lease_id_reads_as_the_table_prints_it() raises:
    assert_true(lease_of("0-0").value() == LeaseId.new(0, 0))
    var top = String(UInt64.MAX) + "-" + String(UInt64.MAX)
    assert_true(
        lease_of(top).value() == LeaseId.new(UInt64.MAX, UInt64.MAX)
    )
    assert_false(Bool(lease_of("1.9")))
    assert_equal(String(LeaseId.new(1, 9)), "1-9")


def test_limits_round_cores_up_and_never_to_zero() raises:
    assert_equal(limits_of(8000, 7).threads, UInt32(8))
    assert_equal(limits_of(8001, 7).threads, UInt32(9))
    assert_equal(limits_of(500, 7).threads, UInt32(1))
    assert_equal(limits_of(0, 7).threads, UInt32(1))
    assert_equal(limits_of(UInt64.MAX, 7).threads, UInt32.MAX)
    assert_equal(limits_of(1, 7).memory_bytes, UInt64(7))


def test_a_host_id_is_read_as_the_registry_reads_it() raises:
    assert_true(host_of("burst-1").value() == HostId.new("burst-1"))
    assert_false(Bool(host_of("UPPER")))
    assert_false(Bool(host_of("")))


def main() raises:
    test_the_registry_converter_and_the_usage_converter_agree()
    test_the_working_set_is_the_hosts_non_file_memory_when_the_agent_sends_it()
    test_every_field_crosses_and_the_ids_are_parsed()
    test_the_node_cpu_is_the_hosts_when_the_agent_sends_it()
    test_an_unparsable_id_drops_its_record_and_is_counted()
    test_a_lease_id_reads_as_the_table_prints_it()
    test_limits_round_cores_up_and_never_to_zero()
    test_a_host_id_is_read_as_the_registry_reads_it()
    print("test_map: PASS")
