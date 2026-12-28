# =============================================================================
# adopt.mojo: what a container of an earlier process says of itself in its
# labels, and whether a restarted lifecycle can take it over.
#
# The port of the label reading of crates/js-agent/src/lifecycle/machine/
# adopt.rs (`Job::adopted`, `keyed_by_job`, `may_change_host`) and of the
# labels a run's container is made with (`run_spec` of machine/job.rs). Only a
# container keyed by job, whose labels say what it booked, is taken over; any
# other is stopped and removed by the lifecycle (`evict`).
#
# Differences from Rust: the open-files, egress-class, VM-kind and host-port
# labels are neither written nor read here; they come with the runtimes that
# set them (J17 to J20).
# =============================================================================

from js_types import TextMap
from js_wire import Isolation
from js_wire.check import At, ident
from js_wire.refusal import INVALID_JOB

from .runtime import (
    Found,
    KEYING_JOB,
    LABEL_CPU_MILLIS,
    LABEL_DISK_BYTES,
    LABEL_GPUS,
    LABEL_ISOLATION,
    LABEL_KEYING,
    LABEL_LEASE,
    LABEL_MEMORY_BYTES,
    LABEL_RUN,
    LABEL_SLOT,
    LABEL_WALL_MS,
)
from .slots import SLOTS
from .job import Booking


comptime NEVER_STARTED: StaticString = "it was created and never started"
"""Why a container created and never started is not taken over."""
comptime NOT_KEYED_BY_JOB: StaticString = "it is not keyed by job: an older release's run start made it"
"""Why a container of an older release's run start is not taken over."""
comptime LABELS_UNREADABLE: StaticString = "its labels do not say what it booked"
"""Why a container whose labels do not read is not taken over."""
comptime RUN_HELD: StaticString = "its run id is held already"
"""Why a second container of a held run is not taken over."""
comptime SLOT_HELD: StaticString = "its slot is held already"
"""Why a container whose slot is held is not taken over."""
comptime LISTING_FULL: StaticString = "the agent holds as many runs as a heartbeat can list"
"""Why a container the listing has no room for is not taken over."""
comptime GPU_UNFIT: StaticString = "one of its GPUs is not offered or is held by a job taken over"
"""Why a container whose GPU is not free is not taken over."""


def _u64(text: String) -> Optional[UInt64]:
    """The decimal number `text` spells, or none."""
    if text.byte_length() == 0 or text.byte_length() > 20:
        return None
    var value: UInt64 = 0
    for b in text.as_bytes():
        if b < 0x30 or b > 0x39:
            return None
        var digit = UInt64(b - 0x30)
        if value > (UInt64.MAX - digit) // 10:
            return None
        value = value * 10 + digit
    return value


def _label_u64(labels: TextMap, name: StaticString) -> Optional[UInt64]:
    var text = labels.get(String(name))
    if not text:
        return None
    return _u64(text.value())


def gpus_label(gpus: List[UInt32]) -> String:
    """The GPU list as its label spells it: the indices, comma separated."""
    var text = String()
    for i in range(len(gpus)):
        if i > 0:
            text += ","
        text += String(gpus[i])
    return text^


def _gpus(text: String) -> Optional[List[UInt32]]:
    """The GPU indices of a label: comma separated, empty entries skipped, no
    index twice; none when an entry is not a number."""
    var out = List[UInt32]()
    for part in text.split(","):
        var entry = String(part)
        if entry.byte_length() == 0:
            continue
        var n = _u64(entry)
        if not n or n.value() > UInt64(UInt32.MAX):
            return None
        var index = UInt32(n.value())
        for known in out:
            if known == index:
                return None
        out.append(index)
    return out^


def _valid_id(text: String) -> Bool:
    try:
        ident(At("labels", INVALID_JOB), text)
        return True
    except:
        return False


def keyed_by_job(found: Found) -> Bool:
    """Whether the container is keyed by job (`jobscheduler.dev/keying=job`)."""
    var keying = found.labels.get(String(LABEL_KEYING))
    return Bool(keying) and keying.value() == KEYING_JOB


