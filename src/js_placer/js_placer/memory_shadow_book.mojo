# =============================================================================
# memory_shadow_book.mojo: what the memory shadow keeps beside the scheduler,
# and what a placement did to its host's memory sum.
#
# The port of the data of crates/js-sched-placer/src/memory_shadow.rs (the part
# before `impl Engine`): `FRESH_MS`, `Queued`, `MemoryShadow`, `PlacedMemory`
# with its log line, and `curve_peak`.
#
# Under `--placement-curves shadow` and `on`, beside the memory test that places
# each job, the memory sum would have allowed or refused each placement on every
# host that has one. The book holds the queued jobs of the walk under way, the
# hosts of the walk the room holds to a memory capacity, each host's last
# reading and what it held outside its jobs, the queued jobs placed nowhere
# while their memory charge fitted a host the flat booking refused, the counts
# `/metrics` reads and what each placement did to the sum of its host.
#
# Differences from Rust:
#
#   - Public here: Mojo has no crate privacy.
#   - `BTreeMap` is `js_sched.ordered.OrderedMap`; `BTreeSet<HostId>` is a
#     sorted `List[HostId]` kept by `set_insert` and `set_contains`. The value
#     of `readings`, a pair in Rust, is `Reading`.
#   - `PlacedMemory.log` says its line through the `PlaceLog` it is given, under
#     the target `js_placer::sizes`, and takes the class and the `sized_from`
#     label as two arguments.
#   - `curve_peak` answers a `CurvePeak` where Rust answers a pair.
# =============================================================================

from js_sizing import JobCurve, Key
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId
from js_types.sched import FarmTime

from .curves import MemoryShadowView
from .log import LogField, LogLevel, PlaceLog, quoted
from .sizes_mean import MeanKeys

# A reading older than this at a walk is not read into the sum of a host the
# walk does not judge, and a report of a job's own older than this does not
# correct its term: three windows of 5 s, the age at which the scheduler takes a
# reading for stale.
comptime FRESH_MS: UInt64 = 15_000


struct Queued(Copyable, Movable):
    """A queued job of the walk under way: its class, and its class's key and
    what its flat memory figure is read from when it left its memory at 0."""

    var key: Optional[Key]
    """Its class's key, when it left its memory at 0."""
    var class_: String
    """Its class's name."""
    var mean_keys: Optional[MeanKeys]
    """What its flat memory figure is read from, when it left its memory at 0."""

    def __init__(out self, var key: Optional[Key], var class_: String, var mean_keys: Optional[MeanKeys]):
        """A queued job of class `class_` with `key` and `mean_keys`."""
        self.key = key^
        self.class_ = class_^
        self.mean_keys = mean_keys^


