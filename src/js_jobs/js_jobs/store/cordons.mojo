# =============================================================================
# cordons.mojo: the cordon table (`cordon/<host>`): a host taken out of job
# placement.
#
# The port of crates/js-jobs/src/store/cordons.rs. The row is written with a
# time to live, so it lapses when the cordon does, and holds the cordon's
# holder when the request that placed it named one. Every placement's
# transaction checks the row absent, so a host a cordon is in force on is
# placed on by no server that shares the store. `cordon_host` and
# `uncordon_host` decide by the rule of `js_types.cordon` on the row as they
# read it, and commit at the version they read, so two requests that race
# commit one and the other is a `CordonConflict`, which writes nothing.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over a `_Core` (the job store
#     forwards to it). `read_cordon`, `cordon_in`, `cordon_cond` and
#     `commit_cordon` are private (leading underscore).
#   - A `Duration` is a `UInt64` count of nanoseconds (`lease_ns`, a
#     cordon's `until`); the longest time, Rust's `Duration::MAX`, is
#     `UInt64.MAX`. `Cordon<Duration>` is `Cordon[UInt64]`.
#   - `BTreeMap<HostId, Cordon>` is an `OrderedMap[HostId, Cordon[UInt64]]`.
#   - `cordons` strips the prefix `cordon/` repeatedly, as Rust's
#     `trim_start_matches` does, so the key `cordon/cordon/x` names host `x`.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn, Version, Versioned
from js_types import CordonHolder, HostId
from js_types.cordon import Asker, Cordon
from js_types.cordon import cordon as decide_cordon
from js_types.cordon import uncordon as decide_uncordon

from .._ordered import OrderedMap
from ..codec.error import DecodeError
from ..codec.host_fields import decode_cordon, encode_cordon
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import CORDON, CORDONS_RESTORED
from ..keys import cordon as cordon_key
from ._io import get_row, now, scan_prefix, write
from .core import _Core


@fieldwise_init
struct CordonWrite(Copyable, Equatable, Movable):
    """What `cordon_host` did."""

    # The cordon in force after the call, with the time it has left by the
    # store's clock.
    var cordon: Cordon[UInt64]
    # Whether a cordon was already in force.
    var already: Bool
    # Whether the cordon in force is another holder's and was left as it was:
    # nothing was written.
    var held_by_other: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cordon == other.cordon
            and self.already == other.already
            and self.held_by_other == other.held_by_other
        )


@fieldwise_init
struct UncordonWrite(Copyable, Equatable, Movable):
    """What `uncordon_host` did."""

    # Whether a cordon was in force and the call lifted it.
    var lifted: Bool
    # Whether a cordon is in force that another holder holds, so the call left
    # it.
    var held_by_other: Bool
    # The cordon in force after the call, with the time it has left; nothing
    # when there is none.
    var cordon: Optional[Cordon[UInt64]]

    def __eq__(self, other: Self) -> Bool:
        var same = False
        if self.cordon is not None and other.cordon is not None:
            same = self.cordon.value() == other.cordon.value()
        else:
            same = not self.cordon and not other.cordon
        return (
            self.lifted == other.lifted
            and self.held_by_other == other.held_by_other
            and same
        )


@fieldwise_init
struct _CordonRead(Copyable, Movable):
    """A cordon row as read: the cordon with the time it has left, and the
    version to commit against."""

    var cordon: Cordon[UInt64]
    var version: Version


def _cordon_in(
    key: String, row: Versioned, at: StoreTime
) raises JobStoreError -> Cordon[UInt64]:
    """The cordon the live row `row` of `key` holds, with the time it has left
    at `at`."""
    var holder = Optional[CordonHolder]()
    try:
        holder = decode_cordon(row.value)
    except why:
        raise JobStoreError.row(key, why)
    # A cordon row is always put with a time to live; tag 0 stands for the
    # expiry, which is not a field of the row.
    if not row.expires_at:
        raise JobStoreError.row(key, DecodeError.missing(0))
    return Cordon[UInt64](
        until=row.expires_at.value().since(at), holder=holder^
    )


