# =============================================================================
# admission/profile.mojo: how a lease is charged over time: a charge per minute of the
# horizon instead of one number for its whole life (the time-profile layer of
# the placement-by-load design).
#
# The port of crates/js-sched/src/admission/profile.rs, everything but `Lanes`
# (which is in totals.mojo, with the ledger entry it reads).
#
# The predicate looks at `tau` minutes ahead for `tau` in `0..=HORIZON`, and
# once more at the slot `H_PLUS` (what each lease asks for from minute
# `HORIZON` on). A lease of age `e` minutes is charged, at slot `tau`:
#
#     CPU, by curve:  c(tau) = max(curve(e + tau), g * p_bar)
#     CPU, flat:      p_bar          (covered leases: f * p_bar, applied to the sum)
#     memory, curve:  R(tau)  = max(remaining maximum of the curve from e + tau, held)
#     memory, flat:   m
#
# A lease that has just started (no reading covers it yet) is charged, at its
# first two minutes, the larger of the curve's minutes 0 and 1, so it is never
# counted at a quiet start. `held` is the working set of the lease's newest
# closed minute when that was above the curve's remaining maximum from that
# minute: a lease past its curve is charged what it uses, until a minute says
# it uses less.
#
# A lease is charged flat, as before, when its key is cold, has fewer than
# `MIN_RUNS` runs, is demoted by the shape guard, is a retry up the memory
# ladder, or sits on a worker charged by prediction alone; a flat lease is a
# lane of constants.
#
# The sums of the charges of the leases on one worker are kept per slot (the
# `Lanes` of totals.mojo) and rebuilt whenever a reading moves a lease's age;
# a placement adds one lease's.
#
# Departures from Rust: the `Arc<Curve>` is a plain `Curve` held by value (the
# profile owns its copy); the `[u64; SLOTS]` of a `Lane` is a `List[UInt64]`
# of exactly `PROFILE_SLOTS` cells; the profile's `HORIZON`, `H_PLUS` and
# `SLOTS` carry the prefix `PROFILE_` (the package root has its own, equal to
# them, from load.mojo); `Lane.set` stands for the Rust profile's direct write
# of a cell of its new-lease lanes. `slot_minute`, `Lane`, `shift_cell`,
# `Choice`, `Profile` and `MIN_RUNS`, crate-private in Rust, are public here:
# Mojo has no crate privacy.
# =============================================================================

from js_sched.admission.config import scale_up
from js_types.sched.usage import Curve, LeaseCost

# `H`: how many minutes ahead the predicate looks.
comptime HORIZON_MINUTES: UInt32 = 30
comptime PROFILE_HORIZON: UInt32 = HORIZON_MINUTES

# The slot of the `H+` check: what each lease asks for from minute `HORIZON` on.
comptime PROFILE_H_PLUS: Int = 31

# The slots checked: minutes `0..=HORIZON`, then `H_PLUS`.
comptime PROFILE_SLOTS: Int = 32

# A key is charged by curve once its curve was fitted from this many runs.
comptime MIN_RUNS: UInt16 = 3

# The first minutes of an uncovered lease's life that are charged at the
# larger of the curve's minutes 0 and 1.
comptime _IN_FLIGHT_MINUTES: UInt32 = 2


def _sat_add_u32(a: UInt32, b: UInt32) -> UInt32:
    if b <= UInt32.MAX - a:
        return a + b
    return UInt32.MAX


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if b <= UInt64.MAX - a:
        return a + b
    return UInt64.MAX


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    if a >= b:
        return a - b
    return 0


def _sat_mul(a: UInt64, b: UInt64) -> UInt64:
    if a == 0 or b <= UInt64.MAX // a:
        return a * b
    return UInt64.MAX


def slot_minute(slot: Int) -> UInt32:
    """The minutes ahead a slot stands for."""
    if slot >= Int(PROFILE_HORIZON):
        return PROFILE_HORIZON
    return UInt32(slot)


def shift_cell(mut cell: UInt64, value: UInt64, up: Bool):
    """Adds (`up`) or takes off `value`, saturating at both ends."""
    if up:
        cell = _sat_add(cell, value)
    else:
        cell = _sat_sub(cell, value)


