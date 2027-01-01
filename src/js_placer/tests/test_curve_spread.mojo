# =============================================================================
# test_curve_spread.mojo: five equal hosts under `--placement-curves on`, both
# curves judged, fed a steady stream of two classes pass after pass: does a class
# that holds much memory and little CPU spread over the hosts, or pile on one of
# them while its cores idle? Farm time is the test's own: each second the jobs
# that ran their time end, every `READ_EVERY_S` seconds each host reads the CPU
# and the memory its jobs used, and every `PASS_EVERY_S` seconds new jobs arrive
# and one pass walks the queue; each job it places starts at once.
#
# Two classes are taught 24 runs that each record both series, flat:
#   - `big` uses a quarter core and holds 40 GiB for 100 s (a compile of a large
#     binary);
#   - `small` uses 4 cores and holds 1 GiB for 20 s.
#
# A host has 88 cores (88 000 m, the limit of a curve host) and 219 119 MiB, which
# its agent reports as the cap of its jobs, so its memory is judged by curve.
#
# The port of crates/js-sched-placer/src/curve_spread_tests.rs: the test
# a_class_that_holds_much_memory_spreads_over_equal_hosts_and_leaves_no_host_idle.
#
# Differences from the Rust test: a class of the stream is an index (0 `big`, 1
# `small`) into the list of the two; what the stream showed of the hosts is lists
# indexed by host (`a` to `e`); a running job holds the farm time it started, in
# seconds.
#
# Catches a class that holds much memory piled on one host while the cores of the
# others idle, a host whose jobs hold more than its memory, and a host the `big`
# jobs wait for that takes no `small` job.
# =============================================================================

from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, JobId, JobRecord
from js_placer.curve_room_book import Ended, LiveJob
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_jobs import job_failed
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost, Room
from js_placer.sizes_base import key_of
from js_placer.sizes_mean import mean_keys_of
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_burst import slack, text_of, text_of_ints
from js_placer.testing_curve_room import NOW_MS, names_of
from js_placer.testing_curves import queued_of, teach_both
from js_placer.testing_engine import capped_shape
from js_sched.ordered import OrderedMap
from js_sizing import Key
from js_placer.sizes_mean import MeanKeys
from js_types import HostId
from js_types.sched.usage import NodeLoad
from std.testing import assert_true

comptime MIB: UInt64 = 1 << 20
comptime MEMORY: UInt64 = 219_119 * MIB
"""The memory of a host of the farm, and of the room's capacity for it."""
comptime CORES: UInt64 = 88_000
"""The cores of a host, in millicores."""
comptime PASS_EVERY_S: UInt64 = 2
"""Seconds between two passes."""
comptime READ_EVERY_S: UInt64 = 5
"""Seconds between two readings of a host."""
comptime HORIZON_S: UInt64 = 600
"""Seconds the stream runs."""
comptime BIG_EVERY_S: UInt64 = 2
"""A `big` job arrives every this many seconds."""
comptime SMALL_PER_PASS: Int = 6
"""`small` jobs that arrive at each pass."""


struct _Class(Copyable, Movable):
    # A class of the stream: its name, the sixteenths of a core it uses, the MiB it holds and the seconds it runs.
    var name: String
    var sixteenths: UInt16
    var mib: UInt32
    var run_s: UInt64

    def __init__(out self, name: String, sixteenths: UInt16, mib: UInt32, run_s: UInt64):
        self.name = name
        self.sixteenths = sixteenths
        self.mib = mib
        self.run_s = run_s

    def millis(self) -> UInt64:
        # The millicores a job of the class uses while it runs.
        return UInt64(self.sixteenths) * 1000 // 16

    def bytes(self) -> UInt64:
        # The bytes a job of the class holds while it runs.
        return UInt64(self.mib) * MIB


def _classes() -> List[_Class]:
    var out = List[_Class]()
    out.append(_Class("big", 4, 40_960, 100))
    out.append(_Class("small", 64, 1_024, 20))
    return out^


struct _Running(Copyable, Movable):
    # A running job: its class (an index into the classes), its host, what it booked and the second it started.
    var class_: Int
    var on: HostId
    var booked: Booked
    var start_s: UInt64

    def __init__(out self, class_: Int, var on: HostId, var booked: Booked, start_s: UInt64):
        self.class_ = class_
        self.on = on^
        self.booked = booked^
        self.start_s = start_s


