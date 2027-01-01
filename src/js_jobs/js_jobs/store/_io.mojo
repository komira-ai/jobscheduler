# =============================================================================
# _io.mojo: every call of the state store the job store makes, with the
# `StoreError` turned into a `JobStoreError` as Rust's `?` and
# `#[from] StoreError` do, and the writes of the job tables with the counting
# Rust does around them.
#
# The port of the call plumbing of crates/js-jobs/src/store.rs and of the
# primitives of store/written.rs that need no `Step`: `write_stepped`'s send
# (`send_txn`), `tell`, `write_stamped`'s store call (`stamped_run`), the
# batch send of `write_each` (`send_group`), `write`, `write_node` and `commit`;
# and of store/guard.rs's `refuse_moved`. The `Step`, `Written` and `stepped`
# of written.rs, and the chunking of `write_each`, are the topic module's:
# they build on `SentTxn`, `StampedRun` and `send_group`.
#
# Differences from the Rust code:
#   - A `Result<Result<Commit, Conflict>, E>` is an `Outcome` returned by a
#     function that `raises JobStoreError`.
#   - Rust's closures passed to the store are the traits `StampedBuild`
#     (`Stamped` adapts it to the store's `TxnBuilder`) and `CheckedDecider`
#     (`Decided` adapts it to the store's `ClaimDecider`). The store's builder
#     and decider cannot raise, so the adapter keeps the error in its
#     `failed` field and the caller re-raises it after the store call, in the
#     order Rust's `match` gives (`claim_decide` leaves that to the caller,
#     because the callbacks and the dispatch claim combine the failure and the
#     outcome differently).
#   - The value a stamped build makes beside its transaction (Rust's `T`) is a
#     field of the `StampedBuild` struct the caller reads after the call; the
#     last call of `build` wins, as in Rust.
#   - A stamped write that built nothing, or that the store answered with
#     nothing, is the store failure `DECLINED`, as in Rust.
# =============================================================================

from js_state import (
    Changes,
    Claim,
    ClaimDecider,
    Commit,
    CommitStats,
    Cond,
    Conflict,
    Entry,
    Notice,
    Outcome,
    Revision,
    ScanPage,
    ScanRange,
    Store,
    StoreError,
    StoreTime,
    Txn,
    TxnBuilder,
    TxnRead,
    Version,
    Versioned,
)

from .._eq import _opt_eq
from .._ordered import OrderedSet
from ..codec.error import DecodeError
from ..codec.job_row import decode_job
from ..error import JobStoreError
from ..ids import IdSource, JobId
from ..keys import node as node_key
from ..record_rows import JobRecord
from ..wake import Wake, wakes_of
from .core import Guard, _Core

# The text of the failure a stamped write answers when the store applied
# nothing although its transaction was built.
comptime DECLINED: StaticString = "the store declined a transaction that was built"


# -- single calls of the store --------------------------------------------------


def get_row[
    S: Store, I: IdSource
](core: _Core[S, I], key: String) raises JobStoreError -> Optional[Versioned]:
    """The row under `key` (`Store.get`)."""
    try:
        return core.store[].get(key)
    except e:
        raise JobStoreError.store(e)


def get_many[
    S: Store, I: IdSource
](core: _Core[S, I], keys: List[String]) raises JobStoreError -> List[Entry]:
    """The rows under `keys` that exist, in key order (`Store.get_many`)."""
    try:
        return core.store[].get_many(keys)
    except e:
        raise JobStoreError.store(e)


def scan_prefix[
    S: Store, I: IdSource
](core: _Core[S, I], prefix: String) raises JobStoreError -> List[Entry]:
    """The live rows whose key starts with `prefix` (`Store.scan_prefix`)."""
    try:
        return core.store[].scan_prefix(prefix)
    except e:
        raise JobStoreError.store(e)


def scan_range[
    S: Store, I: IdSource
](core: _Core[S, I], scan: ScanRange) raises JobStoreError -> ScanPage:
    """One page of a range scan (`Store.scan_range`)."""
    try:
        return core.store[].scan_range(scan)
    except e:
        raise JobStoreError.store(e)


