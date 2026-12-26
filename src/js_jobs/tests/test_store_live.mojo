# =============================================================================
# test_store_live.mojo: the live list's `LiveFilter`: the rows it rules out by
# their labels or client are passed over without being decoded, the rows it
# keeps are judged as before, and the pages and their tokens are those of the
# unfiltered list; and where a token falls in the index spaces.
#
# The ported tests of crates/js-jobs/src/store/live_tests.rs and of the inline
# test of crates/js-jobs/src/store/live.rs, under their Rust names, on a `_Core`
# over the in-memory fake.
#
# Differences from the Rust code:
#   - The jobs are written as rows directly (`put_job` in one transaction each,
#     as `test_store_queue_reads.mojo` does), not through the suite's `Rig` and
#     `insert_queued`; each is a `bare_job` with the labels and client of the
#     Rust table. The rows decoded are counted by the core's decode counter
#     (Rust's `peek::decodes`).
#   - A page is compared by its ids, its skipped keys and its resume key.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, ResumeToken, Txn
from js_types import JobId, Labels, TextMap

from js_jobs import ClientName, RandomIds
from js_jobs._ordered import OrderedMap
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, bare_job, set_field
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.tags import JOB_ID
from js_jobs.error import JobStoreError
from js_jobs.record_rows import JobRecord
from js_jobs.states import JobState
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.index import put_job
from js_jobs.store.jobs import JobPage
from js_jobs.store.live import LiveFilter, Place, list_live_jobs, place_of

comptime Core = _Core[Fake, RandomIds]


def _opened() -> Core:
    """A core over an empty in-memory fake."""
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return Core(fake^, RandomIds(), SCHEMA_VERSION)


def _client(name: String) raises -> ClientName:
    """The client name `name`."""
    return ClientName.parse(name)


def _submit(
    core: Core, text: String, by: Optional[String], instance: String
) raises:
    """Records the queued job `text` of `by` (nothing: recorded with no
    client) with the labels `kbf-instance` = `instance` and `team` = `build`."""
    var caller = TextMap()
    _ = caller.insert("kbf-instance", instance)
    _ = caller.insert("team", "build")
    var job = bare_job()
    job.id = JobId.parse(text)
    job.spec.labels = Labels.from_caller(caller)
    if by:
        job.client = Optional[ClientName](_client(by.value()))
    var txn = put_job(Txn(), Optional[JobRecord](), job, Cond.absent())
    var outcome = core.store[].txn(txn^)
    assert_true(outcome.is_ok(), "a fresh job is created")


def _six() raises -> Core:
    """Six queued jobs of two clients and one with no client, two processes'
    instance labels between them:

    | id  | client | `kbf-instance` |
    |-----|--------|----------------|
    | a-1 | ci     | fe-1           |
    | b-1 | ops    | fe-1           |
    | c-2 | ci     | fe-2           |
    | d-1 | ci     | fe-1           |
    | e-2 | ops    | fe-2           |
    | f-1 | none   | fe-1           |
    """
    var core = _opened()
    _submit(core, "a-1", Optional[String]("ci"), "fe-1")
    _submit(core, "b-1", Optional[String]("ops"), "fe-1")
    _submit(core, "c-2", Optional[String]("ci"), "fe-2")
    _submit(core, "d-1", Optional[String]("ci"), "fe-1")
    _submit(core, "e-2", Optional[String]("ops"), "fe-2")
    _submit(core, "f-1", Optional[String](), "fe-1")
    return core^


def _instance(instance: String, by: Optional[String]) raises -> LiveFilter:
    """The filter of the label `kbf-instance` = `instance`, and the client `by`
    when one is named."""
    var labels = OrderedMap[String, String]()
    _ = labels.insert("kbf-instance", instance)
    var client = Optional[ClientName]()
    if by:
        client = Optional[ClientName](_client(by.value()))
    return LiveFilter(labels^, client^)


def _join(items: List[String]) -> String:
    """The items in one text, comma separated."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _ids(page: JobPage) -> String:
    """The ids of a page's jobs."""
    var out = List[String]()
    for i in range(len(page.jobs)):
        out.append(page.jobs[i].id.as_str())
    return _join(out)


def _resume_key(page: JobPage) -> String:
    """The key of a page's resume token, `none` for the last page."""
    if page.resume:
        return page.resume.value().key()
    return "none"


def _put_raw(core: Core, key: String, value: List[UInt8]) raises:
    """Writes `value` under `key`, whatever it held."""
    var outcome = core.store[].txn(Txn().put(key.copy(), value.copy(), Cond.any()))
    assert_true(outcome.is_ok())


