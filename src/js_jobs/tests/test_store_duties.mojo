# =============================================================================
# test_store_duties.mojo: the claim of a periodic duty over the in-memory
# store.
#
# Tests of crates/js-jobs/src/store/duties.rs (it has none of its own in Rust;
# the suite covers it through the rig). Time is a `ManualClock` that the tests
# advance.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Cond, FAKE_SYNC_COST_NS, Fake, Flaw, Store, StoreTime, Txn

from js_jobs.ids import RandomIds
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.duties import claim_duty, due_at, encode_due

comptime SECOND: UInt64 = 1_000_000_000


def _core(clock: ManualClock) -> _Core[Fake, RandomIds]:
    var store = ArcPointer[Fake](Fake.with_flaw(clock, Flaw.NONE))
    return _Core[Fake, RandomIds](store^, RandomIds(), SCHEMA_VERSION)


def test_a_duty_row_holds_big_endian_microseconds() raises:
    """A time is written as eight big-endian bytes of microseconds and read
    back; a value of another length is no time. Catches a row written in
    another unit, byte order or width."""
    var bytes = encode_due(StoreTime(258_000))
    assert_equal(len(bytes), 8)
    assert_equal(Int(bytes[6]), 1)
    assert_equal(Int(bytes[7]), 2)
    assert_equal(due_at(bytes).value().ns, UInt64(258_000))
    assert_false(Bool(due_at([UInt8(1), UInt8(2), UInt8(3)])))
    assert_false(Bool(due_at(List[UInt8]())))


def test_a_zero_period_claims_every_call_and_writes_nothing() raises:
    """A period of zero is claimed every time, with no write. Catches a claim
    that makes a server wait for another."""
    var core = _core(ManualClock())
    assert_true(claim_duty(core, String("expiry"), 0))
    assert_true(claim_duty(core, String("expiry"), 0))
    assert_equal(core.writes_load(), UInt64(0))


def test_one_claim_per_period() raises:
    """The first claim of a period wins and the next finds it not due, until the
    period has passed. Catches a claim that is not held for its period."""
    var clock = ManualClock()
    var core = _core(clock)
    assert_true(claim_duty(core, String("expiry"), SECOND))
    assert_false(claim_duty(core, String("expiry"), SECOND))
    # The claim's write cost the store a sync of the injected clock.
    clock.advance_ns(SECOND - 1 - FAKE_SYNC_COST_NS)
    assert_false(claim_duty(core, String("expiry"), SECOND))
    clock.advance_ns(1)
    assert_true(claim_duty(core, String("expiry"), SECOND))
    assert_true(claim_duty(core, String("trim"), SECOND))


def test_a_row_of_another_build_is_due_and_written_over() raises:
    """A value that is not a time counts as due and is overwritten. Catches a
    duty that never runs again after an unreadable row."""
    var clock = ManualClock()
    var core = _core(clock)
    var key = String("periodic/expiry")
    _ = core.store[].txn(Txn().put(key.copy(), [UInt8(1), UInt8(2), UInt8(3)], Cond.absent()))
    assert_true(claim_duty(core, String("expiry"), SECOND))
    assert_false(claim_duty(core, String("expiry"), SECOND))


def main() raises:
    test_a_duty_row_holds_big_endian_microseconds()
    test_a_zero_period_claims_every_call_and_writes_nothing()
    test_one_claim_per_period()
    test_a_row_of_another_build_is_due_and_written_over()
    print("test_store_duties: PASS")
