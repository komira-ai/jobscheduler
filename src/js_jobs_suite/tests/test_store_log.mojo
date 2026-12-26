# =============================================================================
# test_store_log.mojo: the lines a backfill and a boot raise say when they read
# rows again.
#
# The port of `a_backfill_and_a_raise_that_read_rows_again_each_say_so_once_
# with_the_count` of crates/js-jobs/src/store/tests.rs. The other tests of that
# file are in src/js_jobs/tests/test_store_jobs.mojo.
#
# Differences from the Rust test:
# - The lines are a capturing `LogSink`'s, each `<LEVEL> <message> <field>=
#   <value>` (Rust's formatter also writes the module path of the event).
# - `said_again` and `raise_said_again` take the core the store holds; it is
#   built as the other tests of the package build theirs.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock

from js_jobs import RandomIds
from js_jobs._log import LogSink
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.ending import raise_said_again
from js_jobs.store.index import said_again
from js_state import Fake, Flaw


def test_a_backfill_and_a_raise_that_read_rows_again_each_say_so_once_with_the_count() raises:
    """Each says so in one line with the count of rows it read again, and
    nothing when it read none. Catches a backfill or a boot raise that reads
    rows again without a word, or says it once a row."""
    var sink = LogSink.capturing()
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var core = _Core[Fake, RandomIds](store^, RandomIds(), SCHEMA_VERSION).with_log(
        sink.copy()
    )
    said_again(core, 0)
    said_again(core, 3)
    raise_said_again(core, 0)
    raise_said_again(core, 2)
    var want = String(
        "INFO the index backfill read again the rows another server changed"
        " while it ran again=3\n"
        "INFO the boot's raise read again the rows another server changed"
        " before its commit again=2\n"
    )
    var said = sink.text()
    if said != want:
        raise Error("the lines said are not the two counts' lines: " + said)


def main() raises:
    test_a_backfill_and_a_raise_that_read_rows_again_each_say_so_once_with_the_count()
    print("test_store_log: PASS")
