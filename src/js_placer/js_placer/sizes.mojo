# =============================================================================
# sizes.mojo: `JobSizes`, the history of every class the server has seen, and
# the job allocations live at the last pass: what a job that books nothing is
# sized from.
#
# The port of the `JobSizes` struct and its constructors of
# crates/js-sched-placer/src/sizes.rs (`new`, `with_cold`, `with_cold_memory_on`,
# `with_cold_cpu_on`, `with_curves`) and of `with_kind_curves` of sizes_kind.rs.
# The rest of its methods are free functions over it, in the modules whose names
# end in `_on`: `sizes_mean_on`, `sizes_retried_on`, `sizes_kind_on`,
# `sizes_profile_on`, `sizes_profile_demand_on`, `sizes_profile_curves_on`,
# `sizes_profile_ahead_on`, `sizes_budget_on`, `sizes_kill_on`, `sizes_observe_on`, `sizes_on`,
# `sizes_stored_on` and `sizes_teach_on`.
#
# Differences from Rust:
#
#   - `JobSizes` is moved, never copied: it holds `Summaries`, which has no copy.
#   - Every field is public: the tests read `summaries`, `live`, `bounds`,
#     `held`, `profiles` and `log` as the Rust tests read them in the module.
#   - The `tracing` subscriber is the field `log` (`PlaceLog.silent()` until
#     `with_log`), which the profiles' classes share: `with_log` and
#     `with_curves` hand it to them, in either order.
#   - The builders take `var self` and return it: `JobSizes.with_cold(c)
#     .with_curves(Curves.Shadow)`.
#   - `live` is the `js_jobs` ordered map, the type `SizesHead.live` has.
# =============================================================================

from js_jobs import Booked
from js_jobs._ordered import OrderedMap as JobsMap
from js_sizing import Bounds, Summaries
from js_types import JobId

from .log import PlaceLog
from .sizes_base import ColdCpuOn, ColdMemoryOn, ColdSize, PendingRun
from .sizes_class import Curves
from .sizes_kind import KindCurves
from .sizes_profile import Profiles
from .sizes_profile_demand import Squeezes
from .sizes_stored import Stored
from .sizes_teach import Held
from .telemetry import RunFit


struct JobSizes(Movable):
    """The history of every class the server has seen, and the job allocations
    live at the last pass."""

    var cold: ColdSize
    """What a class with no estimate books."""
    var cold_on: ColdMemoryOn
    """The cold memory of the jobs of an operating system the server names."""
    var cold_cpu_on: ColdCpuOn
    """The cold CPU of the jobs of an operating system the server names."""
    var summaries: Summaries
    """What the estimator learned of each class."""
    var live: JobsMap[JobId, Booked]
    """Each job whose allocation was live at the last pass, with what it
    booked."""
    var bounds: Optional[Bounds]
    """The bounds of the hosts the engine knows, from the last walk that knew
    one: what the sizes and the runs are taken against. None before any."""
    var pending: List[PendingRun]
    """The runs observed before any bounds were known, in the order they came:
    taught when the first bounds come."""
    var held: Optional[Held]
    """What a teaching of the ended jobs begun and not taught holds; none
    otherwise, when a freed job is taught at once."""
    var profiles: Optional[Profiles]
    """The CPU and memory profiles learned in shadow and on, a pair for each
    class; none with `Curves.Off`."""
    var kind_curves: KindCurves
    """Whether a class with no curve falls back to its kind's."""
    var stored: Stored
    """What the store holds of these sizes and what changed since they were last
    written."""
    var fit: RunFit
    """How the runs freed while serving did against what they booked."""
    var squeezes: Squeezes
    """How far over its cores each host's readings showed it, which a run's CPU
    is learned by."""
    var log: PlaceLog
    """Where the sizes say what they do."""

    def __init__(out self):
        """No history, a class with no estimate booking the default cold size:
        22 cores and 4 GiB."""
        self.cold = ColdSize.default()
        self.cold_on = ColdMemoryOn()
        self.cold_cpu_on = ColdCpuOn()
        self.summaries = Summaries()
        self.live = JobsMap[JobId, Booked]()
        self.bounds = Optional[Bounds]()
        self.pending = List[PendingRun]()
        self.held = Optional[Held]()
        self.profiles = Optional[Profiles]()
        self.kind_curves = KindCurves.default()
        self.stored = Stored()
        self.fit = RunFit()
        self.squeezes = Squeezes()
        self.log = PlaceLog.silent()

    @staticmethod
    def new() -> Self:
        """No history, a class with no estimate booking the default cold size:
        22 cores and 4 GiB."""
        return Self()

    @staticmethod
    def with_cold(cold: ColdSize) -> Self:
        """No history, a class with no estimate booking `cold`."""
        var sizes = Self()
        sizes.cold = cold
        return sizes^

    def with_cold_memory_on(var self, var on: ColdMemoryOn) -> Self:
        """The same sizes, a class with no estimate of a job whose `os` is one
        `on` names booking that operating system's cold memory in place of the
        server's."""
        self.cold_on = on^
        return self^

    def with_cold_cpu_on(var self, var on: ColdCpuOn) -> Self:
        """The same sizes, a class with no CPU sample of a job whose `os` is one
        `on` names booking that operating system's cold CPU in place of the
        server's."""
        self.cold_cpu_on = on^
        return self^

    def with_curves(var self, curves: Curves) -> Self:
        """This history with the profiles `curves` names: `Curves.Off` keeps
        none, `Curves.Shadow` and `Curves.On` learn a CPU and a memory profile
        for each class from every run they observe, and log a line for each run
        freed while serving. The sizes it books are the same in all three."""
        if curves == Curves.Off:
            self.profiles = Optional[Profiles]()
        else:
            var profiles = Profiles()
            profiles.classes.log = self.log.copy()
            self.profiles = Optional[Profiles](profiles^)
        return self^

    def with_kind_curves(var self, kinds: KindCurves) -> Self:
        """This history with `kinds` as whether a class with no curve falls back
        to its kind's."""
        self.kind_curves = kinds
        return self^

    def with_log(var self, var log: PlaceLog) -> Self:
        """This history saying what it does to `log`, the profiles it keeps
        included: they say the crossing of their budget to it."""
        if self.profiles:
            self.profiles.value().classes.log = log.copy()
        self.log = log^
        return self^
