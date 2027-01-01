# =============================================================================
# admission/state.mojo: the scheduler's admission state, and the view of how a
# worker is charged right now.
#
# The port of `Admission` and `LoadView` of crates/js-sched/src/admission.rs.
# Departures from Rust, all of form and none of behaviour:
#
# - The curve source is not stored. Rust keeps an `Arc<dyn CurveSource>` set by
#   `use_curves`; here every method that reads curves (`wall_minutes_p90`,
#   `profile_of`, `count_admitted`) takes the source as a generic argument
#   `curves: S`, and there is no `use_curves`.
# - The predictions fed for queued operations are a list sorted by operation
#   and searched by bisection, where Rust has a `BTreeMap`.
# - A profile is held as a plain `Optional[Profile]`, where Rust shares an
#   `Arc<Profile>`.
# - `Admission` and its methods, crate-private in Rust, are public here: Mojo
#   has no crate privacy.
# - `scorer` (`Scorer.new(ScoreConfig.of(cfg))`) is not a method here: the
#   score reads `LoadConfig`, so `admission` importing it would import itself.
#   The scheduler builds the scorer from `cfg` in that one expression.
#   `count_scored` reads only the score's `Choice`, which `load` holds.
# =============================================================================

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import (
    Blocked,
    LoadCounters,
    Prediction,
    fit_minutes_of,
)
from js_sched.admission.`guard` import Resource, RunsLeft, ShapeGuard
from js_sched.admission.ledger import WorkerLoad
from js_sched.admission.profile import MIN_RUNS, Choice, Profile
from js_sched.admission.totals import Ended
from js_sched.input import Request
from js_sched.load import Choice as ScoreChoice
from js_sched.refusal import Refusal, RefusalKind, RefusalLog, Refusals
from js_types.sched import FarmTime, LeaseKind, OperationId, Resources, WorkerId
from js_types.sched.usage import Curve, CurveSource, LeaseCost, RunEnd, key_hash
from js_types.sched.work import WorkKey


def _sat_add_u32(a: UInt32, b: UInt32) -> UInt32:
    """`a + b`, or `UInt32.MAX` where it would overflow."""
    if b <= UInt32.MAX - a:
        return a + b
    return UInt32.MAX


def _flag(value: Bool) -> UInt64:
    """1 for true, 0 for false (Rust `u64::from(bool)`)."""
    if value:
        return 1
    return 0


@fieldwise_init
struct _Hint(ImplicitlyCopyable, Copyable, Movable):
    """The prediction fed for one operation."""

    var operation: OperationId
    var prediction: Prediction


