# =============================================================================
# cordon.mojo: the cordon of a host: a host takes itself out of placement for
# a while without stopping its work, as an update of its agent needs.
#
# The port of crates/js-registry/src/registry/cordon.rs. A cordoned host is
# offered no new job; the work it has goes on. A cordon is a lease of its own:
# whoever sets it says how long it lasts, setting it again renews it, and it
# lifts by itself at the time it lapses. A cordon never shortens when it is set
# again; only an uncordon ends it early. The rules of who may renew, take over
# or lift are those of `js_types.cordon`. The functions here change the tables
# of one `_State`; `Registry` takes the lock around each.
#
# Differences from Rust:
#   - A `Duration` is `UInt64` nanoseconds, so a cordon's time left is a
#     `Cordon[UInt64]`.
#   - A `BTreeMap<HostId, Cordon<Duration>>` is an `OrderedMap`.
#   - `NotHeld` is raised as an error.
# =============================================================================

from js_types import CordonHolder, HostId, Timestamp
from js_types.cordon import Asker, Cordon, cordon as decide_cordon, uncordon as decide_uncordon

from .config import PoolConfig
from .host_view import HostView
from .ordered import OrderedMap
from .record import Record
from .state import _State
from .view import view_of


struct NotHeld(Copyable, Movable, Equatable, Writable):
    """The registry does not hold the host: it never said hello since the
    registry started, and it holds no taint and no cordon that a restart put
    back."""

    def __init__(out self):
        """The error."""
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's sentence."""
        writer.write("the registry does not hold the host")


@fieldwise_init
struct OwnHost(Copyable, Movable, Equatable):
    """One host as it is read about itself: what the update hook of its agent
    waits on."""

    # The host as the listing shows it.
    var host: HostView
    # When the cordon lapses, when the host is cordoned.
    var cordon_until: Optional[Timestamp]
    # Who holds the cordon, when the host is cordoned and the cordon names a
    # holder.
    var cordon_holder: Optional[CordonHolder]
    # When the current session began (the time of its hello); none for a host
    # that has not said hello since the registry started.
    var session_started: Optional[Timestamp]
    # The `runtime` the host reported at its last hello, when it reported one.
    var runtime: Optional[String]
    # The time the registry read these at.
    var now: Timestamp

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host == other.host
            and _same(self.cordon_until, other.cordon_until)
            and _same(self.cordon_holder, other.cordon_holder)
            and _same(self.session_started, other.session_started)
            and _same(self.runtime, other.runtime)
            and self.now == other.now
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same[T: Copyable & Equatable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both optionals are empty, or both hold equal values."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()


@fieldwise_init
struct Cordoned(Copyable, Movable):
    """What a cordon request did."""

    # The host as it is now.
    var host: OwnHost
    # Whether this call placed the cordon, as opposed to renewing one the host
    # had.
    var placed: Bool
    # Whether the cordon in force is another holder's and was left as it was.
    var held_by_other: Bool


@fieldwise_init
struct Uncordoned(Copyable, Movable):
    """What a lift did."""

    # The host as it is now.
    var host: OwnHost
    # Whether a cordon was in force and this call ended it.
    var lifted: Bool
    # Whether the cordon in force is another holder's and was left as it was.
    var held_by_other: Bool


def own_host_of(pools: List[PoolConfig], id: HostId, record: Record, now: Timestamp) -> OwnHost:
    """The host `id` as it is read about itself at `now`."""
    var until = Optional[Timestamp]()
    if Bool(record.cordon) and record.cordon.value() > now:
        until = record.cordon
    return OwnHost(
        host=view_of(pools, id, record, now),
        cordon_until=until,
        cordon_holder=record.cordon_holder_at(now),
        session_started=record.hello_at,
        runtime=record.runtime.copy(),
        now=now,
    )


def place_cordon(
    pools: List[PoolConfig], mut state: _State, host: HostId, lease: UInt64, by: Asker, now: Timestamp
) raises NotHeld -> Cordoned:
    """Cordons `host` until `lease` nanoseconds after `now`, by the rule of
    `js_types.cordon.cordon` for the asker `by`."""
    var at = state.records.find(host)
    if at < 0:
        raise NotHeld()
    ref record = state.records.items[at]
    var held = record.cordon_at(now)
    var done = decide_cordon[UInt64](held, lease, by)
    record.set_cordon(Optional[Cordon[UInt64]](done.cordon.copy()), now)
    var own = own_host_of(pools, host, record, now)
    return Cordoned(host=own^, placed=not done.already, held_by_other=done.held_by_other)


def lift_cordon(
    pools: List[PoolConfig], mut state: _State, host: HostId, holder: Optional[CordonHolder], now: Timestamp
) raises NotHeld -> Uncordoned:
    """Ends the cordon of `host`, if it has one, by the rule of
    `js_types.cordon.uncordon`: a lift that names a holder ends only that
    holder's cordon; one that names none ends any."""
    var at = state.records.find(host)
    if at < 0:
        raise NotHeld()
    ref record = state.records.items[at]
    var held = record.cordon_at(now)
    var done = decide_uncordon[UInt64](held, holder)
    if not done.held_by_other:
        record.set_cordon(Optional[Cordon[UInt64]](), now)
    var own = own_host_of(pools, host, record, now)
    return Uncordoned(host=own^, lifted=done.lifted, held_by_other=done.held_by_other)


def set_cordon_of(
    pools: List[PoolConfig],
    mut state: _State,
    host: HostId,
    cordon: Optional[Cordon[UInt64]],
    now: Timestamp,
) raises NotHeld -> OwnHost:
    """Sets the cordon of `host` exactly to `cordon`, which a store decided:
    it lapses its `until` after `now` and is held by its holder; none clears
    it."""
    var at = state.records.find(host)
    if at < 0:
        raise NotHeld()
    ref record = state.records.items[at]
    record.set_cordon(cordon, now)
    return own_host_of(pools, host, record, now)


def mirror_cordons_of(mut state: _State, cordons: OrderedMap[HostId, Cordon[UInt64]], now: Timestamp):
    """Sets the cordon of every host held to the entry `cordons` has for it,
    and clears the cordon of a host it has none for; a host in `cordons` that
    the registry does not hold is ignored."""
    for i in range(len(state.records.ids)):
        var named = cordons.get(state.records.ids[i])
        state.records.items[i].set_cordon(named, now)


def cordons_of(state: _State, now: Timestamp) -> OrderedMap[HostId, Cordon[UInt64]]:
    """Every cordon in force, by host, with the time it has left and its
    holder."""
    var out = OrderedMap[HostId, Cordon[UInt64]]()
    for i in range(len(state.records.ids)):
        var held = state.records.items[i].cordon_at(now)
        if held:
            out.insert(state.records.ids[i].copy(), held.value().copy())
    return out^


def own_host_in(pools: List[PoolConfig], state: _State, host: HostId, now: Timestamp) -> Optional[OwnHost]:
    """`host` as it is read about itself, or none for a host the registry does
    not hold."""
    var at = state.records.find(host)
    if at < 0:
        return Optional[OwnHost]()
    return Optional[OwnHost](own_host_of(pools, host, state.records.items[at], now))