def _read_cordon[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> Optional[_CordonRead]:
    """The cordon row of `host` as it stands: the cordon with the time it has
    left, and the version to commit against; nothing when there is no live row.
    The store's clock is read before the row."""
    var key = cordon_key(host)
    var at = now(core)
    var row = get_row(core, key)
    if not row:
        return Optional[_CordonRead]()
    return Optional[_CordonRead](
        _CordonRead(
            cordon=_cordon_in(key, row.value(), at), version=row.value().version
        )
    )


def _cordon_cond(seen: Optional[_CordonRead]) -> Cond:
    """The condition a write of the cordon row of `host` carries, given what
    was seen."""
    if seen:
        return Cond.version(seen.value().version)
    return Cond.absent()


def _held_of(seen: Optional[_CordonRead]) -> Optional[Cordon[UInt64]]:
    """The cordon of a read, if any."""
    if seen:
        return Optional[Cordon[UInt64]](seen.value().cordon.copy())
    return Optional[Cordon[UInt64]]()


def _commit_cordon[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, var txn: Txn) raises JobStoreError:
    """Commits `txn`, a write of the cordon row of `host` at the version read:
    a conflict is `CordonConflict`."""
    var outcome = write(core, txn^)
    if outcome.is_err():
        raise JobStoreError.cordon_conflict(host)


def cordon_host[
    S: Store, I: IdSource
](
    core: _Core[S, I], host: HostId, lease_ns: UInt64, by: Asker
) raises JobStoreError -> CordonWrite:
    """Cordons `host` for `lease_ns` from the store's time now, as `by` asks,
    by the rule of `js_types.cordon`: with no cordon in force it places one
    held by the holder `by` names; a request that names none, and the holder's
    own, extend the cordon in force and never shorten it; a take-over makes it
    the asker's; any other holder's request leaves it as it is and writes
    nothing (`held_by_other`). The row is put with the time left as its time to
    live, at its absence or at the version read. Raises `CordonConflict` when
    the row changed before the commit (nothing is written), `Corrupt` or
    `UnknownRow` when the row cannot be read or is live with no expiry,
    `Store`."""
    var read = _read_cordon(core, host)
    var decided = decide_cordon[UInt64](_held_of(read), lease_ns, by)
    var result = CordonWrite(
        cordon=decided.cordon.copy(),
        already=decided.already,
        held_by_other=decided.held_by_other,
    )
    if result.held_by_other:
        return result^
    var txn = Txn().put_ttl(
        cordon_key(host),
        encode_cordon(result.cordon.holder.copy()),
        result.cordon.until,
        _cordon_cond(read),
    )
    _commit_cordon(core, host, txn^)
    return result^


def uncordon_host[
    S: Store, I: IdSource
](
    core: _Core[S, I], host: HostId, holder: Optional[CordonHolder]
) raises JobStoreError -> UncordonWrite:
    """Lifts the cordon of `host` as `holder` asks: with a holder, only that
    holder's cordon is lifted and another's is left (`held_by_other`); with
    none, any cordon is. The row is deleted at the version read. Nothing is
    written when no cordon is in force or the cordon is left. Errors as
    `cordon_host`."""
    var read = _read_cordon(core, host)
    var decided = decide_uncordon[UInt64](_held_of(read), holder)
    if decided.lifted:
        var txn = Txn().delete(cordon_key(host), _cordon_cond(read))
        _commit_cordon(core, host, txn^)
    var left = Optional[Cordon[UInt64]]()
    if not decided.lifted:
        left = _held_of(read)
    return UncordonWrite(
        lifted=decided.lifted, held_by_other=decided.held_by_other, cordon=left^
    )


def cordons[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedMap[HostId, Cordon[UInt64]]:
    """Every cordon in force, by host, each with the time it has left by the
    store's clock: what every pass leaves out and every tick puts on the
    registry. It fails closed, so one row it cannot read keeps no other host
    from placement: a live row that does not parse, or that a later build
    wrote, is a cordon in force with no holder this build can name, for the
    time the row has left (for ever, `UInt64.MAX`, for a row with no expiry,
    which every placement's check finds in force too); a key that names no
    host is no host's cordon and is passed over. Raises `Store`."""
    var at = now(core)
    var rows = scan_prefix(core, String(CORDON))
    var found = OrderedMap[HostId, Cordon[UInt64]]()
    var prefix = String(CORDON)
    var skip = prefix.byte_length()
    for i in range(len(rows)):
        # Rust's `trim_start_matches` takes the prefix off as often as it
        # starts the text.
        var rest = rows[i].key.copy()
        while rest.startswith(prefix):
            var next = String(rest[byte=skip:])
            rest = next^
        var host = Optional[HostId]()
        try:
            host = Optional[HostId](HostId.new(rest))
        except:
            continue
        var holder = Optional[CordonHolder]()
        try:
            holder = decode_cordon(rows[i].row.value)
        except:
            holder = Optional[CordonHolder]()
        var until = UInt64.MAX
        if rows[i].row.expires_at:
            until = rows[i].row.expires_at.value().since(at)
        _ = found.insert(
            host.take(), Cordon[UInt64](until=until, holder=holder^)
        )
    return found^


def restore_cordon[
    S: Store, I: IdSource
](
    core: _Core[S, I], host: HostId, held: Cordon[UInt64]
) raises JobStoreError -> Bool:
    """Puts the cordon `held` on `host` for the time it has left, if no cordon
    is in force there, and never overwrites one: a server carries the cordons
    an earlier release kept only in its host bindings into the table once, at
    its start. True when the row was written, false when a cordon was already
    in force (the one there stands). Raises `TooLarge`, `Store`."""
    var txn = Txn().put_ttl(
        cordon_key(host),
        encode_cordon(held.holder.copy()),
        held.until,
        Cond.absent(),
    )
    return write(core, txn^).is_ok()


def restore_cordons[
    S: Store, I: IdSource
](
    core: _Core[S, I], held: OrderedMap[HostId, Cordon[UInt64]]
) raises JobStoreError -> Bool:
    """Puts each of `held`, the cordons a server's host bindings brought back
    at its start, into the table as `restore_cordon` does, once for the store:
    the first server to do so writes `CORDONS_RESTORED` after them, and every
    later call writes nothing and answers false. A failure before the marker is
    written leaves it absent, so the next start carries the cordons over again.
    Raises `TooLarge`, `Store`."""
    if get_row(core, String(CORDONS_RESTORED)):
        return False
    for i in range(len(held)):
        _ = restore_cordon(core, held.key_at(i), held.value_at(i))
    # Another server marking it first is the same end: the commit's answer is
    # not needed.
    var mark = Txn().put(
        String(CORDONS_RESTORED), List[UInt8](), Cond.absent()
    )
    _ = write(core, mark^)
    return True
