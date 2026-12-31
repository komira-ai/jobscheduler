# =============================================================================
# telemetry.mojo: what `/metrics` reads of the placement at each scrape: the
# scheduler's admission counters, how each host is charged (`HostLoad`), how
# the runs freed while serving did against what they booked (`RunFit`) and how
# the checks of those runs against their classes' profiles came out
# (`CurveChecks`), and what the class profiles hold against their budget
# (`ProfileMemory`). All of it is plain data.
#
# The port of crates/js-sched-placer/src/telemetry.rs (the whole file).
#
# Differences from Rust:
#   - `FIT_BOUNDS_PERMILLE` is the function `fit_bounds_permille()`, a list is
#     not a constant that can be indexed at run time.
#   - `RatioHistogram.counts` is a `List` of exactly ten counts, not an array.
#   - `RunFit.record` and `CheckCounts.count` are public: Mojo has no crate
#     privacy.
#   - `Engine::telemetry`, which fills a `Telemetry` under the engine's lock,
#     is not ported: the Mojo `js_sched` has no scheduler for it to read.
#   - `RunFit.record` takes the run's CPU peak from `result.usage.cpu_peak`,
#     whose `millicores` is the same figure as in Rust; times are in the
#     microseconds `Run` carries.
# =============================================================================

from js_jobs import JobResult
from js_sched import LoadCounters, LoadView
from js_sched.ordered import OrderedMap
from js_sizing import Outcome, Run
from js_types import HostId

from ._arith import U64_MAX, sat_add


# How many bounds `fit_bounds_permille` holds; a histogram has one more bucket.
comptime FIT_BOUNDS_PERMILLE_LEN = 9


def fit_bounds_permille() -> List[UInt64]:
    """The upper bounds of the buckets of a `RatioHistogram`, in thousandths: a
    quarter, a half, three quarters, one, one and a quarter, one and a half,
    two, three and five times."""
    var bounds = List[UInt64]()
    bounds.append(250)
    bounds.append(500)
    bounds.append(750)
    bounds.append(1000)
    bounds.append(1250)
    bounds.append(1500)
    bounds.append(2000)
    bounds.append(3000)
    bounds.append(5000)
    return bounds^


struct RatioHistogram(Copyable, Equatable, Movable):
    """A histogram of a ratio, in thousandths, over the buckets
    `fit_bounds_permille` bounds."""

    var counts: List[UInt64]
    """The observations of each bucket, not cumulative: `counts[i]`, for `i`
    below 9, holds those at most `fit_bounds_permille()[i]` and above the bound
    before it (above 0 for the first); `counts[9]` holds those above the last
    bound. Always ten elements."""
    var sum_permille: UInt64
    """The sum of the observations, in thousandths; it stops at `UInt64.MAX`."""

    def __init__(out self):
        """A histogram with no observation."""
        self.counts = List[UInt64]()
        for _ in range(FIT_BOUNDS_PERMILLE_LEN + 1):
            self.counts.append(0)
        self.sum_permille = 0

    def observe(mut self, permille: UInt64):
        """Takes one observation of `permille` thousandths into its bucket and
        its sum."""
        var bounds = fit_bounds_permille()
        var bucket = 0
        while bucket < len(bounds) and bounds[bucket] < permille:
            bucket += 1
        self.counts[bucket] += 1
        self.sum_permille = sat_add(self.sum_permille, permille)

    def count(self) -> UInt64:
        """How many observations the histogram holds."""
        var total = UInt64(0)
        for i in range(len(self.counts)):
            total += self.counts[i]
        return total

    def __eq__(self, other: Self) -> Bool:
        return self.counts == other.counts and self.sum_permille == other.sum_permille

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _ratio(numerator: UInt128, denominator: UInt128) -> Optional[UInt64]:
    """`numerator` over `denominator`, rounded down and held at `UInt64.MAX`;
    none over 0."""
    if denominator == 0:
        return None
    var quotient = numerator // denominator
    if quotient > UInt128(U64_MAX):
        return Optional[UInt64](U64_MAX)
    return Optional[UInt64](UInt64(quotient))


