# =============================================================================
# record.mojo: what the registry keeps of one host.
#
# The port of crates/js-registry/src/registry/record.rs, with `Leaving` of
# crates/js-registry/src/registry/marks.rs (a record holds one, so it is here
# and `marks` need not be imported by it).
#
# Differences from Rust:
#   - A `Duration` is `UInt64` nanoseconds: `cordon_at` answers the time a
#     cordon has left as a `Cordon[UInt64]` of nanoseconds, `set_cordon` takes
#     one, and a millisecond count saturates where it is turned into
#     nanoseconds.
#   - A `BTreeSet<String>` is a sorted `List[String]`; `held` and
#     `providers_down` are kept sorted and free of duplicates.
#   - Every field is public: the registry's modules read and write them.
# =============================================================================

from js_types import CordonHolder, HostMark, HostState, Shape, TextMap, Timestamp
from js_types.cordon import Cordon
from js_wire import Phase, Taint

from .credential import Binding
from .load import LoadKept
from .session import SessionDigest

comptime _DRAINING: UInt8 = 0
comptime _RELEASING: UInt8 = 1


def ms_to_ns(ms: UInt64) -> UInt64:
    """`ms` milliseconds as nanoseconds, stopping at `UInt64.MAX`."""
    if ms > UInt64.MAX // 1_000_000:
        return UInt64.MAX
    return ms * 1_000_000