struct Admission(Copyable, Movable):
    """The scheduler's admission state: settings, counters and the cost
    predictions fed for queued operations."""

    # The settings of the load predicate.
    var cfg: LoadConfig
    # What admission has done so far.
    var counters: LoadCounters
    # The predictions, sorted by operation.
    var _hints: List[_Hint]
    var _guard: ShapeGuard
    var _refusals: RefusalLog

    def __init__(out self):
        """A scheduler is built admitting by load, as `LoadConfig.default`
        says."""
        self.cfg = LoadConfig.default()
        self.counters = LoadCounters.default()
        self._hints = List[_Hint]()
        self._guard = ShapeGuard()
        self._refusals = RefusalLog()

    def _lower_bound(self, operation: OperationId) -> Int:
        """The index of the first hint whose operation is not below
        `operation`."""
        var lo = 0
        var hi = len(self._hints)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self._hints[mid].operation < operation:
                lo = mid + 1
            else:
                hi = mid
        return lo

    def _find(self, operation: OperationId) -> Optional[Int]:
        var at = self._lower_bound(operation)
        if at < len(self._hints) and self._hints[at].operation == operation:
            return Optional[Int](at)
        return Optional[Int]()

    def _hint(self, operation: OperationId) -> Optional[Prediction]:
        var at = self._find(operation)
        if not at:
            return Optional[Prediction]()
        return Optional[Prediction](self._hints[at.value()].prediction)

    def configure(mut self, cfg: LoadConfig):
        """Takes the settings, normalised."""
        self.cfg = cfg.normalised()

    def wall_minutes_p90[
        S: CurveSource
    ](self, curves: S, key: WorkKey) -> Optional[UInt32]:
        """The P90 of the wall minutes the runs of `key` lasted, when the curve
        source knows it. Read whatever the load settings are: the drain cost
        uses it for the tail. It is the raw P90 (`Fit.wall_minutes_p90`), not
        `Profile.life`, which adds `expected_life_delta_minutes`."""
        return curves.wall_minutes_p90(key)

    def by_load(self) -> Bool:
        """Whether placement is decided by the predicate."""
        return self.cfg.mode == PlacementLoad.On

    def set_prediction(mut self, operation: OperationId, prediction: Prediction):
        """Holds `prediction` for `operation`, replacing any."""
        var at = self._lower_bound(operation)
        if at < len(self._hints) and self._hints[at].operation == operation:
            self._hints[at] = _Hint(operation, prediction)
        else:
            self._hints.insert(at, _Hint(operation, prediction))

    def fit_minutes(self, operation: OperationId, profile: Optional[Profile]) -> UInt8:
        """`L` for the fit of `operation`'s lease: the key's life where the
        lease is charged by a curve (in CPU or in memory), 1 where it is
        charged flat."""
        var life: UInt8 = 1
        var hint = self._hint(operation)
        if hint:
            life = hint.value().life_minutes
        var by_curve = Bool(profile) and profile.value().by_curve()
        return fit_minutes_of(life, by_curve)

    def forget(mut self, operation: OperationId):
        """Drops the prediction held for `operation`, if any."""
        var at = self._find(operation)
        if at:
            _ = self._hints.pop(at.value())

    def hinted(self, operation: OperationId) -> Bool:
        """Whether a prediction is held for `operation`."""
        return Bool(self._find(operation))

    def cost_of(
        self, operation: OperationId, request: Request, retried: Bool
    ) -> LeaseCost:
        """The cost `request`, operation `operation`, is charged if placed now:
        its prediction (else its request's cores and no memory), the limit it
        runs under, and for a retry up the memory ladder (`retried`) at least
        that limit as memory: a spiky key killed at its learned size is not
        counted at it again."""
        if request.kind == LeaseKind.Vm:
            return Self.booked_cost(request)
        var limit = request.resources.memory_bytes
        var cpu = request.resources.cpu_millis
        var memory: UInt64 = 0
        var cold = False
        var hint = self._hint(operation)
        if hint:
            cpu = hint.value().cpu_millis
            memory = hint.value().memory_bytes
            cold = hint.value().cold
        return LeaseCost(
            cpu_millis=cpu,
            memory_bytes=max(memory, limit) if retried else memory,
            limit_bytes=limit,
            cold=cold,
            retry=retried,
            key_hash=key_hash(request.key),
        )

    @staticmethod
    def booked_cost(request: Request) -> LeaseCost:
        """The cost a lease of `request` is charged when no prediction is
        known: a lease taken over from a store written before costs were kept,
        or a VM, which is charged what it books."""
        var r = request.resources.copy()
        if request.kind == LeaseKind.Vm:
            return LeaseCost(
                cpu_millis=r.cpu_millis,
                memory_bytes=r.memory_bytes,
                limit_bytes=r.memory_bytes,
                cold=False,
                retry=False,
                key_hash=key_hash(request.key),
            )
        return LeaseCost(
            cpu_millis=r.cpu_millis,
            memory_bytes=0,
            limit_bytes=r.memory_bytes,
            cold=False,
            retry=False,
            key_hash=key_hash(request.key),
        )

    def profile_of[
        S: CurveSource
    ](
        self,
        curves: S,
        operation: OperationId,
        request: Request,
        cost: LeaseCost,
        guard_key: UInt64,
    ) -> Optional[Profile]:
        """How the lease of `operation`, `request`, charged `cost` if placed
        now, is charged over time: by its key's curve (in CPU, in memory, or
        both), up to an expected life, or flat, which is empty.

        A key is charged by curve in CPU when `LoadConfig.profile` is on and in
        memory when `LoadConfig.profile_memory` is on, independently: a switch
        that is off charges that resource flat. Either way the key has a
        prediction that is not cold, its curve was fitted from `MIN_RUNS` runs
        or more, the lease is not a retry up the memory ladder (charged flat at
        its rung), and the shape guard has not demoted the resource."""
        # A scheduler that places by the booked rule reads no curve.
        if (
            request.kind != LeaseKind.Action
            or cost.retry
            or self.cfg.mode == PlacementLoad.Off
        ):
            return Optional[Profile]()
        var cfg = self.cfg
        var hint = self._hint(operation)
        if not hint or hint.value().cold:
            return Optional[Profile]()
        # CPU and memory each follow their own switch: a curve is read when
        # either is on.
        var curve = Optional[Curve]()
        if cfg.profile or cfg.profile_memory:
            var found = curves.curve(request.key)
            if (
                found
                and found.value().runs() >= MIN_RUNS
                and len(found.value().points()) > 0
            ):
                curve = found^
        var life = Optional[UInt32]()
        if cfg.expected_life_delta_minutes:
            var minutes = curves.wall_minutes_p90(request.key)
            if minutes:
                life = Optional[UInt32](
                    _sat_add_u32(
                        minutes.value(), cfg.expected_life_delta_minutes.value()
                    )
                )
        if not curve and not life:
            return Optional[Profile]()
        var left = self._guard.runs_left(guard_key)
        var charged = Bool(curve)
        var choice = Choice(
            curve=curve^,
            cpu=cfg.profile and left.cpu == 0,
            mem=cfg.profile_memory and left.mem == 0,
            demoted_cpu=charged and cfg.profile and left.cpu > 0,
            demoted_mem=charged and cfg.profile_memory and left.mem > 0,
            life=life^,
            floor_permille=cfg.profile_floor_permille,
            guard_key=guard_key,
        )
        return Optional[Profile](Profile.new(choice^, cost))

    def shape_runs_left(self, guard_key: UInt64) -> RunsLeft:
        """The runs left that the shape guard charges `guard_key`'s CPU and
        memory flat."""
        return self._guard.runs_left(guard_key)

    def run_ended(mut self, ended: Ended, end: RunEnd):
        """A lease taken off its worker's ledger ended as `end`: its run is
        judged by the shape guard if it was charged by curve (a run that did
        not run to its end, or was killed by the node, says nothing about the
        curve), or counted off the flat runs of a demoted key."""
        if not ended.profile:
            return
        var p = ended.profile.value().copy()
        var key = p.guard_key
        var ran = end == RunEnd.Clean or end == RunEnd.KilledAtLimit
        if p.demoted_cpu:
            if ran:
                self._guard.flat_run(key, Resource.Cpu)
        elif (
            p.cpu_by_curve()
            and end == RunEnd.Clean
            and self._guard.record(key, Resource.Cpu, ended.cpu_misfit)
        ):
            self.counters.demotions_cpu += 1
        if p.demoted_mem:
            if ran:
                self._guard.flat_run(key, Resource.Memory)
        elif p.mem_by_curve():
            var misfit = Optional[Bool]()
            if end == RunEnd.Clean:
                misfit = Optional[Bool](ended.mem_misfit)
            elif end == RunEnd.KilledAtLimit:
                # A kill at the lease's own limit is a misfit by itself.
                misfit = Optional[Bool](True)
            if misfit:
                if self._guard.record(key, Resource.Memory, misfit.value()):
                    self.counters.demotions_memory += 1

    @staticmethod
    def with_key_hash(cost: LeaseCost, request: Request) -> LeaseCost:
        """`cost` with the key hash of `request`'s key if it has none and the
        request is an action: a cost record written before the key hash was
        kept is rebuilt with it."""
        if cost.key_hash == 0 and request.kind == LeaseKind.Action:
            return LeaseCost(
                cpu_millis=cost.cpu_millis,
                memory_bytes=cost.memory_bytes,
                limit_bytes=cost.limit_bytes,
                cold=cost.cold,
                retry=cost.retry,
                key_hash=key_hash(request.key),
            )
        return cost

    def count_admitted[
        S: CurveSource
    ](
        mut self,
        curves: S,
        key: WorkKey,
        cost: LeaseCost,
        fallback: Bool,
        profile: Optional[Profile],
    ):
        """Counts a lease the predicate admitted."""
        self.counters.admitted += 1
        self.counters.admitted_fallback += _flag(fallback)
        self.counters.admitted_cold += _flag(cost.cold)
        # On a worker charged by prediction alone, a curve is not used either.
        var cpu = Bool(profile) and not fallback and profile.value().cpu_by_curve()
        var memory = (
            Bool(profile) and not fallback and profile.value().mem_by_curve()
        )
        self.counters.profile_cpu += _flag(cpu)
        self.counters.profile_memory += _flag(memory)
        # A key with a curve that was charged flat: say how often.
        self.counters.curve_flat += _flag(
            not cpu and not memory and Bool(curves.curve(key))
        )

    def count_scored(mut self, evaluations: UInt64, choice: ScoreChoice):
        """Counts a placement the score made: the evaluations it spent and how
        it decided."""
        self.counters.score_evaluations += evaluations
        if choice.scored:
            self.counters.scored += 1
            self.counters.chose_slack += _flag(choice.slack_used)
            self.counters.chose_distrusted += _flag(choice.distrusted)
            self.counters.chose_concentrated += _flag(choice.concentrated)
            self.counters.chose_by_tie_break += _flag(choice.tie_break)

    def note_refusal(mut self, worker: WorkerId, refusal: Refusal):
        """Counts a refusal by kind and keeps it for `take_refusals`."""
        var kind = refusal.kind
        if kind == RefusalKind.Cpu or kind == RefusalKind.CpuCurve:
            self.counters.refused_cpu += 1
        elif kind == RefusalKind.PredictedMemory or kind == RefusalKind.MemoryCurve:
            self.counters.refused_predicted_memory += 1
        elif kind == RefusalKind.BookedMemory or kind == RefusalKind.BookedOpenFiles:
            # The scheduler never makes an open-file refusal (its caller books
            # open files); one would be counted with the other flat guard.
            self.counters.refused_booked_memory += 1
        else:
            self.counters.refused_cold_cap += 1
        self._refusals.push(worker, refusal)

    def take_refusals(mut self) -> Refusals:
        """The refusals kept since the last take."""
        return self._refusals.take()

    def count_blocked(mut self, why: Blocked):
        """Counts a request the load held back, and whether the cold cap alone
        did."""
        self.counters.blocked += 1
        self.counters.cold_deferred += _flag(why == Blocked.ColdCap)


