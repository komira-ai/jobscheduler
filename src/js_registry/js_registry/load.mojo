# =============================================================================
# load.mojo: what the registry keeps of a host's load readings.
#
# The port of crates/js-registry/src/load.rs: `node_load` (a heartbeat's load in
# the scheduler's own form), `LoadSeconds` (the per-second series of a host) and
# `LoadKept` (Rust's `load::Kept`: what a record keeps of the readings of one
# session, and which it takes only when they are newer).
#
# Differences from Rust:
#   - The Rust `Kept` is `LoadKept`, so that it is not taken for the admission's
#     `Kept` (`_PriorHello` in `admit`).
#   - `LoadKept.take` answers a copy of the reading it keeps, where Rust
#     answers a reference to it.
#   - `BadLease` is raised as an error.
# =============================================================================

from js_types.sched import LeaseId
from js_types.sched.usage import LeaseClock, LeaseMinute, NodeLoad
from js_wire import NodeLoad as WireLoad, lease_parts


struct BadLease(Copyable, Movable, Equatable, Writable):
    """A load names a lease that is not of the form `term-seq`."""

    def __init__(out self):
        """The error."""
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's sentence."""
        writer.write("the load names a lease that is not of the form term-seq")


def _lease(text: String) raises BadLease -> LeaseId:
    var parts = lease_parts(text)
    if not parts:
        raise BadLease()
    return LeaseId.new(parts.value().term, parts.value().seq)


def node_load(wire: WireLoad) raises BadLease -> NodeLoad:
    """The load of a heartbeat in the scheduler's form: the counters as they
    are, the host's CPU and memory as the wire's `node_cpu_usec` and
    `node_memory_bytes` read them, and each lease named by its id. Refused
    when a lease id is not of the form `term-seq`."""
    var memory = wire.node_memory_bytes()
    var covered = List[LeaseId]()
    for id in wire.covered:
        covered.append(_lease(id))
    var clocks = List[LeaseClock]()
    for clock in wire.clocks:
        clocks.append(LeaseClock(lease=_lease(clock.lease_id), started_mono_usec=clock.started_mono_usec))
    var minutes = List[LeaseMinute]()
    for minute in wire.minutes:
        minutes.append(
            LeaseMinute(
                lease=_lease(minute.lease_id),
                minute=UInt32(minute.minute),
                cpu_mean_millis=minute.cpu_mean_millis,
                cpu_peak_window_millis=minute.cpu_peak_window_millis,
                ws_max_bytes=minute.ws_max_bytes,
            )
        )
    var swap = UInt64(0)
    if wire.host_swap_used_bytes:
        swap = wire.host_swap_used_bytes.value()
    var pressure = UInt64(0)
    if wire.host_cpu_pressure_some_usec:
        pressure = wire.host_cpu_pressure_some_usec.value()
    return NodeLoad(
        seq=wire.seq,
        mono_usec=wire.mono_usec,
        cpu_usage_usec=wire.node_cpu_usec(),
        memory_working_set_bytes=memory[0],
        memory_active_file_bytes=memory[1],
        host_swap_used_bytes=swap,
        jobs_memory_bytes=wire.jobs_memory_bytes,
        nonjob_memory_bytes=wire.nonjob_memory_bytes,
        covered=covered^,
        actions_cpu_limited=wire.actions_cpu_limited,
        cpu_throttled_usec=0,
        cpu_pressure_some_total_usec=pressure,
        lease_clocks=clocks^,
        minutes=minutes^,
    )


