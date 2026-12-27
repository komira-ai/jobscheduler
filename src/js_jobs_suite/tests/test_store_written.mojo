# =============================================================================
# test_store_written.mojo: `Written` when the store's head cannot be read.
#
# The port of `a_head_that_cannot_be_read_fails_the_reading_with_the_stores_
# error` of the `tests` module of crates/js-jobs/src/store/written.rs. The other
# tests of that module are in src/js_jobs/tests/test_store_written.mojo.
#
# Differences from the Rust test:
# - The failure is set with `Interfere.fail_with` and `fail_next_head`, as in
#   Rust; the error the reading answers is the `JobStoreError` the call raised.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock

from js_jobs import RandomIds
from js_jobs.error import JobStoreError
from js_jobs.store.job_store import JobStore
from js_state import Fake, Flaw, StoreError

from js_jobs_suite.interfere import Interfere


def test_a_head_that_cannot_be_read_fails_the_reading_with_the_stores_error() raises:
    """A reading whose head cannot be read fails with the store's error, once,
    and the next reading is what it was. Catches a reading that answers a mark
    without the store's head when the head cannot be read, or answers some
    error other than the store's."""
    var store = ArcPointer[Interfere[Fake]](
        Interfere[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    )
    var jobs = JobStore[Interfere[Fake], RandomIds].new(store.copy(), RandomIds())
    var before = jobs.written()
    store[].fail_with(StoreError.disconnected("the head read failed"))
    store[].fail_next_head()
    var refused = Optional[JobStoreError]()
    try:
        _ = jobs.written()
    except e:
        refused = Optional[JobStoreError](e.copy())
    if refused is None or not (
        refused.value()
        == JobStoreError.store(StoreError.disconnected("the head read failed"))
    ):
        raise Error("the reading did not answer the store's error")
    if not (jobs.written() == before):
        raise Error(
            "only the one head read fails, and nothing was written in between"
        )


def main() raises:
    test_a_head_that_cannot_be_read_fails_the_reading_with_the_stores_error()
    print("test_store_written: PASS")
