# =============================================================================
# admission/ledger.mojo: one worker's load as admission sees it: the readings
# it sent, the cost fixed for each lease placed on it, and the sums the
# predicate reads.
#
# The port of `WorkerLoad`, `clamped` and the private types around them of
# crates/js-sched/src/admission/ledger.rs. The per-lease `Entry`, `Ended`,
# `Totals`, `Left` and `UNMEASURED_CPU_FLOOR_MILLIS` are in totals.mojo.
# Everything here is integer arithmetic on plain values; time is the
# scheduler's `FarmTime`, never a clock.
#
# Departures from Rust, none of them in behaviour:
#   - The ledger `BTreeMap<LeaseId, Entry>` is a `List` of entries kept
#     sorted by lease and found by binary search, so every walk over it is in
#     lease order as Rust's is. The sets and maps of `accept` (the covered
#     leases, the lease clocks) are sorted lists the same way; a lease listed
#     twice in the clocks keeps the last, as a map does.
#   - `WorkerLoad.check` and `WorkerLoad.totals` return copies, not
#     references; `WorkerLoad.covered` is a sorted `List[LeaseId]` and
#     `WorkerLoad.charges` a `List[LeaseCharge]` (Rust: a `BTreeSet` and a
#     `Vec` of tuples).
#   - The tuple arguments of `accept`, `left_at` and `admits` are separate
#     arguments, `left_at` returns a `Charge`, and the `Result` of `admits` is
#     an `Optional[Refusal]` (empty: admitted).
#   - The fresh reading is not returned by reference: `_is_fresh` answers
#     whether the worker is charged by measurement and the callers read the
#     stored reading.
#   - `WorkerLoad`, `LeaseCharge` and `clamped`, crate-private in Rust, are
#     public here: Mojo has no crate privacy.
# =============================================================================

from js_types.sched import FarmTime, LeaseId, Resources
from js_types.sched.usage import LeaseCost, LeaseMinute, NodeLoad

from ..load import Charge
from ..refusal import Refusal, RefusalKind
from .config import LoadConfig
from .counters import LoadCounters, charge
from .horizon import cpu_left, mem_left
from .horizon import flat_memory_refusal as _flat_memory_refusal
from .horizon import refusal as _horizon_refusal
from .plausible import Check, Mark
from .profile import Profile
from .totals import (
    UNMEASURED_CPU_FLOOR_MILLIS,
    Ended,
    Entry,
    Left,
    Totals,
)

# A reading is dropped when it implies more cores than this many times the
# worker's capacity, or more memory than this many times its capacity.
comptime _IMPLAUSIBLE_FACTOR: UInt64 = 4

# A minute of the agent's clock, in microseconds.
comptime _MINUTE_USEC: UInt64 = 60_000_000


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


def _clamp_u32(n: Int) -> UInt32:
    return UInt32(min(UInt64(n), UInt64(UInt32.MAX)))


# The index of the first lease in the sorted `leases` that is not below
# `lease`.
def _lower_bound(leases: List[LeaseId], lease: LeaseId) -> Int:
    var lo = 0
    var hi = len(leases)
    while lo < hi:
        var mid = (lo + hi) // 2
        if leases[mid] < lease:
            lo = mid + 1
        else:
            hi = mid
    return lo


# Whether the sorted `leases` holds `lease`.
def _contains(leases: List[LeaseId], lease: LeaseId) -> Bool:
    var i = _lower_bound(leases, lease)
    return i < len(leases) and leases[i] == lease


# The leases, sorted ascending, each once: the `BTreeSet` of Rust.
def _sorted_set(leases: List[LeaseId]) -> List[LeaseId]:
    var out = List[LeaseId]()
    for i in range(len(leases)):
        var at = _lower_bound(out, leases[i])
        if at < len(out) and out[at] == leases[i]:
            continue
        out.insert(at, leases[i])
    return out^


