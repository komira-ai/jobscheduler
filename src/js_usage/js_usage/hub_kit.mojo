# =============================================================================
# hub_kit.mojo: what the tests of the hub share: a recording sink and some key
# sources that stand in for the measuring side and the owner of the runs, and the
# beats they build from plain values.
#
# Test support, part of the package for the reason `js_usage.testkit` is (a test
# file cannot export what the others import). The port of the helpers at the top of
# crates/js-usage/src/hub/tests.rs (`Fake`, `Keys`, `Forgetting`, `row`, `host`,
# `lease`, `hub_over`, `usage`, `load`, `read`, `done`, `anyone`, `send_held`, `send`,
# `send_result`, `quiet_beats`, `grace`) and of the `Recording` sink, `ended_row` and
# `reading` of crates/js-usage/src/hub/tests/history.rs.
#
# Differences from the Rust code:
# - A sink's state is behind an `ArcPointer` (`FakeState`); a test keeps a handle on
#   it (`FakeSink.state`) before it gives the sink to the hub.
# - `FakeSink` is both Rust's `Fake` and `Recording`: with `real_recorder` its readings
#   go through a `Recorder`. Its `fail_history` is what the Rust `panics` switch of
#   `Recording` becomes: a raised `UsageFault` (there is no panic to catch), and
#   `during_write` (rows queued through `log` while the first record is being
#   written) is what the Rust gate that held a write until released becomes (there
#   are no threads).
# - A minute of a load is a `Minute` of four numbers (Rust's tuple); the `holds`
#   closure is a `LeaseHolds` (`Anyone`, `Nobody`, `OnlyHostOneLeaseOne`).
# =============================================================================

from std.memory import ArcPointer

from js_state import Fake
from js_types import HostId, LeaseId

from ._ordered import OrderedMap
from .curves import ProfileCurves
from .history import AllocationId, EndedPage, EndedQuery, EndedRow
from .history_kit import bare
from .hub import HubLog, UsageHub
from .hub_types import (
    AcceptedResult,
    Beat,
    BeatLoad,
    Finish,
    GRACE_BEATS,
    LeaseHolds,
)
from .input import ClockIn, LoadIn, MinuteIn
from .key import BadKey, ProfileKey
from .minute import NodeMinute
from .profile_store import KeyProfile
from .recorder import Recorder
from .recorder_types import (
    DropReason,
    HostMinute,
    Limits,
    Observation,
    Observed,
)
from .sink import KeySource, RunEnd, SinkCounters, UsageFault, UsageSink
from .tail_sink import StoreTailSink
from .testkit import Wrapped, host, row

# The wall minute every test starts at, and the minute the hub is made at.
comptime T0: UInt64 = 16


def lease_of(n: UInt64) -> LeaseId:
    """The lease `1-n`."""
    return LeaseId.new(1, n)


@fieldwise_init
struct Seen(Copyable, Movable, Equatable):
    """A reading the sink was given: the host's name, the epoch and the
    sequence."""

    var host: String
    var epoch: UInt64
    var seq: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host == other.host
            and self.epoch == other.epoch
            and self.seq == other.seq
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct FakeState(Movable):
    """What a `FakeSink` records and the switches it answers from."""

    var observed: List[Seen]
    var ended: List[RunEnd]
    var closed: List[HostMinute]
    var flushes: Int
    var prunes: Int
    var fail: Bool
    var drop_with: Optional[DropReason]
    var tail: Optional[ArcPointer[StoreTailSink[Wrapped[Fake]]]]
    # The records of ended allocations written, in order.
    var history: List[EndedRow]
    # Refuses to write the record of this allocation.
    var refuse: Optional[AllocationId]
    # Fails every write of a record with this fault.
    var fail_history: Optional[UsageFault]
    # Whether a reading goes through a real `Recorder`, which `recorder` is.
    var real_recorder: Bool
    var recorder: Recorder
    # The rows queued through `log` while the next record is written, once.
    var during_write: List[EndedRow]
    var log: Optional[HubLog]

    def __init__(out self):
        """A sink state that records nothing yet and fails nothing."""
        self.observed = List[Seen]()
        self.ended = List[RunEnd]()
        self.closed = List[HostMinute]()
        self.flushes = 0
        self.prunes = 0
        self.fail = False
        self.drop_with = Optional[DropReason]()
        self.tail = Optional[ArcPointer[StoreTailSink[Wrapped[Fake]]]]()
        self.history = List[EndedRow]()
        self.refuse = Optional[AllocationId]()
        self.fail_history = Optional[UsageFault]()
        self.real_recorder = False
        self.recorder = Recorder()
        self.during_write = List[EndedRow]()
        self.log = Optional[HubLog]()