struct RunFit(Copyable, Equatable, Movable):
    """What the runs freed while serving did against what they booked. Only
    successful runs give a ratio."""

    var cpu_mean_over_booked: RatioHistogram
    """A run's mean CPU over its booked CPU (`k`): its CPU time over its wall
    time, over the cores it booked. A run under a second has no CPU sample, nor
    has one that used no CPU time or booked none."""
    var cpu_peak_over_mean: RatioHistogram
    """A run's CPU peak over its mean CPU (`r`): the most cores its group used
    over the agent's window, over its mean. A run with no reported peak or no
    mean has none."""
    var memory_peak_over_booked: RatioHistogram
    """A run's peak memory over its booked memory (`k_m`). A run with no
    measured peak or no booked memory has none."""
    var memory_kills: UInt64
    """The runs that ended killed at their own memory limit."""

    def __init__(out self):
        """A fit with nothing counted."""
        self.cpu_mean_over_booked = RatioHistogram()
        self.cpu_peak_over_mean = RatioHistogram()
        self.memory_peak_over_booked = RatioHistogram()
        self.memory_kills = 0

    def record(mut self, run: Run, result: JobResult, booked_cpu_millis: UInt64):
        """Takes the run `run` of `result`, which booked `booked_cpu_millis` of
        CPU and ended as `run.outcome` says: a memory kill is counted, and a
        success gives its ratios."""
        if run.outcome == Outcome.OwnLimitKill:
            self.memory_kills += 1
        if run.outcome != Outcome.Success:
            return
        var cpu = UInt128(run.cpu_usage_us)
        var wall = UInt128(run.wall_us)
        var wall_floor = wall
        if wall_floor < 1:
            wall_floor = 1
        var mean_millis = cpu * 1000 // wall_floor
        var mean = _ratio(cpu * 1_000_000, wall * UInt128(booked_cpu_millis))
        var peak = Optional[UInt64]()
        if Bool(result.usage) and Bool(result.usage.value().cpu_peak):
            var millicores = result.usage.value().cpu_peak.value().millicores
            peak = _ratio(UInt128(millicores) * 1000, mean_millis)
        var memory = Optional[UInt64]()
        if run.peak_memory_bytes:
            memory = _ratio(
                UInt128(run.peak_memory_bytes.value()) * 1000,
                UInt128(run.booked_memory_bytes),
            )
        if Bool(mean) and cpu > 0:
            self.cpu_mean_over_booked.observe(mean.value())
        if peak:
            self.cpu_peak_over_mean.observe(peak.value())
        if memory:
            self.memory_peak_over_booked.observe(memory.value())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_mean_over_booked == other.cpu_mean_over_booked
            and self.cpu_peak_over_mean == other.cpu_peak_over_mean
            and self.memory_peak_over_booked == other.memory_peak_over_booked
            and self.memory_kills == other.memory_kills
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct CheckCounts(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The checks of the runs freed while serving against their class's
    profile, for one resource, each run counted under the status of its
    check."""

    var learned: UInt64
    """Runs the profile checked and learned."""
    var not_learned: UInt64
    """Runs the profile checked and chose not to learn."""
    var no_series: UInt64
    """Runs whose host recorded no series of the resource."""
    var partial: UInt64
    """Runs whose series misses the start of the run."""
    var disagrees: UInt64
    """Runs whose CPU series disagrees with the run's exact CPU time."""
    var not_a_success: UInt64
    """Runs that were no success, which the profile never checks."""
    var overran: UInt64
    """Checked runs that overran their predicted peak: the profile had a
    prediction for the run and the run's peak was more than a quarter above it.
    Counted besides the run's status."""

    def __init__(out self):
        """Every count at zero."""
        self.learned = 0
        self.not_learned = 0
        self.no_series = 0
        self.partial = 0
        self.disagrees = 0
        self.not_a_success = 0
        self.overran = 0

    def __init__(
        out self,
        learned: UInt64,
        not_learned: UInt64,
        no_series: UInt64,
        partial: UInt64,
        disagrees: UInt64,
        not_a_success: UInt64,
        overran: UInt64,
    ):
        """The counts named."""
        self.learned = learned
        self.not_learned = not_learned
        self.no_series = no_series
        self.partial = partial
        self.disagrees = disagrees
        self.not_a_success = not_a_success
        self.overran = overran

    def count(mut self, status: String, overran: Bool):
        """Counts one run whose check came out as `status` (the words of the log
        line: `learned`, `not-learned`, `no-series`, `partial`, `disagrees`; any
        other is `not-a-success`), and as an overrun when `overran`."""
        if status == "learned":
            self.learned += 1
        elif status == "not-learned":
            self.not_learned += 1
        elif status == "no-series":
            self.no_series += 1
        elif status == "partial":
            self.partial += 1
        elif status == "disagrees":
            self.disagrees += 1
        else:
            self.not_a_success += 1
        if overran:
            self.overran += 1

    def __eq__(self, other: Self) -> Bool:
        return (
            self.learned == other.learned
            and self.not_learned == other.not_learned
            and self.no_series == other.no_series
            and self.partial == other.partial
            and self.disagrees == other.disagrees
            and self.not_a_success == other.not_a_success
            and self.overran == other.overran
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct ProfileMemory(Copyable, Equatable, Movable):
    """What the class profiles hold against their budget
    (`sizes_profile_bound`)."""

    var held_bytes: UInt64
    """The bytes the profiles of every class hold."""
    var budget_bytes: Optional[UInt64]
    """The most bytes they may hold, a share of the server's memory limit;
    None when they are not bounded (no limit could be read)."""
    var released: UInt64
    """How many classes the background release let go: idle past the history
    retention, once the profiles held more than nine tenths of the budget."""
    var evicted: UInt64
    """How many classes not in use were evicted at the budget, whenever their
    last run ended."""
    var over_budget: Bool
    """Whether the profiles hold more than their budget: every class left is
    in use (a job queued, placed or running names it), and none is let go."""
    var over_budget_total: UInt64
    """How many times the profiles went over their budget."""

    def __eq__(self, other: Self) -> Bool:
        var same_budget = Bool(self.budget_bytes) == Bool(other.budget_bytes)
        if same_budget and self.budget_bytes:
            same_budget = self.budget_bytes.value() == other.budget_bytes.value()
        return (
            self.held_bytes == other.held_bytes
            and same_budget
            and self.released == other.released
            and self.evicted == other.evicted
            and self.over_budget == other.over_budget
            and self.over_budget_total == other.over_budget_total
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct CurveChecks(Copyable, Equatable, Movable):
    """The checks of the runs freed while serving, for each resource."""

    var cpu: CheckCounts
    """The checks of the CPU profile."""
    var memory: CheckCounts
    """The checks of the memory profile."""

    def __init__(out self):
        """No run counted."""
        self.cpu = CheckCounts()
        self.memory = CheckCounts()

    def __init__(out self, cpu: CheckCounts, memory: CheckCounts):
        """The counts of each resource."""
        self.cpu = cpu
        self.memory = memory

    def __eq__(self, other: Self) -> Bool:
        return self.cpu == other.cpu and self.memory == other.memory

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct ProfileMemory(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What the class profiles hold against their budget
    (`sizes_profile_bound`)."""

    var held_bytes: UInt64
    """The bytes the profiles of every class hold."""
    var budget_bytes: Optional[UInt64]
    """The most bytes they may hold, a share of the server's memory limit; None
    when they are not bounded (no limit could be read)."""
    var released: UInt64
    """How many classes the background release let go: idle past the history
    retention, once the profiles held more than nine tenths of the budget."""
    var evicted: UInt64
    """How many classes not in use were evicted at the budget, whenever their
    last run ended."""
    var over_budget: Bool
    """Whether the profiles hold more than their budget: every class left is in
    use (a job queued, placed or running names it), and none is let go."""
    var over_budget_total: UInt64
    """How many times the profiles went over their budget."""

    def __init__(out self):
        """Nothing held, no budget, nothing let go."""
        self.held_bytes = 0
        self.budget_bytes = Optional[UInt64]()
        self.released = 0
        self.evicted = 0
        self.over_budget = False
        self.over_budget_total = 0

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.budget_bytes) != Bool(other.budget_bytes):
            return False
        if Bool(self.budget_bytes) and self.budget_bytes.value() != other.budget_bytes.value():
            return False
        return (
            self.held_bytes == other.held_bytes
            and self.released == other.released
            and self.evicted == other.evicted
            and self.over_budget == other.over_budget
            and self.over_budget_total == other.over_budget_total
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HostLoad(Copyable, Movable):
    """One host's load as the scheduler charges it."""

    var cpu_capacity_millis: UInt64
    """The CPU the host offers, in millicores."""
    var memory_capacity_bytes: UInt64
    """The memory the host offers for booking, in bytes: its memory cut to the
    share the scheduler books."""
    var load: LoadView
    """How the scheduler charges the host now."""


struct Telemetry(Copyable, Movable):
    """What `/metrics` reads of the placement at each scrape."""

    var counters: LoadCounters
    """What admission has done since the scheduler was built."""
    var hosts: OrderedMap[HostId, HostLoad]
    """How each host that is a worker of the scheduler is charged; a host the
    engine keeps with no worker is absent."""
    var fit: RunFit
    """How the runs freed while serving did against what they booked."""
    var checks: CurveChecks
    """The checks of those runs against their classes' profiles; all zero with
    `Curves.Off`."""
    var profiles: Optional[ProfileMemory]
    """What the class profiles hold against their budget; None with
    `Curves.Off`, which keeps none."""

    def __init__(out self):
        """Nothing read: no counts, no host."""
        self.counters = LoadCounters()
        self.hosts = OrderedMap[HostId, HostLoad]()
        self.fit = RunFit()
        self.checks = CurveChecks()
        self.profiles = Optional[ProfileMemory]()
