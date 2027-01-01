# =============================================================================
# callbacks.mojo: the delivery of jobs' completion callbacks, kept in the row
# `callback/<job id>`.
#
# The port of crates/js-jobs/src/store/callbacks.rs (docs/design/
# job-retry-and-completion-callback.md, section 5.5):
#
#   - Armed in the transaction that records a job that asks for a callback
#     (`recorded`): the row takes the signing key, which the job row replaces by
#     its digest, and a `webhook-id` minted from the store's id source.
#   - Due in the transaction that ends the job (`due_callback`): the first call
#     is due at the end, and the deadline is the end plus the one the job asked
#     for, cut to its retention end. A pending row has one entry under
#     `idx/callback/due/`, at the instant a claim may next take it.
#   - Claimed by one instance at a time (`claim_callbacks`): each due row in its
#     own claimed transaction, for `CALLBACK_CLAIM_LEASE_NS`; a claim not
#     answered by then lapses. A row past its deadline is expired instead.
#   - Answered by the claim that holds it (`answer_callback`): delivered,
#     abandoned, or due again after a doubling wait. A final state erases the
#     key.
#   - Raised at boot (`raise_callbacks_at_boot`): a pending row's deadline is
#     raised to at least the boot plus `BOOT_GRACE_NS`, and a pending row whose
#     job row is gone is deleted.
#   - Deleted with its job's row by the retention sweep (`drop_callbacks`).
#
# Differences from the Rust code:
#   - Each method of `JobStore` is a free function over the store's `_Core`.
#     The functions Rust marks `pub(super)` (`recorded`, `due_callback`,
#     `drop_callbacks`, `raise_callbacks_at_boot`, `base64url`) are for the
#     store: the other topic modules call them.
#   - Rust's `claim_decide` closure is the `_ClaimDecider` struct, which keeps
#     the claim it made in a field; a failure of the decider is kept by the
#     `Decided` adapter and re-raised after the store call, a failure winning
#     over the store's answer as Rust's `match (outcome?, failed)` has it.
#   - `base64url` takes the 16 bytes as a `List[UInt8]`.
#   - `recorded` returns a `Tuple[Txn, JobRecord]`, and `raise_callbacks_at_boot`
#     a `Tuple[Int, Int]` (written, read again), as Rust does.
#   - The tracing warning is a `say_fields` on the store's log sink.
#   - The entry reads (`entry_page`, `entries`, `rows_at`), `put_job`,
#     `write_each` are the topic modules' of index.rs and written.rs; the
#     read of a job's row is jobs.mojo's `job_row`, which answers a tuple.
# =============================================================================

from js_state import (
    Cond,
    ResumeToken,
    Store,
    StoreTime,
    Txn,
    TxnRead,
    Version,
    Versioned,
)
from js_types import CallbackAnswer, JobId

from ..keys import (
    CALLBACK as keys_CALLBACK,
    CALLBACK_DUE as keys_CALLBACK_DUE,
    JOB as keys_JOB,
    callback as keys_callback,
    callback_due as keys_callback_due,
    callback_due_below as keys_callback_due_below,
    job as keys_job,
)
from .._log import LogField, LogLevel
from .._ordered import OrderedSet
from ..callback import CallbackClaim, CallbackStatus, JobCallback
from ..callback_record import CallbackRecord
from ..codec.callback_fields import decode_callback, encode_callback
from ..codec.error import DecodeError
from ..error import JobStoreError
from ..ids import IdSource, InstanceId
from ..record_rows import JobRecord
from ..result import BOOT_GRACE_NS, SWEEP_BATCH
from ._io import (
    CheckedDecider,
    Decided,
    claim_decide,
    commit,
    get_row,
    mint,
    view_get,
    write,
)
from .core import _Core
from .index import IndexSpan, entries, entry_page, put_job, rows_at
from .jobs import job_row
from .written_write import write_each


# The alphabet of base64url (RFC 4648, section 5).
comptime _BASE64URL: StaticString = (
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
)


