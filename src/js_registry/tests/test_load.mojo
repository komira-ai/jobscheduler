# Ported from crates/js-registry/tests/load.rs. Difference: a wire `NodeLoad`
# has no equality, so "the round trip is the wire load again" compares the
# encodings (`same_wire`), and a scheduler `NodeLoad` of a changed field is
# compared field by field where Rust uses struct update syntax.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import BadLease, Refusal, node_load
from js_registry.testing import Fixture, cred, fixture, host
from js_types import HostState
from js_types.sched import LeaseId
from js_types.sched.usage import NodeLoad
from js_wire import LeaseClock, LeaseMinute, LoadDrops
from js_wire import NodeLoad as Wire
from js_wire.limits import MAX_MEMORY_BYTES


def full() -> Wire:
    var out = Wire(17, 61_000_123, 125_000_456, 7_000_000_789)
    out.active_file_bytes = 250_001
    out.actions_cpu_limited = True
    out.covered.append("3-7")
    out.covered.append("0-0")
    out.clocks.append(LeaseClock("3-7", 500_000))
    out.clocks.append(LeaseClock("3-9", 61_000_123))
    out.minutes.append(LeaseMinute("3-7", 0, 1500, 2000, 3_000_000_000))
    out.minutes.append(LeaseMinute("3-7", 63, 0, 0, 0))
    return out^


def _text(id: LeaseId) -> String:
    return String(id.term) + "-" + String(id.seq)


def back(load: NodeLoad) -> Wire:
    var out = Wire(load.seq, load.mono_usec, load.cpu_usage_usec, load.memory_working_set_bytes)
    out.active_file_bytes = load.memory_active_file_bytes
    out.actions_cpu_limited = load.actions_cpu_limited
    for id in load.covered:
        out.covered.append(_text(id))
    for c in load.lease_clocks:
        out.clocks.append(LeaseClock(_text(c.lease), c.started_mono_usec))
    for m in load.minutes:
        out.minutes.append(
            LeaseMinute(_text(m.lease), UInt16(m.minute), m.cpu_mean_millis, m.cpu_peak_window_millis, m.ws_max_bytes)
        )
    return out^


def same_wire(a: Wire, b: Wire) -> Bool:
    return a.encode() == b.encode()


def _refused(wire: Wire) raises -> Bool:
    try:
        _ = node_load(wire)
    except e:
        return e == BadLease()
    return False


# (ported)
def test_a_wire_load_converts_field_for_field_and_back() raises:
    var wire = full()
    var load = node_load(wire)
    assert_equal(load.seq, UInt64(17))
    assert_equal(load.mono_usec, UInt64(61_000_123))
    assert_equal(load.cpu_usage_usec, UInt64(125_000_456))
    assert_equal(load.memory_working_set_bytes, UInt64(7_000_000_789))
    assert_equal(load.memory_active_file_bytes, UInt64(250_001))
    assert_true(load.actions_cpu_limited)
    assert_equal(load.cpu_throttled_usec, UInt64(0))
    assert_equal(load.cpu_pressure_some_total_usec, UInt64(0))
    assert_equal(len(load.covered), 2)
    assert_equal(load.covered[1].term, UInt64(0))
    assert_equal(load.covered[1].seq, UInt64(0))
    assert_equal(load.lease_clocks[0].started_mono_usec, UInt64(500_000))
    assert_equal(load.lease_clocks[1].lease.seq, UInt64(9))
    assert_equal(load.minutes[0].cpu_mean_millis, UInt32(1500))
    assert_equal(load.minutes[0].cpu_peak_window_millis, UInt32(2000))
    assert_equal(load.minutes[0].ws_max_bytes, UInt64(3_000_000_000))
    assert_equal(load.minutes[1].minute, UInt32(63))
    assert_true(same_wire(back(load), wire))


# (ported)
def test_the_hosts_cpu_pressure_converts_and_reads_0_when_absent() raises:
    var sents = List[UInt64]()
    sents.append(1)
    sents.append(9_876_543_210)
    sents.append(UInt64.MAX)
    for sent in sents:
        var wire = full()
        wire.host_cpu_pressure_some_usec = Optional[UInt64](sent)
        var load = node_load(wire)
        assert_equal(load.cpu_pressure_some_total_usec, sent)
        assert_equal(load.cpu_throttled_usec, UInt64(0))
        var plain = node_load(full())
        var expected = plain.copy()
        expected.cpu_pressure_some_total_usec = sent
        assert_true(expected == load)
        assert_equal(plain.cpu_pressure_some_total_usec, UInt64(0))