struct _Shown(Movable):
    # What the stream showed of each host: the jobs of each class placed there, the CPU its jobs used summed over every second
    # (millicore-seconds), and the most memory its jobs held at once.
    var big: List[Int]
    var small: List[Int]
    var cpu_used: List[UInt64]
    var held_most: List[UInt64]

    def __init__(out self, hosts: Int):
        self.big = List[Int]()
        self.small = List[Int]()
        self.cpu_used = List[UInt64]()
        self.held_most = List[UInt64]()
        for _ in range(hosts):
            self.big.append(0)
            self.small.append(0)
            self.cpu_used.append(0)
            self.held_most.append(0)

    def text(self) -> String:
        return String("big=", text_of_ints(self.big), " small=", text_of_ints(self.small), " cpu=", text_of(self.cpu_used), " held=", text_of(self.held_most))


def _farm(mut tables: Tables, names: List[String], classes: List[_Class]) raises -> Engine:
    # An engine under `--placement-curves on` at the default slack over the hosts, each of 88 cores and `MEMORY` capped, with both
    # classes taught.
    var engine = Engine.build(slack(100), at(0)).with_curve_settings(CurveSettings())
    for name in names:
        host_up(engine, host(name), capped_shape(CORES, MEMORY), at(0))
    for class_ in classes:
        teach_both(engine.sizes, tables, class_.name, 24, class_.sixteenths, class_.mib, Int(class_.run_s))
    return engine^


def _reading(seq: UInt64, cpu_usec: UInt64, held: UInt64) -> NodeLoad:
    # A reading numbered `seq` of a host whose CPU counter stands at `cpu_usec`, whose jobs hold `held` bytes.
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * READ_EVERY_S * 1_000_000
    load.cpu_usage_usec = cpu_usec
    load.memory_working_set_bytes = held
    return load^


def _bits_of(name: String) -> List[UInt8]:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(0)
    var text = name.as_bytes()
    for i in range(min(len(text), 16)):
        bits[i] = text[i]
    return bits^


def _started(mut engine: Engine, job: JobId, record: JobRecord, on: HostId, booked: Booked, start_ms: UInt64) raises:
    # Holds `job` of `record`, placed on `on` with `booked` at `start_ms`, as the pass after its placement reads it from the job
    # table: of its class for both curves and for the mean memory charge (as `read_live_curve` records a job that left its memory
    # at 0), started at once.
    var held = LiveJob(
        AllocationId.from_bits(_bits_of(String(job.as_str()))),
        on.copy(),
        booked.cpu_millis,
        booked.memory_bytes,
        Optional[MeanKeys](mean_keys_of(record)),
        Optional[Key](key_of(record)),
        Optional[MeanKeys](mean_keys_of(record)),
        Optional[UInt64](start_ms),
        Optional[Ended](),
    )
    engine.book.live.insert(job.copy(), held^)


def _used_on(running: OrderedMap[JobId, _Running], classes: List[_Class], on: HostId) -> UInt64:
    # The millicores the jobs of `running` on `on` use.
    var total = UInt64(0)
    for i in range(len(running)):
        if running.value_ref(i).on == on:
            total += classes[running.value_ref(i).class_].millis()
    return total


def _held_on(running: OrderedMap[JobId, _Running], classes: List[_Class], on: HostId) -> UInt64:
    # The bytes the jobs of `running` on `on` hold.
    var total = UInt64(0)
    for i in range(len(running)):
        if running.value_ref(i).on == on:
            total += classes[running.value_ref(i).class_].bytes()
    return total


def _index_of(hosts: List[HostId], on: HostId) -> Int:
    for i in range(len(hosts)):
        if hosts[i] == on:
            return i
    return -1