def base64url(bits: List[UInt8]) -> String:
    """`bits` in base64url without padding: 22 characters for the 16 bytes of a
    `webhook-id`. For the store."""
    var alphabet = _BASE64URL.as_bytes()
    var out = String()
    var at = 0
    var n = len(bits)
    while at < n:
        var have = n - at
        if have > 3:
            have = 3
        var a = UInt32(bits[at])
        var b = UInt32(0)
        var c = UInt32(0)
        if have > 1:
            b = UInt32(bits[at + 1])
        if have > 2:
            c = UInt32(bits[at + 2])
        var group = (a << 16) | (b << 8) | c
        var shift = 18
        for _ in range(have + 1):
            var sextet = Int((group >> UInt32(shift)) & 63)
            out += chr(Int(alphabet[sextet]))
            shift -= 6
        at += 3
    return out^


struct _Read(Copyable, Movable):
    """A callback row as read: the record and its version."""

    # The record the row holds.
    var callback: CallbackRecord
    # The version of the row.
    var version: Version

    def __init__(out self, var callback: CallbackRecord, version: Version):
        self.callback = callback^
        self.version = version


def callback_at(
    key: String, value: List[UInt8]
) raises JobStoreError -> CallbackRecord:
    """The callback the row `key` holds: `UnknownRow` for a row a later build
    wrote, `Corrupt` for any other that cannot be read, or that names another
    job than the key does. For the store."""
    var decoded = Optional[CallbackRecord]()
    try:
        decoded = Optional[CallbackRecord](decode_callback(value))
        if key != keys_callback(decoded.value().job):
            raise DecodeError.wrong_key()
    except e:
        raise JobStoreError.row(key, e^)
    return decoded.take()


def entry_of(callback: CallbackRecord) -> Optional[String]:
    """The due entry `callback` calls for: one while it is pending, none
    otherwise."""
    var at = callback.due_at()
    if not at:
        return Optional[String]()
    return Optional[String](keys_callback_due(at.value(), callback.job))


def row_of(entry: String) -> Optional[String]:
    """The row a due entry points at: `callback/<id>`; nothing for an entry
    that names no job."""
    if not entry.startswith(String(keys_CALLBACK_DUE)):
        return Optional[String]()
    var rest = String(entry[byte = keys_CALLBACK_DUE.byte_length() :])
    var slash = rest.find("/").or_else(-1)
    if slash < 0:
        return Optional[String]()
    try:
        var id = JobId.parse(String(rest[byte = slash + 1 :]))
        return Optional[String](keys_callback(id))
    except e:
        return Optional[String]()


def put_callback(
    var txn: Txn,
    before: Optional[CallbackRecord],
    after: CallbackRecord,
    cond: Cond,
) raises JobStoreError -> Txn:
    """`txn` with a put of `after` on `cond`, its due entry moved from that of
    `before`: the row's put, then the delete of the old entry when it differs,
    then the put of the new one. For the store."""
    txn = txn^.put(keys_callback(after.job), encode_callback(after), cond)
    var gone = Optional[String]()
    if before:
        gone = entry_of(before.value())
    var kept = entry_of(after)
    if gone:
        var differs = True
        if kept:
            differs = gone.value() != kept.value()
        if differs:
            txn = txn^.delete(gone.value().copy(), Cond.any())
    if kept:
        txn = txn^.put(kept.value().copy(), List[UInt8](), Cond.any())
    return txn^


def delete_callback(
    var txn: Txn, key: String, seen: Optional[CallbackRecord], cond: Cond
) -> Txn:
    """`txn` with a delete of the callback row `key`, as `seen` holds it, on
    `cond`, and of its due entry when `seen` is one this build reads. For the
    store."""
    txn = txn^.delete(key.copy(), cond)
    if seen:
        var entry = entry_of(seen.value())
        if entry:
            txn = txn^.delete(entry.value().copy(), Cond.any())
    return txn^


# -- armed and due ------------------------------------------------------------


