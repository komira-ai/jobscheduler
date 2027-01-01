# =============================================================================
# testing_score_fake.mojo: a fake load model for scorer-level simulations:
# per-worker curves of the load without the new lease and of the new lease's
# charge, at the 32 slots of the predicate, and the predicate's own admission
# test over them. Time is the slot index (logical minutes).
#
# The port of crates/js-sched/tests/support_score_y_ag/mod.rs: `cpu_cap`,
# `Host`, `Fake`, `AtSlotZero`, `pick_with`, `pick` and `key_1_constant`.
#
# Differences from the Rust code:
# - A curve is a list of `SLOTS` values (`slots_of`, `flat_slots`) where Rust
#   gives a closure of the slot; `Host.cpu_load`, `cpu_new`, `mem_load`,
#   `mem_new` and `life` are setters (`set_cpu_load` and so on) that change the
#   host.
# - `Fake.new` is `Fake(cold)` followed by `Fake.add(name, host)` for each
#   host.
# - `AtSlotZero` holds a copy of the `Fake` where Rust holds a reference.
# - `pick` and `pick_with` raise where Rust's `expect("a candidate")` panics,
#   and `key_1_constant` raises where `expect("balance in range")` panics.
# =============================================================================

from std.testing import assert_true

from js_sched.load import Charge, SLOTS
from js_sched.ordered import OrderedMap
from js_sched.score import HostFacts, LeaseFacts, PredictedLoad, ScoreConfig
from js_sched.scorer import Scorer
from js_types.sched import LeaseId, WorkerId

comptime GIB: UInt64 = 1 << 30
# An 88-thread host in millicores.
comptime CORES_88: UInt64 = 88_000


def cpu_cap(capacity: UInt64) -> UInt64:
    """The predicate's cap: 110% of the CPU capacity."""
    return capacity * 110 // 100


def worker(name: String) -> WorkerId:
    """The worker `name`."""
    return WorkerId.new(name)


def flat_slots(value: UInt64) -> List[UInt64]:
    """`value` at every slot."""
    var out = List[UInt64]()
    for _ in range(SLOTS):
        out.append(value)
    return out^


def slots_of(*values: UInt64) -> List[UInt64]:
    """The first slots as given; the last given value holds at the slots
    after."""
    var out = List[UInt64]()
    for slot in range(SLOTS):
        out.append(values[min(slot, len(values) - 1)])
    return out^


def slots_until(first: UInt64, last_slot: Int, after: UInt64) -> List[UInt64]:
    """`first` at the slots 0 to `last_slot` and `after` at the rest."""
    var out = List[UInt64]()
    for slot in range(SLOTS):
        if slot <= last_slot:
            out.append(first)
        else:
            out.append(after)
    return out^


struct Host(Copyable, Movable):
    """What the fake knows of one worker."""

    var facts: HostFacts
    var load: List[Charge]
    var new: List[Charge]

    def __init__(out self, cpu: UInt64, memory: UInt64):
        """A worker of `cpu` millicores and `memory` bytes with no load and a
        free lease."""
        self.facts = HostFacts(
            cpu_capacity_millis=cpu,
            memory_capacity_bytes=memory,
            fit_minutes=1,
            fallback=False,
            measured_above_predicted=False,
            same_key_millis=0,
            new_key_millis=0,
            uncovered_leases=0,
            booked_with_lease=Charge.default(),
        )
        self.load = List[Charge]()
        self.new = List[Charge]()
        for _ in range(SLOTS):
            self.load.append(Charge.default())
            self.new.append(Charge.default())

    @staticmethod
    def empty(cpu: UInt64, memory: UInt64) -> Self:
        """A worker of `cpu` millicores and `memory` bytes with no load and a
        free lease."""
        return Self(cpu, memory)

    def set_cpu_load(mut self, values: List[UInt64]):
        """The CPU load without the new lease, by slot."""
        for slot in range(SLOTS):
            self.load[slot].cpu_millis = values[slot]

    def set_cpu_new(mut self, values: List[UInt64]):
        """The CPU the new lease is charged, by slot."""
        for slot in range(SLOTS):
            self.new[slot].cpu_millis = values[slot]

    def set_mem_load(mut self, values: List[UInt64]):
        """The memory load without the new lease, by slot."""
        for slot in range(SLOTS):
            self.load[slot].memory_bytes = values[slot]

    def set_mem_new(mut self, values: List[UInt64]):
        """The memory the new lease is charged, by slot."""
        for slot in range(SLOTS):
            self.new[slot].memory_bytes = values[slot]

    def set_life(mut self, minutes: UInt8):
        """The fit minutes `L` of the lease on this host."""
        self.facts.fit_minutes = minutes


