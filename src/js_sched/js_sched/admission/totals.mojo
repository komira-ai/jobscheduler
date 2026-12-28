# =============================================================================
# admission/totals.mojo: one lease on a worker's ledger, and the sums of the
# charges of the leases on it: the scalar sums, the per-slot lanes of the
# leases charged over time, and the left side of the predicate built from them.
#
# The port of `Entry`, `Ended`, `Totals`, `Left` and
# `UNMEASURED_CPU_FLOOR_MILLIS` of crates/js-sched/src/admission/ledger.rs, and
# of `Lanes` of crates/js-sched/src/admission/profile.rs (the rest of that file
# is in profile.mojo). They are in a module of their own so the predicate
# (horizon.mojo) and the ledger (ledger.mojo), which import each other's
# types in Rust, do not import each other here.
#
# Everything here is integer arithmetic on plain values; time is the
# scheduler's `FarmTime`, never a clock.
#
# Departures from Rust, none of them in behaviour:
#   - The `Arc<Profile>` of an entry is a plain `Optional[Profile]` held by
#     value.
#   - The items Rust gives `pub(crate)` or `pub(super)`, and the private
#     fields of `Entry` the ledger reads (`seen_minute`, `cpu_misfit`,
#     `mem_misfit`, `admitted`, `cpu_used`), are public here: Mojo has no
#     crate privacy.
# =============================================================================

from js_types.sched import FarmTime
from js_types.sched.usage import LeaseCost, LeaseMinute

from .config import LoadConfig
from .counters import LoadCounters, charge
from .profile import PROFILE_SLOTS, Lane, Profile, shift_cell

# The least a lease is charged on a worker that has never sent an accepted
# reading (a Mac, a native or VM node): nothing there measures a light
# population, so only the predictions protect it. A worker that has measured
# keeps the sub-core charge of the estimate (250 m at least) even when its
# signal has gone stale.
comptime UNMEASURED_CPU_FLOOR_MILLIS: UInt64 = 1000


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if b <= UInt64.MAX - a:
        return a + b
    return UInt64.MAX


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    if a >= b:
        return a - b
    return 0


def _shifted(cell: UInt64, value: UInt64, up: Bool) -> UInt64:
    if up:
        return _sat_add(cell, value)
    return _sat_sub(cell, value)


struct Entry(Copyable, Movable):
    """One lease on the ledger."""

    var cost: LeaseCost
    # A VM lease: it runs outside the actions cgroup, so its booked cost is
    # added to every sum and no reading covers it.
    var vm: Bool
    # The newest accepted reading lists it as running for the whole window.
    var covered: Bool
    # It was on the ledger when the newest accepted reading was taken in, so
    # the reading's window may hold some of its CPU: at minute 0 its cores are
    # added to the window before the newest, not to the measurement. Every
    # covered lease is seen.
    var seen: Bool
    # How it is charged over time, when it is charged by curve or to an
    # expected life.
    var profile: Optional[Profile]
    # Its age in whole minutes as of the newest accepted reading (its own
    # clock); 0 for a lease no reading has given a clock.
    var age: UInt32
    # The newest accepted reading gives it a clock.
    var clocked: Bool
    # Its age is known: a lease no reading covers is as old as it was placed
    # (0), a covered one needs the clock. A covered lease without one is
    # charged flat.
    var aged: Bool
    # The working set of its newest closed minute when that was above what its
    # curve asks for from that minute on, else 0: the lease is charged what it
    # uses until a minute says it uses less. Only a lease charged by a memory
    # curve can have one.
    var ws_over: UInt64
    # The newest minute record taken in.
    var seen_minute: Optional[UInt32]
    # Some minute of it misfit its CPU curve.
    var cpu_misfit: Bool
    # Some minute of it misfit its memory curve.
    var mem_misfit: Bool
    # When placement admitted it; empty for a lease taken in otherwise
    # (recovered), whose start the plausibility check cannot place in a span.
    var admitted: Optional[FarmTime]
    # The CPU time its result reported, in microseconds, when it arrived
    # before the lease left the ledger.
    var cpu_used: Optional[UInt64]

    def __init__(
        out self,
        *,
        var cost: LeaseCost,
        vm: Bool,
        var profile: Optional[Profile],
    ):
        self.cost = cost
        self.vm = vm
        self.covered = False
        self.seen = False
        self.profile = profile^
        self.age = 0
        self.clocked = False
        self.aged = True
        self.ws_over = 0
        self.seen_minute = Optional[UInt32]()
        self.cpu_misfit = False
        self.mem_misfit = False
        self.admitted = Optional[FarmTime]()
        self.cpu_used = Optional[UInt64]()

    @staticmethod
    def new(cost: LeaseCost, vm: Bool, var profile: Optional[Profile]) -> Self:
        """A lease just placed: uncovered, unseen, unclocked, aged (as old as
        it was placed), with no misfit, working set, admission time or CPU
        time."""
        return Self(cost=cost, vm=vm, profile=profile^)

    def observe(mut self, minute: LeaseMinute, mut counters: LoadCounters):
        """Takes in a closed minute of the lease; counts the minutes that
        misfit. A minute not after the newest taken in is ignored."""
        if self.seen_minute and minute.minute <= self.seen_minute.value():
            return
        self.seen_minute = Optional[UInt32](minute.minute)
        self.ws_over = 0
        if not self.profile:
            return
        if self.profile.value().cpu_misfit(
            minute.minute, minute.cpu_mean_millis
        ):
            self.cpu_misfit = True
            counters.misfit_cpu_minutes += 1
        if self.profile.value().mem_misfit(minute.minute, minute.ws_max_bytes):
            self.mem_misfit = True
            self.ws_over = minute.ws_max_bytes
            counters.misfit_memory_minutes += 1