# (ported)
def test_the_hosts_swap_in_use_converts_and_reads_0_when_absent() raises:
    var plain = node_load(full())
    assert_equal(plain.host_swap_used_bytes, UInt64(0))
    var sents = List[UInt64]()
    sents.append(1)
    sents.append(UInt64(64) << 30)
    sents.append(MAX_MEMORY_BYTES)
    for sent in sents:
        var wire = full()
        wire.host_swap_used_bytes = Optional[UInt64](sent)
        var load = node_load(wire)
        var expected = plain.copy()
        expected.host_swap_used_bytes = sent
        assert_true(load == expected)
        assert_equal(load.memory_working_set_bytes, UInt64(7_000_000_789))


# (ported)
def test_the_round_trip_holds_at_the_extremes_and_when_empty() raises:
    var big = String(UInt64.MAX) + "-" + String(UInt64.MAX)
    var wire = Wire(UInt64.MAX, UInt64.MAX, UInt64.MAX, MAX_MEMORY_BYTES)
    wire.active_file_bytes = MAX_MEMORY_BYTES
    wire.covered.append(big)
    wire.clocks.append(LeaseClock(big, UInt64.MAX))
    wire.minutes.append(LeaseMinute(big, 63, UInt32.MAX, UInt32.MAX, MAX_MEMORY_BYTES))
    assert_true(same_wire(back(node_load(wire)), wire))
    var bare = Wire(0, 0, 0, 0)
    assert_true(same_wire(back(node_load(bare)), bare))


# (ported)
def test_a_lease_that_is_not_term_dash_seq_is_refused() raises:
    var bads = List[String]()
    bads.append("01-2")
    bads.append("3.7")
    bads.append("-1")
    bads.append("x")
    bads.append("3-7 ")
    bads.append("")
    for bad in bads:
        var covered = full()
        covered.covered = List[String]()
        covered.covered.append(bad)
        assert_true(_refused(covered))
        var clock = full()
        clock.clocks[0].lease_id = bad
        assert_true(_refused(clock))
        var minute = full()
        minute.minutes[1].lease_id = bad
        assert_true(_refused(minute))


def stored(fx: Fixture, name: String) raises -> Optional[NodeLoad]:
    for view in fx.registry.hosts():
        if view.id == host(name):
            return view.load.copy()
    raise Error("no such host")


def beat_with(fx: Fixture, name: String, epoch: UInt64, load: Optional[Wire]) raises:
    var beat = fx.heartbeat(name, epoch)
    beat.load = load.copy()
    _ = fx.registry.heartbeat(beat, cred("t"))


def at(seq: UInt64) -> Optional[Wire]:
    var out = full()
    out.seq = seq
    return Optional[Wire](out^)


def huge_at(seq: UInt64) -> Optional[Wire]:
    var out = full()
    out.seq = seq
    out.working_set_bytes = MAX_MEMORY_BYTES + 1
    return Optional[Wire](out^)


# (ported)
def test_the_latest_load_is_kept_per_host_and_cleared_by_a_beat_without_one() raises:
    var fx = fixture(2)
    var a = fx.join("a", "t")
    var b = fx.join("b", "t")
    assert_false(Bool(stored(fx, "a")))
    beat_with(fx, "a", a, at(5))
    assert_equal(stored(fx, "a").value().seq, UInt64(5))
    assert_false(Bool(stored(fx, "b")))
    beat_with(fx, "a", a, at(5))
    beat_with(fx, "a", a, at(4))
    assert_equal(stored(fx, "a").value().seq, UInt64(5))
    beat_with(fx, "a", a, at(6))
    assert_equal(stored(fx, "a").value().seq, UInt64(6))
    beat_with(fx, "b", b, at(1))
    assert_equal(stored(fx, "b").value().seq, UInt64(1))
    beat_with(fx, "a", a, Optional[Wire]())
    assert_false(Bool(stored(fx, "a")))
    assert_equal(stored(fx, "b").value().seq, UInt64(1))
    beat_with(fx, "a", a, at(2))
    assert_false(Bool(stored(fx, "a")))  # 2 is below the 6 seen before the clear
    beat_with(fx, "a", a, at(7))
    assert_equal(stored(fx, "a").value().seq, UInt64(7))