@fieldwise_init
struct LoadView(Copyable, Movable, Equatable):
    """How a worker is charged right now, for the operator and for tests."""

    # No usable measurement: every lease is charged its full predicted cost.
    var fallback: Bool
    # Cores demanded, in millicores, over the last two windows (the larger): the
    # busy cores plus the busy cores times the share of the window in which some
    # task of the host waited for a CPU (`NodeLoad.demand_millicores_since`), so
    # a saturated host reads above its cores. Empty before the first window.
    var measured_cpu_millis: Optional[UInt32]
    # Cores demanded, in millicores, over the newest window alone (the figure
    # `measured_cpu_millis` is the larger of with the window before it), for a
    # caller that believes a fall at once. Empty before the first window.
    var measured_newest_cpu_millis: Optional[UInt32]
    # Of `measured_cpu_millis`, the cores busy over the window it was read from,
    # in millicores; the rest of it is those busy cores times the share of that
    # window in which some task waited for a CPU. Empty exactly when
    # `measured_cpu_millis` is. Nothing is charged by it.
    var measured_busy_cpu_millis: Optional[UInt32]
    # The newest reading's working set, as reported.
    var working_set_bytes: Optional[UInt64]
    # The CPU the predicate charges the worker before a new lease, in
    # millicores.
    var left_cpu_millis: UInt64
    # The memory it charges, in bytes.
    var left_memory_bytes: UInt64
    # Predicted cores of every action lease, in millicores.
    var predicted_cpu_millis: UInt64
    # Of those, the leases no reading has covered yet.
    var uncovered_cpu_millis: UInt64
    # Predicted memory of every action lease, in bytes.
    var predicted_memory_bytes: UInt64
    # Of those, the leases no reading has covered yet.
    var uncovered_memory_bytes: UInt64
    # Booked CPU and memory of VM leases, added to every sum.
    var vm_cpu_millis: UInt64
    # Booked memory of VM leases.
    var vm_memory_bytes: UInt64
    # Cold leases admitted in the current window.
    var cold_this_window: UInt32
    # The plausibility check marks the signal: the counter grew by less than
    # half the CPU time of the leases that ended inside a span. The worker is
    # charged by prediction.
    var implausible_lease_cpu: Bool
    # The plausibility check marks the signal: holding no lease, the worker read
    # more than half its cores for three windows in a row. The worker is charged
    # by prediction.
    var implausible_idle: Bool
    # How long, on the agent's clock in microseconds, the windows in a row up to
    # the newest were unchecked (no span of at most an hour held 60 core-seconds
    # of leases that ended in it); 0 when the newest window was checked or there
    # is none.
    var unchecked_usec: UInt64

    @staticmethod
    def of(
        load: WorkerLoad, capacity: Resources, now: FarmTime, cfg: LoadConfig
    ) -> Self:
        """How `load` is charged at `now` on a worker of `capacity`."""
        var left = load.left(now, capacity, cfg)
        var t = load.totals()
        var check = load.check()
        return Self(
            fallback=left.fallback,
            measured_cpu_millis=load.measured(),
            measured_newest_cpu_millis=load.measured_newest(),
            measured_busy_cpu_millis=load.measured_busy(),
            working_set_bytes=load.working_set(),
            left_cpu_millis=left.cpu,
            left_memory_bytes=left.mem,
            predicted_cpu_millis=t.cpu_all(),
            uncovered_cpu_millis=t.cpu_uncovered,
            predicted_memory_bytes=t.mem_all(),
            uncovered_memory_bytes=t.mem_uncovered,
            vm_cpu_millis=t.vm_cpu,
            vm_memory_bytes=t.vm_mem,
            cold_this_window=load.cold_admitted(now, cfg),
            implausible_lease_cpu=check.lease_cpu_implausible(),
            implausible_idle=check.idle_implausible(),
            unchecked_usec=check.unchecked_usec(),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.fallback == other.fallback
            and self.measured_cpu_millis == other.measured_cpu_millis
            and self.measured_newest_cpu_millis == other.measured_newest_cpu_millis
            and self.measured_busy_cpu_millis == other.measured_busy_cpu_millis
            and self.working_set_bytes == other.working_set_bytes
            and self.left_cpu_millis == other.left_cpu_millis
            and self.left_memory_bytes == other.left_memory_bytes
            and self.predicted_cpu_millis == other.predicted_cpu_millis
            and self.uncovered_cpu_millis == other.uncovered_cpu_millis
            and self.predicted_memory_bytes == other.predicted_memory_bytes
            and self.uncovered_memory_bytes == other.uncovered_memory_bytes
            and self.vm_cpu_millis == other.vm_cpu_millis
            and self.vm_memory_bytes == other.vm_memory_bytes
            and self.cold_this_window == other.cold_this_window
            and self.implausible_lease_cpu == other.implausible_lease_cpu
            and self.implausible_idle == other.implausible_idle
            and self.unchecked_usec == other.unchecked_usec
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
