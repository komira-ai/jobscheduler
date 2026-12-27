# =============================================================================
# class_fields.mojo: a job's priority class.
#
# The port of crates/js-jobs/src/codec/class_fields.rs: tag 81 of a job row, one
# byte (`JobClass`'s code: 1 a pull-request check, 2 release, 3 a build target,
# 4 merge-queue work).
#
# The tag is written only for a job of a class above the default, so the row of
# every other job is the bytes a build before the tag wrote, and a row without
# it reads as of the default class. A build before the tag keeps it as a field
# it does not know and writes it back unchanged; it orders the job by its
# submit, as it ordered every job. (Tags 78 to 80 are not written by any build
# of `main`; a row holding one reads, and the field is carried as any unknown
# one is.)
#
# Additive (B8). A value that is not one byte of a class this build knows is
# neither an error nor dropped: the job reads as of the default class, and the
# field stays among the fields the record carries, so the next write of the row
# keeps it for the build that wrote it. A class only moves a job forward, so
# reading none hides nothing and refuses nothing.
#
# Differences from the Rust code:
# - The tag is `CLASS` (Rust's `job_class_tag::CLASS`).
# =============================================================================

from ..class_ import JobClass
from .core import Fields, Writer, be_u8

# The job's priority class, when above the default (one byte).
comptime CLASS: UInt16 = 81


def put_job(mut row: Writer, class_: JobClass):
    """Puts the job's class in `row` when it is above the default."""
    if class_ != JobClass.Default:
        row.put(CLASS, be_u8(class_.code()))


def take_job(mut fields: Fields) -> JobClass:
    """The class of the job of `fields`: the class of the row's byte when it is
    one this build writes (a class above the default), which is then taken from
    the fields; else the default, and any other value (the default's own byte
    included, which no build writes) is left among them to be carried."""
    var value = fields.get_raw(CLASS)
    if not value:
        return JobClass.Default
    var bytes = value.take()
    if len(bytes) != 1:
        return JobClass.Default
    var class_ = JobClass.of_code(bytes[0])
    if class_ is not None and class_.value() != JobClass.Default:
        _ = fields.take_raw(CLASS)
        return class_.value()
    return JobClass.Default