@fieldwise_init
struct Reading(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A host's last reading: its time and the memory it showed held, its
    non-file memory and its swap in use together."""

    var at: FarmTime
    """When the reading was taken."""
    var bytes: UInt64
    """The memory it showed held."""

    def __eq__(self, other: Self) -> Bool:
        return self.at == other.at and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct PlacedMemory(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a placement did to its host's memory sum, as the line that logs the
    committed placement says it: the most the job's memory curve reaches from
    age 0 and the first offset it does, the largest total of the host's sum
    before the job was added and after, the memory the host can book, and
    whether the walk judged the host's memory by the sum (else the sum is the
    shadow's and the host was booked flat)."""

    var peak_bytes: UInt64
    """The most the job's memory curve reaches, in bytes."""
    var peak_offset_ms: UInt64
    """The first offset from the placement, in milliseconds, at which it does."""
    var booked_max_before_bytes: UInt64
    """The largest total of the host's sum before the job was added, in bytes."""
    var booked_max_after_bytes: UInt64
    """The largest total of the host's sum with the job added, in bytes."""
    var capacity_bytes: UInt64
    """The memory the host can book, in bytes."""
    var judged: Bool
    """Whether the walk judged the host's memory by the sum."""

    def log(self, sink: PlaceLog, job: JobId, host: HostId, class_: String, sized_from: String):
        """Logs the committed placement of `job` on `host`, of the class
        `class_` that `sized_from` sized, with what it did to the host's memory
        sum: the line `log_sized` writes for any placement the history sized,
        under the same target, with `memory_peak_bytes`,
        `memory_peak_offset_ms`, `booked_max_before_bytes`,
        `booked_max_after_bytes`, `memory_capacity_bytes` and `memory_judged`
        after its fields."""
        var fields = List[LogField]()
        fields.append(LogField("job", String(job.as_str())))
        fields.append(LogField("host", String(host.as_str())))
        fields.append(LogField("class", class_.copy()))
        fields.append(LogField("sized_from", quoted(sized_from)))
        fields.append(LogField("memory_peak_bytes", String(self.peak_bytes)))
        fields.append(LogField("memory_peak_offset_ms", String(self.peak_offset_ms)))
        fields.append(LogField("booked_max_before_bytes", String(self.booked_max_before_bytes)))
        fields.append(LogField("booked_max_after_bytes", String(self.booked_max_after_bytes)))
        fields.append(LogField("memory_capacity_bytes", String(self.capacity_bytes)))
        fields.append(LogField("memory_judged", String("true") if self.judged else String("false")))
        sink.say(LogLevel.Info, "js_placer::sizes", "a job the history sized was placed", fields)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.peak_bytes == other.peak_bytes
            and self.peak_offset_ms == other.peak_offset_ms
            and self.booked_max_before_bytes == other.booked_max_before_bytes
            and self.booked_max_after_bytes == other.booked_max_after_bytes
            and self.capacity_bytes == other.capacity_bytes
            and self.judged == other.judged
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct MemoryShadow(Movable):
    """What the memory shadow keeps beside the scheduler. `MemoryShadow()` is
    the Rust `Default`: nothing counted, no host."""

    var queued: OrderedMap[JobId, Queued]
    """The queued jobs of the walk under way."""
    var hosts: List[HostId]
    """The hosts of the walk under way, or of the last walk, that the room holds
    to a memory capacity (a sorted set)."""
    var readings: OrderedMap[HostId, Reading]
    """Each host's last reading."""
    var nonjob: OrderedMap[HostId, UInt64]
    """What each host held outside its jobs at its last reading, for a host
    whose last reading carried it with what its jobs held; a host whose last
    reading did not is absent."""
    var remaining_since: OrderedMap[JobId, FarmTime]
    """Each queued job placed nowhere while its memory charge fitted a host the
    flat memory booking refused, with the walk time of the first such round."""
    var view: MemoryShadowView
    """The counts `/metrics` reads."""
    var placed: OrderedMap[JobId, PlacedMemory]
    """What each placement of the walk under way did to the memory sum of its
    host, by job, for the line that logs the placement once it is committed."""

    def __init__(out self):
        """Nothing counted, no host."""
        self.queued = OrderedMap[JobId, Queued]()
        self.hosts = List[HostId]()
        self.readings = OrderedMap[HostId, Reading]()
        self.nonjob = OrderedMap[HostId, UInt64]()
        self.remaining_since = OrderedMap[JobId, FarmTime]()
        self.view = MemoryShadowView()
        self.placed = OrderedMap[JobId, PlacedMemory]()


@fieldwise_init
struct CurvePeak(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The most a curve reaches and the first offset at which it does."""

    var value: UInt64
    """The most the curve reaches, in its unit."""
    var from_ms: UInt64
    """The first offset, in milliseconds, at which it does."""

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value and self.from_ms == other.from_ms

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def curve_peak(curve: JobCurve) -> CurvePeak:
    """The most `curve` reaches and the first offset, in milliseconds, at which
    it does; 0 at 0 for a curve that holds nothing."""
    var most = CurvePeak(0, 0)
    var steps = curve.steps()
    for i in range(len(steps)):
        if steps[i].value > most.value:
            most = CurvePeak(steps[i].value, steps[i].from_ms)
    return most
