# =============================================================================
# nodes_forget.mojo: forgetting and retiring a host's row of the presence
# table, and what keeps a row from it.
#
# The second half of the port of crates/js-jobs/src/store/nodes.rs (the first
# is `nodes.mojo`): `forget_silent_nodes`, `forget_node`, `retire_node`,
# `forget_txn`, and the reads that judge what a host still holds or is owed
# (`holds_nothing`, `forget_kept`, `kept_by`, `kept`, `holds_work`,
# `job_ended`).
#
# Differences from the Rust code:
#   - Every public method of `JobStore` is a free function over the store's
#     `_Core` (`core`); `JobStore` forwards to them.
#   - Rust's closures passed to `claim_decide` are the structs
#     `_ForgetDecider` and `_RetireDecider`, which implement `CheckedDecider`
#     and hold a copy of the core (a view sharing its state), because the
#     reading functions take the core to count the job rows they decode;
#     `claim_decide` runs them through `Decided`, which keeps a decider's
#     failure in `failed` (Rust keeps it in a captured variable), and the
#     function re-raises or logs it after the call as the Rust `match` does.
#     `_RetireDecider` keeps the reason it refused in `refused`.
#   - The reads of a decision go through `view_get` and `view_scan_prefix` of
#     `_io.mojo`, which turn a `StoreError` into a `JobStoreError`; the
#     reading functions here are generic over the view's `TxnRead`.
#   - A `Duration` is a count of nanoseconds.
#   - `tracing::warn!(%host, %error, ..)` is the core's `say_fields` with a
#     `host` and an `error` field.
# =============================================================================

from js_state import Cond, Store, Txn, TxnRead, Version, Versioned
from js_types import HostId, JobId

from .._log import LogField, LogLevel
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import binding as binding_key
from ..keys import cordon as cordon_key
from ..keys import hostbook as hostbook_key
from ..keys import hostmark as hostmark_key
from ..keys import job as job_key
from ..keys import node as node_key
from ..keys import taint as taint_key
from ..node import Kept, Retire
from ..states import AllocationStep
from ._io import CheckedDecider, Decided, claim_decide, now, view_get, write_node
from .core import _Core
from .host_rows import binding_tainted
from .nodes import heard_within, nodes, read_node
from .jobs import allocation_at, booked_in, job_at, live_rows_in
from .unclean import note_node


def forget_txn(host: HostId, at: Version) -> Txn:
    """The transaction that forgets `host`: its `node/` row deleted at `at`,
    and its reservation row (`hostbook/<host>`) with it, whatever version that
    holds. The reservation row means nothing but the version a placement on
    the host serializes on, so a placement that read it before this delete
    loses and is read again, and the next placement on the host writes it
    anew. The delete of the node row comes first."""
    return (
        Txn()
        .delete(node_key(host), Cond.version(at))
        .delete(hostbook_key(host), Cond.any())
    )


def _present(row: Optional[Versioned]) -> Bool:
    if row:
        return True
    return False


def job_ended[
    S: Store, I: IdSource, R: TxnRead
](core: _Core[S, I], mut read: R, id: JobId) raises JobStoreError -> Bool:
    """Whether the job `id` has ended, as the reads of `read` show it: its row
    says so, or it has no row (deleted at its retention end, which only an
    ended job reaches)."""
    var key = job_key(id)
    var row = view_get(read, key)
    if not row:
        return True
    return job_at(core, key, row.value().value).state.is_ended()


def holds_work[
    S: Store, I: IdSource, R: TxnRead
](core: _Core[S, I], mut read: R, host: HostId) raises JobStoreError -> Bool:
    """Whether `host` holds work that keeps its row from a retirement, as the
    reads of `read` show it: an allocation live there that is booked, or
    releasing under a job that has not ended. A releasing allocation whose job
    has ended, or whose job's row is gone, is not work. Every row is read, so
    an unreadable one after the first work still fails the judgement."""
    var holds = False
    var rows = live_rows_in(read, host)
    for i in range(len(rows)):
        var allocation = allocation_at(rows[i].key, rows[i].value)
        var given_up = False
        if allocation.step == AllocationStep.Releasing:
            given_up = job_ended(core, read, allocation.job)
        if not given_up:
            holds = True
    return holds


