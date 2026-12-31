# =============================================================================
# test_store_sizes.mojo: the rows of the learned job sizes (`store/sizes`): the
# head's stored form, the paged read and the write that only the server holding
# the head makes.
#
# The ported tests of crates/js-jobs/src/store/sizes_tests.rs, under their Rust
# names, on a `_Core` over the in-memory fake.
#
# Differences from the Rust code:
#   - The store functions are free functions over a `_Core` (no `JobStore`
#     here); the core is built without the schema step of `JobStore::new`,
#     which these functions do not read.
#   - Deferred: a_write_of_the_sizes_is_not_a_write_of_the_job_tables (it reads
#     `written`, the topic module of `store/written`, and runs with the suite).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true, assert_false

from clock import ManualClock

from js_state import Cond, Fake, Flaw, ResumeToken, StoreTime, Txn, Version
from js_types import JobId

from js_jobs import RandomIds
from js_jobs._ordered import OrderedMap
from js_jobs.keys import SIZES_HEAD
from js_jobs.record import Booked
from js_jobs.store.core import MAX_PAGE, SCHEMA_VERSION, _Core
from js_jobs.store.sizes import (
    SizesChange,
    SizesHead,
    SizesWrite,
    StoredHead,
    sizes_head,
    sizes_rows,
    write_sizes,
)

comptime Core = _Core[Fake, RandomIds]


def _opened() -> Core:
    """A core over the in-memory fake."""
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return Core(store^, RandomIds(), SCHEMA_VERSION)


def _job(text: String) raises -> JobId:
    return JobId.parse(text)


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for value in values:
        out.append(UInt8(value))
    return out^


