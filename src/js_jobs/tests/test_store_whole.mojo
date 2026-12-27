# =============================================================================
# test_store_whole.mojo: the placement a server decides on the rows its own
# transaction has locked (`decide_placement`), and the default `Placement`.
#
# The ported test of the `tests` module of crates/js-jobs/src/store/whole.rs,
# under its Rust name, on a `_Core` over the in-memory fake, and one test of
# `Placement`'s equality that Rust gets from its derive.
#
# Differences from the Rust code:
#   - The job store is a `_Core` made directly over the fake (no schema step is
#     needed: the decision reads only through the view it is given).
#   - `Empty`, the view that holds no row, is `_Empty`, a `TxnRead`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Entry, Fake, Flaw, StoreError, StoreTime, TxnRead, Versioned
from js_types import HostId, JobId

from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.record import Booked
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.whole import Placement, decide_placement

comptime Core = _Core[Fake, RandomIds]


struct _Empty(TxnRead):
    """A view of a store that holds no row."""

    def __init__(out self):
        pass

    def get(mut self, key: String) raises StoreError -> Optional[Versioned]:
        return None

    def scan_prefix(mut self, prefix: String) raises StoreError -> List[Entry]:
        return List[Entry]()


def _opened() -> Core:
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return Core(fake^, RandomIds(), SCHEMA_VERSION)


def _decision_error(core: Core, id: JobId, host: HostId) -> Optional[JobStoreError]:
    """What `decide_placement` of `id` on `host` raises over a view with no
    row, or nothing when it decided."""
    var view = _Empty()
    try:
        _ = decide_placement(
            core,
            view,
            id,
            host,
            Booked.whole_host(),
            Placement(),
            None,
            StoreTime.ZERO,
        )
        return None
    except e:
        return Optional[JobStoreError](e^)


def test_a_decision_on_a_view_without_the_job_says_it_is_not_found() raises:
    """A decision made on a view that holds no row for the job says the job is
    not found, writing nothing. (The store claims the row before it decides, so
    a store never shows this; the decision does not rest on that.) Catches a
    decision that invents a job."""
    var core = _opened()
    var id = JobId.parse("ghost")
    var host = HostId.new("host-a")
    var view = _Empty()
    assert_equal(len(view.scan_prefix("x/")), 0)
    var error = _decision_error(core, id, host)
    assert_true(Bool(error), "the decision refused")
    assert_true(error.value() == JobStoreError.not_found(id))


def test_a_default_placement_writes_nothing_beside_the_booking_and_compares_by_field() raises:
    """The default placement has no deadline, no wall limit, no sizing, no
    prediction, no queue notes, no start and no picture of the host; two of them
    are equal, and one with a deadline is not equal to one without. Catches a
    default that writes something beside the booking, and an equality that
    ignores a field."""
    var plain = Placement()
    assert_false(Bool(plain.prepare_timeout_ns))
    assert_false(Bool(plain.wall_limit_secs))
    assert_false(Bool(plain.sized_from))
    assert_false(Bool(plain.prediction))
    assert_equal(len(plain.queue), 0)
    assert_false(Bool(plain.start))
    assert_false(Bool(plain.seen))
    assert_true(plain == Placement())
    var timed = Placement()
    timed.prepare_timeout_ns = Optional[UInt64](UInt64(5))
    assert_true(timed != plain)
    var limited = Placement()
    limited.wall_limit_secs = Optional[UInt64](UInt64(60))
    assert_true(limited != plain)
    assert_true(limited != timed)


def main() raises:
    test_a_decision_on_a_view_without_the_job_says_it_is_not_found()
    test_a_default_placement_writes_nothing_beside_the_booking_and_compares_by_field()
    print("test_store_whole.mojo: PASS")
