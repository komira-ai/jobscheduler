# =============================================================================
# lost_fields.mojo: why a job was lost.
#
# The port of crates/js-jobs/src/codec/lost_fields.rs: tag 75 of a job row, one
# byte, 0 for a host silent past the server's `silence_limit`
# (`LostCause.HostSilent`).
#
# The tag is written only for a job whose end recorded a cause, so the row of
# every other job is the bytes a build before the tag wrote, and a row without
# it reads with no cause. A build before the tag keeps it as a field it does not
# know and writes it back unchanged.
#
# Additive (B8). A code this build does not know, or a value that is not one
# byte, is neither an error nor dropped: the job reads with no cause, and the
# field stays among the fields the record carries, so the next write of the row
# keeps it for the build that wrote it. Unlike an unknown state, which makes the
# row a later build's, a cause changes nothing this build decides, so it does
# not hide the job.
#
# Differences from the Rust code:
# - The tag is `LOST_CAUSE` (Rust's `job_lost_tag::LOST_CAUSE`).
# - The byte of a cause is the `code()` of `LostCause` in `js_jobs.states`.
# =============================================================================

from ..states import LostCause
from .core import Fields, Writer, be_u8

# Why the job was lost (one byte: 0 a host silent past the server's limit).
comptime LOST_CAUSE: UInt16 = 75


def put_job(mut row: Writer, cause: Optional[LostCause]):
    """Puts why the job was lost, when its end recorded a cause, in `row`."""
    if cause:
        row.put(LOST_CAUSE, be_u8(cause.value().code()))


def take_job(mut fields: Fields) -> Optional[LostCause]:
    """Why the job of `fields` was lost, when the row holds a cause this build
    knows, which is then taken from the fields; a value this build does not
    know (or of another length) is left among them to be carried."""
    var value = fields.get_raw(LOST_CAUSE)
    if not value:
        return None
    var bytes = value.take()
    if len(bytes) != 1:
        return None
    var cause = LostCause.from_code(bytes[0])
    if cause:
        _ = fields.take_raw(LOST_CAUSE)
    return cause