def _text(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _head(secs: UInt64) raises -> SizesHead:
    """A head written at `secs` seconds that follows a share of a host and a
    whole host."""
    var shape = Booked.shape(1500, UInt64(3) << 30, UInt64.MAX, 1, 0)
    var live = OrderedMap[JobId, Booked]()
    _ = live.insert(_job("b-2"), Booked.whole_host())
    _ = live.insert(_job("a-1"), shape)
    return SizesHead(StoreTime(secs * 1_000_000_000), live^)


def _is_head(found: Optional[SizesHead], wanted: SizesHead) -> Bool:
    return Bool(found) and found.value() == wanted


def _put(name: String, value: List[UInt8]) -> SizesChange:
    return SizesChange(name, Optional[List[UInt8]](value.copy()))


def _delete(name: String) -> SizesChange:
    return SizesChange(name, Optional[List[UInt8]]())


def _u64_le(value: UInt64) -> List[UInt8]:
    var out = List[UInt8]()
    for shift in range(8):
        out.append(UInt8((value >> UInt64(8 * shift)) & 0xFF))
    return out^


def _one(id: List[UInt8], kind: UInt8) -> List[UInt8]:
    """A head of one job, written by hand: the version, the writer, the count,
    the id, the booking's kind."""
    var out = List[UInt8]()
    out.append(1)
    out.extend(_u64_le(5))
    out.extend(_u64_le(1))
    out.append(UInt8(len(id)))
    out.extend(id.copy())
    out.append(kind)
    return out^


def _two(first: List[UInt8], second: List[UInt8]) -> List[UInt8]:
    """A head of two whole-host jobs, in the order given."""
    var out = List[UInt8]()
    out.append(1)
    out.extend(_u64_le(5))
    out.extend(_u64_le(2))
    out.append(UInt8(len(first)))
    out.extend(first.copy())
    out.append(1)
    out.append(UInt8(len(second)))
    out.extend(second.copy())
    out.append(1)
    return out^


def _pad5(n: Int) -> String:
    var digits = String(n)
    while digits.byte_length() < 5:
        var joined = "0" + digits
        digits = joined^
    return digits^


def test_a_sizes_head_round_trips() raises:
    """A head round-trips, with and without live jobs, and the same head always
    encodes to the same bytes. Catches a head that loses a live job or its
    booking, so that the next server's first pass would not teach a job freed
    since the last write, or teach it with another booking."""
    var empty = SizesHead(StoreTime.ZERO, OrderedMap[JobId, Booked]())
    var heads = List[SizesHead]()
    heads.append(_head(7))
    heads.append(empty^)
    for i in range(len(heads)):
        var bytes = heads[i].encode()
        assert_true(bytes == heads[i].encode())
        assert_true(_is_head(SizesHead.decode(bytes), heads[i]))


def test_a_sizes_head_that_is_not_exactly_one_record_does_not_decode() raises:
    """A head decodes only when it is exactly the bytes a head encodes to:
    nothing, a record cut short anywhere or followed by a byte, another
    version, an id that is no job id or not UTF-8, a booking of a third kind,
    ids out of order or named twice, and a count past the jobs held all decode
    to `None`. Catches a server that loads a damaged head, or a later build's,
    as its own."""
    var bytes = _head(7).encode()
    assert_false(Bool(SizesHead.decode(List[UInt8]())))
    for cut in range(len(bytes)):
        assert_false(
            Bool(SizesHead.decode(List[UInt8](bytes[:cut]))),
            "cut at " + String(cut),
        )
    var longer = bytes.copy()
    longer.append(0)
    assert_false(Bool(SizesHead.decode(longer)))
    var later = bytes.copy()
    later[0] = 2
    assert_false(Bool(SizesHead.decode(later)), "another version")
    assert_true(Bool(SizesHead.decode(_one(_text("a-1"), 1))), "a whole host")
    assert_false(Bool(SizesHead.decode(_one(_text("a-1"), 2))), "a third kind")
    assert_false(Bool(SizesHead.decode(_one(_text("a/1"), 1))), "no job id")
    assert_false(Bool(SizesHead.decode(_one(_bytes(0xFF), 1))), "not UTF-8")
    assert_true(
        Bool(SizesHead.decode(_two(_text("a-1"), _text("b-2")))), "in order"
    )
    assert_false(
        Bool(SizesHead.decode(_two(_text("b-2"), _text("a-1")))), "out of order"
    )
    assert_false(
        Bool(SizesHead.decode(_two(_text("a-1"), _text("a-1")))), "twice"
    )
    var counted = _one(_text("a-1"), 1)
    counted[9] = 2
    assert_false(Bool(SizesHead.decode(counted)), "a count past the jobs held")


def test_a_first_write_of_the_sizes_puts_its_rows_and_its_head_while_there_is_none() raises:
    """A store no server wrote sizes to has no head and no rows; a first write
    commits only while there is still no head, puts its rows and its head, and
    answers the version the store holds for the head, which the head's read
    gives back. Catches a first write that would overwrite the head another
    server wrote meanwhile, or a version that the writer's next write would not
    commit against."""
    var core = _opened()
    assert_false(Bool(sizes_head(core)))
    assert_equal(len(sizes_rows(core, Optional[ResumeToken]()).rows.copy()), 0)
    var rows = List[SizesChange]()
    rows.append(_put("s01", _bytes(1, 2)))
    rows.append(_put("c01", _bytes(3)))
    rows.append(_delete("s02"))
    var write = SizesWrite(rows^, _head(7), Optional[Version]())
    var written = write_sizes(core, write)
    assert_true(written.is_ok())
    var stored = sizes_head(core)
    assert_true(Bool(stored))
    assert_true(
        stored.value() == StoredHead(Optional[SizesHead](_head(7)), written.version)
    )
    var page = sizes_rows(core, Optional[ResumeToken]())
    assert_equal(len(page.rows), 2)
    assert_equal(page.rows[0].name, "c01")
    assert_true(page.rows[0].bytes == _bytes(3))
    assert_equal(page.rows[1].name, "s01")
    assert_true(page.rows[1].bytes == _bytes(1, 2))
    assert_false(Bool(page.resume))
    var again = write_sizes(core, write)
    assert_false(again.is_ok())
    assert_equal(again.conflict.key, String(SIZES_HEAD))


def test_a_write_of_the_sizes_at_a_version_the_head_has_left_writes_nothing() raises:
    """A write at the head's version puts and deletes its rows and answers the
    head's new version; a write at an older version, a server's after another
    took the head over, writes nothing: neither its rows nor its head. Catches
    two servers that both write their sizes, which would leave rows of one
    beside the live jobs of the other."""
    var core = _opened()
    var first_rows = List[SizesChange]()
    first_rows.append(_put("s01", _bytes(1)))
    var old = write_sizes(
        core, SizesWrite(first_rows^, _head(7), Optional[Version]())
    )
    assert_true(old.is_ok())
    var takeover_rows = List[SizesChange]()
    takeover_rows.append(_delete("s01"))
    takeover_rows.append(_put("s03", _bytes(9)))
    var new = write_sizes(
        core,
        SizesWrite(takeover_rows^, _head(8), Optional[Version](old.version)),
    )
    assert_true(new.is_ok())
    assert_true(new.version != old.version)
    var stale_rows = List[SizesChange]()
    stale_rows.append(_put("s04", _bytes(4)))
    var stale = write_sizes(
        core, SizesWrite(stale_rows^, _head(7), Optional[Version](old.version))
    )
    assert_false(stale.is_ok())
    var stored = sizes_head(core)
    assert_true(Bool(stored))
    assert_true(_is_head(stored.value().head, _head(8)))
    assert_true(stored.value().version == new.version)
    var rows = sizes_rows(core, Optional[ResumeToken]()).rows.copy()
    assert_equal(len(rows), 1)
    assert_equal(rows[0].name, "s03")
    assert_true(rows[0].bytes == _bytes(9))


def test_the_rows_of_the_sizes_are_read_a_page_at_a_time() raises:
    """The rows are read a page of at most `MAX_PAGE` at a time, in name order,
    the next page from where the last ended, so a server reads every row
    however many there are, without holding them all at once. Catches a read
    that stops at the first page."""
    var core = _opened()
    var rows = List[SizesChange]()
    for n in range(MAX_PAGE + 1):
        rows.append(_put("s" + _pad5(n), _bytes(1)))
    var written = write_sizes(
        core, SizesWrite(rows^, _head(1), Optional[Version]())
    )
    assert_true(written.is_ok())
    var first = sizes_rows(core, Optional[ResumeToken]())
    assert_equal(len(first.rows), MAX_PAGE)
    assert_equal(first.rows[0].name, "s00000")
    assert_true(Bool(first.resume))
    var second = sizes_rows(core, first.resume)
    assert_equal(len(second.rows), 1)
    assert_equal(second.rows[0].name, "s" + _pad5(MAX_PAGE))
    assert_true(second.rows[0].bytes == _bytes(1))
    assert_false(Bool(second.resume))


def test_a_head_this_build_cannot_read_is_told_with_its_version() raises:
    """A head row this build cannot read is told as one, with its version, so a
    server loads none of its rows and takes it over at that version. Catches a
    server that fails its start on a later build's head, or overwrites it
    without taking it over."""
    var core = _opened()
    var txn = Txn().put(String(SIZES_HEAD), _bytes(9, 9), Cond.absent())
    var outcome = core.store[].txn(txn^)
    assert_true(outcome.is_ok())
    var stored = sizes_head(core)
    assert_true(Bool(stored))
    assert_false(Bool(stored.value().head))
    var takeover = write_sizes(
        core,
        SizesWrite(
            List[SizesChange](), _head(2), Optional[Version](stored.value().version)
        ),
    )
    assert_true(takeover.is_ok())
    var after = sizes_head(core)
    assert_true(Bool(after))
    assert_true(after.value().version == takeover.version)


def main() raises:
    test_a_sizes_head_round_trips()
    test_a_sizes_head_that_is_not_exactly_one_record_does_not_decode()
    test_a_first_write_of_the_sizes_puts_its_rows_and_its_head_while_there_is_none()
    test_a_write_of_the_sizes_at_a_version_the_head_has_left_writes_nothing()
    test_the_rows_of_the_sizes_are_read_a_page_at_a_time()
    test_a_head_this_build_cannot_read_is_told_with_its_version()
    print("test_store_sizes: PASS")
