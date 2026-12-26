# =============================================================================
# test_codec_callback_fields.mojo: a job's callback in its job row (tag 68) and
# the callback row: each reads back as written, a job without a callback writes
# no tag (the bytes a build before the field wrote), the job row never holds the
# key, a field a later build adds is carried, and each malformed value is
# refused by its tag.
#
# The port of crates/js-jobs/src/codec/callback_fields_tests.rs, test for test.
# Differences from the Rust code: the helpers that read, set and remove a row's
# field are written here on `Fields` and `Writer`; a time is a `StoreTime` of
# nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import FailureClass, JobId, SigningKey
from js_jobs.callback import (
    CallbackKey,
    CallbackState,
    JobCallback,
    KeyDigest,
)
from js_jobs.callback_record import CallbackRecord
from js_jobs.codec.callback_fields import (
    CALLBACK_CLAIMED_BY,
    CALLBACK_DEADLINE_SECONDS,
    CALLBACK_JOB,
    CALLBACK_KEY,
    CALLBACK_LAST_FAILURE,
    CALLBACK_STATE,
    CALLBACK_TRIES,
    CALLBACK_URL,
    CALLBACK_WEBHOOK_ID,
    JOB_CALLBACK_CALLBACK,
    decode_callback,
    encode_callback,
)
from js_jobs.codec.core import (
    Carried,
    FORMAT,
    Fields,
    Writer,
    be_u32,
    list_value,
)
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, full_job
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.ids import InstanceId
from js_jobs.record_rows import JobRecord

# A tag no build has used: a field a later build adds to a callback row.
comptime LATER_TAG: UInt16 = 903

comptime _URL = "https://hooks.example/js-done/ref-1?token=t"


def _b(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _filled(value: Int, count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=UInt8(value))


def _field_of(row: List[UInt8], tag: UInt16) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, 3)
        return fields.take_raw(tag)
    except:
        return None


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, 3)
    fields.insert_raw(tag, value.copy())
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, 3)
    _ = fields.take_raw(tag)
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _list3(a: List[UInt8], b: List[UInt8], c: List[UInt8]) -> List[UInt8]:
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    items.append(c.copy())
    return list_value(items)


def _contains(haystack: List[UInt8], needle: List[UInt8]) -> Bool:
    """Whether `needle` appears in `haystack`."""
    var n = len(needle)
    if n == 0 or len(haystack) < n:
        return False
    for start in range(len(haystack) - n + 1):
        var same = True
        for i in range(n):
            if haystack[start + i] != needle[i]:
                same = False
                break
        if same:
            return True
    return False