def kept[
    S: Store, I: IdSource, R: TxnRead
](
    core: _Core[S, I], mut read: R, host: HostId, retiring: Bool
) raises JobStoreError -> Optional[Kept]:
    """What the rows `read` shows `host` still holds or is owed: a live
    allocation first (for a `retiring` judgement, only work), then a taint (its
    own row or its binding's), a cordon and a scale-down mark; nothing when it
    holds none of them. The reads are in a fixed order: the binding, the taint
    row, the cordon row, the scale-down mark, then the allocations."""
    var bkey = binding_key(host)
    var binding_taint = False
    var brow = view_get(read, bkey)
    if brow:
        binding_taint = binding_tainted(bkey, brow.value().value)
    var taint_row = _present(view_get(read, taint_key(host)))
    var cordoned = _present(view_get(read, cordon_key(host)))
    var marked = _present(view_get(read, hostmark_key(host)))
    var holds = False
    if retiring:
        holds = holds_work(core, read, host)
    else:
        holds = booked_in(read, host).allocations > 0
    if holds:
        return Optional[Kept](Kept.HoldsJobs)
    if binding_taint or taint_row:
        return Optional[Kept](Kept.Tainted)
    if cordoned:
        return Optional[Kept](Kept.Cordoned)
    if marked:
        return Optional[Kept](Kept.Marked)
    return Optional[Kept]()


def forget_kept[
    S: Store, I: IdSource, R: TxnRead
](core: _Core[S, I], mut read: R, host: HostId) raises JobStoreError -> Optional[Kept]:
    """What the rows `read` shows `host` still holds or is owed, which keeps
    its row from being forgotten: a live allocation first, then a taint, a
    cordon and a scale-down mark; nothing when it holds none of them."""
    return kept(core, read, host, False)


def kept_by[
    S: Store, I: IdSource, R: TxnRead
](core: _Core[S, I], mut read: R, host: HostId) raises JobStoreError -> Optional[Kept]:
    """What keeps the row of `host` from a retirement, as `forget_kept` judges
    it, but for the live allocations: only work keeps it (`holds_work`)."""
    return kept(core, read, host, True)


def holds_nothing[
    S: Store, I: IdSource, R: TxnRead
](
    core: _Core[S, I], mut read: R, host: HostId, version: Version
) raises JobStoreError -> Bool:
    """Whether the rows `read` shows let the row of `host`, read at `version`,
    be forgotten: it is still at that version, and the host holds nothing
    (`forget_kept`). Both are read whatever the first says, so an unreadable
    row the second reads is the failure even when the version moved."""
    var same = False
    var row = view_get(read, node_key(host))
    if row:
        same = row.value().version == version
    var held = forget_kept(core, read, host)
    return same and not held


struct _ForgetDecider[S: Store, I: IdSource](CheckedDecider, Movable):
    """Decides to forget the row of `host` read at `version` when it holds
    nothing."""

    var core: _Core[Self.S, Self.I]
    var host: HostId
    var version: Version

    def __init__(
        out self, var core: _Core[Self.S, Self.I], var host: HostId, version: Version
    ):
        self.core = core^
        self.host = host^
        self.version = version

    def decide[
        R: TxnRead
    ](mut self, mut view: R) raises JobStoreError -> Optional[Txn]:
        if holds_nothing(self.core, view, self.host, self.version):
            return Optional[Txn](forget_txn(self.host, self.version))
        return Optional[Txn]()


struct _RetireDecider[S: Store, I: IdSource](CheckedDecider, Movable):
    """Decides to retire the row of `host` read at `version` when nothing
    keeps it; what kept it is left in `refused`."""

    var core: _Core[Self.S, Self.I]
    var host: HostId
    var version: Version
    var refused: Optional[Kept]

    def __init__(
        out self, var core: _Core[Self.S, Self.I], var host: HostId, version: Version
    ):
        self.core = core^
        self.host = host^
        self.version = version
        self.refused = Optional[Kept]()

    def decide[
        R: TxnRead
    ](mut self, mut view: R) raises JobStoreError -> Optional[Txn]:
        var why = kept_by(self.core, view, self.host)
        if why:
            self.refused = why^
            return Optional[Txn]()
        return Optional[Txn](forget_txn(self.host, self.version))