def may_change_host(found: Found) -> Bool:
    """Whether the container's job may change the host: unless its isolation
    label says `contained`, it may (fail closed)."""
    var isolation = found.labels.get(String(LABEL_ISOLATION))
    return not (Bool(isolation) and isolation.value() == "contained")


def label_run(found: Found) -> Optional[String]:
    """The run id the container's label names, when it is a valid id."""
    var run = found.labels.get(String(LABEL_RUN))
    if run and _valid_id(run.value()):
        return run.value().copy()
    return None


def label_slot(found: Found) -> Optional[UInt32]:
    """The slot the container's label names, when it is one of the host's."""
    var slot = _label_u64(found.labels, LABEL_SLOT)
    if slot and slot.value() < UInt64(SLOTS):
        return UInt32(slot.value())
    return None


@fieldwise_init
struct Labelled(Copyable, Movable):
    """What a container keyed by job says it is."""

    # The run (job) id.
    var run_id: String
    # The lease (allocation) id.
    var lease_id: String
    # What it booked.
    var booking: Booking
    # Its wall-time limit, in milliseconds.
    var wall_ms: UInt64
    # The slot it holds, when the label names one.
    var slot: Optional[UInt32]


def read_labels(found: Found) -> Optional[Labelled]:
    """What the container's labels say it booked; none when a required label
    is missing or does not read: the run and lease ids, CPU, memory, GPUs and
    wall time are required, disk defaults to 0, and a slot label that is there
    must name one of the host's slots."""
    var run = found.labels.get(String(LABEL_RUN))
    var lease = found.labels.get(String(LABEL_LEASE))
    if not run or not lease or not _valid_id(run.value()) or not _valid_id(lease.value()):
        return None
    var cpu = _label_u64(found.labels, LABEL_CPU_MILLIS)
    var memory = _label_u64(found.labels, LABEL_MEMORY_BYTES)
    var wall = _label_u64(found.labels, LABEL_WALL_MS)
    var gpus_text = found.labels.get(String(LABEL_GPUS))
    if not cpu or not memory or not wall or not gpus_text:
        return None
    var gpus = _gpus(gpus_text.value())
    if not gpus:
        return None
    var disk = UInt64(0)
    if found.labels.contains(String(LABEL_DISK_BYTES)):
        var given = _label_u64(found.labels, LABEL_DISK_BYTES)
        if not given:
            return None
        disk = given.value()
    var slot = Optional[UInt32]()
    if found.labels.contains(String(LABEL_SLOT)):
        slot = label_slot(found)
        if not slot:
            return None
    return Labelled(
        run.value().copy(),
        lease.value().copy(),
        Booking(cpu.value(), memory.value(), disk, gpus.value().copy()),
        wall.value(),
        slot,
    )


def run_labels(
    var own: TextMap,
    run_id: String,
    lease_id: String,
    booking: Booking,
    slot: UInt32,
    wall_ms: UInt64,
    isolation: Isolation,
) -> TextMap:
    """The labels a run's container is made with: the start's own, then the
    agent's, which win."""
    var labels = own^
    _ = labels.insert(String(LABEL_RUN), run_id.copy())
    _ = labels.insert(String(LABEL_LEASE), lease_id.copy())
    _ = labels.insert(String(LABEL_CPU_MILLIS), String(booking.cpu_millis))
    _ = labels.insert(String(LABEL_MEMORY_BYTES), String(booking.memory_bytes))
    _ = labels.insert(String(LABEL_DISK_BYTES), String(booking.disk_bytes))
    _ = labels.insert(String(LABEL_GPUS), gpus_label(booking.gpus))
    _ = labels.insert(String(LABEL_SLOT), String(slot))
    _ = labels.insert(String(LABEL_WALL_MS), String(wall_ms))
    _ = labels.insert(String(LABEL_ISOLATION), String("host") if isolation == Isolation.Host else String("contained"))
    _ = labels.insert(String(LABEL_KEYING), String(KEYING_JOB))
    return labels^
