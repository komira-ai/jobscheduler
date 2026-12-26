# =============================================================================
# rows.mojo: the bytes of a stored job or allocation row, read and written
# outside the store.
#
# The port of crates/js-jobs/src/rows.rs: four functions over the codec of the
# job store and nothing else. The fuzz targets and the examples of README.md
# feed them rows; see the codec's layout notes (codec/core.mojo) for the row
# format.
#
# Differences from the Rust code:
#   - `JobStoreError.TooLarge` and `DecodeError` are raised as typed errors, as
#     the codec raises them.
# =============================================================================

from .codec.alloc_row import decode_allocation, encode_allocation
from .codec.error import DecodeError
from .codec.job_row import decode_job, encode_job
from .error import JobStoreError
from .record_rows import AllocationRecord, JobRecord


def decode_job_row(row: List[UInt8]) raises DecodeError -> JobRecord:
    """The job a stored row holds. Raises `DecodeError` when the bytes are not
    a job row, or a later build wrote them."""
    return decode_job(row)


def encode_job_row(job: JobRecord) raises JobStoreError -> List[UInt8]:
    """The stored row of `job`. Raises `JobStoreError.too_large` when a field is
    over 4 GiB."""
    return encode_job(job)


def decode_allocation_row(
    row: List[UInt8],
) raises DecodeError -> AllocationRecord:
    """The allocation a stored row holds. Raises `DecodeError` when the bytes
    are not an allocation row, or a later build wrote them."""
    return decode_allocation(row)


def encode_allocation_row(
    allocation: AllocationRecord,
) raises JobStoreError -> List[UInt8]:
    """The stored row of `allocation`. Raises `JobStoreError.too_large` when a
    field is over 4 GiB."""
    return encode_allocation(allocation)
