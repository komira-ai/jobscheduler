# =============================================================================
# booked_fields.mojo: what a job asks for and an allocation books, beyond the
# CPU, memory, GPUs and disk of a job row.
#
# The port of crates/js-jobs/src/codec/booked_fields.rs: the open files a job
# asks for (tag 84 of a job row, a u64) and an allocation's charge of its host's
# open-file table (tag 18 of an allocation row, a u64), with the allocation
# row's whole booking (`put_booked`, `take_booked`).
#
# Additive (B8). Each tag is written only when its number is above zero, so the
# row of a job that asks for no open files, and of an allocation on a host with
# no open-file table, is the bytes a build before the tags wrote; a row without
# a tag reads as zero. A build before the tags keeps each as a field it does not
# know and writes it back unchanged (`Carried`); it books the allocation's other
# axes as before and sends its host no charge, which an agent of that build does
# not read.
#
# Differences from the Rust code:
# - The tags are `JOB_OPEN_FILES` and `ALLOC_OPEN_FILES` (Rust's
#   `job_open_files_tag::OPEN_FILES` and `alloc_open_files_tag::OPEN_FILES`).
# - `put_ask` takes the open files count (Rust takes the `Resources`).
# =============================================================================

from ..record import Booked
from .core import Fields, Writer
from .error import DecodeError
from .tags import (
    ALLOC_ACCELERATORS,
    ALLOC_CPU_MILLIS,
    ALLOC_DISK_BYTES,
    ALLOC_MEMORY_BYTES,
    ALLOC_WHOLE_HOST,
)

# The open files the job asks for (u64), when it asks for any.
comptime JOB_OPEN_FILES: UInt16 = 84

# The open files the allocation books of its host's open-file table (u64), when any.
comptime ALLOC_OPEN_FILES: UInt16 = 18


def _above_zero(mut row: Writer, tag: UInt16, count: UInt64):
    """Puts `count` under `tag` when it is above zero; nothing for zero."""
    if count > 0:
        row.put_u64(tag, count)


def put_ask(mut row: Writer, open_files: UInt64):
    """Puts the open files a job asks for in a job row; nothing for none."""
    _above_zero(row, JOB_OPEN_FILES, open_files)


def take_ask(mut fields: Fields) raises DecodeError -> UInt64:
    """The open files a job row asks for: zero when the row lacks the field."""
    var open_files = fields.opt_u64(JOB_OPEN_FILES)
    if open_files:
        return open_files.value()
    return 0


def put_booked(mut row: Writer, booked: Booked):
    """Puts what an allocation books in its row."""
    if booked.is_whole_host():
        row.put_marker(ALLOC_WHOLE_HOST)
        return
    row.put_u64(ALLOC_CPU_MILLIS, booked.cpu_millis)
    row.put_u64(ALLOC_MEMORY_BYTES, booked.memory_bytes)
    row.put_u64(ALLOC_DISK_BYTES, booked.disk_bytes)
    row.put_u64(ALLOC_ACCELERATORS, booked.accelerators)
    _above_zero(row, ALLOC_OPEN_FILES, booked.open_files)


def _count(mut fields: Fields, tag: UInt16) raises DecodeError -> UInt64:
    """The u64 of `tag`, zero when the row lacks it."""
    var value = fields.opt_u64(tag)
    if value:
        return value.value()
    return 0


def take_booked(mut fields: Fields) raises DecodeError -> Booked:
    """What an allocation row books: each count a row lacks reads as zero."""
    if fields.has(ALLOC_WHOLE_HOST):
        return Booked.whole_host()
    var cpu_millis = _count(fields, ALLOC_CPU_MILLIS)
    var memory_bytes = _count(fields, ALLOC_MEMORY_BYTES)
    var disk_bytes = _count(fields, ALLOC_DISK_BYTES)
    var accelerators = _count(fields, ALLOC_ACCELERATORS)
    var open_files = _count(fields, ALLOC_OPEN_FILES)
    return Booked.shape(
        cpu_millis, memory_bytes, disk_bytes, accelerators, open_files
    )