def recorded[
    S: Store, I: IdSource
](
    core: _Core[S, I], var record: JobRecord
) raises JobStoreError -> Tuple[Txn, JobRecord]:
    """The transaction that records `record`, a new queued job, on its row
    absent, and the record as it is stored. A job that asks for a callback has
    its key replaced by the key's digest, and the same transaction writes its
    armed `callback/` row, with the key and a `webhook-id` minted from the
    store's id source, whatever the key held (a row of an earlier job of the id
    that an older build's sweep left). Raises `CallbackKeyMissing` when the
    callback holds its key's digest, not the key; `Mint`; `TooLarge`. For the
    store."""
    if not record.spec.callback:
        var txn = put_job(Txn(), Optional[JobRecord](), record, Cond.absent())
        return Tuple[Txn, JobRecord](txn^, record^)
    var callback = record.spec.callback.value().copy()
    if not callback.key.is_key():
        raise JobStoreError.callback_key_missing(record.id.copy())
    var key = callback.key.signing_key()
    var webhook_id = base64url(mint(core))
    var armed = CallbackRecord.armed(
        record.id.copy(), callback, key^, webhook_id^
    )
    var stored = record^
    stored.spec.callback = Optional[JobCallback](callback.digested())
    var txn = put_job(Txn(), Optional[JobRecord](), stored, Cond.absent())
    txn = put_callback(txn^, Optional[CallbackRecord](), armed, Cond.any())
    return Tuple[Txn, JobRecord](txn^, stored^)