def _check(
    core: Core, filter: LiveFilter, expected: String, name: String
) raises:
    """Asserts a page of the live list from the start under `filter` lists
    exactly the ids `expected`, decoded that many rows, and has no next page."""
    var before = core.decodes()
    var page = list_live_jobs(core, Optional[ResumeToken](), 100, filter)
    var decoded = core.decodes() - before
    assert_equal(_ids(page), expected, name)
    var count = 0
    if expected.byte_length() > 0:
        count = len(expected.split(","))
    assert_equal(decoded, count, name + ": rows decoded")
    assert_equal(_resume_key(page), "none", name)


def _fails(core: Core, filter: LiveFilter) -> Optional[JobStoreError]:
    """The error a page of the live list from the start under `filter`
    raises, nothing when it lists."""
    try:
        _ = list_live_jobs(core, Optional[ResumeToken](), 100, filter)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


struct _Walk(Copyable, Movable):
    """The pages of a walk: each page's ids (comma separated) and the key its
    resume token names."""

    var ids: List[String]
    var tokens: List[String]

    def __init__(out self):
        self.ids = List[String]()
        self.tokens = List[String]()


def _walk(core: Core, filter: LiveFilter, limit: Int) raises -> _Walk:
    """Lists `limit` entries at a time from the start until a page has no next
    page."""
    var out = _Walk()
    var token = Optional[ResumeToken]()
    while True:
        var page = list_live_jobs(core, token, limit, filter)
        token = page.resume.copy()
        out.ids.append(_ids(page))
        out.tokens.append(_resume_key(page))
        if not token:
            return out^


def test_a_filtered_live_list_decodes_only_the_rows_it_keeps() raises:
    """Over jobs of two clients (`_six`), the live list of one client's
    instance label decodes exactly the rows of that client and label and lists
    them, while the unfiltered list decodes and lists every live row; a label
    alone keeps every client's jobs of it, the one with no client among them; a
    client alone keeps that client's; two labels keep the jobs that carry both;
    and a label no job carries, or a client with no job, decodes nothing.
    Catches a list that decodes every live row and filters after, whose cost
    grows with every client's live jobs rather than with the ones asked for."""
    var core = _six()
    _check(core, LiveFilter(), "a-1,b-1,c-2,d-1,e-2,f-1", "default")
    _check(core, _instance("fe-1", Optional[String]("ci")), "a-1,d-1", "fe-1 ci")
    _check(core, _instance("fe-2", Optional[String]("ops")), "e-2", "fe-2 ops")
    _check(core, _instance("fe-1", Optional[String]()), "a-1,b-1,d-1,f-1", "fe-1")
    var ops = LiveFilter(
        OrderedMap[String, String](), Optional[ClientName](_client("ops"))
    )
    _check(core, ops, "b-1,e-2", "ops")
    var both = OrderedMap[String, String]()
    _ = both.insert("kbf-instance", "fe-2")
    _ = both.insert("team", "build")
    _check(core, LiveFilter(both^, Optional[ClientName]()), "c-2,e-2", "two labels")
    _check(core, _instance("fe-3", Optional[String]()), "", "no such instance")
    _check(
        core, _instance("fe-1", Optional[String]("nobody")), "", "no such client"
    )
    var zone = OrderedMap[String, String]()
    _ = zone.insert("zone", "fe-1")
    _check(core, LiveFilter(zone^, Optional[ClientName]()), "", "no such label")


def test_the_rows_a_filter_passes_over_still_move_the_pages_on() raises:
    """A page of two entries, both another client's, holds no job and resumes
    after the second entry, and the walk of the client's jobs a page of two
    entries at a time lists each of them once with the tokens the unfiltered
    walk gives. Catches a token taken from the jobs kept rather than the
    entries read, which would read the same entries again or skip a kept
    one."""
    var core = _six()
    var ops = _instance("fe-1", Optional[String]("ops"))
    var filtered = _walk(core, ops, 2)
    var every = _walk(core, LiveFilter(), 2)
    assert_equal(_join(filtered.tokens), _join(every.tokens))
    assert_equal(_join(filtered.ids), "b-1,,")
    assert_equal(_join(filtered.tokens), "job/b-1,job/d-1,none")
    var page = list_live_jobs(
        core,
        Optional[ResumeToken](),
        1,
        _instance("fe-2", Optional[String]("ops")),
    )
    assert_equal(_ids(page), "")
    assert_equal(_resume_key(page), "job/a-1")