struct Lane(Copyable, Movable, Equatable):
    """A sum per slot."""

    var _cells: List[UInt64]

    def __init__(out self):
        """A lane of `PROFILE_SLOTS` zeros."""
        self._cells = List[UInt64]()
        for _ in range(PROFILE_SLOTS):
            self._cells.append(0)

    def at(self, slot: Int) -> UInt64:
        """The sum at `slot`."""
        return self._cells[slot]

    def shift(mut self, slot: Int, value: UInt64, up: Bool):
        """Adds (`up`) or takes off `value` at `slot`, saturating at both
        ends."""
        shift_cell(self._cells[slot], value, up)

    def set(mut self, slot: Int, value: UInt64):
        """Writes the sum at `slot`."""
        self._cells[slot] = value

    def __eq__(self, other: Self) -> Bool:
        return self._cells == other._cells

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Choice(Copyable, Movable):
    """The choices that make a `Profile`."""

    var curve: Optional[Curve]
    var cpu: Bool
    var mem: Bool
    var demoted_cpu: Bool
    var demoted_mem: Bool
    var life: Optional[UInt32]
    var floor_permille: UInt32
    var guard_key: UInt64


struct Profile(Copyable, Movable):
    """What is known about how a lease is charged over time: its key's curve,
    which resources use it, and when its charge ends. Fixed when the lease is
    placed, and kept on the worker's ledger until the lease ends."""

    var _curve: Optional[Curve]
    # CPU is charged by the curve (the setting is on and the shape guard has
    # not demoted the key).
    var _cpu: Bool
    # Memory is charged by the curve.
    var _mem: Bool
    # The shape guard has the key's CPU charged flat.
    var demoted_cpu: Bool
    # The shape guard has the key's memory charged flat.
    var demoted_mem: Bool
    # `g * p_bar`: the least a curve charges.
    var _cpu_floor: UInt64
    # Minutes after which the charge ends, when ending it at the expected life
    # is on.
    var life: Optional[UInt32]
    # `p_bar`: the flat cores.
    var _p_bar: UInt64
    # The flat memory.
    var _m_flat: UInt64
    # The key the shape guard judges the lease's runs under.
    var guard_key: UInt64
    # What the lease would be charged at each slot when it starts now.
    var _new_cpu: Lane
    var _new_mem: Lane

    def __init__(
        out self,
        *,
        var curve: Optional[Curve],
        cpu: Bool,
        mem: Bool,
        demoted_cpu: Bool,
        demoted_mem: Bool,
        cpu_floor: UInt64,
        life: Optional[UInt32],
        p_bar: UInt64,
        m_flat: UInt64,
        guard_key: UInt64,
    ):
        self._curve = curve^
        self._cpu = cpu
        self._mem = mem
        self.demoted_cpu = demoted_cpu
        self.demoted_mem = demoted_mem
        self._cpu_floor = cpu_floor
        self.life = life
        self._p_bar = p_bar
        self._m_flat = m_flat
        self.guard_key = guard_key
        self._new_cpu = Lane()
        self._new_mem = Lane()

    @staticmethod
    def new(choice: Choice, cost: LeaseCost) -> Self:
        """The profile of a lease of `cost`."""
        var p = Self(
            curve=choice.curve.copy(),
            cpu=choice.cpu,
            mem=choice.mem,
            demoted_cpu=choice.demoted_cpu,
            demoted_mem=choice.demoted_mem,
            cpu_floor=scale_up(
                cost.cpu_millis, UInt64(choice.floor_permille), 1000
            ),
            life=choice.life,
            p_bar=cost.cpu_millis,
            m_flat=cost.memory_bytes,
            guard_key=choice.guard_key,
        )
        var by_cpu = p.cpu_by_curve()
        var by_mem = p.mem_by_curve()
        for slot in range(PROFILE_SLOTS):
            var c = p.cpu_charge(p._p_bar, False, by_cpu, 0, slot)
            var m = p.mem_charge(p._m_flat, by_mem, 0, slot, 0)
            p._new_cpu.set(slot, c)
            p._new_mem.set(slot, m)
        return p^

    def cpu_by_curve(self) -> Bool:
        """CPU is charged by the curve: not by one whose cores are unknown,
        which leaves the request's own cores booked."""
        return (
            self._cpu
            and Bool(self._curve)
            and self._curve.value().cores_known()
        )

    def mem_by_curve(self) -> Bool:
        """Memory is charged by the curve."""
        return self._mem and Bool(self._curve)

    def by_curve(self) -> Bool:
        """Whether the lease is charged by its key's curve in CPU or in
        memory."""
        return self.cpu_by_curve() or self.mem_by_curve()

    def timed(self) -> Bool:
        """Whether the lease's charge is a lane over time, not a constant, in
        some resource."""
        return (
            self.cpu_by_curve() or self.mem_by_curve() or Bool(self.life)
        )

    def new_cpu(self, slot: Int) -> UInt64:
        """What a new lease of this profile is charged in CPU at `slot`."""
        return self._new_cpu.at(slot)

    def new_mem(self, slot: Int) -> UInt64:
        """What a new lease of this profile is charged in memory at `slot`."""
        return self._new_mem.at(slot)

    # Whether the charge is still on `tau` minutes ahead, for a lease of age
    # `age`. The present minute is always charged.
    def _alive(self, age: UInt32, tau: UInt32) -> Bool:
        if tau == 0:
            return True
        if not self.life:
            return True
        return _sat_add_u32(age, tau) < self.life.value()

    def _cores_at(self, minute: UInt32) -> UInt64:
        if not self._curve:
            return 0
        var point = self._curve.value().at(minute)
        if not point:
            return 0
        return UInt64(point.value().cores_milli)

    def cpu_charge(
        self,
        p_flat: UInt64,
        covered: Bool,
        by_curve: Bool,
        age: UInt32,
        slot: Int,
    ) -> UInt64:
        """The CPU charge, in millicores, of a lease of age `age` minutes at
        `slot`.

        By curve: the curve at minute `age + tau` (an uncovered lease in its
        first two minutes: the larger of the curve's minutes 0 and 1; the `H+`
        slot: the largest from `age + HORIZON` on), never below the floor.
        Otherwise `p_flat` (the caller applies the covered floor `f` to the
        sum of these). Zero once the expected life is over.
        """
        var tau = slot_minute(slot)
        if not self._alive(age, tau):
            return 0
        if not by_curve:
            return p_flat
        var minute = _sat_add_u32(age, tau)
        var raw: UInt64
        if slot == PROFILE_H_PLUS:
            if self._curve:
                raw = UInt64(self._curve.value().remaining_max_cores(minute))
            else:
                raw = 0
        elif not covered and minute < _IN_FLIGHT_MINUTES:
            raw = max(self._cores_at(0), self._cores_at(1))
        else:
            raw = self._cores_at(minute)
        return max(raw, self._cpu_floor)

    def mem_charge(
        self,
        m_flat: UInt64,
        by_curve: Bool,
        age: UInt32,
        slot: Int,
        held: UInt64,
    ) -> UInt64:
        """The memory charge, in bytes, of a lease of age `age` minutes at
        `slot`: the largest working set the curve asks for from minute
        `age + tau` on, never below `held`. Otherwise `m_flat`. Zero once the
        expected life is over.
        """
        var tau = slot_minute(slot)
        if not self._alive(age, tau):
            return 0
        if not by_curve:
            return m_flat
        return max(self.mem_remaining(_sat_add_u32(age, tau)), held)

    def mem_remaining(self, minute: UInt32) -> UInt64:
        """The largest working set the curve asks for from `minute` on."""
        if not self._curve:
            return 0
        return self._curve.value().remaining_max_ws(minute)

    def cpu_misfit(self, minute: UInt32, mean_millis: UInt32) -> Bool:
        """Whether a lease that used `mean_millis` cores over its minute
        `minute` misfit its CPU curve: more than twice its charge, and by at
        least 250 m (so that a tiny charge cannot dominate)."""
        if not self.cpu_by_curve():
            return False
        var charge = self.cpu_charge(self._p_bar, True, True, minute, 0)
        var actual = UInt64(mean_millis)
        return actual > _sat_mul(charge, 2) and actual >= _sat_add(charge, 250)

    def mem_misfit(self, minute: UInt32, ws_max: UInt64) -> Bool:
        """Whether a lease whose working set reached `ws_max` bytes in its
        minute `minute` misfit its memory curve: above the curve's remaining
        maximum."""
        return self.mem_by_curve() and ws_max > self.mem_remaining(minute)
