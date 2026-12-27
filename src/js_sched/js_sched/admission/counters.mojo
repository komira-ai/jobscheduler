# =============================================================================
# admission/counters.mojo: what admission counts, the cost predictions fed for
# queued operations, and the one place a lease's flat charge is computed.
#
# The plain types of crates/js-sched/src/admission.rs, in a module of their
# own so the ledger and the plausibility check, which count into
# `LoadCounters`, import them without importing the `Admission` that holds
# them (`admission/state.mojo`). `charge` and `fit_minutes_of` are
# crate-private in Rust and public here: Mojo has no crate privacy.
# =============================================================================

from js_sizing import COLD_CPU_MILLIS, Estimate
from js_types.sched.usage import LeaseCost

from ..load import Charge, HORIZON


struct LoadCounters(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What admission has done since the scheduler was built. Plain counts for
    the caller to export; a count is of a decision, not of a lease, where it
    says so."""

    # Leases the predicate admitted (mode `On`).
    var admitted: UInt64
    # Of those, on a worker charged by prediction alone.
    var admitted_fallback: UInt64
    # Of those, cold ones.
    var admitted_cold: UInt64
    # Of those, whose key has a curve that was not used: charged flat in both CPU
    # and memory (the switches are off, the key is demoted, or it is a retry).
    var curve_flat: UInt64
    # Of those, charged by curve in CPU.
    var profile_cpu: UInt64
    # Of those, charged by curve in memory.
    var profile_memory: UInt64
    # Lease-minutes whose mean cores were over twice the charge (and 250 m over
    # it).
    var misfit_cpu_minutes: UInt64
    # Lease-minutes whose working set was above the curve's remaining maximum.
    var misfit_memory_minutes: UInt64
    # Times the shape guard charged a key's CPU flat for the next runs.
    var demotions_cpu: UInt64
    # Times the shape guard charged a key's memory flat for the next runs.
    var demotions_memory: UInt64
    # Queued requests, one count per request per round, that had a worker with
    # room apart from the predicate and found none it admitted.
    var blocked: UInt64
    # Of those, requests whose only obstacle was the cold cap.
    var cold_deferred: UInt64
    # Refusals of a host to a request by the CPU side of the load predicate
    # (`RefusalKind.Cpu`). Unlike `blocked`, a request is counted once for every
    # host that refused it, and once for the kind of each refusal.
    var refused_cpu: UInt64
    # Refusals by the memory side of the load predicate
    # (`RefusalKind.PredictedMemory`).
    var refused_predicted_memory: UInt64
    # Refusals by the flat memory guard (`RefusalKind.BookedMemory`).
    var refused_booked_memory: UInt64
    # Refusals by the cold cap (`RefusalKind.ColdCap`).
    var refused_cold_cap: UInt64
    # Head reservations taken or moved.
    var reservations: UInt64
    # Readings accepted.
    var readings_accepted: UInt64
    # Readings dropped: out of order, a counter or the clock going back, or
    # implausible.
    var readings_dropped: UInt64
    # Accepted readings that gave a window: the denominator of the share of
    # windows in which the floor binds.
    var floor_windows: UInt64
    # Of those, windows in which `f * sum p(covered)` was above the measurement.
    var floor_binds: UInt64
    # Slot-resource evaluations of the score: 64 per scored worker per request.
    # Zero for a worker the predicate refused or that was excluded before it, and
    # for a request with one worker left.
    var score_evaluations: UInt64
    # Placements chosen by the score among two or more workers.
    var scored: UInt64
    # Of those, placements on a worker predicted above its capacity (plus the
    # tolerance): key 1, the slack zone was used.
    var chose_slack: UInt64
    # Of those, placements on a distrusted worker (key 3).
    var chose_distrusted: UInt64
    # Of those, placements on a worker concentrated on the lease's key (key 4).
    var chose_concentrated: UInt64
    # Of those, placements where the best two were equal in keys 1 to 5 and a tie-
    # break decided.
    var chose_by_tie_break: UInt64
    # Not a running total: the live workers, as of the call that returned this,
    # that are charged by prediction because their newest reading says the actions
    # cgroup has a CPU limit, while the load rule is on. Part of
    # the scheduler's `fallback_workers`; a count above zero is a node whose
    # cgroup limit and pool do not match.
    var fallback_cpu_limited: UInt64
    # Windows in which the plausibility check compared the CPU time of the leases
    # that ended inside a span of at most an hour (at least 60 core-seconds of it)
    # with the growth of the node's CPU counter.
    var signal_checked_windows: UInt64
    # Windows in which it could not: no span of at most an hour held 60 core-
    # seconds of such leases. Unchecked, not failed.
    var signal_unchecked_windows: UInt64
    # The length of those windows on the agents' clocks, in microseconds: the time
    # the check did not cover.
    var signal_unchecked_usec: UInt64
    # Times a worker's signal was marked implausible because its counter grew by
    # less than half the CPU time its leases reported.
    var signal_implausible_lease_cpu: UInt64
    # Times a worker's signal was marked implausible because, holding no lease, it
    # read more than half its cores for three windows in a row.
    var signal_implausible_idle: UInt64
    # Not a running total: the live workers, as of the call that returned this,
    # charged by prediction because the plausibility check marks their signal,
    # while the load rule is on. Part of the scheduler's `fallback_workers`.
    var fallback_implausible: UInt64

    def __init__(out self):
        """Every count at zero."""
        self.admitted = 0
        self.admitted_fallback = 0
        self.admitted_cold = 0
        self.curve_flat = 0
        self.profile_cpu = 0
        self.profile_memory = 0
        self.misfit_cpu_minutes = 0
        self.misfit_memory_minutes = 0
        self.demotions_cpu = 0
        self.demotions_memory = 0
        self.blocked = 0
        self.cold_deferred = 0
        self.refused_cpu = 0
        self.refused_predicted_memory = 0
        self.refused_booked_memory = 0
        self.refused_cold_cap = 0
        self.reservations = 0
        self.readings_accepted = 0
        self.readings_dropped = 0
        self.floor_windows = 0
        self.floor_binds = 0
        self.score_evaluations = 0
        self.scored = 0
        self.chose_slack = 0
        self.chose_distrusted = 0
        self.chose_concentrated = 0
        self.chose_by_tie_break = 0
        self.fallback_cpu_limited = 0
        self.signal_checked_windows = 0
        self.signal_unchecked_windows = 0
        self.signal_unchecked_usec = 0
        self.signal_implausible_lease_cpu = 0
        self.signal_implausible_idle = 0
        self.fallback_implausible = 0

    @staticmethod
    def default() -> Self:
        """Every count at zero."""
        return Self()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.admitted == other.admitted
            and self.admitted_fallback == other.admitted_fallback
            and self.admitted_cold == other.admitted_cold
            and self.curve_flat == other.curve_flat
            and self.profile_cpu == other.profile_cpu
            and self.profile_memory == other.profile_memory
            and self.misfit_cpu_minutes == other.misfit_cpu_minutes
            and self.misfit_memory_minutes == other.misfit_memory_minutes
            and self.demotions_cpu == other.demotions_cpu
            and self.demotions_memory == other.demotions_memory
            and self.blocked == other.blocked
            and self.cold_deferred == other.cold_deferred
            and self.refused_cpu == other.refused_cpu
            and self.refused_predicted_memory == other.refused_predicted_memory
            and self.refused_booked_memory == other.refused_booked_memory
            and self.refused_cold_cap == other.refused_cold_cap
            and self.reservations == other.reservations
            and self.readings_accepted == other.readings_accepted
            and self.readings_dropped == other.readings_dropped
            and self.floor_windows == other.floor_windows
            and self.floor_binds == other.floor_binds
            and self.score_evaluations == other.score_evaluations
            and self.scored == other.scored
            and self.chose_slack == other.chose_slack
            and self.chose_distrusted == other.chose_distrusted
            and self.chose_concentrated == other.chose_concentrated
            and self.chose_by_tie_break == other.chose_by_tie_break
            and self.fallback_cpu_limited == other.fallback_cpu_limited
            and self.signal_checked_windows == other.signal_checked_windows
            and self.signal_unchecked_windows == other.signal_unchecked_windows
            and self.signal_unchecked_usec == other.signal_unchecked_usec
            and self.signal_implausible_lease_cpu == other.signal_implausible_lease_cpu
            and self.signal_implausible_idle == other.signal_implausible_idle
            and self.fallback_implausible == other.fallback_implausible
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Prediction(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A prediction of what an action costs, from the estimator, fed for an
    operation (`Admission.set_prediction`). An operation with none is charged
    its request's cores and no memory: the booked rule's figures."""

    # Predicted cores, in millicores; sub-core allowed.
    var cpu_millis: UInt64
    # Predicted memory peak, in bytes.
    var memory_bytes: UInt64
    # The key had no usable estimate and these are the cold costs.
    var cold: Bool
    # `L`, the key's life in minutes (`Summary.life_minutes` of js_sizing), 1
    # for a cold key. The score's fit reads it only for a lease charged by a
    # curve.
    var life_minutes: UInt8

    @staticmethod
    def from_estimate(estimate: Estimate) -> Self:
        """The prediction of a learned estimate."""
        return Self(
            cpu_millis=UInt64(estimate.cpu_millis),
            memory_bytes=estimate.memory_bytes,
            cold=False,
            life_minutes=estimate.life_minutes,
        )

    @staticmethod
    def cold_of(default_memory: UInt64) -> Self:
        """The cost of a key with no estimate: `COLD_CPU_MILLIS` cores and
        `default_memory` bytes (the first rung of the ladder), counted against
        the cold cap. Rust's `Prediction::cold`; the field `cold` takes that
        name here."""
        return Self(
            cpu_millis=UInt64(COLD_CPU_MILLIS),
            memory_bytes=default_memory,
            cold=True,
            life_minutes=1,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.cold == other.cold
            and self.life_minutes == other.life_minutes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def charge(cost: LeaseCost) -> Charge:
    """The charge of a lease: its predicted cores and its predicted memory
    peak, whole for its whole life. The one place a lease's flat charge is
    computed; the charge by a curve over the lease's minutes is `Profile`'s."""
    return Charge(cpu_millis=cost.cpu_millis, memory_bytes=cost.memory_bytes)


def fit_minutes_of(life_minutes: UInt8, charged_by_curve: Bool) -> UInt8:
    """The minutes of the lease's own life the score's fit looks at (`L`): the
    key's `life_minutes`, clamped to `1..=HORIZON`, where the lease is charged
    by a curve; 1 where it is charged flat."""
    if not charged_by_curve:
        return 1
    return max(UInt8(1), min(life_minutes, UInt8(HORIZON)))


@fieldwise_init
struct Blocked(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How a request that was not placed was held back by the load."""

    var _v: UInt8

    # Some worker had room apart from the predicate, and the predicate refused
    # each on CPU or memory.
    comptime Load = Blocked(_v=0)
    # As above, and only the cold cap stood in the way somewhere and nowhere
    # else.
    comptime ColdCap = Blocked(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
