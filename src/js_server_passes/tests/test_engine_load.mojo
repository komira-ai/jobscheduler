# =============================================================================
# test_engine_load.mojo: the one placement engine, in process: fed the
# heartbeats' load readings, held to the CPU slack setting and to the pool's
# memory percent when it places queued jobs. The agent side is assembled from
# the flags as the server assembles it, on a manual clock; no listener is
# bound.
#
# The port of crates/js-lease-server/src/sched/engine_tests.rs: the tests
# load_readings_choose_among_hosts_that_fit,
# a_heartbeat_with_a_bad_load_still_counts_as_a_beat,
# slack_1_1_lets_cpu_book_ten_percent_over,
# a_host_keeps_room_for_a_jobs_peak_when_its_jobs_hold_more_than_they_book,
# memory_percent_cuts_bookable_memory_in_the_engine,
# an_agent_claim_is_booked_as_claimed_under_the_percent and
# memory_percent_values_outside_1_to_100_are_refused.
#
# Differences from the Rust tests: the rig is `testing_engine.rig` (the flags
# are read over files served from memory); the two beats of a reading of
# `load_readings_choose_among_hosts_that_fit` are told by `_second_after` with
# a flag where Rust passes a closure; the refusal of a percent outside 1 to 100
# is the text `config_of` raises.
#
# Catches: readings not fed to the engine, and readings fed to the wrong host
# (which would send job 2 to the busy one); a beat whose bad load reaches the
# engine, and a bad load that loses the beat; the CPU slack setting dropped on
# either side, a default restated that drifts, and slack applied to memory; a
# share that books all of a host's memory, and readings that placement does not
# count against the share; the engine ignoring `memory_schedulable_percent`; a
# host booked at the pool's shape instead of its claim, and a claim that
# escapes the percent; a percent outside 1 to 100 let through unchecked.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.numbers import CpuSlack
from js_sched import LoadConfig
from js_types import HostState, MemoryPercent
from js_wire import NodeLoad as Wire
from js_wire.limits import MAX_MEMORY_BYTES

from js_server_passes.testing_engine import GIB, Rig, config_of, hello_of, pool, reading, rig


def _hosts() -> List[String]:
    var hosts = List[String]()
    hosts.append("h1")
    hosts.append("h2")
    return hosts^


def _second_after(busy: Bool) raises -> Tuple[String, String]:
    """The host the first job lands on over two equal hosts with room, and the
    host a second lands on after two readings of each host: with `busy`, the host
    of job 1 reports all 8 of its cores busy and a 15 GiB working set and the
    other an idle one; otherwise no reading is sent."""
    var hosts = _hosts()
    var r = rig(pool(2, 8000, ""), hosts, List[String]())
    var first = r.place("job-1", 1_000, 1 << 20).value()
    for at in range(2):
        r.advance(5_000)
        var seq = UInt64(at + 1)
        for host in hosts:
            var load = Optional[Wire]()
            if busy:
                if host == first:
                    load = Optional[Wire](reading(seq, 8_000, 15 * GIB))
                else:
                    load = Optional[Wire](reading(seq, 0, GIB))
            r.beat(host, load)
    var second = r.place("job-2", 1_000, 1 << 20).value()
    return (first^, second^)


def test_load_readings_choose_among_hosts_that_fit() raises:
    var loaded = _second_after(True)
    assert_true(loaded[1] != loaded[0])
    var plain = _second_after(False)
    assert_equal(plain[1], plain[0])


def test_a_heartbeat_with_a_bad_load_still_counts_as_a_beat() raises:
    var hosts = _hosts()
    var r = rig(pool(2, 8000, ""), hosts, List[String]())
    var first = r.place("job-1", 1_000, 1 << 20).value()
    for seq in range(1, 5):
        r.advance(5_000)
        for host in hosts:
            var bad = reading(UInt64(seq), 8_000, GIB)
            bad.active_file_bytes = MAX_MEMORY_BYTES + 1
            r.beat(host, Optional[Wire](bad^))
    var listed = r.registry().hosts()
    for view in listed:
        assert_true(view.state == HostState.Live)
        assert_false(Bool(view.load))
    assert_equal(r.place("job-2", 1_000, 1 << 20).value(), first)


def _full(extra: List[String]) raises -> Rig:
    """A rig of one host of 10 cores whose ten jobs of one core book it."""
    var r = rig(pool(1, 10_000, ""), List[String](), extra)
    r.hello(hello_of("h1", 10_000, 16 * GIB))
    for n in range(1, 11):
        assert_equal(r.place("job-" + String(n), 1_000, GIB).value(), "h1")
    return r^


def test_slack_1_1_lets_cpu_book_ten_percent_over() raises:
    var r = _full(List[String]())
    assert_false(Bool(r.place("job-11", 1_200, 1)))
    assert_false(Bool(r.place("job-12", 1, 7 * GIB)))
    assert_equal(r.place("job-13", 1_000, 1).value(), "h1")
    assert_false(Bool(r.place("job-14", 1, 1)))
    assert_equal(CpuSlack.default().above_permille, LoadConfig().s_cpu_permille)

    var one = List[String]()
    one.append("--cpu-slack")
    one.append("1.0")
    var r_one = _full(one)
    assert_false(Bool(r_one.place("job-11", 1_000, 1)))

    var half = List[String]()
    half.append("--cpu-slack")
    half.append("1.5")
    var r_half = _full(half)
    for n in range(11, 16):
        assert_equal(r_half.place("job-" + String(n), 1_000, 1).value(), "h1")
    assert_false(Bool(r_half.place("job-16", 1_000, 1)))