def test_a_row_the_filter_keeps_is_judged_and_one_it_rules_out_is_not() raises:
    """A live row of another client that does not decode (a bad job id) is
    passed over by a filter that rules it out by its client or its label, while
    the unfiltered list and a filter that keeps it fail as corrupt, naming its
    key; and a row a later build wrote (its format byte past this build's) is
    not ruled out by any filter, since its labels cannot be read: it is skipped
    and named as before. Catches a filter that hides a broken row it would
    keep, and one that reads a later build's row as this build's."""
    var core = _six()
    var row = core.store[].get(String("job/b-1")).value().value.copy()
    var id = List[UInt8]()
    id.extend(Span(String("not an id!").as_bytes()))
    var broken = set_field(row, JOB_ID, id)
    assert_true(Bool(broken), "a row")
    _put_raw(core, "job/b-1", broken.take())
    var corrupt = JobStoreError.corrupt("job/b-1", DecodeError.bad_value(JOB_ID))
    var unfiltered = _fails(core, LiveFilter())
    assert_true(Bool(unfiltered) and unfiltered.value() == corrupt)
    var by_client = _fails(core, _instance("fe-1", Optional[String]("ops")))
    assert_true(Bool(by_client) and by_client.value() == corrupt)
    var by_label = _fails(core, _instance("fe-1", Optional[String]()))
    assert_true(Bool(by_label) and by_label.value() == corrupt)
    _check(core, _instance("fe-1", Optional[String]("ci")), "a-1,d-1", "ci")
    _check(core, _instance("fe-2", Optional[String]()), "c-2,e-2", "fe-2")

    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    _put_raw(core, "job/b-1", later)
    var before = core.decodes()
    var page = list_live_jobs(
        core,
        Optional[ResumeToken](),
        100,
        _instance("fe-2", Optional[String]("ci")),
    )
    assert_equal(_ids(page), "c-2")
    assert_equal(_join(page.skipped), "job/b-1")
    assert_equal(core.decodes() - before, 2, "the later build's row and c-2")


def test_a_kept_row_that_has_ended_is_left_out() raises:
    """A row that ended since its entry was read is still left out when the
    filter keeps it: the filter decides only what is not decoded. Catches a
    filtered list that takes a row it keeps as live without judging its
    state."""
    var core = _six()
    var row = core.store[].get(String("job/d-1")).value().value.copy()
    var record = decode_job(row)
    record.state = JobState.Cancelled
    _put_raw(core, "job/d-1", encode_job(record))
    var before = core.decodes()
    var page = list_live_jobs(
        core,
        Optional[ResumeToken](),
        100,
        _instance("fe-1", Optional[String]("ci")),
    )
    assert_equal(_ids(page), "a-1")
    assert_equal(core.decodes() - before, 2)


def test_a_token_falls_in_the_spaces_where_it_falls_in_the_table() raises:
    """Where a list resumes in the index spaces for each kind of key: none and
    a key before the table from the first entry, a row's key after that row's
    entry (the bare prefix after no id), and a key past the table nowhere.
    Catches a key outside the table read as a row's, which would list jobs
    before the token or none after it."""
    assert_true(place_of(Optional[ResumeToken]()) == Place.start())
    assert_true(
        place_of(Optional[ResumeToken](ResumeToken.after("alloc/a")))
        == Place.start()
    )
    assert_true(
        place_of(Optional[ResumeToken](ResumeToken.after("job"))) == Place.start()
    )
    assert_true(
        place_of(Optional[ResumeToken](ResumeToken.after("job/a-1")))
        == Place.after("a-1")
    )
    assert_true(
        place_of(Optional[ResumeToken](ResumeToken.after("job/")))
        == Place.after("")
    )
    assert_true(
        place_of(Optional[ResumeToken](ResumeToken.after("job0"))) == Place.end()
    )
    assert_true(
        place_of(Optional[ResumeToken](ResumeToken.after("node/a")))
        == Place.end()
    )


def main() raises:
    test_a_filtered_live_list_decodes_only_the_rows_it_keeps()
    test_the_rows_a_filter_passes_over_still_move_the_pages_on()
    test_a_row_the_filter_keeps_is_judged_and_one_it_rules_out_is_not()
    test_a_kept_row_that_has_ended_is_left_out()
    test_a_token_falls_in_the_spaces_where_it_falls_in_the_table()
    print("test_store_live: PASS")
