# =============================================================================
# memory_retry_fields.mojo: the least memory a job's later attempts book after
# a kill at its own memory limit (`JobRecord.retry_memory_bytes`): tag 77 of a
# job row, the bytes as a big-endian `u64`.
#
# Port of crates/js-jobs/src/codec/memory_retry_fields.rs.
#
# The tag is written only for a job a kill at its own limit sent back to the
# queue, so the row of every other job is the bytes a build before the tag
# wrote, and a row without it reads with no such memory. A build before the tag
# keeps it as a field it does not know and writes it back unchanged.
#
# Additive (B8). A value that is not eight bytes is neither an error nor
# dropped: the job reads with no such memory, and the field stays among the
# fields the record carries, so the next write of the row keeps it for the
# build that wrote it.
#
# Differences from the Rust code:
# - The tag is a module-level `comptime` (`RETRY_MEMORY`), not an item of an
#   inner module.
# - `take_job` reads the value with `Fields.get_raw` and removes the tag with
#   `Fields.take_raw` only when the value parsed, as Rust does with the map.
# =============================================================================

from .core import Fields, Writer

# The least memory a later attempt books, in bytes (a big-endian `u64`).
comptime RETRY_MEMORY: UInt16 = 77


def put_job(mut row: Writer, bytes: Optional[UInt64]):
    """Puts the least memory a later attempt of the job books, when a kill set
    one, in `row`."""
    row.put_opt_u64(RETRY_MEMORY, bytes)


def take_job(mut fields: Fields) -> Optional[UInt64]:
    """The least memory a later attempt of the job of `fields` books, when the
    row holds a value this build reads (eight bytes), which is then taken from
    the fields; any other value is left among them to be carried."""
    var raw = fields.get_raw(RETRY_MEMORY)
    if not raw:
        return None
    var value = raw.value().copy()
    if len(value) != 8:
        return None
    var bytes = UInt64(0)
    for i in range(8):
        bytes = (bytes << 8) | UInt64(value[i])
    _ = fields.take_raw(RETRY_MEMORY)
    return Optional[UInt64](bytes)
