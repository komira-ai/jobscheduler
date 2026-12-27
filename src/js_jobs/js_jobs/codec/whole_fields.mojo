# =============================================================================
# whole_fields.mojo: the fields a whole-host job adds to its rows (design
# sections 5.4 and 6.2), with the same additive rules (B8) as every other
# field: a row that lacks one reads as its default, and one at its default is
# not written, so a row that has none of them has the bytes it had before.
#
# Port of crates/js-jobs/src/codec/whole_fields.rs.
#
# A job row gains the count of its failed prepares (`JOB_WHOLE_FAILED_PREPARES`,
# a `u32`, written when above zero), the hosts those prepares keep it off
# (`JOB_WHOLE_PREPARE_BARS`, a map of host to exclusion in the encoding of a
# mark's exclusions, written when it holds any), the host of each start a held
# host refused (`JOB_WHOLE_HELD_REFUSALS`, a list of text in order), the host of
# each start a host refused for capacity (`JOB_WHOLE_CAPACITY_REFUSALS`) and the
# host of each start whose input provider did not mount a source within its
# agent's wait (`JOB_WHOLE_INPUT_REFUSALS`; a build before it carries it unread
# and writes it back as it was). An allocation row gains the instant the agent
# must have reported the host ready (`ALLOC_WHOLE_PREPARE_DEADLINE`, a time) and
# the placement's own wall limit (`ALLOC_WHOLE_WALL_LIMIT_SECS`, a `u64`), each
# written when set; which history sized the job (`ALLOC_WHOLE_SIZED_FROM`, one
# byte per `SizedFrom`; a byte this build does not know reads as none), and what
# placement predicted (`ALLOC_WHOLE_PREDICTION`, the bytes of
# `Prediction.encode`; bytes `Prediction.decode` cannot read are none and the
# row still reads).
#
# Differences from the Rust code:
# - The tags of Rust's `job_whole_tag` and `alloc_whole_tag` modules are
#   module-level `comptime`s named `JOB_WHOLE_*` and `ALLOC_WHOLE_*`.
# - Rust's `u32_of` of this file is `core.u32_of`.
# - `WholeOfJob` and the tuple `WholeOfAllocation` are structs with named
#   fields (`prepare_deadline`, `wall_limit_secs`, `sized_from`, `prediction`).
# # - `Fields.opt` with a closure is `take_raw` followed by the reader.
# =============================================================================

from js_state import StoreTime
from js_types import HostId, Prediction

from .._ordered import OrderedMap
from ..record_rows import AllocationRecord, JobRecord
from ..states import Exclusion, SizedFrom
from .core import Fields, Writer, items_of, text_of
from .error import DecodeError
from .value_of import host_of
from .mark_fields import exclusions_of, exclusions_value

# How many whole-host prepares of the job failed (u32).
comptime JOB_WHOLE_FAILED_PREPARES: UInt16 = 45
# The hosts those prepares keep the job off (map of text to a kind byte and,
# but for a kind of 2, a time).
comptime JOB_WHOLE_PREPARE_BARS: UInt16 = 46
# The host of each start a held host refused that sent the job back to the
# queue, in order (list of text).
comptime JOB_WHOLE_HELD_REFUSALS: UInt16 = 59
# The host of each start a host refused for capacity that sent the job back to
# the queue, in order (list of text).
comptime JOB_WHOLE_CAPACITY_REFUSALS: UInt16 = 63
# The host of each start whose input provider did not mount a source within its
# agent's wait that sent the job back to the queue, in order (list of text).
comptime JOB_WHOLE_INPUT_REFUSALS: UInt16 = 82

# When the agent must have reported the host ready (time).
comptime ALLOC_WHOLE_PREPARE_DEADLINE: UInt16 = 14
# The placement's wall limit in seconds (u64).
comptime ALLOC_WHOLE_WALL_LIMIT_SECS: UInt16 = 15
# Which history sized the job (u8: 1 class, 2 fallback, 3 cold, 4 over-cap).
comptime ALLOC_WHOLE_SIZED_FROM: UInt16 = 16
# What placement predicted of the job and its host (the bytes of
# `Prediction.encode`).
comptime ALLOC_WHOLE_PREDICTION: UInt16 = 17


def _put_hosts(mut row: Writer, tag: UInt16, hosts: List[HostId]):
    """Puts `hosts`, in order, as a list of text; nothing for none."""
    if len(hosts) == 0:
        return
    var texts = List[String]()
    for i in range(len(hosts)):
        texts.append(hosts[i].as_str())
    row.put_texts(tag, texts)


def put_job(mut row: Writer, job: JobRecord):
    """Writes the whole-host fields of `job` that are not at their default."""
    if job.failed_prepares > 0:
        row.put_u32(JOB_WHOLE_FAILED_PREPARES, UInt32(job.failed_prepares))
    if len(job.prepare_bars) > 0:
        row.put(JOB_WHOLE_PREPARE_BARS, exclusions_value(job.prepare_bars))
    _put_hosts(row, JOB_WHOLE_HELD_REFUSALS, job.held_refusals)
    _put_hosts(row, JOB_WHOLE_CAPACITY_REFUSALS, job.capacity_refusals)
    _put_hosts(row, JOB_WHOLE_INPUT_REFUSALS, job.input_refusals)