struct FakeSink(UsageSink, Copyable):
    """A sink that records what it is asked and answers from switches."""

    comptime Tail = StoreTailSink[Wrapped[Fake]]

    var _state: ArcPointer[FakeState]

    def __init__(out self):
        """A sink that records and fails nothing."""
        self._state = ArcPointer[FakeState](FakeState())

    def state(self) -> ArcPointer[FakeState]:
        """A handle on the sink's state."""
        return self._state.copy()

    def _down(self) raises UsageFault:
        if self._state[].fail:
            raise UsageFault("down")

    def observe(
        self,
        host: HostId,
        epoch: UInt64,
        load: LoadIn,
        limits: Limits,
        now_minute: UInt64,
    ) -> Observation:
        """Records the reading and answers from the switches."""
        ref st = self._state[]
        st.observed.append(Seen(String(host), epoch, load.seq))
        if st.real_recorder:
            return st.recorder.observe(host, epoch, load, limits, now_minute)
        if st.drop_with:
            return Observation(
                Observed.dropped(st.drop_with.value()), List[MinuteIn]()
            )
        return Observation(Observed.Accepted, load.minutes.copy())

    def run_ended(self, end: RunEnd, now_minute: UInt64) raises UsageFault:
        """Records the run, or fails when told to."""
        self._down()
        self._state[].ended.append(end.copy())

    def flush(self, now_minute: UInt64) raises UsageFault -> List[HostMinute]:
        """Counts the flush and hands out the minutes it holds, or fails."""
        ref st = self._state[]
        st.flushes += 1
        self._down()
        var out = st.closed.copy()
        st.closed = List[HostMinute]()
        return out^

    def prune(self, now_minute: UInt64) raises UsageFault:
        """Counts the prune, or fails when told to."""
        self._state[].prunes += 1
        self._down()

    def node_rows(
        self, host: HostId, start: UInt64, end: UInt64, limit: Int
    ) raises UsageFault -> List[NodeMinute]:
        """One row at `start`, or a failure."""
        self._down()
        var out = List[NodeMinute]()
        out.append(row(start))
        return out^

    def key_profile(
        self, key: ProfileKey
    ) raises UsageFault -> Optional[KeyProfile]:
        """Knows no key, or fails."""
        self._down()
        return Optional[KeyProfile]()

    def curves(self) -> Optional[ProfileCurves]:
        """Learns no curves."""
        return Optional[ProfileCurves]()

    def tail(self) -> Optional[ArcPointer[Self.Tail]]:
        """The tail sink it was given, if any."""
        return self._state[].tail.copy()

    def allocation_ended(self, row: EndedRow) raises UsageFault:
        """Keeps the record, unless told to refuse it or to fail."""
        ref st = self._state[]
        if st.fail_history:
            raise st.fail_history.value().copy()
        if st.refuse and st.refuse.value() == row.id:
            raise UsageFault("refused")
        if len(st.during_write) > 0 and st.log:
            var queued = st.during_write.copy()
            st.during_write = List[EndedRow]()
            for i in range(len(queued)):
                st.log.value().ended(queued[i])
        st.history.append(row.copy())

    def ended_rows(
        self, from_ms: UInt64, to_ms: UInt64, limit: Int
    ) raises UsageFault -> List[EndedRow]:
        """Holds no rows."""
        return List[EndedRow]()

    def ended_rows_after(
        self, query: EndedQuery
    ) raises UsageFault -> EndedPage:
        """An empty page."""
        return EndedPage.empty()

    def counters(self) -> SinkCounters:
        """Seven minutes deduplicated."""
        var out = SinkCounters()
        out.minutes_deduped = 7
        return out^


