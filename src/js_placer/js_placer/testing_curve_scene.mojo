# =============================================================================
# testing_curve_scene.mojo: the scene of the CPU backfill tests of the curve
# mode: hosts of 88 cores busy with jobs of `fill` (4000 m each for 40 s, then
# done), a compile at the front of the queue that fits no host now, and small
# jobs behind it. A pass at a farm time first ends the jobs that ran their time,
# then walks the queue, and each job it places starts at once. Each job uses,
# second by second, what its class was taught.
#
# The port of the `Scene` of crates/js-sched-placer/src/curve_backfill_tests.rs
# and the `started` helper of curve_burst_tests.rs.
#
# The classes, each taught 24 runs:
#   - `fill` uses 4 cores for 40 s;
#   - `compile` uses 22 cores for 60 s, then a quarter core to 140 s;
#   - `link` uses 22 cores for 80 s, then a quarter core to 140 s;
#   - `pin` uses a core and 64 MiB for 6 s;
#   - `slow` uses a core and 64 MiB for 30 s;
#   - `ward` uses 4 cores for 200 s.
#
# Differences from the Rust scene:
#
#   - A tuple argument is separate arguments, in order; the fills of a scene are
#     a list of `Fill`.
#   - What a walk decided is a `Walked` of the placements as `job@host` and the
#     waiting jobs as `job:capable` text, besides the jobs and hosts themselves.
# =============================================================================

from js_jobs import AllocationId, JobId, JobRecord
from js_sched.ordered import OrderedMap
from js_sizing import Key
from js_types import HostId
from js_types.sched.usage import NodeLoad

from .curve_room_book import Ended, LiveJob
from .engine import Engine, Settings
from .engine_hosts import heard
from .engine_jobs import job_failed
from .engine_walk import walk_jobs
from .curves import CurveSettings
from .room import OpenHost
from .sizes_mean import MeanKeys, mean_keys_of
from .testing import Tables, at, host
from .testing_curve_room import (
    NOW_MS,
    aged,
    busy_until,
    engine_in,
    live,
    of,
    teach_shaped,
)
from .testing_curves import queued_of, teach

comptime CORES: UInt64 = 88_000
"""The cores of a host of the tests, in millicores."""
comptime FILL_MILLIS: UInt64 = 4_000
"""What a job of `fill` books while it runs."""
comptime IDLE_MILLIS: UInt64 = 250
"""What a job uses after its burst, in millicores: a quarter core."""


@fieldwise_init
struct Fill(Copyable, Movable):
    """What a host of a scene holds: `count` jobs of `fill`, each started `age_s` seconds before `NOW_MS`."""

    var on: String
    """The host."""
    var count: Int
    """How many jobs."""
    var age_s: UInt64
    """How old each is, in seconds."""


def measured() -> List[Fill]:
    """The measured shape: each host holds 19 jobs of `fill` (76 000 m) that end 10 s (`a`), 20 s (`b`) and 30 s (`c`) after `NOW_MS`, so a compile's 22 000 m fits none of them now (98 000 m) and fits `a` first, from 10 s, while a small job fits every one of them now."""
    var out = List[Fill]()
    out.append(Fill("a", 19, 30))
    out.append(Fill("b", 19, 20))
    out.append(Fill("c", 19, 10))
    return out^


def _run_of(id: JobId) -> UInt64:
    # How long a run of the job `id` lasts, in seconds, by the class its id starts with.
    var name = String(id.as_str())
    if name.startswith("compile-"):
        return 140
    if name.startswith("fill-"):
        return 40
    if name.startswith("link-"):
        return 140
    if name.startswith("pin-"):
        return 6
    if name.startswith("slow-"):
        return 30
    if name.startswith("ward-"):
        return 200
    return 0


def _use_of(id: JobId, age_s: UInt64) -> UInt64:
    # What the job `id` uses `age_s` seconds into its run, in millicores.
    var name = String(id.as_str())
    var burst = UInt64(0)
    var secs = UInt64(0)
    if name.startswith("compile-"):
        burst = 22_000
        secs = 60
    elif name.startswith("fill-"):
        burst = 4_000
        secs = 40
    elif name.startswith("link-"):
        burst = 22_000
        secs = 80
    elif name.startswith("pin-"):
        burst = 1_000
        secs = 6
    elif name.startswith("slow-"):
        burst = 1_000
        secs = 30
    elif name.startswith("ward-"):
        burst = 4_000
        secs = 200
    return burst if age_s < secs else IDLE_MILLIS