struct Fake(PredictedLoad, Copyable, Movable):
    """The model: one lease and the hosts by worker."""

    var facts_lease: LeaseFacts
    var hosts: OrderedMap[WorkerId, Host]

    def __init__(out self, cold: Bool):
        """A fake of the lease 1-2, cold or warm, with no host."""
        self.facts_lease = LeaseFacts(lease=LeaseId.new(1, 2), cold=cold, retry=False)
        self.hosts = OrderedMap[WorkerId, Host]()

    def add(mut self, name: String, var host: Host):
        """Adds the worker `name`."""
        self.hosts.insert(worker(name), host^)

    def lease(self) -> LeaseFacts:
        """The lease being placed."""
        return self.facts_lease

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        """The load of `worker` at `slot` without the lease."""
        return self.hosts.value_ref(self.hosts.index_of(worker)).load[slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        """The lease's charge on `worker` at `slot`."""
        return self.hosts.value_ref(self.hosts.index_of(worker)).new[slot]

    def host(self, worker: WorkerId) -> HostFacts:
        """The scalars of `worker`."""
        return self.hosts.value_ref(self.hosts.index_of(worker)).facts

    def admits(self, name: String) -> Bool:
        """The predicate over the fake: the lease fits on `name` when, at every
        slot, the load plus the lease's charge is within 110% of the CPU
        capacity and within the memory capacity."""
        ref host = self.hosts.value_ref(self.hosts.index_of(worker(name)))
        var fits = True
        for slot in range(SLOTS):
            var l = host.load[slot]
            var n = host.new[slot]
            fits = fits and l.cpu_millis + n.cpu_millis <= cpu_cap(host.facts.cpu_capacity_millis)
            fits = fits and l.memory_bytes + n.memory_bytes <= host.facts.memory_capacity_bytes
        return fits

    def admitted(self, order: List[String]) -> List[WorkerId]:
        """The hosts that pass the predicate, in the given order."""
        var out = List[WorkerId]()
        for name in order:
            if self.admits(name):
                out.append(worker(name))
        return out^

    def least_loaded_now(self, candidates: List[WorkerId]) -> String:
        """The previous rule: the least loaded now (slot 0), the first by name
        on a tie. Empty for no candidate."""
        var best = -1
        for i in range(len(candidates)):
            if best < 0:
                best = i
                continue
            var a = self.load(candidates[i], 0).cpu_millis
            var b = self.load(candidates[best], 0).cpu_millis
            if a < b or (a == b and candidates[i] < candidates[best]):
                best = i
        var name = String()
        if best >= 0:
            name = candidates[best].as_str()
        return name^


struct AtSlotZero(PredictedLoad, Copyable, Movable):
    """The same model with every slot read as slot 0: scoring the lease at
    `tau = 0` only."""

    var fake: Fake

    def __init__(out self, var fake: Fake):
        """The model of `fake` read at slot 0."""
        self.fake = fake^

    def lease(self) -> LeaseFacts:
        """The lease being placed."""
        return self.fake.lease()

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        """The load of `worker` at slot 0."""
        return self.fake.load(worker, 0)

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        """The lease's charge on `worker` at slot 0."""
        return self.fake.charge(worker, 0)

    def host(self, worker: WorkerId) -> HostFacts:
        """The scalars of `worker`."""
        return self.fake.host(worker)


def pick_with[M: PredictedLoad](mut scorer: Scorer, model: M, candidates: List[WorkerId]) raises -> String:
    """The worker `scorer` chooses among `candidates`."""
    var chosen = scorer.choose(model, candidates)
    assert_true(Bool(chosen), "a candidate")
    return chosen.value().as_str()


def pick[M: PredictedLoad](model: M, candidates: List[WorkerId]) raises -> String:
    """The worker the default score chooses."""
    var scorer = Scorer.default()
    return pick_with(scorer, model, candidates)


def key_1_constant() raises -> Scorer:
    """A score whose slack tolerance is the whole capacity range, so key 1 is
    the constant 0."""
    var config = ScoreConfig.new(1, 1_000_000_000, 250_000)
    assert_true(Bool(config), "balance in range")
    return Scorer.new(config.value())