@fieldwise_init
struct LeaseCharge(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What taking one lease off the ledger takes off the left side: the
    lease, its cores and its memory."""

    var lease: LeaseId
    var cpu_millis: UInt64
    var memory_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# One lease and its entry: an element of the sorted ledger.
struct _Slot(Copyable, Movable):
    var lease: LeaseId
    var entry: Entry

    def __init__(out self, lease: LeaseId, var entry: Entry):
        self.lease = lease
        self.entry = entry^


# The clock of one lease in a reading.
@fieldwise_init
struct _Clock(ImplicitlyCopyable, Copyable, Movable):
    var lease: LeaseId
    var started_mono_usec: UInt64


# The newest accepted reading and what it gives.
struct _Readings(Copyable, Movable):
    var last: NodeLoad
    # The farm time the newest reading arrived at: the only time base of
    # freshness.
    var arrived: FarmTime
    # Cores demanded over the last two windows (`NodeLoad.demand_millicores_since`),
    # newest first, in millicores. Known once two consecutive readings are
    # accepted.
    var window_newest: Optional[UInt32]
    var window_older: Optional[UInt32]
    # The cores busy over the same two windows (`NodeLoad.busy_millicores_since`),
    # newest first, in millicores: each window's demand less the share of it
    # that waited for a CPU.
    var busy_newest: Optional[UInt32]
    var busy_older: Optional[UInt32]

    def __init__(
        out self,
        var last: NodeLoad,
        arrived: FarmTime,
        window_newest: Optional[UInt32],
        window_older: Optional[UInt32],
        busy_newest: Optional[UInt32],
        busy_older: Optional[UInt32],
    ):
        self.last = last^
        self.arrived = arrived
        self.window_newest = window_newest
        self.window_older = window_older
        self.busy_newest = busy_newest
        self.busy_older = busy_older


# The cold leases admitted in one window.
@fieldwise_init
struct _ColdWindow(ImplicitlyCopyable, Copyable, Movable):
    var index: UInt64
    var admitted: UInt32


struct WorkerLoad(Copyable, Movable):
    """A worker's load state."""

    var _readings: Optional[_Readings]
    # The leases charged, sorted by lease.
    var _ledger: List[_Slot]
    var _totals: Totals
    var _cold: _ColdWindow
    # An accepted reading has arrived at some time: the worker measures, even
    # if its signal is gone for now.
    var _measured_once: Bool
    # Whether its signal is believed (`plausible.mojo`).
    var _check: Check

    def __init__(out self):
        """A worker that has sent nothing and holds no lease."""
        self._readings = Optional[_Readings]()
        self._ledger = List[_Slot]()
        self._totals = Totals()
        self._cold = _ColdWindow(index=0, admitted=0)
        self._measured_once = False
        self._check = Check()

    # The index of the first slot whose lease is not below `lease`.
    def _lower_bound(self, lease: LeaseId) -> Int:
        var lo = 0
        var hi = len(self._ledger)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self._ledger[mid].lease < lease:
                lo = mid + 1
            else:
                hi = mid
        return lo

    # The index of `lease`'s slot, or -1 when it is not on the ledger.
    def _find(self, lease: LeaseId) -> Int:
        var i = self._lower_bound(lease)
        if i < len(self._ledger) and self._ledger[i].lease == lease:
            return i
        return -1

    def insert(
        mut self,
        lease: LeaseId,
        cost: LeaseCost,
        vm: Bool,
        var profile: Optional[Profile],
    ):
        """Charges `lease` at `cost` from now until `remove`, over time as
        `profile` says if it has one. It is uncovered: no reading has listed
        it."""
        self._put(lease, Entry.new(cost, vm, profile^))

    def admit(
        mut self,
        lease: LeaseId,
        cost: LeaseCost,
        var profile: Optional[Profile],
        now: FarmTime,
    ):
        """`insert` for an action lease placement admits at `now`: the
        plausibility check can count its CPU time once it ends."""
        var entry = Entry.new(cost, False, profile^)
        entry.admitted = Optional[FarmTime](now)
        self._put(lease, entry^)

    def _put(mut self, lease: LeaseId, var entry: Entry):
        self._totals.shift(entry, True)
        self._check.lease_present()
        # A lease booked twice is charged once.
        var i = self._lower_bound(lease)
        if i < len(self._ledger) and self._ledger[i].lease == lease:
            self._totals.shift(self._ledger[i].entry, False)
            self._ledger[i].entry = entry^
        else:
            self._ledger.insert(i, _Slot(lease, entry^))

    def remove(mut self, lease: LeaseId) -> Optional[Ended]:
        """Takes `lease`'s charge off, whatever its outcome. A lease not
        charged is ignored."""
        var i = self._find(lease)
        if i < 0:
            return Optional[Ended]()
        var slot = self._ledger.pop(i)
        self._totals.shift(slot.entry, False)
        return Optional[Ended](
            Ended(
                profile=slot.entry.profile.copy(),
                cpu_misfit=slot.entry.cpu_misfit,
                mem_misfit=slot.entry.mem_misfit,
            )
        )

    def end(mut self, lease: LeaseId, now: FarmTime) -> Optional[Ended]:
        """`remove` of a lease whose run ended at `now`: an action lease
        placement admitted is kept for the plausibility check."""
        var i = self._find(lease)
        if i >= 0 and not self._ledger[i].entry.vm:
            self._check.ended(
                lease,
                self._ledger[i].entry.admitted,
                self._ledger[i].entry.cpu_used,
                now,
            )
        return self.remove(lease)

    def totals(self) -> Totals:
        """The sums of the charges on the worker."""
        return self._totals.copy()

    def covered(self) -> List[LeaseId]:
        """The action leases the newest accepted reading lists as running for
        its whole window: those whose CPU the measurement holds. Sorted
        ascending."""
        var out = List[LeaseId]()
        for i in range(len(self._ledger)):
            if self._ledger[i].entry.covered:
                out.append(self._ledger[i].lease)
        return out^

    def charges(self, left: Left) -> List[LeaseCharge]:
        """What taking each lease off the ledger takes off the left side
        `left`: the lease, its cores (at least the floor `left` holds for an
        action lease) and its memory. By lease ascending."""
        var out = List[LeaseCharge]()
        for i in range(len(self._ledger)):
            ref entry = self._ledger[i].entry
            var c = charge(entry.cost)
            var floor = UInt64(0) if entry.vm else left.floor_cpu
            out.append(
                LeaseCharge(
                    lease=self._ledger[i].lease,
                    cpu_millis=max(c.cpu_millis, floor),
                    memory_bytes=c.memory_bytes,
                )
            )
        return out^

    def lease_cpu(
        mut self, lease: LeaseId, cpu_usec: UInt64, now: FarmTime
    ) -> Bool:
        """The CPU time `lease`'s result reported, `cpu_usec` microseconds,
        arrived at `now`, for the plausibility check: kept with the lease
        until it leaves the ledger, or counted at once if it has left.
        Answers whether this worker holds or held `lease`; a VM lease, whose
        CPU the check does not count, is not taken."""
        var i = self._find(lease)
        if i >= 0:
            if not self._ledger[i].entry.vm:
                self._ledger[i].entry.cpu_used = Optional[UInt64](cpu_usec)
            return True
        return self._check.late_cpu(lease, cpu_usec, now)

    def note_lease(mut self):
        """The worker holds a lease the ledger does not charge (a
        whole-machine lease): the window under way is not idle for the
        plausibility check."""
        self._check.lease_present()

    def check(self) -> Check:
        """What the plausibility check holds of the signal
        (`plausible.mojo`)."""
        return self._check.copy()

    def new_session(mut self):
        """A new session: readings of the old one say nothing about the new.
        The leases stay charged, uncovered, and what the old session said of
        their working sets is forgotten."""
        self._readings = Optional[_Readings]()
        self._check.new_session()
        for i in range(len(self._ledger)):
            self._ledger[i].entry.ws_over = 0
        self._cover(List[LeaseId](), False)

    def note_cold(mut self, now: FarmTime, cfg: LoadConfig):
        """Records that one more cold lease was admitted in the window of
        `now`."""
        var index = cfg.window_index(now)
        if self._cold.index != index:
            self._cold = _ColdWindow(index=index, admitted=0)
        self._cold.admitted += 1

    def cold_admitted(self, now: FarmTime, cfg: LoadConfig) -> UInt32:
        """Cold leases admitted in the window of `now`."""
        if self._cold.index == cfg.window_index(now):
            return self._cold.admitted
        return 0

    # Rebuilds the sums with `covered` (sorted) as the leases that ran the
    # whole window; every action lease on the ledger is `seen` by the reading
    # taken in, or none when there is no reading (and then `covered` is empty,
    # so every covered lease is seen).
    def _cover(mut self, covered: List[LeaseId], seen: Bool):
        self._totals = Totals()
        for i in range(len(self._ledger)):
            var vm = self._ledger[i].entry.vm
            self._ledger[i].entry.covered = not vm and _contains(
                covered, self._ledger[i].lease
            )
            self._ledger[i].entry.seen = not vm and seen
            self._ledger[i].entry.aged = (
                not self._ledger[i].entry.covered
                or self._ledger[i].entry.clocked
            )
            self._totals.shift(self._ledger[i].entry, True)

    # Takes the clocks and closed minutes of an accepted reading in: each
    # lease's age, its newest working set, and the minutes that misfit its
    # curves.
    def _take_clocks(mut self, load: NodeLoad, mut counters: LoadCounters):
        # The clocks as a map: sorted by lease, the last of a lease wins.
        var clocks = List[_Clock]()
        for i in range(len(load.lease_clocks)):
            var c = load.lease_clocks[i]
            var lo = 0
            var hi = len(clocks)
            while lo < hi:
                var mid = (lo + hi) // 2
                if clocks[mid].lease < c.lease:
                    lo = mid + 1
                else:
                    hi = mid
            if lo < len(clocks) and clocks[lo].lease == c.lease:
                clocks[lo] = _Clock(c.lease, c.started_mono_usec)
            else:
                clocks.insert(lo, _Clock(c.lease, c.started_mono_usec))
        var next = 0
        for i in range(len(self._ledger)):
            var lease = self._ledger[i].lease
            # Both lists are sorted by lease: walk the clocks alongside.
            while next < len(clocks) and clocks[next].lease < lease:
                next += 1
            var found = next < len(clocks) and clocks[next].lease == lease
            self._ledger[i].entry.clocked = found
            if found:
                var minutes = (
                    _sat_sub(load.mono_usec, clocks[next].started_mono_usec)
                    // _MINUTE_USEC
                )
                if minutes > UInt64(UInt32.MAX):
                    self._ledger[i].entry.age = UInt32.MAX
                else:
                    self._ledger[i].entry.age = UInt32(minutes)
            else:
                self._ledger[i].entry.age = 0
        for m in range(len(load.minutes)):
            var at = self._find(load.minutes[m].lease)
            if at >= 0:
                self._ledger[at].entry.observe(load.minutes[m], counters)

    def accept(
        mut self,
        var load: NodeLoad,
        now: FarmTime,
        capacity: Resources,
        raw_memory_bytes: UInt64,
        held: Bool,
        cfg: LoadConfig,
        mut counters: LoadCounters,
    ):
        """Takes a heartbeat's reading in, or drops it. `held` is whether the
        worker holds a lease of any kind now, the whole-machine leases the
        ledger does not charge included.

        The first reading of a session is a baseline and gives no window.
        After that a reading is accepted when `NodeLoad.busy_millicores_since`
        gives the window (`seq` above the last accepted one, neither the
        clock nor the counter back) and the figures are plausible: no more
        busy cores than the implausible factor (4) times the worker's, no more
        memory than that times its. The cores are judged against `capacity`
        and the memory against `raw_memory_bytes`, what the worker reported: a
        working set is measured on the whole machine, so the share admission
        books does not make a legitimate reading implausible. The window kept
        is the cores demanded. A dropped reading forgets the baseline too, so
        the worker is charged by prediction until two in a row are accepted.
        Each accepted reading is handed to the plausibility check
        (`plausible.mojo`), which can mark the signal, and then the worker is
        charged by prediction too.
        """
        var windowed = False
        var cores = UInt32(0)
        var demand = UInt32(0)
        if self._readings:
            var busy = load.busy_millicores_since(self._readings.value().last)
            if not busy:
                self._drop_readings(counters)
                return
            windowed = True
            cores = busy.value()
            demand = load.demand_millicores_since(
                self._readings.value().last, cores
            )
        var too_many_cores = (
            windowed
            and capacity.cpu_millis > 0
            and UInt64(cores)
            > _sat_mul(capacity.cpu_millis, _IMPLAUSIBLE_FACTOR)
        )
        var too_much_memory = (
            raw_memory_bytes > 0
            and load.memory_working_set_bytes
            > _sat_mul(raw_memory_bytes, _IMPLAUSIBLE_FACTOR)
        )
        if too_many_cores or too_much_memory:
            self._drop_readings(counters)
            return
        counters.readings_accepted += 1
        self._measured_once = True
        var mark = Mark.new(now, load.mono_usec, load.cpu_usage_usec)
        if not windowed:
            self._check.baseline(mark, held)
        else:
            self._check.window(mark, cores, capacity.cpu_millis, held, counters)
        var older = Optional[UInt32]()
        var older_busy = Optional[UInt32]()
        if self._readings:
            older = self._readings.value().window_newest
            older_busy = self._readings.value().busy_newest
        var covered = _sorted_set(load.covered)
        self._take_clocks(load, counters)
        self._readings = Optional[_Readings](
            _Readings(
                load^,
                now,
                Optional[UInt32](demand) if windowed else Optional[UInt32](),
                older,
                Optional[UInt32](cores) if windowed else Optional[UInt32](),
                older_busy,
            )
        )
        self._cover(covered, True)
        var measured = self.measured()
        if measured:
            counters.floor_windows += 1
            if self._totals.cpu_covered_at(0, cfg) > UInt64(measured.value()):
                counters.floor_binds += 1

    def _drop_readings(mut self, mut counters: LoadCounters):
        counters.readings_dropped += 1
        self.new_session()

    def measured(self) -> Optional[UInt32]:
        """Cores demanded, busy and waiting, in millicores: the larger of the
        last two windows, so a rise is believed at once and a fall after two
        windows. Empty before the first."""
        if not self._readings:
            return Optional[UInt32]()
        ref r = self._readings.value()
        if r.window_newest and r.window_older:
            return Optional[UInt32](
                max(r.window_newest.value(), r.window_older.value())
            )
        if r.window_newest:
            return r.window_newest
        return r.window_older

    def measured_newest(self) -> Optional[UInt32]:
        """Cores demanded, busy and waiting, in millicores, over the newest
        window alone: a fall is believed as soon as it is read, where
        `measured` holds the larger of the last two windows. Empty before the
        first window."""
        if not self._readings:
            return Optional[UInt32]()
        return self._readings.value().window_newest

    def measured_busy(self) -> Optional[UInt32]:
        """The cores busy, in millicores, over the window `measured` reads:
        the part of its demand a CPU ran, the rest being the busy cores times
        the share of the window in which some task waited for a CPU. Of two
        windows that demanded the same, the newest. Empty before the first
        window, as `measured` is. It is said, and decides nothing."""
        if not self._readings:
            return Optional[UInt32]()
        ref r = self._readings.value()
        var best = Optional[UInt32]()
        var best_demand = UInt32(0)
        # The older window first, so that on a tie the newest wins.
        if r.window_older and r.busy_older:
            best = r.busy_older
            best_demand = r.window_older.value()
        if r.window_newest and r.busy_newest:
            if not best or r.window_newest.value() >= best_demand:
                best = r.busy_newest
        return best

    def measured_before(self) -> Optional[UInt32]:
        """Cores demanded, in millicores, over the window before the newest,
        which ended at the reading before the newest, so it holds none of the
        CPU of a lease placed after it. `measured` when there is no such
        window yet."""
        if not self._readings:
            return Optional[UInt32]()
        if self._readings.value().window_older:
            return self._readings.value().window_older
        return self.measured()

    def measured_above_covered(self) -> Bool:
        """Whether the measured CPU, the whole host's, is above the covered
        leases' predicted sum (`M > P_c`, before the floor): the predictions
        are too low, or other work loads the host."""
        var m = self.measured()
        return Bool(m) and UInt64(m.value()) > self._totals.cpu_covered

    def same_key_millis(self, hash: UInt64) -> UInt64:
        """The predicted cores of the action leases, covered or not, whose key
        hash is `hash`. A hash of 0 (no key known) matches none."""
        if hash == 0:
            return 0
        var sum = UInt64(0)
        for i in range(len(self._ledger)):
            ref e = self._ledger[i].entry
            if not e.vm and e.cost.key_hash == hash:
                sum = _sat_add(sum, charge(e.cost).cpu_millis)
        return sum

    def uncovered_leases(self) -> UInt32:
        """How many action leases no reading has covered yet."""
        var n = 0
        for i in range(len(self._ledger)):
            ref e = self._ledger[i].entry
            if not e.vm and not e.covered:
                n += 1
        return _clamp_u32(n)

    # Whether the worker is charged by measurement: the newest reading has a
    # window, it is not older than `STALE_WINDOWS` windows at `now`, the
    # actions cgroup has no CPU limit and the plausibility check has not
    # marked the signal.
    def _is_fresh(self, now: FarmTime, cfg: LoadConfig) -> Bool:
        if not self._readings:
            return False
        ref r = self._readings.value()
        if (
            not r.window_newest
            or r.last.actions_cpu_limited
            or self._check.implausible()
        ):
            return False
        # The age is read on the scheduler's clock and carried over to the
        # agent's, so the one staleness rule is `NodeLoad.is_stale`.
        var age = now.saturating_duration_since(r.arrived) // 1000
        return not r.last.is_stale(
            cfg.window_usec(), _sat_add(r.last.mono_usec, age)
        )

    def fresh(self, now: FarmTime, cfg: LoadConfig) -> Bool:
        """Whether the worker is charged by measurement: it has a window, the
        newest reading is not older than `STALE_WINDOWS` windows at `now`, the
        actions cgroup has no CPU limit and the plausibility check has not
        marked the signal."""
        return self._is_fresh(now, cfg)

    def cpu_limited(self) -> Bool:
        """Whether the newest reading says the actions cgroup has a CPU
        limit."""
        return Bool(self._readings) and self._readings.value().last.actions_cpu_limited

    def working_set(self) -> Optional[UInt64]:
        """The newest reading's working set, if there is one."""
        if not self._readings:
            return Optional[UInt64]()
        return Optional[UInt64](
            self._readings.value().last.memory_working_set_bytes
        )

    # The working set that counts against memory, of the fresh reading.
    #
    # `memory.current` minus the inactive file pages still holds the hot
    # (active) file pages of leases that have ended, and the kernel reclaims
    # them only under pressure, which a node that admits nothing never feels.
    # Counted whole they could fill the node's memory on an idle node and
    # refuse every lease for good. So the active file pages count for at most
    # `LoadConfig.file_share_permille` of the node's memory
    # (`NodeLoad.admission_working_set`: anon and kernel memory in full plus a
    # bounded share of the file pages), and a node with no action lease counts
    # none of the working set: it is all residue, and an idle node admits
    # anything that fits it.
    def _working_set_counted(
        self, capacity: Resources, cfg: LoadConfig
    ) -> UInt64:
        if self._totals.actions == 0:
            return 0
        return self._readings.value().last.admission_working_set(
            capacity.memory_bytes, cfg.file_share_permille
        )

    def left(
        self, now: FarmTime, capacity: Resources, cfg: LoadConfig
    ) -> Left:
        """The left side of the predicate: what the worker is charged before
        the new lease.

        By measurement (a fresh signal):

            cpu = max(measured, max(before, f * sum p(covered)) + sum p(seen)) + sum p(unseen) + V_cpu
            mem = max(sum m(all), working_set + sum m(uncovered)) + V_mem

        A lease placed before the newest reading was taken in is seen by it:
        some of what it has used is in the measurement, so its cores are added
        to the window before the newest (`measured_before`), not to the
        measurement. Only the leases placed after that reading (unseen) are
        charged on top of the measurement.

        Without one, the fallback charges every lease its full predicted cost
        once, and the working set is not read. On a worker that never sent an
        accepted reading each action lease is charged at least
        `UNMEASURED_CPU_FLOOR_MILLIS`; a worker that has measured and gone
        stale is charged the estimates as they are.
        """
        ref t = self._totals
        if self._is_fresh(now, cfg):
            var m = self.measured()
            var b = self.measured_before()
            var measured = UInt64(m.value()) if m else UInt64(0)
            var before = UInt64(b.value()) if b else UInt64(0)
            var ws = self._working_set_counted(capacity, cfg)
            return Left(
                cpu=cpu_left(t, 0, measured, before, cfg),
                mem=mem_left(t, 0, ws),
                fallback=False,
                floor_cpu=0,
                measured=measured,
                before=before,
                working_set=ws,
            )
        if self._measured_once:
            return Left(
                cpu=_sat_add(t.cpu_all(), t.vm_cpu),
                mem=_sat_add(t.mem_all(), t.vm_mem),
                fallback=True,
                floor_cpu=0,
                measured=0,
                before=0,
                working_set=0,
            )
        var floor = min(UNMEASURED_CPU_FLOOR_MILLIS, capacity.cpu_millis)
        var floored = UInt64(0)
        for i in range(len(self._ledger)):
            ref e = self._ledger[i].entry
            if not e.vm:
                floored = _sat_add(
                    floored, max(charge(e.cost).cpu_millis, floor)
                )
        return Left(
            cpu=_sat_add(floored, t.vm_cpu),
            mem=_sat_add(t.mem_all(), t.vm_mem),
            fallback=True,
            floor_cpu=floor,
            measured=0,
            before=0,
            working_set=0,
        )

    def left_at(
        self,
        slot: Int,
        now: FarmTime,
        capacity: Resources,
        cfg: LoadConfig,
    ) -> Charge:
        """What the worker is charged `slot` minutes ahead (slot `H_PLUS`:
        from the horizon on), as cores in millicores and memory in bytes,
        before a new lease. A worker charged by prediction alone is charged
        the same at every slot."""
        return self.left_at_of(self.left(now, capacity, cfg), slot, cfg)

    def left_at_of(self, left: Left, slot: Int, cfg: LoadConfig) -> Charge:
        """What the worker is charged `slot` minutes ahead, as `left_at` gives
        it, where `left` is the worker's left side already read
        (`left(now, capacity, cfg)`)."""
        if left.fallback:
            return Charge(cpu_millis=left.cpu, memory_bytes=left.mem)
        return Charge(
            cpu_millis=cpu_left(
                self._totals, slot, left.measured, left.before, cfg
            ),
            memory_bytes=mem_left(
                self._totals, slot, left.working_set
            ),
        )

    def flat_memory_refusal(
        self, cost: LeaseCost, capacity: Resources, cfg: LoadConfig
    ) -> Optional[Refusal]:
        """The flat-memory guard for a lease of `cost` on this worker
        (`flat_memory_refusal` of horizon.mojo); a VM, which has no predicate, is held
        to it alone, with its booked memory as its cost."""
        return _flat_memory_refusal(self._totals, cost, capacity, cfg)

    def admits(
        self,
        cost: LeaseCost,
        profile: Optional[Profile],
        left: Left,
        capacity: Resources,
        now: FarmTime,
        cpu_judged: Bool,
        memory_judged: Bool,
        cfg: LoadConfig,
    ) -> Optional[Refusal]:
        """Whether a lease of `cost` (already clamped to the capacity) fits
        beside `left`: empty when it does, else why not.

        On a worker charged by measurement, when the new lease or a lease on
        the worker is charged over time, the lease must fit at every slot of
        the horizon (`refusal` of horizon.mojo); otherwise at the one flat figure.
        `profile` is how the new lease is charged over time, if it is. With
        `cpu_judged` no CPU inequality is tested, at one figure or at any
        slot; with `memory_judged` neither is the memory inequality, nor the
        flat-memory guard that follows. Otherwise the flat-memory guard
        (`flat_memory_refusal` of horizon.mojo), which every lease that adds memory
        passes on either path. Only actions come here: a whole-machine lease
        is not judged, and an action at the whole host's memory is placed on a
        worker with no lease, whose flat sum is empty, and its cost is clamped
        to the worker's memory.
        """
        if not left.fallback and (
            self._totals.has_timed()
            or (Bool(profile) and profile.value().timed())
        ):
            var over = _horizon_refusal(
                self._totals,
                cost,
                profile,
                left,
                capacity,
                cfg,
                cpu_judged,
                memory_judged,
            )
            if over:
                return over
        else:
            var new_cpu = left.charged_cpu(cost)
            var cpu_limit = cfg.cpu_limit(capacity)
            if not cpu_judged and _sat_add(left.cpu, new_cpu) > cpu_limit:
                var r = Refusal.of(RefusalKind.Cpu, left.cpu, new_cpu, cpu_limit)
                if left.fallback:
                    return Optional[Refusal](r.measured(Optional[UInt64]()))
                return Optional[Refusal](
                    r.measured(Optional[UInt64](left.measured))
                )
            var mem_limit = cfg.mem_limit(capacity)
            if (
                not memory_judged
                and _sat_add(left.mem, cost.memory_bytes) > mem_limit
            ):
                return Optional[Refusal](
                    Refusal.of(
                        RefusalKind.PredictedMemory,
                        left.mem,
                        cost.memory_bytes,
                        mem_limit,
                    )
                )
        var `guard` = self.flat_memory_refusal(cost, capacity, cfg)
        if Bool(`guard`) and not memory_judged:
            return `guard`
        var admitted = self.cold_admitted(now, cfg)
        var cap = cfg.cold_cap(capacity)
        if cost.cold and admitted >= cap:
            return Optional[Refusal](
                Refusal.of(
                    RefusalKind.ColdCap, UInt64(admitted), 1, UInt64(cap)
                )
            )
        return Optional[Refusal]()


def clamped(cost: LeaseCost, capacity: Resources) -> LeaseCost:
    """`cost` as charged on a worker of `capacity`: never more than the worker
    has, so a key that wants the whole node runs on an otherwise idle one."""
    var out = cost
    out.cpu_millis = min(cost.cpu_millis, capacity.cpu_millis)
    out.memory_bytes = min(cost.memory_bytes, capacity.memory_bytes)
    return out
