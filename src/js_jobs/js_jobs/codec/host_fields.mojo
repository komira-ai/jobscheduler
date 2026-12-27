# =============================================================================
# host_fields.mojo: the host fields of a job and the taint, cordon and scale-down
# mark of its host.
#
# The port of crates/js-jobs/src/codec/host_fields.rs: the job row's exec mode
# (tag 14) and isolation (tag 47, `JOB_HOST_ISOLATION`), the taint row
# (`taint/<host>`, `HostTaint`), the cordon row (`cordon/<host>`, the holder of
# the cordon, if it names one) and the scale-down mark row (`hostmark/<host>`),
# which have the same format byte and tag-length-value fields as the other rows,
# with the `TAINT_*`, `CORDON_*` and `HOSTMARK_*` tags, and the same additive
# rules (B8): a tag this build does not know is skipped, and a format byte above
# this build's is `Newer`.
#
# Isolation is written only for a job that runs on the host (one byte, 1), so
# the row of a contained job is the bytes a build before this field wrote. A row
# without the tag reads as contained, and a value this build does not know is
# `Newer`.
#
# A build from before the tag skips it as it skips any tag it does not know, so
# it reads a host job as contained, and it does not read the taint table: a
# server is not rolled back to such a build while a host job is recorded.
#
# Differences from the Rust code:
# - Rust's tag modules (`job_host_tag`, `taint_tag`, `cordon_tag`,
#   `hostmark_tag`) are the constants `JOB_HOST_*`, `TAINT_*`, `CORDON_*` and
#   `HOSTMARK_*`.
# - `exec_code` and `exec_of` (private to `codec` in Rust, used by the job row)
#   are public here.
# - Rust's `Isolation::default()` is `Isolation.Contained`.
# =============================================================================

from js_types import CordonHolder, ExecMode

from ..error import JobStoreError
from ..record import HostTaint
from ..states import Isolation, ScaleMark
from .core import Carried, Fields, Writer, byte_of, text_of
from .error import DecodeError
from .value_of import job_id_of


# The tag isolation adds to a job row, after the ones of the job tags and the
# whole-host tags.

# Present (one byte, 1) when the job runs on the host itself.
comptime JOB_HOST_ISOLATION: UInt16 = 47

# The job whose placement tainted the host (text), in a taint row.
comptime TAINT_JOB: UInt16 = 1

# The holder of the cordon (text), in a cordon row; absent when the request that
# placed it named none.
comptime CORDON_HOLDER: UInt16 = 1

# The mark (one byte: 1 draining, 2 releasing), in a scale-down mark row.
comptime HOSTMARK_MARK: UInt16 = 1


def put_isolation(mut row: Writer, isolation: Isolation):
    """Puts `isolation` in `row`: the tag for a job that runs on the host,
    nothing for a contained one."""
    if isolation == Isolation.Host:
        row.put_u8(JOB_HOST_ISOLATION, Isolation.Host.code())


def take_isolation(mut fields: Fields) raises DecodeError -> Isolation:
    """The isolation of a row: contained when the row lacks the tag."""
    var raw = fields.take_raw(JOB_HOST_ISOLATION)
    if not raw:
        return Isolation.Contained
    return _isolation_of(JOB_HOST_ISOLATION, raw.value())


def _isolation_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> Isolation:
    """The isolation a value holds: 0 is contained (no build writes it), 1 is
    the host; a value this build does not know is a later build's."""
    var isolation = Isolation.from_code(byte_of(tag, value))
    if not isolation:
        raise DecodeError.newer()
    return isolation.value()


def exec_code(exec: ExecMode) -> UInt8:
    """The byte of the exec mode `exec`."""
    if exec == ExecMode.SandboxExec:
        return 1
    return 0


def exec_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> ExecMode:
    """The exec mode a value holds: a value this build does not know is a later
    build's."""
    var byte = byte_of(tag, value)
    if byte == 0:
        return ExecMode.Container
    if byte == 1:
        return ExecMode.SandboxExec
    raise DecodeError.newer()


def encode_taint(taint: HostTaint) raises JobStoreError -> List[UInt8]:
    """The row of `taint`. Raises `JobStoreError.too_large` when a field is over
    4 GiB."""
    var row = Writer()
    row.put_text(TAINT_JOB, taint.job.as_str())
    return row.finish(Carried())


def decode_taint(row: List[UInt8]) raises DecodeError -> HostTaint:
    """The taint a row holds. A tag this build does not know is skipped. `Newer`
    for a row a later build wrote; another `DecodeError` for one that does not
    parse."""
    var fields = Fields.of(row)
    var job = job_id_of(TAINT_JOB, fields.need_raw(TAINT_JOB))
    return HostTaint(job=job^)


def encode_hostmark(mark: ScaleMark) raises JobStoreError -> List[UInt8]:
    """The row of the scale-down mark `mark`. Raises `JobStoreError.too_large`
    when a field is over 4 GiB."""
    var row = Writer()
    row.put_u8(HOSTMARK_MARK, mark.code())
    return row.finish(Carried())


def decode_hostmark(row: List[UInt8]) raises DecodeError -> ScaleMark:
    """The scale-down mark a row holds. A tag this build does not know is
    skipped. `Newer` for a row a later build wrote or a mark this build does not
    know; another `DecodeError` for one that does not parse."""
    var fields = Fields.of(row)
    var value = fields.need_raw(HOSTMARK_MARK)
    var mark = ScaleMark.from_code(byte_of(HOSTMARK_MARK, value))
    if not mark:
        raise DecodeError.newer()
    return mark.value()


def encode_cordon(
    holder: Optional[CordonHolder],
) raises JobStoreError -> List[UInt8]:
    """The row of a cordon held by `holder` (none: a cordon no holder named).
    The time the cordon lapses is the row's expiry, not a field. Raises
    `JobStoreError.too_large` when a field is over 4 GiB."""
    var row = Writer()
    if holder:
        row.put_text(CORDON_HOLDER, holder.value().as_str())
    return row.finish(Carried())


def decode_cordon(row: List[UInt8]) raises DecodeError -> Optional[CordonHolder]:
    """The holder a cordon row names, if it names one. A tag this build does not
    know is skipped. `Newer` for a row a later build wrote; another
    `DecodeError` for one that does not parse."""
    var fields = Fields.of(row)
    var raw = fields.take_raw(CORDON_HOLDER)
    if not raw:
        return Optional[CordonHolder]()
    return Optional[CordonHolder](_holder_of(CORDON_HOLDER, raw.value()))


def _holder_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> CordonHolder:
    """The cordon holder a value holds: `NotUtf8` first, then `BadValue` for text
    that is not a holder id."""
    var text = text_of(tag, value)
    try:
        return CordonHolder.new(text)
    except:
        raise DecodeError.bad_value(tag)
