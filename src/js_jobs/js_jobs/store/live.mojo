# =============================================================================
# live.mojo: the list of the jobs that have not ended (`list_live_jobs`), read
# through the active space and the space of rows this build cannot read, so its
# cost grows with the live jobs, not with the ended ones the table keeps until
# their retention ends. A `LiveFilter` passes over the rows whose labels or
# client it rules out before they are decoded, so a listing of one client's or
# one label's jobs decodes only those.
#
# The port of crates/js-jobs/src/store/live.rs.
#
# Differences from the Rust code:
#   - `BTreeMap<String, String>` is an `OrderedMap[String, String]`, so
#     `LiveFilter` compares with `map_eq`; the `NonZeroUsize` limit is an `Int`
#     of at least 1 (a limit below 1 is read as 1).
#   - `Place` is a tagged struct (`Place.start()`, `Place.after(id)`,
#     `Place.end()`), built by `place_of`; `LiveFilter.rules_out` is a method.
#   - A row's decode is counted (`decode_job_counted`), as Rust's `decode_job`
#     counts it in `peek::DECODES`.
#   - `tracing::warn!(%key, ..)` is `core.say_fields` with a `key` field.
# =============================================================================

from js_state import ResumeToken, Store
from js_state.scan import compare_keys

from .._eq import _opt_eq
from .._log import LogField, LogLevel
from .._ordered import OrderedMap, OrderedSet, map_eq
from ..codec.error import DecodeError
from ..codec.peek import peek_job
from ..error import JobStoreError
from ..ids import ClientName, IdSource
from ..keys import ACTIVE, JOB, UNREAD_JOB, indexed_row
from ..keys import job as job_key
from ..record_rows import JobRecord
from ._io import decode_job_counted
from .core import MAX_PAGE, _Core
from .index import IndexSpan, entry_page, rows_at
from .jobs import JobPage, same_key


