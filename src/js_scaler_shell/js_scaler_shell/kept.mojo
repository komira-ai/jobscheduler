# =============================================================================
# kept.mojo: where the scaler's records and the hosts the registry refused to
# remove are kept: the two files beside the state file (`RecordsFile`,
# `UnremovedFile`), or, with a store setting, two keys of the state store.
#
# The port of crates/js-lease-server/src/scaler/kept.rs.
#
#   acquires/scaler/records    all of the scaler's `Records`, in their own format
#                              (`encode_records`: JSON, versioned), written whole
#   acquires/scaler/unremoved  the hosts to remove, the text of the unremoved
#                              file: {"version":1,"hosts":[...]}
#
# Each save is one transaction that puts its key whole, made where the file would
# be written: the records before the first call a step decided, the hosts before
# the registry is asked to remove one. A save that cannot be committed is the
# shell's failed save, as a file that cannot be written is. The keys are read once
# at start, and refused as the files are when they cannot be read as written; a
# live pool that is not at its first start does not start without the records key,
# as it does not without the file.
# =============================================================================

from std.memory import ArcPointer

from js_config.refusal import StartupError
from js_config.secret import is_utf8
from js_scaler import Records, decode_records, encode_records
from js_state import Cond, Outcome, Store, Txn, Versioned

from .records_file import RecordsFile
from .replace import IoError
from .unremoved import UnremovedFile, decode, encode

# The key of the scaler's records.
comptime RECORDS = "acquires/scaler/records"

# The key of the hosts the registry refused to remove.
comptime UNREMOVED = "acquires/scaler/unremoved"


def commit_put[S: Store](store: S, key: String, text: String) raises IoError:
    """Puts `text` at `key` in one transaction. The scaler's keys are written
    whole by the one server that runs the scaler, whatever the row holds, so the
    put has no condition.

    Raises:
        `IoError` when the store failed, or refused the write (the key is named).
    """
    var outcome = Optional[Outcome]()
    try:
        outcome = Optional[Outcome](store.txn(Txn().put(key, text, Cond.any())))
    except e:
        raise IoError(String(e))
    if outcome.value().is_err():
        raise IoError("the store refused the write of " + outcome.value().conflict().key)


struct ScalerKeeper[S: Store](Movable):
    """Where the shell's saves go: the files, or the state store."""

    var _records: Optional[RecordsFile]
    var _unremoved: Optional[UnremovedFile]
    var _store: Optional[ArcPointer[Self.S]]

    def __init__(
        out self,
        var records: Optional[RecordsFile],
        var unremoved: Optional[UnremovedFile],
        var store: Optional[ArcPointer[Self.S]],
    ):
        self._records = records^
        self._unremoved = unremoved^
        self._store = store^

    @staticmethod
    def files(var records: RecordsFile, var unremoved: UnremovedFile) -> Self:
        """A keeper that writes the two files."""
        return Self(
            Optional[RecordsFile](records^),
            Optional[UnremovedFile](unremoved^),
            Optional[ArcPointer[Self.S]](),
        )

    @staticmethod
    def in_store(store: ArcPointer[Self.S]) -> Self:
        """A keeper that writes the two keys of `store`."""
        return Self(
            Optional[RecordsFile](),
            Optional[UnremovedFile](),
            Optional[ArcPointer[Self.S]](store),
        )

    def save(self, records: Records) raises IoError:
        """Makes the file or the key hold `records`, all of them.

        Raises:
            `IoError` when the file could not be written, or the store failed or
            refused the commit; what was kept before is still there.
        """
        if self._store:
            commit_put(self._store.value()[], RECORDS, encode_records(records))
            return
        self._records.value().save(records)

    def save_unremoved(self, hosts: List[String]) raises IoError:
        """Makes the file or the key hold `hosts`, all of them.

        Raises:
            `IoError` as for `save`.
        """
        if self._store:
            commit_put(self._store.value()[], UNREMOVED, encode(hosts))
            return
        self._unremoved.value().save(hosts)


struct KeptRead(Movable):
    """The records and the hosts to remove that a store holds."""

    var records: Records
    var unremoved: List[String]

    def __init__(out self, var records: Records, var unremoved: List[String]):
        self.records = records^
        self.unremoved = unremoved^


def _missing() -> String:
    return (
        RECORDS
        + " is missing from the store, and a pool with"
        ' launch = "live" does not start without its scaler records: it would'
        " launch again for machines that may already exist and forget the"
        " day's spend. If this is the first start of the pool, start once with"
        ' --boot initialise (boot = "initialise" in the file)'
    )


def _text[S: Store](store: S, key: String) raises -> Optional[String]:
    """The text at `key`; none when the key is absent."""
    var row = Optional[Versioned]()
    try:
        row = store.get(key)
    except e:
        raise Error(key + " could not be read: " + String(e))
    if not row:
        return None
    if not is_utf8(row.value().value):
        raise Error(key + " is not text")
    return Optional[String](String(unsafe_from_utf8=Span(row.value().value)))


def read[S: Store](store: S, existing: Bool) raises -> KeptRead:
    """The records and the hosts to remove that `store` holds, read at start. No
    records key is no records, unless `existing` (a live pool not at its first
    start), when it is a refusal; no hosts key is no hosts.

    Raises:
        An error whose text names the key: the store could not be read, a value is
        not text, or is not records or a list of hosts, or the records are missing
        and `existing`.
    """
    var records = Records()
    var kept = _text(store, RECORDS)
    if kept:
        try:
            records = decode_records(kept.value())
        except e:
            raise Error(RECORDS + " does not hold valid scaler records: " + String(e))
    elif existing:
        raise Error(_missing())
    var hosts = List[String]()
    var listed = _text(store, UNREMOVED)
    if listed:
        try:
            hosts = decode(listed.value())
        except e:
            raise Error(UNREMOVED + " does not hold a valid list of hosts: " + String(e))
    return KeptRead(records^, hosts^)


def import_pair(
    records: RecordsFile, unremoved: UnremovedFile, existing: Bool
) raises StartupError -> List[Tuple[String, List[UInt8]]]:
    """The keys the first start over a store imports from the two files: the
    records file's text, read and checked as at a start without a store (so its
    refusals stand), when there is a file, and the hosts of the unremoved file,
    when it lists any (no file lists none). `existing` is as for `read`: a live
    pool not at its first start is refused when there is no records file, before
    anything is imported.

    Raises:
        `StartupError` for the readers' refusals of the files, naming the file.
    """
    var text = records.import_text(existing)
    var hosts = unremoved.load()
    var out = List[Tuple[String, List[UInt8]]]()
    if text:
        out.append((String(RECORDS), _bytes(text.value())))
    if len(hosts) > 0:
        out.append((String(UNREMOVED), _bytes(encode(hosts))))
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^