struct WholeOfJob(Copyable, Movable):
    """What `take_job` reads of a job row."""

    # The failed-prepare count.
    var failed_prepares: UInt32
    # The hosts the failed prepares and the held refusals keep the job off.
    var prepare_bars: OrderedMap[HostId, Exclusion]
    # The host of each start a held host refused.
    var held_refusals: List[HostId]
    # The host of each start a host refused for capacity.
    var capacity_refusals: List[HostId]
    # The host of each start whose input provider did not mount a source in
    # time.
    var input_refusals: List[HostId]

    def __init__(
        out self,
        failed_prepares: UInt32,
        var prepare_bars: OrderedMap[HostId, Exclusion],
        var held_refusals: List[HostId],
        var capacity_refusals: List[HostId],
        var input_refusals: List[HostId],
    ):
        self.failed_prepares = failed_prepares
        self.prepare_bars = prepare_bars^
        self.held_refusals = held_refusals^
        self.capacity_refusals = capacity_refusals^
        self.input_refusals = input_refusals^


def _hosts_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> List[HostId]:
    """A list of hosts, each a host id: a list that does not parse, or an item
    that is no host id, is refused with the tag."""
    var items = items_of(tag, value)
    var hosts = List[HostId]()
    for i in range(len(items)):
        hosts.append(host_of(tag, items[i]))
    return hosts^


def _opt_hosts(
    mut fields: Fields, tag: UInt16
) raises DecodeError -> List[HostId]:
    """The hosts of the list `tag`, none when the row lacks it."""
    var raw = fields.take_raw(tag)
    if not raw:
        return List[HostId]()
    return _hosts_of(tag, raw.value())


def take_job(mut fields: Fields) raises DecodeError -> WholeOfJob:
    """The failed-prepare count, the prepare bars, the held, the capacity and
    the input refusals of a job row: zero and none when it has none of them."""
    var failed = fields.opt_u32(JOB_WHOLE_FAILED_PREPARES)
    var failed_prepares = UInt32(0)
    if failed:
        failed_prepares = failed.value()
    var bars = OrderedMap[HostId, Exclusion]()
    var raw_bars = fields.take_raw(JOB_WHOLE_PREPARE_BARS)
    if raw_bars:
        bars = exclusions_of(JOB_WHOLE_PREPARE_BARS, raw_bars.value())
    var held = _opt_hosts(fields, JOB_WHOLE_HELD_REFUSALS)
    var capacity = _opt_hosts(fields, JOB_WHOLE_CAPACITY_REFUSALS)
    var input = _opt_hosts(fields, JOB_WHOLE_INPUT_REFUSALS)
    return WholeOfJob(
        failed_prepares=failed_prepares,
        prepare_bars=bars^,
        held_refusals=held^,
        capacity_refusals=capacity^,
        input_refusals=input^,
    )


def put_allocation(mut row: Writer, allocation: AllocationRecord):
    """Writes the whole-host fields of `allocation` that are set."""
    row.put_opt_time(ALLOC_WHOLE_PREPARE_DEADLINE, allocation.prepare_deadline)
    row.put_opt_u64(ALLOC_WHOLE_WALL_LIMIT_SECS, allocation.wall_limit_secs)
    if allocation.sized_from:
        var byte = List[UInt8]()
        byte.append(allocation.sized_from.value().code())
        row.put(ALLOC_WHOLE_SIZED_FROM, byte^)
    if allocation.prediction:
        row.put(ALLOC_WHOLE_PREDICTION, allocation.prediction.value().encode())


def _sized_of(value: List[UInt8]) -> Optional[SizedFrom]:
    """The history a sized-from value names; a value of another length or a
    byte this build does not know is none, never an error."""
    if len(value) != 1:
        return None
    return SizedFrom.from_code(value[0])


struct WholeOfAllocation(Copyable, Movable):
    """What `take_alloc` reads of an allocation row: its prepare deadline, its
    wall limit, the history that sized it and what placement predicted."""

    # When the agent must have reported the host ready.
    var prepare_deadline: Optional[StoreTime]
    # The placement's wall limit in seconds.
    var wall_limit_secs: Optional[UInt64]
    # The history that sized the job.
    var sized_from: Optional[SizedFrom]
    # What placement predicted of the job and its host.
    var prediction: Optional[Prediction]

    def __init__(
        out self,
        prepare_deadline: Optional[StoreTime],
        wall_limit_secs: Optional[UInt64],
        sized_from: Optional[SizedFrom],
        var prediction: Optional[Prediction],
    ):
        self.prepare_deadline = prepare_deadline
        self.wall_limit_secs = wall_limit_secs
        self.sized_from = sized_from
        self.prediction = prediction^


def take_alloc(mut fields: Fields) raises DecodeError -> WholeOfAllocation:
    """The prepare deadline, the wall limit, the sizing history and the
    prediction of an allocation row: none when it has none of them."""
    var deadline = fields.opt_time(ALLOC_WHOLE_PREPARE_DEADLINE)
    var wall = fields.opt_u64(ALLOC_WHOLE_WALL_LIMIT_SECS)
    var sized = Optional[SizedFrom]()
    var raw_sized = fields.take_raw(ALLOC_WHOLE_SIZED_FROM)
    if raw_sized:
        sized = _sized_of(raw_sized.value())
    var prediction = Optional[Prediction]()
    var raw_prediction = fields.take_raw(ALLOC_WHOLE_PREDICTION)
    if raw_prediction:
        prediction = Prediction.decode(raw_prediction.value())
    return WholeOfAllocation(
        prepare_deadline=deadline,
        wall_limit_secs=wall,
        sized_from=sized,
        prediction=prediction^,
    )
