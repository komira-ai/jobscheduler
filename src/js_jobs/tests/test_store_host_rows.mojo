# =============================================================================
# test_store_host_rows.mojo: the rows of a host that a placement reads beside
# its booking (store/host_rows.mojo), over the in-memory store.
#
# The ported test of the test module of crates/js-jobs/src/store/host_rows.rs
# (`a_binding_is_tainted_only_by_a_text_reason_and_an_unreadable_one_is_corrupt`),
# and tests of the scale-down mark methods and of the read of a binding's
# duplicate member, which the Rust code reaches only through the suite.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, StoreTime, Txn, Version
from js_types import HostId

from js_jobs._log import LogSink
from js_jobs.codec.error import DecodeError
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.states import ScaleMark
from js_jobs.store.core import _Core
from js_jobs.store.host_rows import (
    binding_tainted,
    host_marks,
    mark_host,
    read_host_mark,
    unmark_host,
)

comptime BINDING_KEY: StaticString = "hosts/binding/h"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _read(text: String) -> Optional[JobStoreError]:
    """Nothing when the binding `text` was read for its taint, else why not."""
    try:
        _ = binding_tainted(String(BINDING_KEY), _bytes(text))
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _tainted(text: String) raises JobStoreError -> Bool:
    return binding_tainted(String(BINDING_KEY), _bytes(text))


def _host(text: String) raises -> HostId:
    return HostId.new(text)


def _core() -> _Core[Fake, RandomIds]:
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return _Core[Fake, RandomIds](store^, RandomIds(), 1)


def test_a_binding_is_tainted_only_by_a_text_reason_and_an_unreadable_one_is_corrupt() raises:
    """A `taint_reason` that is text is a taint, a missing or null one is none,
    and a value that is not an object, or whose reason is something else,
    cannot be read.
    Catches a binding read as untainted when it cannot be read, which would
    place a job on a host whose taint is not known."""
    assert_true(_tainted('{"version":1,"taint_reason":"residue"}'))
    assert_false(_tainted('{"version":1}'))
    assert_false(_tainted('{"version":1,"taint_reason":null}'))
    var corrupt = JobStoreError.corrupt(
        String(BINDING_KEY), DecodeError.bad_value(0)
    )
    var values: List[String] = ["not json", "[1]", '{"taint_reason":7}']
    for i in range(len(values)):
        var found = _read(values[i])
        assert_true(Bool(found))
        assert_equal(found.value(), corrupt)


def test_the_last_of_a_duplicate_taint_reason_decides_as_serde_json_reads_it() raises:
    """A binding that names `taint_reason` twice is read by its last member.
    Catches the first member read instead, which would call a binding clean
    that the Rust code reads as tainted."""
    assert_true(_tainted('{"taint_reason":null,"taint_reason":"x"}'))
    assert_false(_tainted('{"taint_reason":"x","taint_reason":null}'))


def test_a_mark_is_written_at_the_version_read_and_deleted_at_it() raises:
    """A mark put on an absent row is written once; a second put that also
    read it absent loses; a put at the version read replaces it; a delete at a
    stale version deletes nothing and at the current one deletes the row.
    Catches a mark written over a row that changed since the caller read it."""
    var core = _core()
    var host = _host("h")
    assert_true(mark_host(core, host, ScaleMark.Draining, Optional[Version]()))
    assert_false(mark_host(core, host, ScaleMark.Releasing, Optional[Version]()))
    var first = read_host_mark(core, host)
    assert_true(Bool(first))
    assert_true(first.value().mark == ScaleMark.Draining)
    assert_true(
        mark_host(
            core,
            host,
            ScaleMark.Releasing,
            Optional[Version](first.value().version.copy()),
        )
    )
    assert_false(unmark_host(core, host, first.value().version.copy()))
    var second = read_host_mark(core, host)
    assert_true(second.value().mark == ScaleMark.Releasing)
    assert_true(unmark_host(core, host, second.value().version.copy()))
    assert_false(Bool(read_host_mark(core, host)))
    assert_false(unmark_host(core, host, second.value().version.copy()))


def test_the_marks_are_listed_by_host_and_a_row_this_build_cannot_read_is_left_out_and_logged() raises:
    """Every readable mark is listed with its version; a row that does not
    parse is left out of the list and logged with its key, and is the error of
    a read of that host alone.
    Catches an unreadable row that fails the whole list or is dropped without a
    line."""
    var sink = LogSink.capturing()
    var core = _core().with_log(sink)
    assert_equal(len(host_marks(core)), 0)
    assert_true(mark_host(core, _host("a"), ScaleMark.Draining, Optional[Version]()))
    assert_true(mark_host(core, _host("b"), ScaleMark.Releasing, Optional[Version]()))
    var bad = Txn().put(String("hostmark/c"), [UInt8(1), UInt8(2), UInt8(3)], Cond.any())
    _ = core.store[].txn(bad^)
    var marks = host_marks(core)
    assert_equal(len(marks), 2)
    assert_true(marks.get(_host("a")).value().mark == ScaleMark.Draining)
    assert_true(marks.get(_host("b")).value().mark == ScaleMark.Releasing)
    assert_false(marks.contains(_host("c")))
    var said = sink.text()
    assert_true(
        "a host mark this build cannot read is skipped key=hostmark/c" in said
    )
    var failed = False
    var host_c = _host("c")
    try:
        _ = read_host_mark(core, host_c)
    except e:
        failed = True
        assert_equal(e.key, String("hostmark/c"))
    assert_true(failed)


def main() raises:
    test_a_binding_is_tainted_only_by_a_text_reason_and_an_unreadable_one_is_corrupt()
    test_the_last_of_a_duplicate_taint_reason_decides_as_serde_json_reads_it()
    test_a_mark_is_written_at_the_version_read_and_deleted_at_it()
    test_the_marks_are_listed_by_host_and_a_row_this_build_cannot_read_is_left_out_and_logged()
    print("test_store_host_rows: PASS")