@fieldwise_init
struct Leaving(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How the registry is setting a host aside: it holds no run and takes no
    new job (`Draining`), or it is being given back (`Releasing`)."""

    var _v: UInt8

    # Held no run, takes no new job.
    comptime Draining = Leaving(_v=_DRAINING)
    # Being given back; nothing clears it but the host's removal.
    comptime Releasing = Leaving(_v=_RELEASING)

    def mark(self) -> HostMark:
        """The mark the host listing shows for it."""
        if self._v == _DRAINING:
            return HostMark.Draining
        return HostMark.Releasing

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct Record(Copyable, Movable):
    """The registry's record of one host: its pool, binding, session, phase,
    what it last said and when, what it holds, its taint, cordon and load."""

    # The index of the pool the host joined; none for a host put back that has
    # not said hello (the first pool is meant).
    var pool: Optional[Int]
    # What the host id is bound to.
    var binding: Optional[Binding]
    # The session's epoch; 0 before a hello.
    var epoch: UInt64
    # The digest of the session secret; none before a hello.
    var session: Optional[SessionDigest]
    # The phase the host last announced.
    var phase: Phase
    # When the host last said hello or heartbeat; none for a host put back that
    # has not.
    var heard: Optional[Timestamp]
    # When a host put back was seated, from which its silence counts.
    var seated: Optional[Timestamp]
    # The agent's version text.
    var agent_version: Optional[String]
    # The host's swap size, in bytes.
    var swap_bytes: Optional[UInt64]
    # When the agent program started, in seconds since the epoch.
    var agent_start_secs: Optional[UInt64]
    # The labels the host announced.
    var labels: TextMap
    # The run ids the host holds, sorted.
    var held: List[String]
    # How many heartbeats the session has had.
    var beats: UInt64
    # The highest `seq` a heartbeat of the session carried.
    var last_seq: Optional[UInt64]
    # The taint the registry holds.
    var taint: Optional[Taint]
    # When the cordon lapses.
    var cordon: Optional[Timestamp]
    # Who holds the cordon.
    var cordon_holder: Optional[CordonHolder]
    # When the session's hello was taken.
    var hello_at: Optional[Timestamp]
    # The host's `runtime` capability.
    var runtime: Optional[String]
    # How the host is being set aside.
    var leaving: Optional[Leaving]
    # The shape the host claimed.
    var claim: Optional[Shape]
    # What it reported of its load.
    var load: LoadKept
    # The agent process that said hello.
    var agent_process: Optional[String]
    # The mount providers the agent found gone, sorted.
    var providers_down: List[String]

    @staticmethod
    def awaiting(var binding: Optional[Binding], seated: Timestamp) -> Self:
        """The record of a host put back after a restart: it has said no
        hello, it is seated at `seated`, and the taint and the cordon of its
        `binding` are lifted out of it into the record."""
        var taint = Optional[Taint]()
        var cordon = Optional[Timestamp]()
        var bare = Optional[Binding]()
        if binding:
            taint = binding.value().taint()
            var until = binding.value().cordon_until_ms()
            if until:
                cordon = Optional[Timestamp](Timestamp.from_millis(until.value()))
            bare = Optional[Binding](binding.take().with_taint(Optional[Taint]()).with_cordon(Optional[UInt64]()))
        return Self(
            pool=Optional[Int](),
            binding=bare^,
            epoch=0,
            session=Optional[SessionDigest](),
            phase=Phase.Quarantined,
            heard=Optional[Timestamp](),
            seated=Optional[Timestamp](seated),
            agent_version=Optional[String](),
            swap_bytes=Optional[UInt64](),
            agent_start_secs=Optional[UInt64](),
            labels=TextMap(),
            held=List[String](),
            beats=0,
            last_seq=Optional[UInt64](),
            taint=taint^,
            cordon=cordon,
            cordon_holder=Optional[CordonHolder](),
            hello_at=Optional[Timestamp](),
            runtime=Optional[String](),
            leaving=Optional[Leaving](),
            claim=Optional[Shape](),
            load=LoadKept(),
            agent_process=Optional[String](),
            providers_down=List[String](),
        )

    def quiet(self) -> Bool:
        """Whether the host holds no run."""
        return len(self.held) == 0

    def cordoned(self, now: Timestamp) -> Bool:
        """Whether a cordon is in force at `now`."""
        return Bool(self.cordon) and self.cordon.value() > now

    def cordon_at(self, now: Timestamp) -> Optional[Cordon[UInt64]]:
        """The cordon in force at `now`, with the time it has left in
        nanoseconds and its holder."""
        if not self.cordon or not (self.cordon.value() > now):
            return Optional[Cordon[UInt64]]()
        var left = self.cordon.value().millis() - now.millis()
        return Optional[Cordon[UInt64]](Cordon[UInt64](until=ms_to_ns(left), holder=self.cordon_holder.copy()))

    def cordon_holder_at(self, now: Timestamp) -> Optional[CordonHolder]:
        """The holder of the cordon in force at `now`."""
        var held = self.cordon_at(now)
        if not held:
            return Optional[CordonHolder]()
        return held.value().holder.copy()

    def set_cordon(mut self, cordon: Optional[Cordon[UInt64]], now: Timestamp):
        """Sets the cordon to lapse after the time `cordon` has left, with its
        holder, or clears it."""
        if cordon:
            self.cordon = Optional[Timestamp](now.plus(cordon.value().until))
            self.cordon_holder = cordon.value().holder.copy()
        else:
            self.cordon = Optional[Timestamp]()
            self.cordon_holder = Optional[CordonHolder]()

    def state(self, now: Timestamp, grace_ms: UInt64) -> HostState:
        """Where the session stands at `now`: awaiting before any word, live
        within `grace_ms` of the last, lost after."""
        if not self.heard:
            return HostState.Awaiting
        var silent = UInt64(0)
        if now.millis() > self.heard.value().millis():
            silent = now.millis() - self.heard.value().millis()
        if silent > grace_ms:
            return HostState.Lost
        return HostState.Live

    def _since(self, now: Timestamp) -> UInt64:
        """When the host's silence counts from: its last word, else its
        seating, else now, in milliseconds."""
        if self.heard:
            return self.heard.value().millis()
        if self.seated:
            return self.seated.value().millis()
        return now.millis()

    def silent_since(self, now: Timestamp, grace_ms: UInt64) -> Optional[Timestamp]:
        """When the host's silence passed the grace, once it has: its last word
        (or seating) plus `grace_ms`."""
        var since = self._since(now)
        var silent = UInt64(0)
        if now.millis() > since:
            silent = now.millis() - since
        if silent > grace_ms:
            var end = UInt64.MAX
            if grace_ms <= UInt64.MAX - since:
                end = since + grace_ms
            return Optional[Timestamp](Timestamp.from_millis(end))
        return Optional[Timestamp]()

    def out_of_retention(self, now: Timestamp, grace_ms: UInt64, retention_ms: UInt64) -> Bool:
        """Whether the host has been silent past the grace and the retention,
        counted from its last word (or its seating), and is neither tainted nor
        cordoned: the registry forgets such a host. A host with neither a last
        word nor a seating is never silent."""
        var kept_for = UInt64.MAX
        if retention_ms <= UInt64.MAX - grace_ms:
            kept_for = grace_ms + retention_ms
        if not self.heard and not self.seated:
            return False
        var since = self._since(now)
        var silent = UInt64(0)
        if now.millis() > since:
            silent = now.millis() - since
        return silent > kept_for and not self.taint and not self.cordoned(now)
