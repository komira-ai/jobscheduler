# =============================================================================
# trace_table.mojo: the reader of the trace tables of the base sets.
#
# The port of `parse` and its types (`Row`, `Kind`, `Mark`, `TraceError::BadRow`) of crates/js-mac-pool/tests/common/
# trace.rs, which the tests of the base sets read the goldens `trace_macos26.tsv` and `trace_macos27.tsv` with. The
# writer of that file and the rest of the Mac trace runner are not ported.
# =============================================================================

from ._text import debug_str, lines_of, split_on

comptime _HEADER = "kind\tline\ttouched\tneeded\tworkloads\ttouched_by\tdenial_changed"


struct TraceError(Copyable, Equatable, Movable, Writable):
    """A table row is not in the table format. It writes `bad table row: <row, quoted>`."""

    var row: String
    """The row as it was read."""

    def __init__(out self, row: String):
        self.row = row

    def __eq__(self, other: Self) -> Bool:
        return self.row == other.row

    def __ne__(self, other: Self) -> Bool:
        return self.row != other.row

    def write_to(self, mut writer: Some[Writer]):
        writer.write("bad table row: ", debug_str(self.row))


struct Kind(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """What a row of the table is about."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Baseline = Kind(_v=0)
    """What a workload did with the whole base set."""
    comptime Name = Kind(_v=1)
    """A `file-read-metadata` name of the base set."""
    comptime Read = Kind(_v=2)
    """A `file-read*` line of the base set."""
    comptime Setuid = Kind(_v=3)
    """A setuid or setgid file of the host that the traced set lists."""
    comptime SetuidNew = Kind(_v=4)
    """A setuid or setgid file of the host that the traced set does not list."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Mark(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """A yes/no column that may also be unknown or not applicable."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Yes = Mark(_v=0)
    """Yes."""
    comptime No = Mark(_v=1)
    """No."""
    comptime Unknown = Mark(_v=2)
    """Not measured."""
    comptime Na = Mark(_v=3)
    """Not a question for this row."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Row(Copyable, Movable):
    """One row of the table."""

    var kind: Kind
    """What the row is about."""
    var line: String
    """The base-set line (`literal /etc`, `subpath /usr/lib`), the workload or the file."""
    var touched: Mark
    """Whether a workload touched the line (from `fs_usage`)."""
    var needed: Mark
    """Whether a workload fails without the line."""
    var workloads: List[String]
    """Baseline: the outcome. Otherwise the workloads that fail without the line."""
    var touched_by: List[String]
    """`workload/process` pairs that touched the line."""
    var denial_changed: List[String]
    """Denied reads whose outcome changed without the line (expected: none)."""

    def __init__(out self, kind: Kind, line: String):
        """A row with nothing measured."""
        self.kind = kind.copy()
        self.line = line
        self.touched = Mark.Na
        self.needed = Mark.Na
        self.workloads = List[String]()
        self.touched_by = List[String]()
        self.denial_changed = List[String]()


def _kind(text: String) -> Optional[Kind]:
    if text == "baseline":
        return Optional[Kind](Kind.Baseline)
    if text == "name":
        return Optional[Kind](Kind.Name)
    if text == "read":
        return Optional[Kind](Kind.Read)
    if text == "setuid":
        return Optional[Kind](Kind.Setuid)
    if text == "setuid-new":
        return Optional[Kind](Kind.SetuidNew)
    return None


def _mark(text: String) -> Optional[Mark]:
    if text == "yes":
        return Optional[Mark](Mark.Yes)
    if text == "no":
        return Optional[Mark](Mark.No)
    if text == "?":
        return Optional[Mark](Mark.Unknown)
    if text == "-":
        return Optional[Mark](Mark.Na)
    return None


def _list(text: String) -> List[String]:
    if text == "-":
        return List[String]()
    return split_on(text, 44)


def parse_table(text: String) raises TraceError -> List[Row]:
    """The rows of a table (the `#` lines and the header are skipped); raises `TraceError` for a row that is not seven
    tab-separated columns of known values."""
    var rows = List[Row]()
    var lines = lines_of(text)
    for i in range(len(lines)):
        var line = lines[i]
        if line.startswith("#") or line == _HEADER:
            continue
        var cols = split_on(line, 9)
        if len(cols) != 7:
            raise TraceError(line)
        var kind = _kind(cols[0])
        var touched = _mark(cols[2])
        var needed = _mark(cols[3])
        if not kind or not touched or not needed:
            raise TraceError(line)
        var row = Row(kind.value(), cols[1])
        row.touched = touched.value().copy()
        row.needed = needed.value().copy()
        row.workloads = _list(cols[4])
        row.touched_by = _list(cols[5])
        row.denial_changed = _list(cols[6])
        rows.append(row^)
    return rows^
