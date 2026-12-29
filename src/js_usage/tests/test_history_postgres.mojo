# =============================================================================
# test_history_postgres.mojo: the ended-allocation rows on Postgres.
#
# The port of crates/js-usage/tests/postgres_history.rs
# (ended_rows_on_postgres_are_written_once_read_in_order_and_pruned_with_their_index):
# written once per allocation whatever its end, read back in time order within
# inclusive bounds, a row under a key its end and id do not give skipped, and pruned
# with its index entry at the retention window. The store is a schema of its own in
# the database of a server the test starts.
#
# Differences from the Rust test: as for test_tail_postgres.mojo, `main` starts a
# server of the test's own (`js_state_testdb.TestServer`) and the factory opening a
# schema is a copy of the suite's, as a test file cannot export what another imports.
#
# Catches: a second record of one allocation under a later end, an index entry that
# does not name the row, a range bound on Postgres that leaves an end out or lets one
# in (keys of the first and last millisecond included), a row under a key its end and
# id do not give read as a row, and a prune that keeps the row at the window's edge
# wrongly or leaves the index entry of a row it deleted.
# =============================================================================

from std.memory import ArcPointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_state import Store
from js_types import HostId
from js_state.postgres import Flaw, PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest_of
from js_state_testdb import TestServer

from js_usage import (
    ENDED_ID_PREFIX,
    ENDED_PREFIX,
    EndedHistory,
    EndedRow,
    ended_id_key,
    ended_key,
)
from js_usage.history_kit import alloc, bare, host_id, put_raw, text_bytes
from js_usage.testkit import Wrapped, keys_under


def _fresh_name() raises -> String:
    """A schema name no other store of this machine has: `kbf_t` and the last
    part of a new temporary directory's name, in lower case with every other
    character turned to `_`."""
    var dir = mkdtemp()
    var bytes = dir.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            start = i + 1
    var name = String("kbf_t")
    for i in range(start, len(bytes)):
        var b = Int(bytes[i])
        if b >= ord("A") and b <= ord("Z"):
            b += 32
        if (b >= ord("a") and b <= ord("z")) or (b >= ord("0") and b <= ord("9")):
            name += chr(b)
        else:
            name += "_"
    return name^


struct _PostgresFactory:
    """Fresh Postgres stores, each a schema of its own in the database at `url`."""

    var url: String

    def __init__(out self, url: String):
        self.url = url

    def open(self) raises -> ArcPointer[Wrapped[PostgresStore[ManualClock]]]:
        """A fresh, empty store in a new schema."""
        var name = _fresh_name()
        var config: PostgresConfig
        try:
            config = (
                PostgresConfig.parse(self.url)
                .with_schema(name)
                .with_application_name(name)
            )
        except e:
            raise Error(String(e))
        var set = embedded()
        try:
            _ = apply(config, set, latest_of(set))
        except e:
            raise Error(String(e))
        try:
            var store = (
                PostgresStore[ManualClock]
                .open(config^)
                .with_clock(ManualClock())
                .with_flaw(Flaw.NONE)
            )
            return ArcPointer[Wrapped[PostgresStore[ManualClock]]](
                Wrapped[PostgresStore[ManualClock]](
                    ArcPointer[PostgresStore[ManualClock]](store^)
                )
            )
        except e:
            raise Error(String(e))


def _row(end: UInt64, id: String) -> EndedRow:
    """The row of allocation `id`, ended at `end`."""
    var out = bare(end, id)
    out.host = Optional[HostId](host_id("h1"))
    out.queued_ms = Optional[UInt64](0)
    out.run_ms = Optional[UInt64](5)
    out.class_ = Optional[String]("komira//src/json:json mojo_compile")
    return out^


def _ends[S: Store](store: ArcPointer[S], from_ms: UInt64, to_ms: UInt64, skipped: UInt64, *want: UInt64) raises:
    """Asserts the rows from `from_ms` to `to_ms` end at `want`, with `skipped` rows
    left out."""
    var read = EndedHistory(store).range(from_ms, to_ms, 1_000)
    assert_equal(len(read.rows), len(want))
    for i in range(len(want)):
        assert_equal(read.rows[i].actual_end, want[i])
    assert_equal(read.skipped, skipped)


def test_ended_rows_on_postgres_are_written_once_read_in_order_and_pruned_with_their_index(url: String) raises:  # (ported)
    var store = _PostgresFactory(url).open()
    var history = EndedHistory(store)
    var ends = List[UInt64]()
    ends.append(0)
    ends.append(100)
    ends.append(100)
    ends.append(200)
    ends.append(UInt64.MAX)
    var ids = List[String]()
    ids.append("a")
    ids.append("b")
    ids.append("c")
    ids.append("d")
    ids.append("e")
    for i in range(5):
        assert_true(history.put(_row(ends[i], ids[i])))
    assert_true(not history.put(_row(300, "b")))
    var index = store[].get(ended_id_key(alloc("b"))).value().copy()
    assert_true(index.value == text_bytes(ended_key(100, alloc("b"))))
    put_raw(store, ENDED_PREFIX + "00000000000000000150/z", text_bytes("unused"))
    _ends(store, 0, UInt64.MAX, 1, 0, 100, 100, 200, UInt64.MAX)
    _ends(store, 100, 200, 1, 100, 100, 200)
    _ends(store, 101, 199, 1)
    # The row under the wrong key ended before the window by its key, and goes too.
    assert_equal(history.prune(300, 100), UInt64(4))
    _ends(store, 0, UInt64.MAX, 0, 200, UInt64.MAX)
    assert_equal(len(keys_under(store, ENDED_ID_PREFIX)), 2)


def main() raises:
    var server = TestServer.start()
    var url = server.config_url("postgres")
    test_ended_rows_on_postgres_are_written_once_read_in_order_and_pruned_with_their_index(url)
    # The server lives to here: a value ends after its last use.
    server.stop()
    print("test_history_postgres: PASS")