def forget_silent_nodes[
    S: Store, I: IdSource
](core: _Core[S, I], silent_for_ns: UInt64) raises JobStoreError -> List[HostId]:
    """Deletes the row of each host silent for longer than `silent_for_ns` by
    the store's clock (its `heard_at` more than that before the store's time
    now) that holds nothing: no live allocation, no `taint/<host>` row, no
    binding that holds a taint, no cordon and no scale-down mark. Each host is
    decided in a transaction of its own that claims its row and reads the
    others; the row is deleted at the version the scan read, so a hello or beat
    that lands in between keeps it, and the host's reservation row is deleted
    with it. Returns the hosts whose rows were deleted, in host order. A host
    whose decision reads a row this build cannot read is logged and its row is
    kept, and the other hosts are decided as usual. Errors: `Store`, its clock
    included: the hosts after the failure are left to the next call."""
    var read = nodes(core)
    var forgotten = List[HostId]()
    for i in range(len(read.rows)):
        var version = read.rows[i].version
        if heard_within(read.rows[i].record.heard_at, silent_for_ns, read.now):
            continue
        var host = read.rows[i].record.host.copy()
        var claim = List[String]()
        claim.append(node_key(host))
        var decided = Decided[_ForgetDecider[S, I]](
            _ForgetDecider[S, I](core.copy(), host.copy(), version)
        )
        var outcome = claim_decide(core, claim, decided, counted=False)
        if decided.failed:
            var fields = List[LogField]()
            fields.append(LogField("host", host.as_str()))
            fields.append(LogField("error", String(decided.failed.value())))
            core.say_fields(
                LogLevel.Warn,
                "a silent host's row is kept: a row it holds cannot be read",
                fields,
            )
            continue
        if outcome.is_committed():
            note_node(core, host, Optional[Bool]())
            forgotten.append(host^)
    return forgotten^


def forget_node[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, at: Version) raises JobStoreError -> Bool:
    """Deletes the row of `host` if it is still at `at`, whatever it holds (a
    row this build cannot read included), with the host's reservation row
    (`hostbook/<host>`): true when it was deleted, false when the row is absent
    or was written since (a hello or a beat landed), and nothing was deleted.
    Errors: `Store`."""
    var deleted = write_node(core, forget_txn(host, at)).is_ok()
    if deleted:
        note_node(core, host, Optional[Bool]())
    return deleted


def retire_node[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, grace_ns: UInt64) raises JobStoreError -> Retire:
    """Deletes the row of `host`, which the operator retires, when the host is
    silent and holds nothing: its `heard_at` is more than `grace_ns` before the
    store's time now (so it is not live), and it holds no work, no taint, no
    cordon and no scale-down mark, as `forget_silent_nodes` judges a row it
    forgets, with one difference: work is an allocation that is booked, or
    releasing under a job that has not ended. A releasing allocation whose job
    has ended, or whose job's row is gone, is a stop the host never confirmed,
    which the operator gives up on by retiring the host. The host's row is
    claimed and deleted at the version read, with its reservation row; a hello
    or beat that lands between the read and the delete moves the row, and the
    row is read and judged again (so a host that came back is `Kept.Live`), as
    is a row another server deleted first (`Retire.absent`). Errors:
    `UnknownRow` or `Corrupt` when the host's row, its binding or an allocation
    row it reads cannot be read; `Store`, its clock included. Nothing is
    deleted."""
    while True:
        var row = read_node(core, host)
        if not row:
            return Retire.absent()
        var at = now(core)
        var version = row.value().version
        if heard_within(row.value().record.heard_at, grace_ns, at):
            return Retire.refused(Kept.Live)
        var claim = List[String]()
        claim.append(node_key(host))
        var decided = Decided[_RetireDecider[S, I]](
            _RetireDecider[S, I](core.copy(), host.copy(), version)
        )
        var outcome = claim_decide(core, claim, decided, counted=False)
        if outcome.is_committed():
            note_node(core, host, Optional[Bool]())
            return Retire.retired()
        if outcome.is_declined():
            if decided.failed:
                raise decided.failed.value().copy()
            if decided.inner.refused:
                return Retire.refused(decided.inner.refused.value())
        # The row moved (a hello or a beat) or went (another server deleted it)
        # since it was read: it is read and judged again.
