# =============================================================================
# sizes_base.mojo: what the sizes of the jobs that book nothing read of a job
# alone: the cold size and its per-system tables, the constants, the key and the
# name of a job's class, the run a finished job is as the estimator takes it,
# the bounds of the hosts, and the unit conversions.
#
# The port of crates/js-sched-placer/src/sizes.rs: the constants, `ColdSize`,
# `ColdMemoryOn`, `ColdCpuOn`, `held_cpu`, `run_of`, `reached`, `host_share`,
# `contention`, `held`, `bounds_of`, `day_of`, `class_name`, `named_class`,
# `key_under`, `class_hash`, `label_hash`, `text_hash`, `millis` and `micros`,
# and the associated functions `key_of`, `fallback_key_of` and `client_key_of`
# of `JobSizes`; and of the pure functions `raised` of sizes_retried.rs and
# `peak_of` of sizes_kill.rs (see below). The `JobSizes` struct is in sizes.mojo
# and the functions that read it are in the `sizes_*_on` modules.
#
# Differences from Rust:
#
#   - `raised` and `peak_of` are here, not in sizes_retried and sizes_kill,
#     which re-export them: `run_of` calls both and those two modules call
#     `run_of` and the unit conversions, so the Rust modules' cycle is cut here.
#   - A Rust `Duration` is a `UInt64` of nanoseconds: `millis` and `micros`
#     take nanoseconds and floor (a `Duration` past what `u64` holds cannot be
#     written, so there is no saturation to do).
#   - `DEFAULT_COLD_*`, `CPU_STEP` and the other constants are `UInt64`.
#   - The tuples `(Run, Day, u64)` and `(Key, Run, Day)` are the structs `RunOf`
#     and `PendingRun`; `held`'s tuple `(cpu_us, wall_us)` is two arguments.
#   - A class hash is the first eight bytes, big-endian, of komira's
#     `crypto.sha256` of the same bytes Rust hashes: `label`, NUL and the class,
#     or `run`, NUL, the image name, NUL and the command joined by NUL.
#   - `ColdMemoryOn` and `ColdCpuOn` hold a `js_sched.ordered.OrderedMap`.
# =============================================================================

from crypto import sha256
from js_jobs import Booked, JobRecord, JobResult, ResourceUsage, ResultReason, after_kill
from js_sched.ordered import OrderedMap
from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    Instance,
    Key,
    MIN_WALL_US,
    Outcome,
    PlatformClass,
    Run,
    Shape,
)
from js_types import MemorySeries, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL
from js_types.sched import FarmTime, Resources

from ._arith import U32_MAX

# The CPU a class books unless the server sets another when neither it, its
# fallback class nor its client has a CPU sample: 22 cores, a quarter of the
# farm's 88-core hosts, held at a quarter of the largest host the engine knows.
comptime DEFAULT_COLD_CPU_MILLIS: UInt64 = 22_000

# The memory a class books unless the server sets another when neither it, its
# fallback class nor its client has a fresh run: 4 GiB.
comptime DEFAULT_COLD_MEMORY_BYTES: UInt64 = 4 << 30

# The least CPU a cold class books: a quarter core.
comptime CPU_STEP: UInt64 = 250

# The milliseconds of a day.
comptime DAY_MILLIS: UInt64 = 86_400_000

# A mean CPU within this many hundredths of the CPU a run was held to was held
# at it, and a group's memory peak within this many hundredths of its booking
# reached it.
comptime AT_LIMIT_PERCENT: UInt64 = 95

# A run throttled in at least one period in this many was held at its CPU
# ceiling (5%).
comptime HELD_PERIODS: UInt64 = 20

# A class's flat number is at most this share of the most cores a host has (one
# quarter).
comptime HOST_CPU_SHARE: UInt64 = 4