struct Keys(KeySource, Copyable):
    """A key source over a map of run ids."""

    var _keys: OrderedMap[String, ProfileKey]

    def __init__(out self):
        """A key source that knows no run."""
        self._keys = OrderedMap[String, ProfileKey]()

    def with_key(var self, run_id: String, key: ProfileKey) -> Self:
        """The source that also knows `key` for `run_id`."""
        _ = self._keys.insert(run_id.copy(), key.copy())
        return self^

    def key_of(self, run_id: String) -> Optional[ProfileKey]:
        """The key of the run, or empty."""
        return self._keys.get(run_id)


struct Forgetting(KeySource, Copyable):
    """A key source that names a run's key once and then forgets it, as a registry
    does when it evicts a finished run or forgets a lost host's runs."""

    var _key: ArcPointer[Optional[ProfileKey]]

    def __init__(out self, key: ProfileKey):
        """A source that answers `key` once."""
        self._key = ArcPointer[Optional[ProfileKey]](Optional[ProfileKey](key.copy()))

    def key_of(self, run_id: String) -> Optional[ProfileKey]:
        """The key the first time, then empty."""
        var out = self._key[].copy()
        self._key[] = Optional[ProfileKey]()
        return out^


struct Anyone(LeaseHolds, Copyable):
    """The server that holds every lease for every host."""

    def __init__(out self):
        """The server that holds everything."""
        pass

    def holds(self, lease: LeaseId, host: HostId) -> Bool:
        """Holds it."""
        return True


struct Nobody(LeaseHolds, Copyable):
    """The server that holds no lease."""

    def __init__(out self):
        """The server that holds nothing."""
        pass

    def holds(self, lease: LeaseId, host: HostId) -> Bool:
        """Holds nothing."""
        return False


struct OnlyHostOneLeaseOne(LeaseHolds, Copyable):
    """The server that holds the lease `1-1` for the host `h1` and nothing else."""

    def __init__(out self):
        """The server that holds one lease."""
        pass

    def holds(self, lease: LeaseId, host: HostId) -> Bool:
        """Whether it is lease `1-1` of host `h1`."""
        return lease == lease_of(1) and host.as_str() == "h1"


def hub_over[
    K: KeySource
](sink: FakeSink, var keys: K) -> UsageHub[FakeSink, K]:
    """The hub over `sink` with `keys`, made at wall minute `T0`."""
    return UsageHub(
        ArcPointer[FakeSink](sink.copy()),
        ArcPointer[K](keys^),
        Limits(threads=8, memory_bytes=UInt64(1) << 34),
        T0,
    )


@fieldwise_init
struct Minute(ImplicitlyCopyable, Copyable, Movable):
    """A lease minute of a load: the lease `1-lease`, the minute index, the mean
    cores in thousandths and the working set."""

    var lease: UInt64
    var minute: UInt16
    var mean: UInt32
    var ws: UInt64


def minutes(*items: Minute) -> List[Minute]:
    """The minutes of `items`."""
    var out = List[Minute]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def load(seq: UInt64, items: List[Minute]) -> LoadIn:
    """A load with these minutes, as a beat carries it."""
    var out = List[MinuteIn]()
    for i in range(len(items)):
        out.append(
            MinuteIn(
                lease=lease_of(items[i].lease),
                minute=items[i].minute,
                mean_cores_milli=items[i].mean,
                peak_window_milli=items[i].mean + 100,
                working_set_max_bytes=items[i].ws,
            )
        )
    return LoadIn(
        seq=seq,
        mono_usec=10,
        cpu_usage_usec=10,
        working_set_bytes=1,
        actions_cpu_limited=False,
        covered=List[LeaseId](),
        minutes=out^,
        clocks=List[ClockIn](),
    )