def now[S: Store, I: IdSource](core: _Core[S, I]) raises JobStoreError -> StoreTime:
    """The store's clock now (`Store.now`; Rust `JobStore::now`): no reading
    is made up when it fails."""
    try:
        return core.store[].now()
    except e:
        raise JobStoreError.store(e)


def head[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Optional[Revision]:
    """The store's head revision when it tells one (`Store.head`)."""
    try:
        return core.store[].head()
    except e:
        raise JobStoreError.store(e)


def changes[
    S: Store, I: IdSource
](core: _Core[S, I], after: Revision, limit: Int) raises JobStoreError -> Changes:
    """The feed rows after `after`, at most `limit` (`Store.changes`)."""
    try:
        return core.store[].changes(after, limit)
    except e:
        raise JobStoreError.store(e)


def trim_feed[
    S: Store, I: IdSource
](core: _Core[S, I], before: Revision) raises JobStoreError -> UInt64:
    """Removes the feed rows at or below `before` (`Store.trim_feed`)."""
    try:
        return core.store[].trim_feed(before)
    except e:
        raise JobStoreError.store(e)


def reap_expired[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Int:
    """Removes the keys the store's clock has expired (`Store.reap_expired`)."""
    try:
        return core.store[].reap_expired()
    except e:
        raise JobStoreError.store(e)


def commit_stats[S: Store, I: IdSource](core: _Core[S, I]) -> CommitStats:
    """Counts of transactions committed and syncs performed
    (`Store.commit_stats`)."""
    return core.store[].commit_stats()


def mint[S: Store, I: IdSource](core: _Core[S, I]) raises JobStoreError -> List[UInt8]:
    """16 bytes from the core's id source; a failed draw is
    `JobStoreError.mint` (Rust's `ids.mint()?`)."""
    try:
        return core.ids.mint()
    except e:
        raise JobStoreError.mint(e)


def txn_plain[
    S: Store, I: IdSource
](core: _Core[S, I], var txn: Txn) raises JobStoreError -> Outcome:
    """`Store.txn` of `txn` as it is: no guard check and no write count (the
    schema row's first write at open, and any caller that counts for itself).
    Use `write` for a job table's write."""
    try:
        return core.store[].txn(txn^)
    except e:
        raise JobStoreError.store(e)


def apply_batch[
    S: Store, I: IdSource
](core: _Core[S, I], var batch: List[Txn]) raises JobStoreError -> List[Outcome]:
    """`Store.apply_batch` of `batch` as it is: no guard check, no count. Use
    `send_group` for the job tables' batches."""
    try:
        return core.store[].apply_batch(batch^)
    except e:
        raise JobStoreError.store(e)


def notify[S: Store, I: IdSource](core: _Core[S, I], notices: List[Notice]):
    """Sends `notices` to the other servers of the store (`Store.notify`),
    best effort."""
    core.store[].notify(notices)


# -- reads inside a claim ---------------------------------------------------------


def view_get[
    R: TxnRead
](mut view: R, key: String) raises JobStoreError -> Optional[Versioned]:
    """The row under `key` as a decider's view reads it."""
    try:
        return view.get(key)
    except e:
        raise JobStoreError.store(e)


def view_scan_prefix[
    R: TxnRead
](mut view: R, prefix: String) raises JobStoreError -> List[Entry]:
    """The live rows under `prefix` as a decider's view reads them."""
    try:
        return view.scan_prefix(prefix)
    except e:
        raise JobStoreError.store(e)


# -- decode counting --------------------------------------------------------------


def decode_job_counted[
    S: Store, I: IdSource
](core: _Core[S, I], row: List[UInt8]) raises DecodeError -> JobRecord:
    """`decode_job` of `row`, counted first, whether it decodes or not
    (Rust's `decode_job` bumps `peek::DECODES` before it reads): every decode
    of a job row in the store goes through this."""
    core.count_decode()
    return decode_job(row)


# -- guard -------------------------------------------------------------------------


def refuse_moved[
    S: Store, I: IdSource
](core: _Core[S, I], conflict: Conflict) raises JobStoreError -> Conflict:
    """The `conflict` for a conflict the caller answers; `NodeMoved` when the
    guard's node row has moved (store/guard.rs `refuse_moved`). A transaction
    that conflicts on several keys reports one of them, which need not be the
    guard's, so a guarded view that loses any write reads the node row again:
    a row no longer at the guard's version (gone, or for a view guarded on the
    row's absence, there) is the move, whatever key the store named. The row is
    read only when the conflict is on another key."""
    if not core.guard:
        return conflict.copy()
    ref `guard` = core.guard.value()
    var key = node_key(`guard`.host)
    var moved = conflict.key == key
    if not moved:
        var row = get_row(core, key)
        var seen = Optional[Version]()
        if row:
            seen = Optional[Version](row.value().version)
        moved = not _opt_eq(seen, `guard`.at)
    if moved:
        raise JobStoreError.node_moved(`guard`.host)
    return conflict.copy()


# -- writes of the job tables --------------------------------------------------------


def txn_row_count(txn: Txn) -> Optional[UInt64]:
    """How many rows `txn` writes, each at a revision of its own, when every
    operation of it is a put; empty otherwise (written.rs `row_count`)."""
    for i in range(len(txn.ops)):
        if not txn.ops[i].is_put():
            return Optional[UInt64]()
    return Optional[UInt64](txn.change_count())


def tell[
    S: Store, I: IdSource
](core: _Core[S, I], committed: Bool, wakes: OrderedSet[Wake]):
    """Tells the other servers of the store what a commit asks them to look at
    again, when it `committed` and asks for anything (written.rs `tell`)."""
    if committed and len(wakes) > 0:
        var notices = List[Notice]()
        for i in range(len(wakes)):
            notices.append(wakes.key_at(i).notice())
        core.store[].notify(notices)


struct SentTxn(Copyable, Movable):
    """What `send_txn` sent and what came back."""

    # The store's answer: committed, or a conflict (not yet judged by
    # `refuse_moved`).
    var outcome: Outcome
    # How many writes the core had counted before this one (Rust's
    # `fetch_add` result).
    var writes: UInt64
    # How many rows the transaction wrote when all its operations are puts.
    var rows: Optional[UInt64]

    def __init__(
        out self, var outcome: Outcome, writes: UInt64, var rows: Optional[UInt64]
    ):
        self.outcome = outcome^
        self.writes = writes
        self.rows = rows^


def send_txn[
    S: Store, I: IdSource
](core: _Core[S, I], var txn: Txn) raises JobStoreError -> SentTxn:
    """The send of written.rs `write_stepped`: adds the guard's check to `txn`,
    sends it to the store, counts it as a write whatever the store answered
    (even a failure), and tells of it when it committed and asks for a wake.
    A store failure is raised after the count. A conflict is returned as it is:
    the caller judges it with `refuse_moved`."""
    var guarded = core.guard_txn(txn^)
    var rows = txn_row_count(guarded)
    var wakes = wakes_of(guarded)
    var answer = Optional[Outcome]()
    var failure = Optional[StoreError]()
    try:
        answer = Optional[Outcome](core.store[].txn(guarded^))
    except e:
        failure = Optional[StoreError](e.copy())
    var writes = core.writes_add(1)
    if answer:
        tell(core, answer.value().is_ok(), wakes)
    if failure:
        raise JobStoreError.store(failure.value())
    return SentTxn(answer.value().copy(), writes, rows^)


def write[
    S: Store, I: IdSource
](core: _Core[S, I], var txn: Txn) raises JobStoreError -> Outcome:
    """Sends `txn` as a write of the job tables (written.rs `write`): guarded,
    counted and told of; a conflict is an error value unless it is the guard's
    node row having moved, which is `NodeMoved`."""
    var sent = send_txn(core, txn^)
    if sent.outcome.is_ok():
        return sent.outcome.copy()
    return Outcome.err(refuse_moved(core, sent.outcome.conflict()))


def write_node[
    S: Store, I: IdSource
](core: _Core[S, I], var txn: Txn) raises JobStoreError -> Outcome:
    """Sends `txn`, which writes only a host's node row (written.rs
    `write_node`): guarded, but not counted as a write of the job tables and
    not told of."""
    var outcome = txn_plain(core, core.guard_txn(txn^))
    if outcome.is_ok():
        return outcome^
    return Outcome.err(refuse_moved(core, outcome.conflict()))


def commit[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId, var txn: Txn) raises JobStoreError -> Commit:
    """Commits `txn`, whose preconditions are the versions of the job `id`'s
    rows the caller read: a conflict is `Stale` (written.rs `commit`)."""
    var outcome = write(core, txn^)
    if outcome.is_err():
        raise JobStoreError.stale(id)
    return outcome.commit()


def send_group[
    S: Store, I: IdSource
](core: _Core[S, I], var batch: List[Txn]) raises JobStoreError -> List[Outcome]:
    """One store batch of `write_each` (written.rs): adds the guard's check to
    each transaction, sends the batch, counts each as one write (even when the
    store failed, before the failure is raised), and tells once of the union of
    the wakes of those that committed. The outcomes are returned as the store
    answered, in order: the caller judges each conflict with `refuse_moved`."""
    var sent = UInt64(len(batch))
    var guarded = List[Txn]()
    var wakes = List[OrderedSet[Wake]]()
    for i in range(len(batch)):
        var txn = core.guard_txn(batch[i].copy())
        wakes.append(wakes_of(txn))
        guarded.append(txn^)
    var answers = List[Outcome]()
    var failure = Optional[StoreError]()
    try:
        answers = core.store[].apply_batch(guarded^)
    except e:
        failure = Optional[StoreError](e.copy())
    _ = core.writes_add(sent)
    if failure:
        raise JobStoreError.store(failure.value())
    var told = OrderedSet[Wake]()
    for i in range(len(answers)):
        if answers[i].is_ok() and i < len(wakes):
            for j in range(len(wakes[i])):
                _ = told.insert(wakes[i].key_at(j))
    tell(core, True, told)
    return answers^


# -- stamped writes ---------------------------------------------------------------------


trait StampedBuild(Movable, Deinitable):
    """What a stamped write builds its transaction with (Rust's
    `FnMut(StoreTime) -> Result<(Txn, T), JobStoreError>`): the value `T`
    beside the transaction is kept in a field of the implementing struct."""

    def build(mut self, now: StoreTime) raises JobStoreError -> Txn:
        """The transaction to commit at `now` (the store's reading of its
        clock). May be called again when the store runs the transaction
        again; the last call's value stands."""
        ...


struct Stamped[B: StampedBuild](TxnBuilder):
    """Adapts a `StampedBuild` to the store's `TxnBuilder`: adds the guard's
    check to what it builds, and keeps what the write needs afterwards (the
    build's failure, the rows and wakes of the last transaction built)."""

    # The caller's builder (read what it made here after the call).
    var inner: Self.B
    # What the builder failed with, when it did.
    var failed: Optional[JobStoreError]
    # The rows of the last transaction built (see `txn_row_count`).
    var rows: Optional[UInt64]
    # The wakes of the last transaction built.
    var wakes: OrderedSet[Wake]
    # Whether a transaction was built at all.
    var built: Bool
    var _guard: Optional[Guard]

    def __init__(out self, var inner: Self.B, var `guard`: Optional[Guard]):
        """An adapter over `inner` for a core whose guard is `guard`: build
        one with `stamped`."""
        self.inner = inner^
        self.failed = None
        self.rows = None
        self.wakes = OrderedSet[Wake]()
        self.built = False
        self._guard = `guard`^

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        try:
            var txn = self.inner.build(now)
            if self._guard:
                ref `guard` = self._guard.value()
                var cond = Cond.absent()
                if `guard`.at:
                    cond = Cond.version(`guard`.at.value())
                txn = txn^.check(node_key(`guard`.host), cond)
            self.rows = txn_row_count(txn)
            self.wakes = wakes_of(txn)
            self.built = True
            return Optional[Txn](txn^)
        except e:
            self.failed = Optional[JobStoreError](e^)
            return None


def stamped[
    S: Store, I: IdSource, B: StampedBuild
](core: _Core[S, I], var inner: B) -> Stamped[B]:
    """The adapter of `inner` for `core` (carrying core's guard)."""
    return Stamped[B](inner^, core.guard.copy())


struct StampedRun(Copyable, Movable):
    """What a stamped write came to."""

    # The store's answer to the transaction the builder made.
    var outcome: Outcome
    # How many writes the core had counted before this one.
    var writes: UInt64
    # The rows of the transaction.
    var rows: Optional[UInt64]

    def __init__(
        out self, var outcome: Outcome, writes: UInt64, var rows: Optional[UInt64]
    ):
        self.outcome = outcome^
        self.writes = writes
        self.rows = rows^


def stamped_run[
    S: Store, I: IdSource, B: StampedBuild
](core: _Core[S, I], mut run: Stamped[B]) raises JobStoreError -> StampedRun:
    """The store call of written.rs `write_stamped`: `Store.txn_stamped` over
    the adapter, then the count (once, whatever the store answered), then the
    tell when it committed. What the builder failed with is raised first, and
    nothing was written; then a store failure; then, when no transaction was
    built or the store answered nothing, the store failure `DECLINED`. The
    caller reads what the builder made in `run.inner`, and judges a conflict
    with `refuse_moved` (the topic module's `stepped`)."""
    var answer = Optional[Outcome]()
    var failure = Optional[StoreError]()
    try:
        answer = core.store[].txn_stamped(run)
    except e:
        failure = Optional[StoreError](e.copy())
    var writes = core.writes_add(1)
    var committed = False
    if answer:
        committed = answer.value().is_ok()
    tell(core, committed, run.wakes)
    if run.failed:
        raise run.failed.value().copy()
    if failure:
        raise JobStoreError.store(failure.value())
    if not answer or not run.built:
        raise JobStoreError.store(StoreError.failed(String(DECLINED)))
    return StampedRun(answer.value().copy(), writes, run.rows.copy())


# -- claims ---------------------------------------------------------------------------


trait CheckedDecider(Movable, Deinitable):
    """What `claim_decide` decides with (Rust's
    `FnMut(&mut dyn TxnRead) -> Option<Txn>`), allowed to fail with a
    `JobStoreError`."""

    def decide[
        R: TxnRead
    ](mut self, mut view: R) raises JobStoreError -> Optional[Txn]:
        """The transaction to commit, or empty to decline. Read through
        `view_get` and `view_scan_prefix` to raise `JobStoreError`s."""
        ...


struct Decided[D: CheckedDecider](ClaimDecider):
    """Adapts a `CheckedDecider` to the store's `ClaimDecider`: when the
    decider fails, the failure is kept in `failed` and the claim declines (the
    store commits nothing); the caller re-raises it after the call."""

    # The caller's decider (read what it made here after the call).
    var inner: Self.D
    # What the decider failed with, when it did.
    var failed: Optional[JobStoreError]

    def __init__(out self, var inner: Self.D):
        """An adapter over `inner`, nothing failed."""
        self.inner = inner^
        self.failed = None

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            return self.inner.decide(view)
        except e:
            self.failed = Optional[JobStoreError](e^)
            return None


def claim_decide[
    S: Store, I: IdSource, D: CheckedDecider
](
    core: _Core[S, I],
    claim: List[String],
    mut decided: Decided[D],
    counted: Bool = True,
) raises JobStoreError -> Claim:
    """`Store.claim_decide` over `claim` with the adapted decider. When
    `counted`, it counts as one write before a store failure is raised (as the
    dispatch, callback and whole paths of Rust count it before their `?`); the
    node paths pass `counted=False`, as Rust's count nothing. Not guarded, and
    no wake is told: claim transactions are neither.
    The caller combines `decided.failed` and the returned claim as its Rust
    `match` does (the two claim paths differ)."""
    var result = Optional[Claim]()
    var failure = Optional[StoreError]()
    try:
        result = Optional[Claim](core.store[].claim_decide(claim, decided))
    except e:
        failure = Optional[StoreError](e.copy())
    if counted:
        _ = core.writes_add(1)
    if failure:
        raise JobStoreError.store(failure.value())
    return result.value().copy()