def _stream(big_every_s: UInt64, small_per_pass: Int) raises -> _Shown:
    # Runs the stream for `HORIZON_S` seconds from `NOW_MS`: per host, what it showed.
    var names = names_of("a", "b", "c", "d", "e")
    var classes = _classes()
    var tables = Tables()
    var engine = _farm(tables, names, classes)
    var hosts = List[HostId]()
    for name in names:
        hosts.append(host(name))
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(cpu_millis=CORES, memory_bytes=MEMORY, disk_bytes=0, accelerators=0, open_files=None)
    )
    var open = OrderedMap[HostId, OpenHost]()
    for on in hosts:
        open.insert(on.copy(), offer.copy())
    var queue = List[JobRecord]()
    var class_of = OrderedMap[JobId, Int]()
    var records = OrderedMap[JobId, JobRecord]()
    var running = OrderedMap[JobId, _Running]()
    var shown = _Shown(len(hosts))
    var counter = List[UInt64]()
    for _ in range(len(hosts)):
        counter.append(0)
    var first_s = NOW_MS // 1000
    var seq = UInt64(1)
    var arrived = 0
    for on in hosts:
        heard(engine, on, Optional[NodeLoad](_reading(seq, 0, 0)), at(NOW_MS - READ_EVERY_S * 1000))
    for now_s in range(first_s, first_s + HORIZON_S):
        var now_ms = now_s * 1000
        var since = now_s - first_s
        var ended = List[JobId]()
        for i in range(len(running)):
            if now_s - running.value_ref(i).start_s >= classes[running.value_ref(i).class_].run_s:
                ended.append(running.key_at(i))
        for id in ended:
            _ = running.remove(id)
            _ = engine.book.live.remove(id)
            job_failed(engine, id)
        if since % READ_EVERY_S == 0:
            seq += 1
            for i in range(len(hosts)):
                var held = _held_on(running, classes, hosts[i])
                heard(engine, hosts[i], Optional[NodeLoad](_reading(seq, counter[i], held)), at(now_ms))
        if since % PASS_EVERY_S == 0:
            var arrivals = List[Int]()
            if since % big_every_s == 0:
                arrivals.append(0)
            for _ in range(small_per_pass):
                arrivals.append(1)
            for class_ in arrivals:
                var number = String(arrived)
                while number.byte_length() < 5:
                    var joined = "0" + number
                    number = joined^
                var id = classes[class_].name + "-" + number
                arrived += 1
                var job = queued_of(tables, id, classes[class_].name)
                class_of.insert(job.id.copy(), class_)
                records.insert(job.id.copy(), job.copy())
                queue.append(job^)
            var room = Room.of(open, List[AllocationRecord]())
            for i in range(len(running)):
                room.add(running.value_ref(i).on, running.value_ref(i).booked)
            engine.set_room(room^)
            for on in hosts:
                heard(engine, on, Optional[NodeLoad](), at(now_ms))
            var walked = walk_jobs(engine, queue, open, at(now_ms))
            for decided in walked[0]:
                var class_ = class_of.get(decided.job).value()
                var record = records.get(decided.job).value().copy()
                # The reading of this second was taken before the pass placed the job, so the job starts just after it: the
                # reading does not show it and the sum does not net it from the reading.
                _started(engine, decided.job, record, decided.host, decided.booked, now_ms + 1)
                var at_ = _index_of(hosts, decided.host)
                if classes[class_].name == classes[0].name:
                    shown.big[at_] += 1
                else:
                    shown.small[at_] += 1
                running.insert(
                    decided.job.copy(), _Running(class_, decided.host.copy(), decided.booked.copy(), now_s)
                )
            var rest = List[JobRecord]()
            for job in queue:
                if not running.contains(job.id):
                    rest.append(job.copy())
            queue = rest^
        for i in range(len(hosts)):
            var used = _used_on(running, classes, hosts[i])
            shown.cpu_used[i] += used
            var held = _held_on(running, classes, hosts[i])
            if held > shown.held_most[i]:
                shown.held_most[i] = held
            counter[i] += used * 1000
    return shown^


# Asserts that a stream of `big` jobs (a quarter core, 40 GiB) among `small` ones (4 cores, 1 GiB) spreads over five equal hosts:
# no host takes more than half again the mean of the `big` jobs, and no host's cores do less than three quarters of the mean work;
# and that no host's jobs ever hold more than its memory. The `big` jobs come faster than the hosts' memory frees, so one of them
# always waits for memory: the host it waits for must still take `small` jobs.
def test_a_class_that_holds_much_memory_spreads_over_equal_hosts_and_leaves_no_host_idle() raises:
    var shown = _stream(BIG_EVERY_S, SMALL_PER_PASS)
    var big = 0
    var cpu = UInt64(0)
    for i in range(len(shown.big)):
        big += shown.big[i]
        cpu += shown.cpu_used[i]
    var hosts = UInt64(len(shown.big))
    for i in range(len(shown.big)):
        var label = "host " + String(i) + ": " + shown.text()
        assert_true(shown.held_most[i] <= MEMORY, label)
        var most_big = UInt64(big) * 3 // (2 * hosts)
        assert_true(UInt64(shown.big[i]) <= most_big, label)
        assert_true(shown.cpu_used[i] * 4 >= cpu * 3 // hosts, label)


def main() raises:
    test_a_class_that_holds_much_memory_spreads_over_equal_hosts_and_leaves_no_host_idle()
    print("test_curve_spread: PASS")