def _bits_of(name: String) -> List[UInt8]:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(0)
    var text = name.as_bytes()
    for i in range(min(len(text), 16)):
        bits[i] = text[i]
    return bits^


struct Running(Copyable, Movable):
    """A running job of a scene: its host and the farm time it started, in milliseconds."""

    var on: HostId
    """The host."""
    var start_ms: UInt64
    """When it started."""

    def __init__(out self, var on: HostId, start_ms: UInt64):
        """The job started at `start_ms` on `on`."""
        self.on = on^
        self.start_ms = start_ms


struct Walked(Movable):
    """What a pass decided: each placement as the job and its host, and each job that waits with whether some host could run it."""

    var placed: List[Tuple[JobId, HostId]]
    """The placements, in the order the walk decided them."""
    var waiting: List[Tuple[JobId, Bool]]
    """The jobs that wait, in queue order, with whether some host could run them."""

    def __init__(out self):
        """A pass that decided nothing."""
        self.placed = List[Tuple[JobId, HostId]]()
        self.waiting = List[Tuple[JobId, Bool]]()

    def placed_text(self) -> List[String]:
        """Each placement as `job@host`."""
        var out = List[String]()
        for entry in self.placed:
            out.append(String(entry[0].as_str()) + "@" + String(entry[1].as_str()))
        return out^

    def waiting_text(self) -> List[String]:
        """The ids of the jobs that wait."""
        var out = List[String]()
        for entry in self.waiting:
            out.append(String(entry[0].as_str()))
        return out^

    def count_on(self, prefix: String, on: String) -> Int:
        """How many placements have a job id starting with `prefix` and went to `on`."""
        var count = 0
        for entry in self.placed:
            if String(entry[0].as_str()).startswith(prefix) and String(entry[1].as_str()) == on:
                count += 1
        return count