# What 80 percent of 16 GiB books, rounded down: 13743895347.2 bytes.
comptime EIGHTY: UInt64 = 16 * GIB // 100 * 80 + 16 * GIB % 100 * 80 // 100

# The memory of a farm host (88 cores, 252 GiB).
comptime FARM_HOST: UInt64 = 252 * GIB
# The most one job has been seen to hold on the farm: 22 GB. The room a host keeps is at least this, so one job rising
# from nothing to it between two readings leaves the host memory.
comptime FARM_JOB_PEAK: UInt64 = 22_000_000_000
# What the host's own services (its agent, its storage service, the kernel) hold, measured.
comptime SERVICES: UInt64 = 8 * GIB
# What each job of the headroom test books: 6.5 GiB.
comptime BOOKING: UInt64 = 13 * GIB // 2
# What each of those jobs holds once it runs, more than it booked: 7.25 GiB.
comptime HELD: UInt64 = 29 * GIB // 4


def _read(r: Rig, mut seq: UInt64, working_set: UInt64) raises:
    """Two readings of `node` of `working_set` bytes, 5 s apart."""
    for _ in range(2):
        seq += 1
        r.advance(5_000)
        r.beat("node", Optional[Wire](reading(seq, 0, working_set)))


def test_a_host_keeps_room_for_a_jobs_peak_when_its_jobs_hold_more_than_they_book() raises:
    var r = rig(pool(1, 88_000, "memory_schedulable_percent = 90"), List[String](), List[String]())
    r.hello(hello_of("node", 88_000, FARM_HOST))
    var seq = UInt64(0)
    _read(r, seq, SERVICES)
    var took = UInt64(0)
    while True:
        var measured = SERVICES + took * HELD
        var host = r.place("job-" + String(took), 1_000, BOOKING)
        if not host:
            assert_true(
                measured + BOOKING > MemoryPercent.new(90).of(FARM_HOST),
                "refused at " + String(measured) + " measured, below the 90 percent share",
            )
            break
        assert_equal(host.value(), "node")
        assert_true(
            measured + BOOKING + FARM_JOB_PEAK <= FARM_HOST,
            "job " + String(took) + " taken at " + String(measured) + " measured leaves no room for a job's peak",
        )
        took += 1
        assert_true(took < 64, "the host never refused a job")
        # The jobs run at what they hold, and two readings cover the new one.
        _read(r, seq, SERVICES + took * HELD)
    assert_true(
        SERVICES + took * HELD + FARM_JOB_PEAK <= FARM_HOST,
        String(took) + " jobs at their peak leave no room for a job's peak",
    )
    # Job `k` is taken while 8 GiB + k * 7.25 GiB + 6.5 GiB is within 90% of 252 GiB (226.8 GiB): jobs 0 to 29.
    assert_equal(took, UInt64(30), "the jobs a farm host takes at the 90 percent share")


def test_memory_percent_cuts_bookable_memory_in_the_engine() raises:
    var percent = "memory_schedulable_percent = 80"
    var r = rig(pool(2, 8000, percent), List[String](), List[String]())
    r.hello(hello_of("h1", 8000, 16 * GIB))
    assert_equal(EIGHTY, UInt64(13_743_895_347))
    var third = EIGHTY - 10 * GIB
    assert_equal(r.place("job-1", 1_000, 5 * GIB).value(), "h1")
    assert_equal(r.place("job-2", 1_000, 5 * GIB).value(), "h1")
    assert_equal(r.place("job-3", 1_000, third).value(), "h1")
    assert_false(Bool(r.place("job-4", 1_000, 1)))
    var hosts = r.registry().hosts()
    assert_equal(Int(hosts[0].memory.percent().get()), 80)
    assert_equal(hosts[0].memory.bookable_bytes(), EIGHTY)


def test_an_agent_claim_is_booked_as_claimed_under_the_percent() raises:
    var percent = "memory_schedulable_percent = 90"
    var r = rig(pool(2, 8000, percent), List[String](), List[String]())
    r.hello(hello_of("big", 64_000, 512 * GIB))
    var claimed = 512 * GIB // 100 * 90 + 512 * GIB % 100 * 90 // 100
    assert_false(Bool(r.place("job-above", 1_000, claimed + 1)))
    assert_equal(r.place("job-fits", 1_000, claimed).value(), "big")
    assert_false(Bool(r.place("job-over", 1_000, 1)))


def test_memory_percent_values_outside_1_to_100_are_refused() raises:
    var values = List[String]()
    values.append("0")
    values.append("101")
    values.append("-1")
    values.append('"ninety"')
    for value in values:
        var text = pool(2, 8000, "memory_schedulable_percent = " + value)
        var said = String()
        var refused = False
        try:
            _ = config_of(text, List[String]())
        except e:
            refused = True
            said = String(e)
        assert_true(refused, value + ": accepted")
        assert_true("memory_schedulable_percent" in said, value + ": " + said)
        if value == "0" or value == "101":
            var text = "memory_schedulable_percent must be from 1 to 100"
            assert_true(text in said, value + ": " + said)


def main() raises:
    test_load_readings_choose_among_hosts_that_fit()
    test_a_heartbeat_with_a_bad_load_still_counts_as_a_beat()
    test_slack_1_1_lets_cpu_book_ten_percent_over()
    test_a_host_keeps_room_for_a_jobs_peak_when_its_jobs_hold_more_than_they_book()
    test_memory_percent_cuts_bookable_memory_in_the_engine()
    test_an_agent_claim_is_booked_as_claimed_under_the_percent()
    test_memory_percent_values_outside_1_to_100_are_refused()
    print("test_engine_load: PASS")