struct Ended(Copyable, Movable):
    """A lease taken off the ledger: what the shape guard needs to judge its
    run."""

    var profile: Optional[Profile]
    var cpu_misfit: Bool
    var mem_misfit: Bool

    def __init__(
        out self,
        *,
        var profile: Optional[Profile],
        cpu_misfit: Bool,
        mem_misfit: Bool,
    ):
        self.profile = profile^
        self.cpu_misfit = cpu_misfit
        self.mem_misfit = mem_misfit


struct Lanes(Copyable, Movable, Equatable):
    """The charges, per slot, of the leases on a worker that are charged over
    time: by curve, or flat but ending at an expected life. The flat charge of
    every other lease stays in the scalar sums of the ledger, and the
    `timed_*` figures are what to take off those sums for the leases counted
    here."""

    # Covered leases charged flat for a while: their predicted cores (the
    # floor `f` applies to the sum).
    var cpu_cov_p: Lane
    # Covered leases charged by curve.
    var cpu_cov_c: Lane
    # Uncovered leases of both kinds.
    var cpu_unc: Lane
    # Of those, the leases no reading has seen (placed after the newest one).
    var cpu_unseen: Lane
    # Memory of every lease counted here.
    var mem_all: Lane
    # Of those, the uncovered.
    var mem_unc: Lane
    # The flat cores of the covered leases counted here, as the scalar sums
    # hold them.
    var timed_cpu_cov_p: UInt64
    # The flat cores of the uncovered leases counted here.
    var timed_cpu_unc_p: UInt64
    # Of `timed_cpu_unc_p`, the flat cores of the unseen leases counted here.
    var timed_cpu_unseen_p: UInt64
    # The flat memory of the covered leases counted here.
    var timed_mem_cov: UInt64
    # The flat memory of the uncovered leases counted here.
    var timed_mem_unc: UInt64
    # How many leases are counted here (CPU or memory).
    var timed: Int

    def __init__(out self):
        """No lease counted: every lane is zero."""
        self.cpu_cov_p = Lane()
        self.cpu_cov_c = Lane()
        self.cpu_unc = Lane()
        self.cpu_unseen = Lane()
        self.mem_all = Lane()
        self.mem_unc = Lane()
        self.timed_cpu_cov_p = 0
        self.timed_cpu_unc_p = 0
        self.timed_cpu_unseen_p = 0
        self.timed_mem_cov = 0
        self.timed_mem_unc = 0
        self.timed = 0

    def shift(mut self, e: Entry, up: Bool):
        """Adds (`up`) or takes off the charges of `e`."""
        if e.vm or not e.profile:
            return
        ref p = e.profile.value()
        var cpu_curve = p.cpu_by_curve() and e.aged
        var mem_curve = p.mem_by_curve() and e.aged
        var cpu_timed = cpu_curve or Bool(p.life)
        var mem_timed = mem_curve or Bool(p.life)
        if cpu_timed or mem_timed:
            if up:
                self.timed += 1
            elif self.timed > 0:
                self.timed -= 1
        if cpu_timed:
            for slot in range(PROFILE_SLOTS):
                var v = p.cpu_charge(
                    e.cost.cpu_millis, e.covered, cpu_curve, e.age, slot
                )
                if e.covered and cpu_curve:
                    self.cpu_cov_c.shift(slot, v, up)
                elif e.covered:
                    self.cpu_cov_p.shift(slot, v, up)
                else:
                    self.cpu_unc.shift(slot, v, up)
                if not e.seen:
                    self.cpu_unseen.shift(slot, v, up)
            if not e.seen:
                shift_cell(self.timed_cpu_unseen_p, e.cost.cpu_millis, up)
            if e.covered:
                shift_cell(self.timed_cpu_cov_p, e.cost.cpu_millis, up)
            else:
                shift_cell(self.timed_cpu_unc_p, e.cost.cpu_millis, up)
        if mem_timed:
            for slot in range(PROFILE_SLOTS):
                var v = p.mem_charge(
                    e.cost.memory_bytes, mem_curve, e.age, slot, e.ws_over
                )
                self.mem_all.shift(slot, v, up)
                if not e.covered:
                    self.mem_unc.shift(slot, v, up)
            if e.covered:
                shift_cell(self.timed_mem_cov, e.cost.memory_bytes, up)
            else:
                shift_cell(self.timed_mem_unc, e.cost.memory_bytes, up)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_cov_p == other.cpu_cov_p
            and self.cpu_cov_c == other.cpu_cov_c
            and self.cpu_unc == other.cpu_unc
            and self.cpu_unseen == other.cpu_unseen
            and self.mem_all == other.mem_all
            and self.mem_unc == other.mem_unc
            and self.timed_cpu_cov_p == other.timed_cpu_cov_p
            and self.timed_cpu_unc_p == other.timed_cpu_unc_p
            and self.timed_cpu_unseen_p == other.timed_cpu_unseen_p
            and self.timed_mem_cov == other.timed_mem_cov
            and self.timed_mem_unc == other.timed_mem_unc
            and self.timed == other.timed
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Totals(Copyable, Movable, Equatable):
    """The sums of the predicted charges on a worker."""

    var cpu_covered: UInt64
    var cpu_uncovered: UInt64
    # Of `cpu_uncovered`, the cores of the leases placed after the newest
    # accepted reading was taken in: no reading has seen them.
    var cpu_unseen: UInt64
    var mem_covered: UInt64
    var mem_uncovered: UInt64
    var vm_cpu: UInt64
    var vm_mem: UInt64
    # How many action leases the ledger holds.
    var actions: Int
    # The per-slot charges of the leases charged over time.
    var lanes: Lanes

    def __init__(out self):
        """Nothing charged."""
        self.cpu_covered = 0
        self.cpu_uncovered = 0
        self.cpu_unseen = 0
        self.mem_covered = 0
        self.mem_uncovered = 0
        self.vm_cpu = 0
        self.vm_mem = 0
        self.actions = 0
        self.lanes = Lanes()

    def shift(mut self, entry: Entry, up: Bool):
        """Adds (`up`) or takes off the charge of `entry`: its lanes, then
        its flat figures in the sums of its kind (a VM's, covered or
        uncovered), the unseen cores and the count of action leases."""
        self.lanes.shift(entry, up)
        var c = charge(entry.cost)
        if entry.vm:
            self.vm_cpu = _shifted(self.vm_cpu, c.cpu_millis, up)
            self.vm_mem = _shifted(self.vm_mem, c.memory_bytes, up)
        elif entry.covered:
            self.cpu_covered = _shifted(self.cpu_covered, c.cpu_millis, up)
            self.mem_covered = _shifted(self.mem_covered, c.memory_bytes, up)
        else:
            self.cpu_uncovered = _shifted(self.cpu_uncovered, c.cpu_millis, up)
            self.mem_uncovered = _shifted(
                self.mem_uncovered, c.memory_bytes, up
            )
        if not entry.vm and not entry.seen:
            self.cpu_unseen = _shifted(self.cpu_unseen, c.cpu_millis, up)
        if not entry.vm:
            if up:
                self.actions += 1
            else:
                self.actions -= 1

    def mem_all(self) -> UInt64:
        """Predicted memory of every action lease, covered or not."""
        return _sat_add(self.mem_covered, self.mem_uncovered)

    def cpu_all(self) -> UInt64:
        """Predicted cores of every action lease, covered or not."""
        return _sat_add(self.cpu_covered, self.cpu_uncovered)

    def cpu_covered_at(self, slot: Int, cfg: LoadConfig) -> UInt64:
        """What the covered leases are charged `slot` minutes ahead (the `H+`
        slot included): the floor `f` on the cores of those charged flat, plus
        the charge of those charged by curve. At slot 0 with no lease charged
        over time this is `f * sum p(covered)`."""
        var flat = _sat_add(
            _sat_sub(self.cpu_covered, self.lanes.timed_cpu_cov_p),
            self.lanes.cpu_cov_p.at(slot),
        )
        return _sat_add(cfg.floor_of(flat), self.lanes.cpu_cov_c.at(slot))

    def cpu_uncovered_at(self, slot: Int) -> UInt64:
        """What the uncovered leases are charged `slot` minutes ahead."""
        return _sat_add(
            _sat_sub(self.cpu_uncovered, self.lanes.timed_cpu_unc_p),
            self.lanes.cpu_unc.at(slot),
        )

    def cpu_unseen_at(self, slot: Int) -> UInt64:
        """What the leases no accepted reading has seen are charged `slot`
        minutes ahead: the part of `cpu_uncovered_at` that is placed after the
        newest reading."""
        return _sat_add(
            _sat_sub(self.cpu_unseen, self.lanes.timed_cpu_unseen_p),
            self.lanes.cpu_unseen.at(slot),
        )

    def mem_all_at(self, slot: Int) -> UInt64:
        """Memory the action leases are charged `slot` minutes ahead, covered
        or not."""
        var flat = _sat_sub(
            _sat_sub(self.mem_all(), self.lanes.timed_mem_cov),
            self.lanes.timed_mem_unc,
        )
        return _sat_add(flat, self.lanes.mem_all.at(slot))

    def mem_uncovered_at(self, slot: Int) -> UInt64:
        """Memory the uncovered leases are charged `slot` minutes ahead."""
        return _sat_add(
            _sat_sub(self.mem_uncovered, self.lanes.timed_mem_unc),
            self.lanes.mem_unc.at(slot),
        )

    def has_timed(self) -> Bool:
        """Whether some lease is charged over time."""
        return self.lanes.timed > 0

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_covered == other.cpu_covered
            and self.cpu_uncovered == other.cpu_uncovered
            and self.cpu_unseen == other.cpu_unseen
            and self.mem_covered == other.mem_covered
            and self.mem_uncovered == other.mem_uncovered
            and self.vm_cpu == other.vm_cpu
            and self.vm_mem == other.vm_mem
            and self.actions == other.actions
            and self.lanes == other.lanes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Left(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What the predicate's left side is made of, for one worker at one
    moment."""

    # Cores the worker is charged, in millicores, without the new lease.
    var cpu: UInt64
    # Memory the worker is charged, in bytes, without the new lease.
    var mem: UInt64
    # No usable measurement: every lease is charged its full predicted cost.
    var fallback: Bool
    # The least CPU any lease is charged on this worker:
    # `UNMEASURED_CPU_FLOOR_MILLIS` (within the worker's cores) on a worker
    # that never sent an accepted reading, else 0. The sum in `cpu` already
    # holds it for the leases on the ledger; the new lease takes it through
    # `charged_cpu`.
    var floor_cpu: UInt64
    # The measured cores, in millicores, the left side holds (0 when it is
    # charged by prediction alone: `fallback` tells that from a host measured
    # idle).
    var measured: UInt64
    # The cores of the window before the newest, which ended before any lease
    # the newest reading has seen uncovered was placed; `measured` when there
    # is no such window, and 0 when charged by prediction alone.
    var before: UInt64
    # The working set that counts against memory (0 when charged by
    # prediction alone).
    var working_set: UInt64

    def charged_cpu(self, cost: LeaseCost) -> UInt64:
        """The cores a new lease of `cost` is charged on this worker."""
        return max(cost.cpu_millis, self.floor_cpu)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu == other.cpu
            and self.mem == other.mem
            and self.fallback == other.fallback
            and self.floor_cpu == other.floor_cpu
            and self.measured == other.measured
            and self.before == other.before
            and self.working_set == other.working_set
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