# (ported)
def test_a_bad_load_is_dropped_and_the_heartbeat_is_taken() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, "a", a, huge_at(3))
    assert_false(Bool(stored(fx, "a")))
    var partial = full()
    partial.seq = 4
    partial.covered.append("not-a-lease")
    partial.minutes[0].lease_id = "01-1"
    beat_with(fx, "a", a, Optional[Wire](partial^))
    var load = stored(fx, "a").value().copy()
    assert_equal(len(load.covered), 2)
    assert_equal(len(load.minutes), 1)
    assert_equal(load.minutes[0].minute, UInt32(63))


# (ported)
def test_a_hello_clears_the_load_and_a_lost_host_shows_none() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, "a", a, at(40))
    fx.pass_grace()
    var view = fx.registry.hosts()[0].copy()
    assert_true(view.state == HostState.Lost)
    assert_false(Bool(view.load))
    beat_with(fx, "a", a, at(41))
    assert_equal(stored(fx, "a").value().seq, UInt64(41))
    fx.pass_grace()
    var again = fx.join("a", "t")
    assert_false(Bool(stored(fx, "a")))
    beat_with(fx, "a", again, at(1))
    assert_equal(stored(fx, "a").value().seq, UInt64(1))


# (ported)
def test_an_older_beat_does_not_come_back_after_a_clear() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, "a", a, at(7))
    beat_with(fx, "a", a, Optional[Wire]())
    assert_false(Bool(stored(fx, "a")))
    beat_with(fx, "a", a, at(6))
    assert_false(Bool(stored(fx, "a")))  # a late beat 6 after the clear
    beat_with(fx, "a", a, at(7))
    assert_false(Bool(stored(fx, "a")))  # a repeat of 7
    beat_with(fx, "a", a, huge_at(9))
    beat_with(fx, "a", a, at(8))
    assert_false(Bool(stored(fx, "a")))  # 8 is below the 9 that failed vetting
    beat_with(fx, "a", a, at(10))
    assert_equal(stored(fx, "a").value().seq, UInt64(10))
    fx.pass_grace()
    var again = fx.join("a", "t")
    beat_with(fx, "a", again, at(1))
    assert_equal(stored(fx, "a").value().seq, UInt64(1))


# (ported)
def test_a_repeat_after_a_gap_and_a_beat_of_an_old_session_leave_the_load() raises:
    var fx = fixture(1)
    var first = fx.join("a", "t")
    beat_with(fx, "a", first, at(8))
    fx.pass_grace()
    assert_false(Bool(stored(fx, "a")))  # hidden while lost
    beat_with(fx, "a", first, at(8))
    assert_equal(stored(fx, "a").value().seq, UInt64(8))  # the old reading is shown again
    fx.pass_grace()
    var second = fx.join("a", "t")
    beat_with(fx, "a", second, at(3))
    var old = fx.heartbeat("a", first)
    old.load = at(99)
    var refused = fx.refused_beat(old, cred("t"))
    assert_true(refused == Refusal.StaleEpoch())
    assert_equal(stored(fx, "a").value().seq, UInt64(3))


def _cpu_wire(seq: UInt64, cores: Optional[UInt64]) -> Wire:
    var out = full()
    out.seq = seq
    out.mono_usec = seq * 5_000_000
    out.cpu_usage_usec = seq * 5_000_000
    if cores:
        out.host_cpu_usec = Optional[UInt64](seq * 5_000_000 * cores.value())
    out.host_cpu_pressure_some_usec = Optional[UInt64]()
    out.actions_oom_events = Optional[UInt64]()
    return out^


def _busy(cores: Optional[UInt64]) raises -> Optional[UInt32]:
    var first = node_load(_cpu_wire(1, cores))
    var second = node_load(_cpu_wire(2, cores))
    return second.busy_millicores_since(first)


