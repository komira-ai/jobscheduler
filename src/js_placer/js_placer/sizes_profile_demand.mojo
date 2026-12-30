# =============================================================================
# sizes_profile_demand.mojo: what a run would have used on a host with room for
# it: the windows between the readings of a host, how far over its cores the
# host was in each, and the series a class's CPU profile learns of a run its
# host squeezed.
#
# The port of `crates/js-sched-placer/src/sizes_profile_demand.rs`, except
# the `impl JobSizes` block (`host_read`, `host_forgotten`), which is
# `sizes_profile_demand_on.mojo`.
#
# A host keeps the windows between the readings it heard (for an hour, at most
# `MOST_WINDOWS` of them) and in each how far the host was over its cores, its
# squeeze, at least `ONE` and at most `MOST_PERMILLE` thousandths. A run's CPU
# series is read as what the job did at the squeeze of the windows it ran in
# (`Squeeze.demand`); a point is never raised above its host's cores
# (`Squeeze.held`).
#
# Differences from Rust:
# - The `BTreeMap<HostId, Host>` is a `js_sched.ordered.OrderedMap`, the
#   `VecDeque<Window>` a `List` whose front goes with `pop(0)`.
# - `Host.last`, Rust's `Option<(u64, NodeLoad)>`, is two fields: `last_ms`
#   (when the reading was heard) and `last` (its counters).
# - `Squeezes.of` takes the job and answers a copy of what a host kept.
# - `Squeeze.over`, `most` and `held` are public: Mojo has no module-private
#   methods that a test can reach.
# =============================================================================

from js_jobs import JobRecord
from js_sched.ordered import OrderedMap
from js_types import HostId
from js_types.sched import FarmTime
from js_types.sched.usage import NodeLoad

from js_placer.sizes_base import millis
from js_placer.sizes_profile_read import Read

# A squeeze of 1, in thousandths: the host had room.
comptime ONE: UInt64 = 1_000

# Sixteenths of a core in a core: the unit of a CPU series' points.
comptime SIXTEENTHS: UInt64 = 16

# The most a squeeze reads, in thousandths: 2. The demand counts each busy
# core once more for the share of the window in which some task waited, so it is
# at most twice the busy cores, which are at most the host's cores.
comptime MOST_PERMILLE: UInt64 = 2_000

# A host's windows that ended this long before its newest reading are let go:
# an hour.
comptime KEEP_MS: UInt64 = 3_600_000

# The most windows a host keeps: at a reading every 5 s, an hour is 720.
comptime MOST_WINDOWS: Int = 4_096


def _sat_mul(a: UInt64, b: UInt64) -> UInt64:
    """`a * b`, held at the largest `UInt64`."""
    var product = UInt128(a) * UInt128(b)
    if product > UInt128(UInt64.MAX):
        return UInt64.MAX
    return UInt64(product)