def whole(seq: UInt64, items: List[Minute]) -> BeatLoad:
    """A load that was read whole."""
    return BeatLoad.read(load(seq, items), 0)


def reading(seq: UInt64, n: UInt64, items: List[Minute]) -> BeatLoad:
    """A reading of a host that runs one core, with `items` (of lease `1-n`) as its
    minutes; the `seq`th."""
    var out = List[MinuteIn]()
    for i in range(len(items)):
        out.append(
            MinuteIn(
                lease=lease_of(n),
                minute=items[i].minute,
                mean_cores_milli=items[i].mean,
                peak_window_milli=items[i].mean,
                working_set_max_bytes=items[i].ws,
            )
        )
    var covered = List[LeaseId]()
    covered.append(lease_of(n))
    return BeatLoad.read(
        LoadIn(
            seq=seq,
            mono_usec=seq * 60_000_000,
            cpu_usage_usec=seq * 60_000_000,
            working_set_bytes=1,
            actions_cpu_limited=False,
            covered=covered^,
            minutes=out^,
            clocks=List[ClockIn](),
        ),
        0,
    )


def done(run: String, n: UInt64, finish: Finish) -> AcceptedResult:
    """An accepted result of `run` under the lease `1-n`."""
    return AcceptedResult(lease=lease_of(n), run_id=run.copy(), finish=finish)


def results(*items: AcceptedResult) -> List[AcceptedResult]:
    """The results of `items`."""
    var out = List[AcceptedResult]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def send_held[
    S: UsageSink, K: KeySource, H: LeaseHolds
](
    hub: UsageHub[S, K],
    name: String,
    var load: BeatLoad,
    var accepted: List[AcceptedResult],
    holds: H,
):
    """One beat of `name` at wall minute `T0`, with the leases `holds` says are
    held."""
    hub.on_beat(
        Beat(host=host(name), epoch=3, load=load^, results=accepted^),
        T0,
        holds,
    )


def send[
    S: UsageSink, K: KeySource
](
    hub: UsageHub[S, K],
    name: String,
    var load: BeatLoad,
    var accepted: List[AcceptedResult],
):
    """One beat of `name` with the server holding every lease."""
    send_held(hub, name, load^, accepted^, Anyone())


def send_result[
    S: UsageSink, K: KeySource
](hub: UsageHub[S, K], name: String, run: String, n: UInt64, finish: Finish):
    """One beat of `name` that carries only the result of `run` under the lease
    `1-n`."""
    send(hub, name, BeatLoad.absent(), results(done(run, n, finish)))


def quiet_beats[
    S: UsageSink, K: KeySource
](hub: UsageHub[S, K], name: String, n: Int):
    """Plain beats of `name`, `n` of them, with nothing in them."""
    for _ in range(n):
        send(hub, name, BeatLoad.absent(), List[AcceptedResult]())


def grace() -> Int:
    """The beats of grace a clean run waits out."""
    return Int(GRACE_BEATS)


def ended_row(n: UInt64, end: UInt64) -> EndedRow:
    """The row of the lease `1-n`, ending at `end`, with nothing measured."""
    var out = bare(end, String(lease_of(n)))
    out.host = Optional[HostId](host("a"))
    out.queued_ms = Optional[UInt64](0)
    out.run_ms = Optional[UInt64](10)
    return out^


def usage(fake: FakeSink, *pairs: String) raises BadKey -> UsageHub[FakeSink, Keys]:
    """The hub over `fake` with a key for each `(run id, key)` of `pairs`, given
    alternately."""
    var keys = Keys()
    for i in range(0, len(pairs), 2):
        keys = keys^.with_key(pairs[i], ProfileKey.parse(pairs[i + 1]))
    return hub_over(fake, keys^)
