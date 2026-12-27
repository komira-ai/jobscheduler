# =============================================================================
# taints.mojo: the taint table (`taint/<host>`, `HostTaint`): the mark a
# host-isolation job's placement puts on its host.
#
# The port of crates/js-jobs/src/store/taints.rs. `place` writes the row in the
# transaction that places the job and books its allocation, with the row's
# absence as a precondition, so a host is tainted by the first host job placed
# on it and never by a second, and a placement that fails writes no taint. The
# row holds the taint until the caller keeps it where it keeps every host's
# taint (the server's host binding), and then deletes it (`drop_taints`): the
# row is the taint's record between the two writes, so a crash between them
# loses nothing. The drop deletes a row at the version it read and only while
# it names the job the caller kept, so a taint put since is not lost. Nothing
# else deletes or rewrites a taint row, and the retention tick does not read
# the table. Every placement's commit checks the row absent for a contained
# job, and `place_claimed` also reads it (and the host's binding) and refuses
# the host (`host_rows`), whichever server placed the host job.
#
# The table is additive: a store written before it has no `taint/` rows and
# reads and writes its jobs and allocations as before; no `idx/` space names a
# taint, so the index backfill neither reads nor writes one. There is one row
# per tainted host, so the table is read whole, by a scan of `taint/`.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the store's `_Core`
#     (`host_taints`, `drop_taints`); `with_taint` and `taint_at` are public
#     for the store and the suite (Rust `pub(super)` and private).
#   - `host_taints` answers an `OrderedMap[HostId, HostTaint]`; `drop_taints`
#     takes a `List[Tuple[HostId, JobId]]` (a host and the job that tainted
#     it), as Rust's `&[(HostId, JobId)]`; `taint_at` answers a
#     `Tuple[HostId, HostTaint]`.
#   - Rust's `trim_start_matches(keys::TAINT)` strips the prefix as many times
#     as it repeats; `_host_of_key` does the same (a key `taint/taint/h` is the
#     host `h`).
# =============================================================================

from js_state import Cond, Store, Txn
from js_types import HostId, JobId

from .._ordered import OrderedMap
from ..codec.error import DecodeError
from ..codec.host_fields import decode_taint, encode_taint
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import TAINT
from ..keys import taint as taint_key
from ..record import HostTaint
from ..record_rows import JobRecord
from ..states import Isolation
from ._io import get_row, scan_prefix, write
from .core import _Core


def with_taint(
    var txn: Txn, job: JobRecord, host: HostId
) raises JobStoreError -> Txn:
    """`txn` with the taint of `host` by `job` put beside it when the job runs
    on the host itself (the row must be absent), and with the row checked
    absent for a contained job: either way a host that is tainted when the
    commit lands makes it conflict. For the store."""
    if job.spec.constraints.isolation != Isolation.Host:
        return txn^.check(taint_key(host), Cond.absent())
    var taint = HostTaint(job=job.id.copy())
    return txn^.put(taint_key(host), encode_taint(taint), Cond.absent())


def _host_of_key(key: String) -> String:
    """`key` with every leading `taint/` taken off, as Rust's
    `trim_start_matches`."""
    var prefix = String(TAINT)
    var at = 0
    var n = prefix.byte_length()
    while key.byte_length() - at >= n and String(key[byte=at : at + n]) == prefix:
        at += n
    return String(key[byte=at:])


def _host_named(key: String) -> Optional[HostId]:
    """The host a `taint/<host>` key names, if it names one."""
    try:
        return Optional[HostId](HostId.new(_host_of_key(key)))
    except:
        return Optional[HostId]()


def taint_at(key: String, value: List[UInt8]) raises JobStoreError -> Tuple[HostId, HostTaint]:
    """The host and taint the row `key` holds. `Corrupt` for a key that names
    no host or a row that does not parse, `UnknownRow` for a row a later build
    wrote. For the store."""
    var host = _host_named(key)
    if not host:
        raise JobStoreError.row(key, DecodeError.wrong_key())
    try:
        return Tuple[HostId, HostTaint](
            host.value().copy(), decode_taint(value)
        )
    except why:
        raise JobStoreError.row(key, why)


def host_taints[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedMap[HostId, HostTaint]:
    """Every taint a host-isolation placement put on a host, by host.

    Raises `Corrupt` when a row does not parse or is under a key that names no
    host (the first such row fails the call), `UnknownRow` when a later build
    wrote one, and `Store`."""
    var out = OrderedMap[HostId, HostTaint]()
    var rows = scan_prefix(core, String(TAINT))
    for i in range(len(rows)):
        var row = taint_at(rows[i].key, rows[i].row.value)
        _ = out.insert(row[0].copy(), row[1].copy())
    return out^


def drop_taints[
    S: Store, I: IdSource
](core: _Core[S, I], kept: List[Tuple[HostId, JobId]]) raises JobStoreError:
    """Deletes the taint rows of `kept`, each a host with the job whose
    placement tainted it, once the caller holds each host's taint elsewhere
    (the server's host binding): in one transaction, each row at the version
    read and only while it still names that job, so a taint a later host job
    put on the host after this one's ended stays. A host whose row is absent or
    names another job is passed over; no transaction is made when none is left.
    A commit that loses a row's version to another write reads the rows again.

    Raises `Corrupt` or `UnknownRow` when a row cannot be read (it is not
    deleted), and `Store`: nothing was deleted."""
    while True:
        var txn = Txn()
        var dropped = 0
        for i in range(len(kept)):
            var key = taint_key(kept[i][0])
            var row = get_row(core, key)
            if not row:
                continue
            var found = taint_at(key, row.value().value)
            if found[1].job == kept[i][1]:
                txn = txn^.delete(key^, Cond.version(row.value().version))
                dropped += 1
        if dropped == 0:
            return
        if write(core, txn^).is_ok():
            return