struct ColdSize(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a class with no estimate books: the server's `cold_cpu_millis` and
    `cold_memory_bytes`, by default 22 cores and 4 GiB. A CPU above a quarter of
    the most cores a known host has books that quarter, and a memory above the
    most a known host has books that most."""

    var cpu_millis: UInt64
    """The CPU a cold class books, in millicores."""
    var memory_bytes: UInt64
    """The memory a cold class books, in bytes."""

    def __init__(out self, cpu_millis: UInt64, memory_bytes: UInt64):
        """A cold size of `cpu_millis` and `memory_bytes`."""
        self.cpu_millis = cpu_millis
        self.memory_bytes = memory_bytes

    @staticmethod
    def default() -> Self:
        """`DEFAULT_COLD_CPU_MILLIS` and `DEFAULT_COLD_MEMORY_BYTES`: 22 cores
        and 4 GiB."""
        return Self(DEFAULT_COLD_CPU_MILLIS, DEFAULT_COLD_MEMORY_BYTES)

    def applied(self, bounds: Bounds) -> Bounds:
        """`bounds` with this cold memory as its default booking, held at the
        host's memory."""
        var memory = self.memory_bytes
        if bounds.host_memory < memory:
            memory = bounds.host_memory
        return Bounds(memory, bounds.host_memory, bounds.node_cpu_millis)

    def __eq__(self, other: Self) -> Bool:
        return self.cpu_millis == other.cpu_millis and self.memory_bytes == other.memory_bytes

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct ColdMemoryOn(Copyable, Movable):
    """The cold memory the server sets for the jobs of each operating system it
    names, in bytes, in place of `ColdSize.memory_bytes`: keyed by the `os` a
    job's constraints name, as it names it (such as `macos`). Each is held at
    the most bookable memory a known host has."""

    var entries: OrderedMap[String, UInt64]
    """The memory of each operating system named."""

    def __init__(out self):
        """No operating system named."""
        self.entries = OrderedMap[String, UInt64]()

    @staticmethod
    def new(var entries: OrderedMap[String, UInt64]) -> Self:
        """The cold memory of each operating system `entries` names, in
        bytes."""
        var out = Self()
        out.entries = entries^
        return out^

    def of(self, os: String) -> Optional[UInt64]:
        """The cold memory set for the jobs of `os`, if any."""
        return self.entries.get(os)


struct ColdCpuOn(Copyable, Movable):
    """The cold CPU the server sets for the jobs of each operating system it
    names, in millicores, in place of `ColdSize.cpu_millis`: keyed by the `os` a
    job's constraints name, as it names it. Each is held at a quarter of the
    most cores a known host has, and at least a quarter core."""

    var entries: OrderedMap[String, UInt64]
    """The CPU of each operating system named."""

    def __init__(out self):
        """No operating system named."""
        self.entries = OrderedMap[String, UInt64]()

    @staticmethod
    def new(var entries: OrderedMap[String, UInt64]) -> Self:
        """The cold CPU of each operating system `entries` names, in
        millicores."""
        var out = Self()
        out.entries = entries^
        return out^

    def of(self, os: String) -> Optional[UInt64]:
        """The cold CPU set for the jobs of `os`, if any."""
        return self.entries.get(os)


@fieldwise_init
struct PendingRun(Copyable, Movable):
    """A run observed before any bounds were known: the key it teaches, the run
    and the day it ended."""

    var key: Key
    """The key the run is taught to."""
    var run: Run
    """The run."""
    var day: Day
    """The day it ended."""


@fieldwise_init
struct RunOf(Copyable, Movable):
    """The run of a finished job as the estimator takes it."""

    var run: Run
    """The run."""
    var day: Day
    """The day the job ended."""
    var cpu_millis: UInt64
    """The CPU the job's allocation booked, in millicores."""


def held_cpu(cpu_millis: UInt64, bounds: Bounds) -> UInt64:
    """`cpu_millis`, a CPU a class books (learned or cold), held at a quarter of
    the most cores a host has under `bounds` (`host_share`), and at least a
    quarter core."""
    var cpu = cpu_millis
    var share = host_share(bounds)
    if share < cpu:
        cpu = share
    if cpu < CPU_STEP:
        cpu = CPU_STEP
    return cpu


def host_share(bounds: Bounds) -> UInt64:
    """The most CPU a class books under `bounds`: a quarter of the most cores a
    host has, rounded down to a quarter core."""
    return UInt64(bounds.node_cpu_millis) // HOST_CPU_SHARE // CPU_STEP * CPU_STEP


def millis(duration_ns: UInt64) -> UInt64:
    """`duration_ns` nanoseconds in whole milliseconds."""
    return duration_ns // 1_000_000


def micros(duration_ns: UInt64) -> UInt64:
    """`duration_ns` nanoseconds in whole microseconds."""
    return duration_ns // 1_000


def day_of_millis(at_ms: UInt64) -> Day:
    """The day of `at_ms` milliseconds since the Unix epoch."""
    var days = at_ms // DAY_MILLIS
    if days > UInt64(U32_MAX):
        return Day(U32_MAX)
    return Day(UInt32(days))


def day_of(now: FarmTime) -> Day:
    """The estimator's day of `now`: whole days since the Unix epoch."""
    return day_of_millis(now.as_millis())


def bounds_of(capacities: List[Resources]) -> Optional[Bounds]:
    """The bounds of hosts of `capacities` (each the CPU and the bookable memory
    a host offers): the most memory and the most cores a host has (each on its
    own), with a cold booking of `DEFAULT_COLD_MEMORY_BYTES` held at that
    memory (`set_bounds` puts the server's cold memory in its place). None with
    no host that offers memory."""
    var cpu = UInt64(0)
    var memory = UInt64(0)
    for i in range(len(capacities)):
        if capacities[i].cpu_millis > cpu:
            cpu = capacities[i].cpu_millis
        if capacities[i].memory_bytes > memory:
            memory = capacities[i].memory_bytes
    if memory == 0:
        return Optional[Bounds]()
    var default_memory = DEFAULT_COLD_MEMORY_BYTES
    if memory < default_memory:
        default_memory = memory
    var node_cpu = U32_MAX
    if cpu <= UInt64(U32_MAX):
        node_cpu = UInt32(cpu)
    return Optional[Bounds](Bounds(default_memory, memory, node_cpu))


def reached(usage: ResourceUsage, booked: UInt64) -> Bool:
    """Whether a run booked `booked` bytes reached its booking: its group's
    `memory.peak` came within `AT_LIMIT_PERCENT` of the booking and stayed
    within it, as a host that holds a job at its booking leaves it. A booking of
    0 is never reached, and a group peak past the booking is a run that used
    more than it booked, which no host held: a measurement."""
    var peak = UInt128(usage.peak_memory_bytes)
    var book = UInt128(booked)
    return book > 0 and peak <= book and peak * 100 >= book * UInt128(AT_LIMIT_PERCENT)


def contention(usage: ResourceUsage, wall_us: UInt64) -> UInt16:
    """The run's own CPU contention, in thousandths of its wall time: how long
    some task of its group waited for a CPU (the `some` total of its
    `cpu.pressure`) per unit of wall time, saturating. 0 when the agent did not
    report the pressure, as every run counted before it: whether such a run was
    held at a ceiling is what `held` decides."""
    var waited = UInt128(0)
    if usage.cpu_pressure_some_ns:
        waited = UInt128(micros(usage.cpu_pressure_some_ns.value()))
    var wall = UInt128(wall_us)
    if wall < 1:
        wall = 1
    var permille = waited * 1000 // wall
    if permille > UInt128(65535):
        return UInt16(65535)
    return UInt16(permille)


def held(usage: ResourceUsage, cpu_us: UInt64, wall_us: UInt64, booked_cpu: UInt64) -> Bool:
    """Whether the run's CPU was held at a ceiling, so that what it used is only
    a lower bound of what it would have used: with the throttle counters, it was
    throttled in at least one period in `HELD_PERIODS` (a group with no
    `cpu.max` counts no periods and is never held); without them, its mean CPU
    over `cpu_us` and `wall_us` came within `AT_LIMIT_PERCENT` of the
    `booked_cpu` millicores."""
    if usage.cpu_throttle:
        ref throttle = usage.cpu_throttle.value()
        var throttled = UInt128(throttle.throttled_periods) * UInt128(HELD_PERIODS)
        return throttle.periods > 0 and throttled >= UInt128(throttle.periods)
    var used = UInt128(cpu_us) * 1000 * 100
    var cap = UInt128(booked_cpu) * UInt128(wall_us) * UInt128(AT_LIMIT_PERCENT)
    return booked_cpu > 0 and used >= cap


def _bytes_of(text: String, mut into: List[UInt8]):
    """Appends the UTF-8 bytes of `text` to `into`."""
    for byte in text.as_bytes():
        into.append(byte)


def _hash_of(data: List[UInt8]) -> UInt64:
    """The first 8 bytes, big-endian, of the SHA-256 of `data`."""
    var digest = sha256(Span(data))
    var out = UInt64(0)
    for i in range(8):
        out = (out << 8) | UInt64(UInt8(digest[i]))
    return out


def text_hash(text: String) -> UInt64:
    """The first 8 bytes, big-endian, of the SHA-256 of `text`."""
    var data = List[UInt8]()
    _bytes_of(text, data)
    return _hash_of(data)


def label_hash(class_: String) -> UInt64:
    """The hash of the class named `class_` by a label: that of `label`, NUL and
    `class_`."""
    var data = List[UInt8]()
    _bytes_of("label", data)
    data.append(0)
    _bytes_of(class_, data)
    return _hash_of(data)


def named_class(job: JobRecord) -> Optional[String]:
    """The class `job`'s client named: its history key, else its `size-class`
    label."""
    if job.spec.history_key:
        return Optional[String](job.spec.history_key.value().as_str())
    return job.spec.labels.get(String(SIZE_CLASS_LABEL))


def class_hash(job: JobRecord) -> UInt64:
    """The first 8 bytes, big-endian, of the SHA-256 of `job`'s class text:
    `label`, NUL and the class its client named (`named_class`; a history key
    and a label of the same text are one class), else `run`, NUL, its image
    name, NUL and its command joined by NUL."""
    var named = named_class(job)
    if named:
        return label_hash(named.value())
    var data = List[UInt8]()
    _bytes_of("run", data)
    data.append(0)
    if job.spec.image:
        _bytes_of(job.spec.image.value().name(), data)
    data.append(0)
    for i in range(len(job.spec.command)):
        if i > 0:
            data.append(0)
        _bytes_of(job.spec.command[i], data)
    return _hash_of(data)


def _hex16(value: UInt64) -> String:
    """`value` as 16 lower-case hexadecimal digits."""
    var alphabet = String("0123456789abcdef")
    var digits = alphabet.as_bytes()
    var out = String("")
    for i in range(16):
        var shift = UInt64(60 - 4 * i)
        out += chr(Int(digits[Int((value >> shift) & 0xF)]))
    return out^


def class_name(job: JobRecord) -> String:
    """The name of `job`'s class, the key its history is kept under, which a
    usage row records and the logs name: its history key as its client sent it,
    else its `size-class` label, each as it is, else `run-` and the 16 hex
    digits of the hash of its image name and command (never its image digest,
    its id or its args, which change with every build or run)."""
    var named = named_class(job)
    if named:
        return named.value()
    return "run-" + _hex16(class_hash(job))


def key_under(job: JobRecord, hash: UInt64) -> Key:
    """The estimator's key of the class whose hash is `hash`, under `job`'s
    client and platform, on the cgroup basis."""
    var client = String("")
    if job.client:
        client = job.client.value().as_str()
    var os = String("")
    if job.spec.constraints.os:
        os = job.spec.constraints.os.value()
    var arch = String("")
    if job.spec.constraints.arch:
        arch = job.spec.constraints.arch.value()
    return Key(
        Instance(client),
        PlatformClass(os + "/" + arch),
        Basis.Cgroup,
        Shape(hash),
        Optional[Cfg](),
    )


def key_of(job: JobRecord) -> Key:
    """The estimator's key of `job`'s class."""
    return key_under(job, class_hash(job))


def fallback_key_of(job: JobRecord) -> Optional[Key]:
    """The estimator's key of `job`'s fallback class, the class named by its
    label `SIZE_FALLBACK_LABEL` (keyed as a `SIZE_CLASS_LABEL` of that name is,
    under `job`'s client and platform); None when it names none, or names its
    own class."""
    var fallback = job.spec.labels.get(String(SIZE_FALLBACK_LABEL))
    if not fallback:
        return Optional[Key]()
    var key = key_under(job, label_hash(fallback.value()))
    if key == key_of(job):
        return Optional[Key]()
    return Optional[Key](key^)


def client_key_of(job: JobRecord) -> Key:
    """The estimator's key of the whole history of `job`'s client on `job`'s
    platform: every run of the client but a memory kill is taught to it (a kill
    raises the floor of its class and its fallback class, not of every class of
    the client), and a class with too few runs whose fallback class has none
    books from it."""
    return key_under(job, text_hash("client"))


def raised(result: JobResult, booked: UInt64) -> UInt64:
    """What a kill at `booked` asks the next attempt for: twice the larger of
    the booking and the most memory the result shows the job held."""
    return after_kill(booked, result.most_memory_bytes())


def peak_of(
    series: Optional[MemorySeries], exact: Optional[UInt64], swap: Optional[UInt64]
) -> Tuple[Optional[UInt64], UInt64]:
    """The peak a run is taught, and the swap peak taught beside it: the peak
    of a whole memory series when there is one (with no swap added when the
    series counts the job's pages in swap), else the exact peak of the group;
    the swap is `swap` or 0."""
    var swapped = UInt64(0)
    if swap:
        swapped = swap.value()
    if series and not series.value().partial:
        var peak = series.value().peak_bytes()
        if peak:
            if series.value().counts_swap:
                return (peak.copy(), UInt64(0))
            return (peak.copy(), swapped)
    return (exact.copy(), swapped)


def run_of(job: JobRecord, booked: Booked) -> Optional[RunOf]:
    """The run of `job`, booked as `booked`, as the estimator takes it (the
    docs of sizes.rs), with the day it ended and the CPU it booked, in
    millicores; None for a job that teaches nothing: one that has not ended,
    ended with no result, never started or booked the whole host."""
    if not booked.is_shape():
        return Optional[RunOf]()
    var cpu_millis = booked.cpu_millis
    var memory_bytes = booked.memory_bytes
    if not job.result:
        return Optional[RunOf]()
    ref result = job.result.value()
    if not result.timing.started_at:
        return Optional[RunOf]()
    var started = result.timing.started_at.value()
    var ended = result.timing.ended_at
    var outcome = Outcome.Cancelled
    if result.reason == ResultReason.Exit:
        outcome = Outcome.Failed
        if result.exit_code and result.exit_code.value() == 0:
            outcome = Outcome.Success
    elif result.reason == ResultReason.WallLimit or result.reason == ResultReason.InputFailed:
        outcome = Outcome.Failed
    elif result.reason == ResultReason.Memory:
        outcome = Outcome.OwnLimitKill
    elif result.reason == ResultReason.HostMemory:
        outcome = Outcome.NodePressureKill
    var killed = outcome == Outcome.OwnLimitKill
    var exact = Optional[UInt64]()
    var swap = Optional[UInt64]()
    if result.usage:
        exact = Optional[UInt64](result.usage.value().peak_memory_bytes)
        swap = result.usage.value().peak_swap_bytes.copy()
    var peaked = peak_of(result.memory_series, exact, swap)
    var cpu = UInt64(0)
    if result.usage:
        cpu = micros(result.usage.value().cpu_time_ns)
    var wall = micros(ended.since(started))
    # A successful run under a second gives its peak and no CPU sample: the
    # estimator takes a memory sample from a run of at least a second, and a CPU
    # sample only from a run that used CPU time.
    var wall_us = wall
    var cpu_us = cpu
    if wall < MIN_WALL_US:
        wall_us = MIN_WALL_US
        cpu_us = 0
    var raised_to = Optional[UInt64]()
    if killed:
        raised_to = Optional[UInt64](raised(result, memory_bytes))
    var limit_hits = UInt64(0)
    var pressure = Optional[UInt16]()
    var cpu_held = False
    if result.usage:
        ref usage = result.usage.value()
        if reached(usage, memory_bytes):
            limit_hits = 1
        pressure = Optional[UInt16](contention(usage, wall))
        cpu_held = held(usage, cpu, wall, cpu_millis)
    var run = Run(
        outcome=outcome,
        wall_us=wall_us,
        peak_memory_bytes=peaked[0].copy(),
        booked_memory_bytes=memory_bytes,
        raised_memory_bytes=raised_to^,
        limit_hits=limit_hits,
        swap_peak_bytes=peaked[1],
        cpu_usage_us=cpu_us,
        cpu_peak_millis=Optional[UInt32](),
        node_cpu_pressure_permille=pressure^,
        cpu_held=cpu_held,
    )
    var day = day_of_millis(millis(ended.ns))
    return Optional[RunOf](RunOf(run^, day, cpu_millis))