# (ported)
def test_the_schedulers_cpu_is_the_whole_hosts_when_the_agent_sends_it() raises:
    assert_equal(node_load(_cpu_wire(1, Optional[UInt64](10))).cpu_usage_usec, UInt64(50_000_000))
    assert_equal(_busy(Optional[UInt64](10)).value(), UInt32(10_000))
    assert_equal(_busy(Optional[UInt64]()).value(), UInt32(1_000))


# (ported)
def test_the_working_set_is_the_hosts_non_file_memory_when_the_agent_sends_it() raises:
    var sent = full()
    sent.host_nonfile_bytes = Optional[UInt64](9_000_000_123)
    var load = node_load(sent)
    assert_equal(load.memory_working_set_bytes, UInt64(9_000_000_123))
    assert_equal(load.memory_active_file_bytes, UInt64(0))

    var without = node_load(full())
    assert_equal(without.memory_working_set_bytes, UInt64(7_000_000_789))
    assert_equal(without.memory_active_file_bytes, UInt64(250_001))

    var widest = full()
    widest.host_nonfile_bytes = Optional[UInt64](MAX_MEMORY_BYTES)
    assert_equal(node_load(widest).memory_working_set_bytes, MAX_MEMORY_BYTES)
    var too_much = full()
    too_much.host_nonfile_bytes = Optional[UInt64](MAX_MEMORY_BYTES + 1)
    var refused = False
    try:
        too_much.vet()
    except:
        refused = True
    assert_true(refused)
    widest.vet()


# (ported)
def test_the_jobs_memory_converts_and_reads_none_when_absent() raises:
    var plain = node_load(full())
    assert_false(Bool(plain.jobs_memory_bytes))
    var sents = List[UInt64]()
    sents.append(0)
    sents.append(UInt64(64) << 30)
    sents.append(MAX_MEMORY_BYTES)
    for sent in sents:
        var wire = full()
        wire.jobs_memory_bytes = Optional[UInt64](sent)
        var load = node_load(wire)
        var expected = plain.copy()
        expected.jobs_memory_bytes = Optional[UInt64](sent)
        assert_true(load == expected)
        assert_equal(load.memory_working_set_bytes, UInt64(7_000_000_789))


# (ported)
def test_the_nonjob_memory_converts_independently_of_the_jobs_memory() raises:
    var plain = node_load(full())
    assert_false(Bool(plain.nonjob_memory_bytes))
    var sents = List[UInt64]()
    sents.append(0)
    sents.append(UInt64(3) << 30)
    sents.append(MAX_MEMORY_BYTES)
    for sent in sents:
        var nonjob_only = full()
        nonjob_only.nonjob_memory_bytes = Optional[UInt64](sent)
        var load = node_load(nonjob_only)
        assert_equal(load.nonjob_memory_bytes.value(), sent)
        assert_false(Bool(load.jobs_memory_bytes))
        var jobs_only = full()
        jobs_only.jobs_memory_bytes = Optional[UInt64](sent)
        var other = node_load(jobs_only)
        assert_equal(other.jobs_memory_bytes.value(), sent)
        assert_false(Bool(other.nonjob_memory_bytes))


def main() raises:
    test_a_wire_load_converts_field_for_field_and_back()
    test_the_hosts_cpu_pressure_converts_and_reads_0_when_absent()
    test_the_hosts_swap_in_use_converts_and_reads_0_when_absent()
    test_the_round_trip_holds_at_the_extremes_and_when_empty()
    test_a_lease_that_is_not_term_dash_seq_is_refused()
    test_the_latest_load_is_kept_per_host_and_cleared_by_a_beat_without_one()
    test_a_bad_load_is_dropped_and_the_heartbeat_is_taken()
    test_a_hello_clears_the_load_and_a_lost_host_shows_none()
    test_an_older_beat_does_not_come_back_after_a_clear()
    test_a_repeat_after_a_gap_and_a_beat_of_an_old_session_leave_the_load()
    test_the_schedulers_cpu_is_the_whole_hosts_when_the_agent_sends_it()
    test_the_working_set_is_the_hosts_non_file_memory_when_the_agent_sends_it()
    test_the_jobs_memory_converts_and_reads_none_when_absent()
    test_the_nonjob_memory_converts_independently_of_the_jobs_memory()
    print("test_load: PASS")