struct LoadSeconds(Copyable, Movable, Equatable):
    """The per-second series a host reported: the busy CPU of each interval
    between two samples, in thousandths of a core, and the share of it in which
    some task waited for a CPU, in thousandths; oldest first."""

    # Busy CPU of the whole host over each interval, in thousandths of a core.
    var cpu_millis: List[UInt32]
    # The share of each interval in which some task waited for a CPU, in
    # thousandths.
    var cpu_pressure_some_permille: List[UInt16]

    def __init__(out self):
        """The empty series."""
        self.cpu_millis = List[UInt32]()
        self.cpu_pressure_some_permille = List[UInt16]()

    def __init__(out self, *, var cpu_millis: List[UInt32], var cpu_pressure_some_permille: List[UInt16]):
        """The series of the two lists."""
        self.cpu_millis = cpu_millis^
        self.cpu_pressure_some_permille = cpu_pressure_some_permille^

    def __eq__(self, other: Self) -> Bool:
        if len(self.cpu_millis) != len(other.cpu_millis):
            return False
        if len(self.cpu_pressure_some_permille) != len(other.cpu_pressure_some_permille):
            return False
        for i in range(len(self.cpu_millis)):
            if self.cpu_millis[i] != other.cpu_millis[i]:
                return False
        for i in range(len(self.cpu_pressure_some_permille)):
            if self.cpu_pressure_some_permille[i] != other.cpu_pressure_some_permille[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct LoadKept(Copyable, Movable):
    """What a record keeps of the load a host reported in its session: the
    latest reading in the scheduler's form, its per-second series, and the
    figures beside it. A reading is taken only when its `seq` is above every
    one seen before."""

    # The latest reading that passed the checks.
    var latest: Optional[NodeLoad]
    # The per-second series of that reading.
    var seconds: LoadSeconds
    # How many times the kernel's OOM killer ran for the actions group.
    var actions_oom_events: Optional[UInt64]
    # The host's swap in use, in bytes.
    var host_swap_used_bytes: Optional[UInt64]
    # The agent's own resident memory, in bytes.
    var agent_rss_bytes: Optional[UInt64]
    # The highest `seq` taken or refused so far.
    var seen: Optional[UInt64]

    def __init__(out self):
        """Nothing kept, nothing seen."""
        self.latest = Optional[NodeLoad]()
        self.seconds = LoadSeconds()
        self.actions_oom_events = Optional[UInt64]()
        self.host_swap_used_bytes = Optional[UInt64]()
        self.agent_rss_bytes = Optional[UInt64]()
        self.seen = Optional[UInt64]()

    def _clear(mut self):
        self.latest = Optional[NodeLoad]()
        self.seconds = LoadSeconds()
        self.actions_oom_events = Optional[UInt64]()
        self.host_swap_used_bytes = Optional[UInt64]()
        self.agent_rss_bytes = Optional[UInt64]()

    def take(mut self, wire: Optional[WireLoad]) -> Optional[NodeLoad]:
        """Takes the load of a heartbeat and answers the reading kept. A beat
        with no load clears what was kept (what was seen stays); a load whose
        `seq` is not above the highest seen changes nothing and answers none; a
        newer one is vetted (its records are clipped and its lists bounded) and
        converted, and when either fails the host is left with none."""
        if not wire:
            self._clear()
            return Optional[NodeLoad]()
        ref load = wire.value()
        if Bool(self.seen) and load.seq <= self.seen.value():
            return Optional[NodeLoad]()
        self.seen = Optional[UInt64](load.seq)
        var vetted = load.copy()
        var vet_ok = True
        try:
            vetted.vet()
        except:
            vet_ok = False
        if not vet_ok:
            self._clear()
            return Optional[NodeLoad]()
        var converted = Optional[NodeLoad]()
        try:
            converted = Optional[NodeLoad](node_load(vetted))
        except:
            converted = Optional[NodeLoad]()
        if not converted:
            self._clear()
            return Optional[NodeLoad]()
        self.latest = converted^
        self.seconds = LoadSeconds(
            cpu_millis=vetted.second_cpu_millis.copy(),
            cpu_pressure_some_permille=vetted.second_cpu_pressure_some_permille.copy(),
        )
        self.actions_oom_events = vetted.actions_oom_events
        self.host_swap_used_bytes = vetted.host_swap_used_bytes
        self.agent_rss_bytes = vetted.agent_rss_bytes
        return self.latest.copy()