def read_callback[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[_Read]:
    """The callback row of the job `id`, with its version; nothing when there
    is none."""
    var key = keys_callback(id)
    var row = get_row(core, key)
    if not row:
        return Optional[_Read]()
    var found = row.take()
    var callback = callback_at(key, found.value)
    return Optional[_Read](_Read(callback^, found.version))


def due_callback[
    S: Store, I: IdSource
](
    core: _Core[S, I], var txn: Txn, ended: JobRecord, now: StoreTime
) raises JobStoreError -> Txn:
    """`txn`, which writes `ended` (the job as it is written) at `now`, with the
    job's callback made due at its version read when that write ends the job:
    the first call due at `now`, and the deadline set. A write that does not end
    the job, a job without a callback, and one whose row is gone or not armed
    (none this build writes), is `txn` as it is. Raises `UnknownRow` or
    `Corrupt` when the row cannot be read; `Store`. For the store."""
    if (not ended.state.is_ended()) or not ended.spec.callback:
        return txn^
    var read = read_callback(core, ended.id)
    if not read:
        return txn^
    var armed = read.take()
    var retention_ends = now
    if ended.retention_ends:
        retention_ends = ended.retention_ends.value()
    var due = armed.callback.due(now, retention_ends)
    if due:
        return put_callback(
            txn^,
            Optional[CallbackRecord](armed.callback.copy()),
            due.value(),
            Cond.version(armed.version),
        )
    return txn^


# -- claimed ------------------------------------------------------------------


struct _ClaimDecider(CheckedDecider):
    """The decision of one claim of the callback row `key`, for `by` at `now`,
    on what the claim's view shows (Rust's `decide_claim`): the transaction that
    claims (or expires) it, and in `made` the claim it makes; nothing when the
    row is not claimable at `now`, or cannot be read."""

    # The callback row's key.
    var key: String
    # The instance claiming.
    var by: InstanceId
    # The instant of the claim.
    var now: StoreTime
    # The claim the last decision made; none for an expiry or a decline.
    var made: Optional[CallbackClaim]

    def __init__(out self, var key: String, var by: InstanceId, now: StoreTime):
        self.key = key^
        self.by = by^
        self.now = now
        self.made = Optional[CallbackClaim]()

    def decide[
        R: TxnRead
    ](mut self, mut view: R) raises JobStoreError -> Optional[Txn]:
        var row = view_get(view, self.key)
        var callback = Optional[CallbackRecord]()
        if row:
            try:
                callback = Optional[CallbackRecord](
                    callback_at(self.key, row.value().value)
                )
            except e:
                # A row that went, or that this build cannot read, is declined
                # as one that is not due is.
                callback = Optional[CallbackRecord]()
        if not row or not callback or not callback.value().claimable(self.now):
            return Optional[Txn]()
        var claimed = callback.value().copy().claimed(self.by, self.now)
        var txn = put_callback(
            Txn(),
            callback,
            claimed.record,
            Cond.version(row.value().version),
        )
        self.made = claimed.claim.copy()
        return Optional[Txn](txn^)


def claim_callbacks[
    S: Store, I: IdSource
](
    core: _Core[S, I], by: InstanceId, now: StoreTime, limit: Int
) raises JobStoreError -> List[CallbackClaim]:
    """Claims up to `limit` callbacks due at `now` for the instance `by`, each
    until `CALLBACK_CLAIM_LEASE_NS` past `now`, so no other instance sends it
    meanwhile. The due entries are read in order of the instant each row became
    claimable; each row is claimed in a transaction of its own on its locked row
    and read again there, so a row another instance holds or has just claimed is
    left to it. A claim counts a try at `now`. A row whose deadline is at or
    before `now` is expired instead, its key erased, and not handed out. An
    entry whose row is gone, or no longer calls for it, is deleted. A row this
    build cannot read is left as it is and logged. Returns the claims, in the
    order of the entries.

    Raises a store error when the due callbacks cannot be read or claimed; what
    was claimed before the failure stays claimed until its lease ends."""
    var claims = List[CallbackClaim]()
    var page = limit
    if page > SWEEP_BATCH:
        page = SWEEP_BATCH
    if page < 1:
        return claims^
    var due = IndexSpan(
        prefix=String(keys_CALLBACK_DUE),
        below=Optional[String](
            keys_callback_due_below(now.saturating_add(1))
        ),
    )
    var resume = Optional[ResumeToken]()
    while True:
        var read = entry_page(core, due, resume, page)
        for i in range(len(read.entries)):
            if len(claims) == limit:
                return claims^
            var made = _claim_entry(core, read.entries[i], by, now)
            if made:
                claims.append(made.take())
        if not read.resume:
            return claims^
        resume = read.resume.copy()


def _claim_entry[
    S: Store, I: IdSource
](
    core: _Core[S, I], entry: String, by: InstanceId, now: StoreTime
) raises JobStoreError -> Optional[CallbackClaim]:
    """One claim of `claim_callbacks`, of the row the due entry `entry` points
    at: the claim it made, or nothing when it made none."""
    # An entry that names no job is a later build's: it is left as it is.
    var named = row_of(entry)
    if not named:
        return Optional[CallbackClaim]()
    var key = named.take()
    var row = get_row(core, key)
    if not row:
        _drop_entry(core, entry, Optional[String](), Optional[Version]())
        return Optional[CallbackClaim]()
    var found = row.take()
    var callback = Optional[CallbackRecord]()
    try:
        callback = Optional[CallbackRecord](callback_at(key, found.value))
    except e:
        callback = Optional[CallbackRecord]()
    if not callback:
        core.say_fields(
            LogLevel.Warn,
            "a callback row this build cannot read is left as it is",
            [LogField(name="key", value=key)],
        )
        return Optional[CallbackClaim]()
    var wanted = entry_of(callback.value())
    if not wanted or wanted.value() != entry:
        _drop_entry(
            core,
            entry,
            Optional[String](key.copy()),
            Optional[Version](found.version),
        )
        return Optional[CallbackClaim]()
    var claim = List[String]()
    claim.append(key.copy())
    var decided = Decided[_ClaimDecider](_ClaimDecider(key^, by.copy(), now))
    var outcome = claim_decide(core, claim, decided)
    if decided.failed:
        raise decided.failed.value().copy()
    if outcome.is_committed():
        return decided.inner.made.copy()
    return Optional[CallbackClaim]()


def _drop_entry[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    entry: String,
    key: Optional[String],
    version: Optional[Version],
) raises JobStoreError:
    """Deletes the due entry `entry`, which its row (`key` and the `version`
    read) no longer calls for, or which has no row: at that version, so a row
    written since keeps an entry it may call for again."""
    var txn = Txn()
    if key is not None and version is not None:
        txn = txn^.check(key.value().copy(), Cond.version(version.value()))
    # A row written since keeps its entry: the next claim decides it again.
    _ = write(core, txn^.delete(entry.copy(), Cond.any()))


# -- answered and read --------------------------------------------------------


def answer_callback[
    S: Store, I: IdSource
](
    core: _Core[S, I], claim: CallbackClaim, answer: CallbackAnswer, now: StoreTime
) raises JobStoreError:
    """Records `answer` to the try `claim` made, at `now`, at the version of the
    callback's row read, when the row still holds `claim`: a delivery or an
    abandon ends the delivery and erases the key; a failure keeps its class, and
    the next try is due after a wait that starts at 5 s and doubles with each
    try to at most 10 minutes, never later than the deadline. A failure at or
    past the deadline expires the callback, and erases the key.

    Raises `Stale` when the callback's row no longer holds `claim` (it lapsed and
    another claim took the row, it was answered, or the row is gone) or changed
    before the commit, and nothing is written; `UnknownRow` or `Corrupt` when the
    row cannot be read; a store error when the answer cannot be written."""
    var read = read_callback(core, claim.job)
    if not read:
        raise JobStoreError.stale(claim.job.copy())
    var held = read.take()
    if not held.callback.holds(claim.held):
        raise JobStoreError.stale(claim.job.copy())
    var answered = held.callback.copy().answered(answer, now)
    var txn = put_callback(
        Txn(),
        Optional[CallbackRecord](held.callback.copy()),
        answered,
        Cond.version(held.version),
    )
    _ = commit(core, claim.job, txn^)


def callback_status[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[CallbackStatus]:
    """Where the delivery of the callback of the job `id` stands. Nothing when
    the job has no callback, or when its row is gone (none this build deletes
    before its job's). Raises `NotFound` when there is no job `id`; `UnknownRow`
    or `Corrupt` when the job's row or its callback's cannot be read; a store
    error when a row cannot be read."""
    var read = job_row(core, id)
    if not read[0].spec.callback:
        return Optional[CallbackStatus]()
    var held = read_callback(core, id)
    if not held:
        return Optional[CallbackStatus]()
    return Optional[CallbackStatus](held.value().callback.status())


def callbacks_pending[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> UInt64:
    """How many callbacks are pending: their jobs have ended, and no try has yet
    been answered 2xx or 410 and no deadline has expired them. Counted from the
    due entries alone (one per pending row, claimed or not), which are read by
    key and never by row. A row past its deadline counts until the next claim
    expires it. Raises a store error when the entries cannot be read."""
    var due = IndexSpan(
        prefix=String(keys_CALLBACK_DUE), below=Optional[String]()
    )
    return UInt64(len(entries(core, due)))


def drop_callbacks[
    S: Store, I: IdSource
](
    core: _Core[S, I], var txn: Txn, jobs: List[JobRecord]
) raises JobStoreError -> Txn:
    """`txn`, which deletes the rows of the jobs `jobs` past their retention
    end, with the callback row of each that has a callback deleted too, and its
    due entry. A row this build cannot read is deleted with its job all the
    same. For the store."""
    for i in range(len(jobs)):
        if not jobs[i].spec.callback:
            continue
        var key = keys_callback(jobs[i].id)
        var row = get_row(core, key)
        var read = Optional[CallbackRecord]()
        if row:
            try:
                read = Optional[CallbackRecord](
                    callback_at(key, row.value().value)
                )
            except e:
                read = Optional[CallbackRecord]()
        txn = delete_callback(txn^, key, read, Cond.any())
    return txn^


# -- raised at boot -----------------------------------------------------------


struct _Due(Movable):
    """A row the boot raises: its key and the transaction that raises it."""

    # The callback row's key.
    var key: String
    # The transaction.
    var txn: Txn

    def __init__(out self, var key: String, var txn: Txn):
        self.key = key^
        self.txn = txn^


def _job_key_of(callback_key: String) -> String:
    """The key of the job row of the callback row `callback_key`
    (`callback/<id>` to `job/<id>`)."""
    return String(keys_JOB) + String(
        callback_key[byte = keys_CALLBACK.byte_length() :]
    )


def raise_callbacks_at_boot[
    S: Store, I: IdSource
](core: _Core[S, I], boot: StoreTime) raises JobStoreError -> Tuple[Int, Int]:
    """The boot's raise of the callback rows, each in a transaction of its own at
    the version read: the pending rows, found by their due entries and read by
    key with their jobs' rows, so a boot reads no callback of a job whose
    delivery is over. A pending row's deadline is raised to at least `boot` plus
    `BOOT_GRACE_NS`, and a pending row whose job row is gone is deleted on that
    row still being absent. A row another writer changed in between is read
    again, with its job row, and decided again. A row a later build wrote is left
    as it is. Returns how many rows it wrote, and how many it read again. For the
    store."""
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    var pending = IndexSpan(
        prefix=String(keys_CALLBACK_DUE), below=Optional[String]()
    )
    var listed = entries(core, pending)
    var named_set = OrderedSet[String]()
    for i in range(len(listed)):
        var row = row_of(listed[i])
        if row:
            _ = named_set.insert(row.take())
    var named = named_set.keys()
    var rows = rows_at(core, named)
    # In key order, as the callback keys they are made from are.
    var job_keys = List[String]()
    for i in range(len(rows)):
        job_keys.append(_job_key_of(rows[i].key))
    var held = OrderedSet[String]()
    var job_rows = rows_at(core, job_keys)
    for i in range(len(job_rows)):
        _ = held.insert(job_rows[i].key.copy())
    var due = List[_Due]()
    for i in range(len(rows)):
        var key = rows[i].key.copy()
        var raised = _raised_callback(
            key, rows[i].row, floor, held.contains(_job_key_of(key))
        )
        if raised:
            due.append(raised.take())
    var written = 0
    var again = 0
    while len(due) > 0:
        var due_keys = List[String]()
        var txns = List[Txn]()
        for i in range(len(due)):
            due_keys.append(due[i].key.copy())
            txns.append(due[i].txn.copy())
        var landed = write_each(core, txns^)
        due = List[_Due]()
        for i in range(len(due_keys)):
            if landed[i]:
                written += 1
                continue
            again += 1
            var job = get_row(core, _job_key_of(due_keys[i]))
            var row = get_row(core, due_keys[i])
            if row:
                var raised = _raised_callback(
                    due_keys[i].copy(), row.value(), floor, Bool(job)
                )
                if raised:
                    due.append(raised.take())
    return Tuple[Int, Int](written, again)


def _raised_callback(
    var key: String, row: Versioned, floor: StoreTime, held: Bool
) raises JobStoreError -> Optional[_Due]:
    """The transaction that raises the callback row `row` at `key` to `floor`, or
    deletes it when its job row is not `held` (on that row being absent still),
    at the version read, with its key; nothing when the row needs neither or is
    one a later build wrote."""
    var found = Optional[CallbackRecord]()
    try:
        found = Optional[CallbackRecord](callback_at(key, row.value))
    except e:
        if e.is_unknown_row():
            return Optional[_Due]()
        raise e^
    var callback = found.take()
    var cond = Cond.version(row.version)
    if not held:
        var txn = Txn().check(keys_job(callback.job), Cond.absent())
        txn = delete_callback(
            txn^, key, Optional[CallbackRecord](callback.copy()), cond
        )
        return Optional[_Due](_Due(key^, txn^))
    var raised = callback.raised_at_boot(floor)
    if not raised:
        return Optional[_Due]()
    var txn = put_callback(
        Txn(), Optional[CallbackRecord](callback.copy()), raised.value(), cond
    )
    return Optional[_Due](_Due(key^, txn^))
