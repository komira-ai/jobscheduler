# =============================================================================
# alloc_row.mojo: the bytes of an allocation row (`alloc/<id>`,
# `AllocationRecord`).
#
# The port of crates/js-jobs/src/codec.rs, the allocation half: `encode_allocation`
# and `decode_allocation`. The booking is `booked_fields.mojo`, the whole-host
# tags 14 to 17 are `whole_fields.mojo`, and what a reader does not know it
# carries (`AllocationRecord.carried`) into the next write.
#
# Differences from the Rust code:
# - The tags of an allocation row are the `ALLOC_*` constants of `tags.mojo`
#   (Rust's `alloc_tag::*`), imported here so they can be reached as
#   `js_jobs.codec.alloc_row.ALLOC_JOB`.
# =============================================================================

from ..error import JobStoreError
from ..record_rows import AllocationRecord
from ..states import EndReason
from .booked_fields import put_booked, take_booked
from .core import Fields, Writer, host_ports_of
from .error import DecodeError
from .tags import (
    ALLOC_ACCELERATORS,
    ALLOC_ALLOCATION_ID,
    ALLOC_CPU_MILLIS,
    ALLOC_CREATED_AT,
    ALLOC_DISK_BYTES,
    ALLOC_END_REASON,
    ALLOC_FREED_AT,
    ALLOC_HOST,
    ALLOC_HOST_PORTS,
    ALLOC_JOB,
    ALLOC_MEMORY_BYTES,
    ALLOC_STEP,
    ALLOC_WHOLE_HOST,
)
from .value_of import (
    allocation_id_of,
    host_of,
    job_id_of,
    reason_code,
    reason_of,
    step_code,
    step_of,
)
from .whole_fields import put_allocation as put_whole, take_alloc as take_whole


def encode_allocation(
    allocation: AllocationRecord,
) raises JobStoreError -> List[UInt8]:
    """The row of `allocation`. Raises `JobStoreError.too_large` when a field
    is over 4 GiB."""
    var row = Writer()
    row.put_text(ALLOC_JOB, allocation.job.as_str())
    row.put(ALLOC_ALLOCATION_ID, allocation.allocation_id.bits())
    row.put_text(ALLOC_HOST, allocation.host.as_str())
    put_booked(row, allocation.booked)
    if len(allocation.host_ports) > 0:
        row.put_u16s(ALLOC_HOST_PORTS, allocation.host_ports)
    row.put_u8(ALLOC_STEP, step_code(allocation.step))
    row.put_time(ALLOC_CREATED_AT, allocation.created_at)
    row.put_opt_time(ALLOC_FREED_AT, allocation.freed_at)
    if allocation.end_reason:
        row.put_u8(ALLOC_END_REASON, reason_code(allocation.end_reason.value()))
    put_whole(row, allocation)
    return row.finish(allocation.carried)


def decode_allocation(row: List[UInt8]) raises DecodeError -> AllocationRecord:
    """The allocation a row holds. `Newer` for a row a later build wrote;
    another `DecodeError` for a bad one. A tag the row holds and this build
    does not know is carried."""
    var fields = Fields.of(row)
    var job = job_id_of(ALLOC_JOB, fields.need_raw(ALLOC_JOB))
    var allocation_id = allocation_id_of(
        ALLOC_ALLOCATION_ID, fields.need_raw(ALLOC_ALLOCATION_ID)
    )
    var host = host_of(ALLOC_HOST, fields.need_raw(ALLOC_HOST))
    var booked = take_booked(fields)
    var host_ports = List[UInt16]()
    var raw_ports = fields.take_raw(ALLOC_HOST_PORTS)
    if raw_ports:
        host_ports = host_ports_of(ALLOC_HOST_PORTS, raw_ports.value())
    var step = step_of(ALLOC_STEP, fields.need_raw(ALLOC_STEP))
    var created_at = fields.need_time(ALLOC_CREATED_AT)
    var freed_at = fields.opt_time(ALLOC_FREED_AT)
    var end_reason = Optional[EndReason]()
    var raw_reason = fields.take_raw(ALLOC_END_REASON)
    if raw_reason:
        end_reason = reason_of(ALLOC_END_REASON, raw_reason.value())
    var whole = take_whole(fields)
    return AllocationRecord(
        job=job^,
        allocation_id=allocation_id,
        host=host^,
        booked=booked,
        host_ports=host_ports^,
        step=step,
        created_at=created_at,
        freed_at=freed_at^,
        end_reason=end_reason^,
        prepare_deadline=whole.prepare_deadline,
        wall_limit_secs=whole.wall_limit_secs,
        sized_from=whole.sized_from,
        prediction=whole.prediction.copy(),
        carried=fields.carried(),
    )