def _job_error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _callback_error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_callback(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _at(secs: Int) -> StoreTime:
    """A time of `secs` seconds and 7 nanoseconds."""
    return StoreTime(UInt64(secs) * 1_000_000_000 + 7)


def _key() raises -> SigningKey:
    var bytes = List[UInt8]()
    for i in range(64):
        bytes.append(UInt8(i))
    return SigningKey.new(bytes^)


def _digest() raises -> KeyDigest:
    return CallbackKey.Key(_key()).digest()


def _callback(deadline_seconds: Optional[UInt32]) raises -> JobCallback:
    return JobCallback(
        url=String(_URL),
        key=CallbackKey.Key(_key()),
        deadline_seconds=deadline_seconds,
    )


def _job_with(callback: Optional[JobCallback]) raises -> JobRecord:
    var job = full_job()
    job.spec.callback = callback.copy()
    return job^


def _full_row() raises -> CallbackRecord:
    """A callback row with every field set."""
    return CallbackRecord(
        job=JobId.parse("job-1"),
        url=String(_URL),
        key=Optional[SigningKey](_key()),
        webhook_id=String("AQEBAQEBAQEBAQEBAQEBAQ"),
        deadline_seconds=Optional[UInt32](60),
        state=CallbackState.Pending,
        tries=3,
        next_try_at=Optional[StoreTime](_at(10)),
        deadline_at=Optional[StoreTime](_at(70)),
        last_try_at=Optional[StoreTime](_at(5)),
        last_failure=Optional[FailureClass](FailureClass.RefusedAddress),
        delivered_at=Optional[StoreTime](_at(6)),
        claimed_by=Optional[InstanceId](InstanceId("server-a")),
        claim_until=Optional[StoreTime](_at(40)),
        carried=Carried(),
    )


def _bare_row() raises -> CallbackRecord:
    """A callback row with nothing optional set."""
    var row = _full_row()
    row.key = Optional[SigningKey]()
    row.deadline_seconds = Optional[UInt32]()
    row.state = CallbackState.Armed
    row.tries = 0
    row.next_try_at = Optional[StoreTime]()
    row.deadline_at = Optional[StoreTime]()
    row.last_try_at = Optional[StoreTime]()
    row.last_failure = Optional[FailureClass]()
    row.delivered_at = Optional[StoreTime]()
    row.claimed_by = Optional[InstanceId]()
    row.claim_until = Optional[StoreTime]()
    return row^


def _check_deadline_round_trip(deadline: Optional[UInt32]) raises:
    var job = _job_with(Optional[JobCallback](_callback(deadline)))
    var row = encode_job(job)
    var deadline_bytes = List[UInt8]()
    if deadline:
        deadline_bytes = be_u32(deadline.value())
    var written = _field_of(row, JOB_CALLBACK_CALLBACK)
    assert_true(Bool(written), "tag 68 is written")
    assert_equal(
        written.value(),
        _list3(_text(_URL), _digest().bytes(), deadline_bytes),
    )
    var stored = JobCallback(
        url=String(_URL),
        key=CallbackKey.Digest(_digest()),
        deadline_seconds=deadline,
    )
    assert_true(
        decode_job(row) == _job_with(Optional[JobCallback](stored^)), "read back"
    )
    assert_true(not _contains(row, _key().as_bytes()), "the key is not in the row")


def test_a_jobs_callback_round_trips_with_its_keys_digest() raises:
    """A job's callback is written as its URL, its key's SHA-256 and its deadline
    (empty for none), and reads back with the digest in place of the key; the
    row holds none of the key's bytes. Catches a key written into the job row, a
    deadline lost, and a field read into another."""
    _check_deadline_round_trip(Optional[UInt32](0))
    _check_deadline_round_trip(Optional[UInt32](UInt32.MAX))
    _check_deadline_round_trip(Optional[UInt32]())


def test_no_callback_writes_no_tag_and_a_row_without_it_reads_as_none() raises:
    """A job without a callback writes no tag 68, so its row is the row a build
    before the field wrote, and that row reads with none. Catches a none written
    as an empty value, and a row from before the field refused."""
    var row = encode_job(_job_with(Optional[JobCallback]()))
    assert_true(not _field_of(row, JOB_CALLBACK_CALLBACK), "tag 68 absent")
    var asked = encode_job(_job_with(Optional[JobCallback](_callback(Optional[UInt32]()))))
    assert_equal(_without(asked, JOB_CALLBACK_CALLBACK), row)
    assert_true(decode_job(row) == _job_with(Optional[JobCallback]()), "reads none")


def test_a_malformed_callback_field_is_refused_by_its_tag() raises:
    """A callback field with another number of items than three, a digest of
    another length than 32 bytes, a deadline of another length than four bytes
    or none, and a URL that is not UTF-8, is refused by its tag. Catches a field
    read past its items, a short digest padded, and a deadline of another width
    read as one."""
    var row = encode_job(_job_with(Optional[JobCallback]()))
    var digest = _digest().bytes()
    var url = _text("https://hooks.example/")
    var empty = List[UInt8]()

    var two = List[List[UInt8]]()
    two.append(url.copy())
    two.append(digest.copy())
    _expect(
        _job_error(_with(row, JOB_CALLBACK_CALLBACK, list_value(two))),
        DecodeError.bad_value(JOB_CALLBACK_CALLBACK),
        "two items",
    )
    var four = List[List[UInt8]]()
    four.append(url.copy())
    four.append(digest.copy())
    four.append(List[UInt8]())
    four.append(List[UInt8]())
    _expect(
        _job_error(_with(row, JOB_CALLBACK_CALLBACK, list_value(four))),
        DecodeError.bad_value(JOB_CALLBACK_CALLBACK),
        "four items",
    )
    _expect(
        _job_error(_with(row, JOB_CALLBACK_CALLBACK, _list3(url, _filled(1, 31), empty))),
        DecodeError.bad_length(JOB_CALLBACK_CALLBACK),
        "a short digest",
    )
    _expect(
        _job_error(_with(row, JOB_CALLBACK_CALLBACK, _list3(url, digest, _b(0, 0, 1)))),
        DecodeError.bad_length(JOB_CALLBACK_CALLBACK),
        "a short deadline",
    )
    _expect(
        _job_error(_with(row, JOB_CALLBACK_CALLBACK, _list3(_b(0xFF), digest, empty))),
        DecodeError.not_utf8(JOB_CALLBACK_CALLBACK),
        "a URL that is not UTF-8",
    )
    _expect(
        _job_error(_with(row, JOB_CALLBACK_CALLBACK, _b(0, 0, 0, 9))),
        DecodeError.bad_value(JOB_CALLBACK_CALLBACK),
        "an item past the end",
    )


def _check_row_round_trip(row: CallbackRecord, state: CallbackState) raises:
    var with_state = row.copy()
    with_state.state = state
    assert_true(
        decode_callback(encode_callback(with_state)) == with_state,
        "state " + String(state),
    )


def test_a_callback_row_reads_back_as_written() raises:
    """A callback row with every field set and one with nothing optional set read
    back as written, in every state; a field a later build adds is carried into
    the next write; a row of a later format is a later build's. Catches a field
    written and not read back, or read into another, and a later build's field
    dropped."""
    var states = List[CallbackState]()
    states.append(CallbackState.Armed)
    states.append(CallbackState.Pending)
    states.append(CallbackState.Delivered)
    states.append(CallbackState.Expired)
    states.append(CallbackState.Abandoned)
    for i in range(len(states)):
        _check_row_round_trip(_full_row(), states[i])
        _check_row_round_trip(_bare_row(), states[i])
    var failed = _full_row()
    failed.last_failure = Optional[FailureClass](FailureClass.Failed)
    assert_true(decode_callback(encode_callback(failed)) == failed, "Failed class")
    var bytes = encode_callback(_full_row())
    var later = _with(bytes, LATER_TAG, _b(1, 2, 3))
    var read = decode_callback(later)
    var again = _field_of(encode_callback(read), LATER_TAG)
    assert_true(Bool(again), "the later field is written back")
    assert_equal(again.value(), _b(1, 2, 3))
    _expect(
        _callback_error(_b(Int(FORMAT) + 1)), DecodeError.newer(), "a later format"
    )
    _expect(_callback_error(List[UInt8]()), DecodeError.empty(), "empty")


def test_a_malformed_callback_row_is_refused_by_its_tag() raises:
    """Each malformed field of a callback row is refused by its tag, a required
    field missing is missing, and a state or failure class this build does not
    know is a later build's. Catches a key of the wrong length taken, a count of
    another width read, and an unknown state read as one this build knows."""
    var row = encode_callback(_full_row())
    _expect(
        _callback_error(_with(row, CALLBACK_KEY, _filled(1, 31))),
        DecodeError.bad_value(CALLBACK_KEY),
        "a short key",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_STATE, _b(5))),
        DecodeError.newer(),
        "a later state",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_STATE, _b(1, 1))),
        DecodeError.bad_length(CALLBACK_STATE),
        "a two byte state",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_LAST_FAILURE, _b(2))),
        DecodeError.newer(),
        "a later class",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_LAST_FAILURE, List[UInt8]())),
        DecodeError.bad_length(CALLBACK_LAST_FAILURE),
        "an empty class",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_TRIES, _b(1))),
        DecodeError.bad_length(CALLBACK_TRIES),
        "a short count",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_DEADLINE_SECONDS, _filled(0, 8))),
        DecodeError.bad_length(CALLBACK_DEADLINE_SECONDS),
        "a long deadline",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_CLAIMED_BY, _b(0xFF))),
        DecodeError.not_utf8(CALLBACK_CLAIMED_BY),
        "a claimer that is not UTF-8",
    )
    _expect(
        _callback_error(_with(row, CALLBACK_JOB, _text("a b"))),
        DecodeError.bad_value(CALLBACK_JOB),
        "a job that is not an id",
    )
    var required = List[UInt16]()
    required.append(CALLBACK_JOB)
    required.append(CALLBACK_URL)
    required.append(CALLBACK_WEBHOOK_ID)
    required.append(CALLBACK_STATE)
    for i in range(len(required)):
        _expect(
            _callback_error(_without(row, required[i])),
            DecodeError.missing(required[i]),
            "missing " + String(required[i]),
        )
    var untried = decode_callback(_without(row, CALLBACK_TRIES))
    assert_equal(untried.tries, UInt32(0))


def main() raises:
    test_a_jobs_callback_round_trips_with_its_keys_digest()
    test_no_callback_writes_no_tag_and_a_row_without_it_reads_as_none()
    test_a_malformed_callback_field_is_refused_by_its_tag()
    test_a_callback_row_reads_back_as_written()
    test_a_malformed_callback_row_is_refused_by_its_tag()
    print("test_codec_callback_fields: PASS")