struct Scene(Movable):
    """Hosts under settings, their running jobs, and the job tables of the queue."""

    var engine: Engine
    """The engine."""
    var tables: Tables
    """The job tables of the queued jobs."""
    var names: List[String]
    """The hosts."""
    var running: OrderedMap[JobId, Running]
    """Each running job, its host and the farm time it started."""

    def __init__(out self, var settings: Settings, fills: List[Fill]) raises:
        """The hosts of `fills` under `settings`, the classes taught, each host holding its count of jobs of `fill` started its age in seconds before `NOW_MS`."""
        self.tables = Tables()
        self.names = List[String]()
        for fill in fills:
            self.names.append(fill.on)
        self.engine = engine_in(settings^, CurveSettings(), self.names)
        self.running = OrderedMap[JobId, Running]()
        teach(self.engine.sizes, self.tables, "fill", 24, busy_until(40, 64, 40))
        teach(self.engine.sizes, self.tables, "compile", 24, busy_until(60, 352, 140))
        teach(self.engine.sizes, self.tables, "link", 24, busy_until(80, 352, 140))
        teach_shaped(self.engine.sizes, self.tables, "pin", 24, _flat(16, 3), 64)
        teach_shaped(self.engine.sizes, self.tables, "slow", 24, _flat(16, 15), 64)
        teach(self.engine.sizes, self.tables, "ward", 24, busy_until(200, 64, 200))
        for fill in fills:
            self.hold(fill.on, "fill", fill.count, fill.age_s)

    def hold(mut self, on: String, class_: String, count: Int, age_s: UInt64) raises:
        """`count` live jobs of `class_` on `on`, each booking `FILL_MILLIS` flat, started `age_s` seconds before `NOW_MS`."""
        var model = queued_of(self.tables, class_ + "-model-" + on, class_)
        for n in range(count):
            var name = class_ + "-" + on + "-" + ("0" if n < 10 else "") + String(n)
            live(self.engine, on, name, FILL_MILLIS, of(model), aged(age_s * 1000))
            var job = JobId.parse(name)
            self.running.insert(job^, Running(host(on), NOW_MS - age_s * 1000))

    def queue(mut self, prefix: String, count: Int, class_: String) raises -> List[JobRecord]:
        """The queued jobs `prefix-00` onwards, `count` of them, of `class_`."""
        var out = List[JobRecord]()
        for n in range(count):
            out.append(queued_of(self.tables, prefix + "-" + ("0" if n < 10 else "") + String(n), class_))
        return out^

    def pass_(mut self, mut queue: List[JobRecord], now_ms: UInt64, open: Optional[OrderedMap[HostId, OpenHost]]) raises -> Walked:
        """One pass at `now_ms` over every host, open as `open` offers it (open with no capacity when none): the jobs that ran their time end, then `queue` is walked and each job placed starts at once and leaves it."""
        self.end_ran(now_ms)
        return self.walk(queue, now_ms, open)

    def end_ran(mut self, now_ms: UInt64) raises:
        """Ends the jobs that ran their time by `now_ms`."""
        var ended = List[JobId]()
        for i in range(len(self.running)):
            var job = self.running.key_at(i)
            if self.running.value_ref(i).start_ms + _run_of(job) * 1000 <= now_ms:
                ended.append(job.copy())
        for job in ended:
            _ = self.running.remove(job)
            _ = self.engine.book.live.remove(job)
            job_failed(self.engine, job)

    def walk(mut self, mut queue: List[JobRecord], now_ms: UInt64, open: Optional[OrderedMap[HostId, OpenHost]]) raises -> Walked:
        """The walk of `pass_`, with no job ended first."""
        var plain = OrderedMap[HostId, OpenHost]()
        for on in self.names:
            plain.insert(host(on), OpenHost())
        for on in self.names:
            heard(self.engine, host(on), Optional[NodeLoad](), at(now_ms))
        var offered = open.value().copy() if open else plain^
        var walked = walk_jobs(self.engine, queue, offered, at(now_ms))
        var out = Walked()
        for decided in walked[0]:
            var record = queue[0].copy()
            for queued in queue:
                if queued.id == decided.job:
                    record = queued.copy()
            started(self.engine, decided.job, record, decided.host, decided.booked.cpu_millis, decided.booked.memory_bytes, now_ms)
            self.running.insert(decided.job.copy(), Running(decided.host.copy(), now_ms))
            out.placed.append((decided.job.copy(), decided.host.copy()))
        var left = List[JobRecord]()
        for queued in queue:
            var gone = False
            for entry in out.placed:
                if entry[0] == queued.id:
                    gone = True
            if not gone:
                left.append(queued.copy())
        queue = left^
        for w in walked[1]:
            out.waiting.append((w.job.copy(), w.capable))
        return out^

    def uses(self, now_ms: UInt64) raises -> OrderedMap[HostId, UInt64]:
        """What each host's running jobs use at `now_ms`, in millicores."""
        var out = OrderedMap[HostId, UInt64]()
        for on in self.names:
            out.insert(host(on), 0)
        for i in range(len(self.running)):
            var on = self.running.value_ref(i).on.copy()
            var age_s = UInt64(0)
            if now_ms > self.running.value_ref(i).start_ms:
                age_s = (now_ms - self.running.value_ref(i).start_ms) // 1000
            var total = out.get(on).or_else(0) + _use_of(self.running.key_at(i), age_s)
            out.insert(on^, total)
        return out^

    def peaks(self) raises -> OrderedMap[HostId, UInt64]:
        """The largest total each host's table reaches after the last walk."""
        var out = OrderedMap[HostId, UInt64]()
        for i in range(len(self.engine.book.tables)):
            out.insert(self.engine.book.tables.key_at(i), self.engine.book.tables.value_ref(i).peak().total)
        return out^


def _flat(level: UInt16, points: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(points):
        out.append(level)
    return out^


def started(
    mut engine: Engine,
    job: JobId,
    record: JobRecord,
    on: HostId,
    cpu_millis: UInt64,
    memory_bytes: UInt64,
    start_ms: UInt64,
):
    """Holds `job` of `record`, placed on `on` booking `cpu_millis` and `memory_bytes` at `start_ms`, as the pass after its placement reads it from the job table: of its class, started at once."""
    var held = LiveJob(
        AllocationId.from_bits(_bits_of(String(job.as_str()))),
        on.copy(),
        cpu_millis,
        memory_bytes,
        Optional[MeanKeys](mean_keys_of(record)),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](start_ms),
        Optional[Ended](),
    )
    engine.book.live.insert(job.copy(), held^)