@fieldwise_init
struct Window(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The span between two readings of a host, in milliseconds of farm time,
    and how far the host was over its cores in it."""

    var from_ms: UInt64
    """When the earlier reading was heard."""
    var to_ms: UInt64
    """When the later one was."""
    var permille: UInt64
    """The cores demanded over the host's cores, in thousandths, from `ONE` to
    `MOST_PERMILLE`."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.from_ms == other.from_ms
            and self.to_ms == other.to_ms
            and self.permille == other.permille
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Host(Copyable, Movable):
    """What a host's readings showed."""

    var last_ms: UInt64
    """When the newest reading was heard."""
    var last: Optional[NodeLoad]
    """The newest reading's counters."""
    var cores: UInt64
    """The host's cores as of its newest reading, in millicores: the most a run
    on it could use."""
    var windows: List[Window]
    """The windows, oldest first."""

    def __init__(out self):
        """A host that was never read."""
        self.last_ms = 0
        self.last = Optional[NodeLoad]()
        self.cores = 0
        self.windows = List[Window]()


struct Squeeze(Copyable, Equatable, Movable):
    """The windows over a run in which its host was over its cores, and when the
    run started, in milliseconds of farm time."""

    var start_ms: UInt64
    """When the run started."""
    var cores: UInt64
    """The cores of the run's host, in millicores: no point is raised above
    them (`Squeeze.demand`)."""
    var windows: List[Window]
    """The windows of the run's host that overlap it and squeezed it."""

    def __init__(out self, start_ms: UInt64, cores: UInt64, var windows: List[Window]):
        """A squeeze of the run that started at `start_ms` on a host of `cores`
        millicores, by `windows`."""
        self.start_ms = start_ms
        self.cores = cores
        self.windows = windows^

    def over(self, start: UInt64, secs: UInt64) -> UInt64:
        """The squeeze over the `secs` seconds of the run from second `start`,
        in thousandths: the windows' squeezes weighted by how much of the span
        each covers, 1 where none does."""
        var from_ms = self.start_ms + start * 1_000
        var to_ms = from_ms + secs * 1_000
        var weighed = UInt128(0)
        var covered = UInt64(0)
        for i in range(len(self.windows)):
            var window = self.windows[i]
            var top = window.to_ms
            if to_ms < top:
                top = to_ms
            var bottom = window.from_ms
            if from_ms > bottom:
                bottom = from_ms
            var overlap = UInt64(0)
            if top > bottom:
                overlap = top - bottom
            weighed += UInt128(overlap) * UInt128(window.permille)
            covered += overlap
        # Windows heard from one host do not overlap, so they cover at most the span.
        var span = to_ms - from_ms
        var rest = UInt64(0)
        if span > covered:
            rest = span - covered
        weighed += UInt128(rest) * UInt128(ONE)
        var divisor = span
        if divisor < 1:
            divisor = 1
        var out = weighed // UInt128(divisor)
        if out > UInt128(UInt64.MAX):
            return MOST_PERMILLE
        return UInt64(out)

    def most(self) -> UInt64:
        """The most a run on the host could use, in sixteenths of a core (the
        unit of a CPU series): the host's cores."""
        return _sat_mul(self.cores, SIXTEENTHS) // 1_000

    def held(self, value: UInt64, permille: UInt64) -> UInt64:
        """The squeeze `permille` a point of `value` (sixteenths of a core) is
        read at, held so that it asks no more than the host's cores
        (`Squeeze.most`): a run that got every core asked no more than it got,
        and one that got half of them asked them all at most. Never below 1: a
        point recorded above the cores (or on a host of unknown cores) is
        learned as recorded."""
        var most = self.most()
        if _sat_mul(value, permille) <= _sat_mul(most, ONE):
            return permille
        var held = _sat_mul(most, ONE) // value
        if held < ONE:
            return ONE
        return held

    def demand(self, rd: Read) -> Optional[Read]:
        """The series `rd` would have been on a host with room for it (the
        module header): each point times the squeeze over its seconds, over
        those seconds divided by it, put back on points of `rd`'s granularity,
        the last one covering what is left. A run its host never squeezed
        answers None: it is learned as recorded."""
        var g = UInt64(rd.granularity_secs)
        if g == 0:
            g = 1
        var n = UInt64(len(rd.points))
        # The spans `js_sizing` reads the points over: `g` seconds each, the
        # last up to the run rounded up to a whole second, at least one second
        # and at most a point.
        var lens = List[UInt64]()
        var values = List[UInt64]()
        var permilles = List[UInt64]()
        var all_one = True
        for i in range(Int(n)):
            var start = UInt64(i) * g
            var span = g
            if UInt64(i) + 1 == n:
                var rounded = rd.run_usec // 1_000_000
                if rd.run_usec % 1_000_000 != 0:
                    rounded += 1
                if rounded < start + 1:
                    rounded = start + 1
                if rounded > n * g:
                    rounded = n * g
                span = rounded - start
            var value = UInt64(rd.points[i])
            var held = self.held(value, self.over(start, span))
            lens.append(span)
            values.append(value)
            permilles.append(held)
            if held != ONE:
                all_one = False
        if all_one:
            return Optional[Read]()
        # In milliseconds of the run as it would have been: each span lasts
        # `len` seconds over its squeeze and holds `value x len` of work.
        var lasts = List[UInt64]()
        var run_ms = UInt64(0)
        for i in range(len(lens)):
            var last = lens[i] * 1_000 * ONE // permilles[i]
            lasts.append(last)
            run_ms += last
        var point_ms = g * 1_000
        # The work of each new point: each span's spread evenly over its
        # milliseconds, which end within the run, so within the last point.
        var count = Int((run_ms + point_ms - 1) // point_ms)
        var work = List[UInt128]()
        for _ in range(count):
            work.append(UInt128(0))
        var from_ms = UInt64(0)
        for i in range(len(lasts)):
            var last = lasts[i]
            var to_ms = from_ms + last
            var t = from_ms
            while t < to_ms:
                var point = t // point_ms
                var upto = (point + 1) * point_ms
                if to_ms < upto:
                    upto = to_ms
                work[Int(point)] += (
                    UInt128(values[i] * lens[i] * 1_000) * UInt128(upto - t) // UInt128(last)
                )
                t = upto
            from_ms = to_ms
        # No point is read above the host's cores (or the run's highest
        # recorded point, where a reading put that above them): a span its
        # rounding shortened stays within them.
        var recorded = UInt32(0)
        for i in range(len(rd.points)):
            if rd.points[i] > recorded:
                recorded = rd.points[i]
        var top = UInt32.MAX
        if self.most() <= UInt64(UInt32.MAX):
            top = UInt32(self.most())
        if recorded > top:
            top = recorded
        var points = List[UInt32]()
        for i in range(len(work)):
            # The last point covers what is left of the run.
            var covers = point_ms
            var left = run_ms - UInt64(i) * point_ms
            if left < covers:
                covers = left
            var cover = UInt128(covers)
            var q = (work[i] + cover // 2) // cover
            if q > UInt128(UInt32.MAX):
                points.append(top)
            else:
                var point = UInt32(q)
                if point > top:
                    point = top
                points.append(point)
        return Optional[Read](Read(rd.granularity_secs, points^, run_ms * 1_000, rd.partial))

    def __eq__(self, other: Self) -> Bool:
        if self.start_ms != other.start_ms or self.cores != other.cores:
            return False
        if len(self.windows) != len(other.windows):
            return False
        for i in range(len(self.windows)):
            if self.windows[i] != other.windows[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def squeeze(demand: UInt32, cores: UInt64) -> UInt64:
    """A host's squeeze over a window that demanded `demand` millicores of its
    `cores`."""
    if cores == 0:
        return ONE
    var value = UInt64(demand) * ONE // cores
    if value < ONE:
        return ONE
    if value > MOST_PERMILLE:
        return MOST_PERMILLE
    return value


struct Squeezes(Copyable, Movable):
    """Each host's windows (`Window`)."""

    var hosts: OrderedMap[HostId, Host]
    """What each host heard showed, by host."""

    def __init__(out self):
        """No host heard."""
        self.hosts = OrderedMap[HostId, Host]()

    def heard(mut self, host: HostId, load: NodeLoad, cores: UInt64, now: FarmTime):
        """`host`, of `cores` millicores, read `load` at `now`: the window since
        its reading before is kept with its squeeze, when the two make a window
        (`NodeLoad.busy_millicores_since`: the same agent's, its sequence and
        counters forward). Windows an hour older than this one go."""
        var at = now.as_millis()
        var kept = NodeLoad.default()
        kept.seq = load.seq
        kept.mono_usec = load.mono_usec
        kept.cpu_usage_usec = load.cpu_usage_usec
        kept.cpu_pressure_some_total_usec = load.cpu_pressure_some_total_usec
        var taken = self.hosts.remove(host)
        var entry = Host()
        if taken:
            entry = taken.take()
        entry.cores = cores
        var from_ms = entry.last_ms
        var earlier = entry.last.copy()
        entry.last_ms = at
        entry.last = Optional[NodeLoad](kept^)
        if earlier:
            var busy = load.busy_millicores_since(earlier.value())
            if busy:
                var demand = load.demand_millicores_since(earlier.value(), busy.value())
                entry.windows.append(Window(from_ms, at, squeeze(demand, cores)))
                while len(entry.windows) > MOST_WINDOWS or (
                    len(entry.windows) > 0 and entry.windows[0].to_ms + KEEP_MS < at
                ):
                    _ = entry.windows.pop(0)
        self.hosts.insert(host.copy(), entry^)

    def forget(mut self, host: HostId):
        """`host` is forgotten: its windows go."""
        _ = self.hosts.remove(host)

    def of(self, job: JobRecord) -> Optional[Squeeze]:
        """The squeeze of the run `job` recorded, when it ran on a host this
        server heard: the windows of its host that overlap its run, which ended
        when its result was recorded and lasted its CPU series' run time. None
        for a job with no host, no result or no series."""
        if not job.host:
            return Optional[Squeeze]()
        var found = self.hosts.get(job.host.value())
        if not found:
            return Optional[Squeeze]()
        if not job.result:
            return Optional[Squeeze]()
        ref result = job.result.value()
        if not result.cpu_series:
            return Optional[Squeeze]()
        var run_ms = result.cpu_series.value().run_usec // 1_000
        var end_ms = millis(result.timing.ended_at.ns)
        var start_ms = UInt64(0)
        if end_ms > run_ms:
            start_ms = end_ms - run_ms
        var host = found.take()
        var windows = List[Window]()
        for i in range(len(host.windows)):
            var w = host.windows[i]
            if w.to_ms > start_ms and w.from_ms < end_ms and w.permille > ONE:
                windows.append(w)
        return Optional[Squeeze](Squeeze(start_ms, host.cores, windows^))


def permille(squeeze: Optional[Squeeze], rd: Read) -> UInt64:
    """How far over its cores the host of the run `rd` recorded was over that
    run, in thousandths, as `squeeze` read it: the windows' squeezes weighted
    by how much of the run's seconds (`Read.secs`, at least one) each covers, 1
    where none does; 1 for a run whose host this server never heard (None).
    The check line logs it beside the mean the class learned."""
    if not squeeze:
        return ONE
    var secs = rd.secs()
    if secs < 1:
        secs = 1
    return squeeze.value().over(0, secs)
