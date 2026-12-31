# =============================================================================
# records_file.mojo: the scaler's records file: `<state file>.scaler`.
#
# The port of crates/js-lease-server/src/scaler/store.rs. With a state store no such
# file is read or written: the records are the key `acquires/scaler/records`, in
# the same format (the `kept` module), and the file is read once, by the first
# start over an empty store, which imports its text.
#
# The file holds all of the `Records` (`encode_records` is its format: JSON,
# versioned), written whole with `replace`: to a new file beside it that only the
# owner can use, synced, renamed over the old one, and the directory synced. A
# reader refuses a file anyone else can use, one of another version and one that
# is not records: a start with no records would launch again.
# =============================================================================

from js_config.refusal import StartupError
from js_config.secret import is_utf8
from js_scaler import Records, decode_records, encode_records

from .replace import IoError, read_if_present, replace

# The flag the refusals name: the file lives beside the state file.
comptime _FLAG = "--state-file"


struct _Checked(Movable):
    """The records in the file and the text they were read from."""

    var records: Records
    var text: String

    def __init__(out self, var records: Records, var text: String):
        self.records = records^
        self.text = text^

    def into_records(deinit self) -> Records:
        """The records, consuming the result."""
        return self.records^

    def into_text(deinit self) -> String:
        """The text, consuming the result."""
        return self.text^


struct RecordsFile(Copyable, Movable):
    """Where the scaler's records are kept."""

    var _path: String

    def __init__(out self, path: String):
        """The file at `path`."""
        self._path = path.copy()

    def load(self) raises StartupError -> Records:
        """The records in the file; the default records when there is no file
        (the first start).

        A live pool does not start on this: it starts on `load_existing` unless
        the operator said it is the first start.

        Raises:
            `StartupError` when the file is not owner-only, cannot be read, is not
            text, is of another version, or is not records.
        """
        var checked = self._checked()
        if not checked:
            return Records()
        return checked.take().into_records()

    def load_existing(self) raises StartupError -> Records:
        """The records in the file, which must be there: a start with no records
        has forgotten every machine in flight and the spend of the day, so a live
        pool that was not told this is its first start does not take a missing
        file for one.

        Raises:
            `StartupError` as for `load`, and when there is no file; the refusal
            names the file and the remedy.
        """
        var checked = self._checked()
        if not checked:
            raise self._missing()
        return checked.take().into_records()

    def _checked(self) raises StartupError -> Optional[_Checked]:
        """The records in the file and the text they were read from; none when
        there is no file."""
        var bytes = Optional[List[UInt8]]()
        try:
            bytes = read_if_present(self._path)
        except e:
            raise StartupError.new(_FLAG, e.text)
        if not bytes:
            return None
        if not is_utf8(bytes.value()):
            raise self._refused("it is not text")
        var text = String(unsafe_from_utf8=Span(bytes.value()))
        try:
            return Optional[_Checked](_Checked(decode_records(text), text^))
        except e:
            raise self._refused(String(e))

    def import_text(self, existing: Bool) raises StartupError -> Optional[String]:
        """The file's text, read and checked as `load` reads it, for the import
        of the first start over a store: none when there is no file, unless
        `existing` (a live pool not at its first start), when a missing file is
        refused as `load_existing` refuses it."""
        var checked = self._checked()
        if checked:
            return Optional[String](checked.take().into_text())
        if existing:
            raise self._missing()
        return None

    def _missing(self) -> StartupError:
        return StartupError.new(
            _FLAG,
            self._path
            + ' is missing, and a pool with launch = "live" does not start without'
            " its scaler records: it would launch again for machines that may"
            " already exist and forget the day's spend. Restore the file; if this"
            " is the first start of the pool, start once with --boot initialise"
            ' (boot = "initialise" in the file)',
        )

    def _refused(self, why: String) -> StartupError:
        return StartupError.new(
            _FLAG, self._path + " is not a valid scaler records file: " + why
        )

    def save(self, records: Records) raises IoError:
        """Replaces the file with `records`, all of them.

        Raises:
            `IoError` when the file could not be written; the old file is then
            still there.
        """
        var text = encode_records(records)
        var bytes = List[UInt8]()
        bytes.extend(Span(text.as_bytes()))
        replace(self._path, bytes)
