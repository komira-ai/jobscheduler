# =============================================================================
# duties.mojo: the periodic duties of the servers over one store.
#
# The port of crates/js-jobs/src/store/duties.rs. Each duty (expiry,
# retention, settlement, the feed's trim) is a row, `periodic/<duty>`, holding
# when it next runs, and whichever server advances it runs the duty for that
# period.
#
# Differences from the Rust code:
#   - `JobStore::claim_duty` is the free function `claim_duty` over a `_Core`
#     (the job store forwards to it).
#   - A `Duration` is a `UInt64` count of nanoseconds, so `period` is
#     `period_ns`. The row still holds microseconds, as the Rust code writes
#     it: a due time is `micros * 1000` nanoseconds (saturating) and a time
#     written is its nanoseconds divided by 1000 (truncating). A time of more
#     than 2^64 microseconds, which Rust's `StoreTime` can hold, cannot exist
#     here; the Rust code saturates it to `u64::MAX` microseconds too.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn

from .._time import sat_mul
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import duty as duty_key
from ._io import get_row, now, write
from .core import _Core


def due_at(value: List[UInt8]) -> Optional[StoreTime]:
    """The time a duty's row holds, or nothing for a value that is not one (a
    row of another build, which is as good as due and is written over): exactly
    eight bytes, big-endian microseconds."""
    if len(value) != 8:
        return Optional[StoreTime]()
    var micros = UInt64(0)
    for i in range(8):
        micros = (micros << 8) | UInt64(value[i])
    return Optional[StoreTime](StoreTime(sat_mul(micros, 1000)))


def encode_due(at: StoreTime) -> List[UInt8]:
    """The bytes of the row for the time `at`: its microseconds (truncating),
    eight bytes big-endian."""
    var micros = at.ns // 1000
    var bytes = List[UInt8]()
    for i in range(8):
        bytes.append(UInt8((micros >> UInt64(8 * (7 - i))) & 0xFF))
    return bytes^


def claim_duty[
    S: Store, I: IdSource
](core: _Core[S, I], duty: String, period_ns: UInt64) raises JobStoreError -> Bool:
    """Claims the periodic duty `duty` for the period that begins now by the
    store's clock (read once by the call): true when this call advanced the
    duty's row to now plus `period_ns`, so the caller runs the duty, and false
    when the duty is not due yet or another server advanced the row first (the
    row is advanced with a compare-and-set, so of any number of servers that
    find it due, one commits). A `period_ns` of zero claims every call and
    writes nothing. Raises `JobStoreError.store` when the store fails, its
    clock included; nothing is written then."""
    if period_ns == 0:
        return True
    var at = now(core)
    var key = duty_key(duty)
    var row = get_row(core, key)
    var cond = Cond.absent()
    if row:
        var due = due_at(row.value().value)
        if due is not None and at < due.value():
            return False
        cond = Cond.version(row.value().version)
    var next = encode_due(at.saturating_add(period_ns))
    var outcome = write(core, Txn().put(key^, next^, cond))
    return outcome.is_ok()