struct LiveFilter(Copyable, Movable, Equatable, Writable):
    """What `list_live_jobs` keeps, judged from a job row's labels and client
    before the row is decoded: a job that carries every label of `labels` with
    the same value and, when `client` names one, was submitted by that client.
    The default (`LiveFilter()`) keeps every job."""

    # The labels every kept job carries, each with the same value.
    var labels: OrderedMap[String, String]
    # The client every kept job was submitted by; nothing keeps the jobs of
    # every client and those recorded with none.
    var client: Optional[ClientName]

    def __init__(out self):
        """The filter that keeps every job."""
        self.labels = OrderedMap[String, String]()
        self.client = Optional[ClientName]()

    def __init__(
        out self,
        var labels: OrderedMap[String, String],
        var client: Optional[ClientName],
    ):
        self.labels = labels^
        self.client = client^

    def rules_out(self, row: List[UInt8]) -> Bool:
        """Whether the job row `row` is one this filter rules out by its labels
        or its client, read without decoding it (`peek_job`). A row whose
        fields cannot be read so is not ruled out: it is decoded, and decoding
        answers it."""
        if len(self.labels) == 0 and not self.client:
            return False
        var peek = peek_job(row)
        if not peek:
            return False
        var look = peek.take()
        var labelled = True
        var keys = self.labels.keys()
        for i in range(len(keys)):
            var found = look.label(keys[i])
            var wanted = _bytes(self.labels.get(keys[i]).value())
            if not found or found.value() != wanted:
                labelled = False
                break
        var by = True
        if self.client:
            var got = look.client()
            by = False
            if got:
                by = got.value() == _bytes(self.client.value().as_str())
        return not (labelled and by)

    def __eq__(self, other: Self) -> Bool:
        return map_eq(self.labels, other.labels) and _opt_eq(
            self.client, other.client
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `LiveFilter { labels: {"k": "v"}, client: None }` (client
        `Some("name")` when named)."""
        writer.write("LiveFilter { labels: {")
        var keys = self.labels.keys()
        for i in range(len(keys)):
            if i > 0:
                writer.write(", ")
            writer.write('"', keys[i], '": "', self.labels.get(keys[i]).value(), '"')
        writer.write("}, client: ")
        if self.client:
            writer.write('Some("', self.client.value().as_str(), '")')
        else:
            writer.write("None")
        writer.write(" }")


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


struct Place(Copyable, Movable, Equatable, Writable):
    """Where a read of an index space begins for a list that resumes after the
    job table's key `after`: the entries of the jobs whose rows sort after it.
    The entries of a space sort as the ids do, and so as the rows' keys do."""

    # 0 start, 1 after, 2 end.
    var kind: UInt8
    # The id `after` names (kind 1); empty otherwise.
    var id: String

    def __init__(out self, kind: UInt8, var id: String):
        self.kind = kind
        self.id = id^

    @staticmethod
    def start() -> Self:
        """From the space's first entry: no key, or a key before every row of
        the table."""
        return Self(0, String())

    @staticmethod
    def after(id: String) -> Self:
        """After the space's entry of the job `id` names."""
        return Self(1, id.copy())

    @staticmethod
    def end() -> Self:
        """Nowhere: a key past every row of the table."""
        return Self(2, String())

    def is_start(self) -> Bool:
        """Whether this is `Place.start()`."""
        return self.kind == 0

    def is_after(self) -> Bool:
        """Whether this is `Place.after(id)`."""
        return self.kind == 1

    def is_end(self) -> Bool:
        """Whether this is `Place.end()`."""
        return self.kind == 2

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.id == other.id

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Start`, `After("id")` or `End`."""
        if self.kind == 0:
            writer.write("Start")
        elif self.kind == 1:
            writer.write('After("', self.id, '")')
        else:
            writer.write("End")


def place_of(after: Optional[ResumeToken]) -> Place:
    """The place in the spaces of a list that resumes after the job table's key
    `after`. For the store."""
    if not after:
        return Place.start()
    var key = after.value().key()
    var table = String(JOB)
    if key.startswith(table):
        return Place.after(String(key[byte = table.byte_length() :]))
    if compare_keys(key, table) < 0:
        return Place.start()
    return Place.end()


def list_live_jobs[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    after: Optional[ResumeToken],
    limit: Int,
    filter: LiveFilter,
) raises JobStoreError -> JobPage:
    """A page of the jobs that have not ended (queued, placed, starting or
    running), in id order, at most `limit` (and at most `MAX_PAGE`), from the
    start or after `after`, a key of the job table as the pages of `list_jobs`
    and of this call name: a token of either resumes the other. It reads a page
    of `limit` entries of the active space and of the space of job rows this
    build cannot read, from where `after` falls in them, and the rows of the
    first `limit` of those entries in id order, in batched reads by key. Each
    row is judged, not its entry: a row gone since is passed over, one that
    `filter` rules out by its labels or client is left out without being
    decoded, one that has ended since is left out, and one a later build wrote
    is left out, logged and named in `JobPage.skipped`, as `list_jobs` does. So
    a page can hold fewer jobs than the limit, or none, and still have a next
    page; it resumes after the last entry it took, whatever the filter left
    out. The ended rows of the table are never read.

    A row the filter rules out is not decoded, so a row of another label or
    client that would not parse is neither an error nor named in
    `JobPage.skipped`: only the rows the filter keeps are judged so.

    Raises `JobStoreError.corrupt` when a row the filter does not rule out does
    not parse, and `JobStoreError.store`. For the store."""
    var take = limit
    if take > MAX_PAGE:
        take = MAX_PAGE
    if take < 1:
        take = 1
    var from_ = place_of(after)
    var named = OrderedSet[String]()
    var more = False
    var spaces = [String(ACTIVE), String(UNREAD_JOB)]
    for i in range(len(spaces)):
        var resume = Optional[ResumeToken]()
        if from_.is_after():
            resume = Optional[ResumeToken](
                ResumeToken.after(spaces[i] + from_.id)
            )
        elif from_.is_end():
            break
        var page = entry_page(core, IndexSpan.all(spaces[i]), resume, take)
        if page.resume:
            more = True
        for j in range(len(page.entries)):
            var row = indexed_row(page.entries[j])
            if row:
                _ = named.insert(row.take())
    var all = named.keys()
    if len(all) > take:
        more = True
    var rows = List[String]()
    for i in range(min(len(all), take)):
        rows.append(all[i].copy())
    var resume = Optional[ResumeToken]()
    if more and len(rows) > 0:
        resume = Optional[ResumeToken](ResumeToken.after(rows[len(rows) - 1]))
    var jobs = List[JobRecord]()
    var skipped = List[String]()
    var read = rows_at(core, rows)
    for i in range(len(read)):
        var key = read[i].key.copy()
        if filter.rules_out(read[i].row.value):
            continue
        var found = Optional[JobRecord]()
        var failure = Optional[DecodeError]()
        try:
            var job = decode_job_counted(core, read[i].row.value)
            same_key(key, job_key(job.id))
            found = Optional[JobRecord](job^)
        except why:
            failure = Optional[DecodeError](why^)
        if failure:
            var why = failure.take()
            if not why.is_newer():
                raise JobStoreError.corrupt(key, why)
            var fields = List[LogField]()
            fields.append(LogField(name="key", value=key.copy()))
            core.say_fields(
                LogLevel.Warn,
                "a job row a later build wrote is left out of the list",
                fields,
            )
            skipped.append(key^)
        else:
            var job = found.take()
            if not job.state.is_ended():
                jobs.append(job^)
    return JobPage(jobs=jobs^, skipped=skipped^, resume=resume^)
