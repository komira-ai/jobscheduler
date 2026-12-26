# =============================================================================
# node_fields.mojo: the bytes of a host's row (`node/<host>`, `NodeRecord`).
#
# The port of crates/js-jobs/src/codec/node_fields.rs: the same format byte and
# tag-length-value fields as a job row, with the tags of the `NODE_*` constants,
# and the same additive rules (B8): a tag this build does not know is carried
# and written back, a known tag the row lacks reads as its default, and a
# format byte this build does not know is `DecodeError.newer()`.
#
# Every row holds the host, the epoch, the pool and the time it was heard; every
# other field is optional. Its default is what a host that announced nothing of
# it reads as: no session digest, no shape, no labels, the phase `quarantined`
# (a phase text this build does not know reads so too, as on the wire: fail
# closed), no load, the first listing applied, the last listing clean, no beat
# applied, no container missed, no agent process, no agent version, no orphan.
# The two listing flags are markers named so that their absence is that default
# (`NODE_FIRST_LISTING_PENDING`, `NODE_LISTING_UNCLEAN`). The start streak
# reads as none refused, no probe refused and no probe time when its tags are
# absent.
#
# The agent version, the swap size, the agent's start time and the silence
# limit are each written with the epoch of the hello that gave it, and read
# only while that is the row's epoch. A build that does not know the tag
# carries it, so a hello such a build takes leaves the value of the hello
# before; the epoch that hello moved on makes that value read as none, never as
# the value of the agent now in session.
#
# A shape is a marker tag and the six tags after it: the resources as a job row
# writes them and the capabilities as a map of text. A load is a marker and the
# six tags after it.
#
# Differences from the Rust code:
# - The tags are public `comptime` constants prefixed `NODE_` (Rust's
#   `node_tag` module is `pub(crate)`); the offsets of a shape and a load are
#   private. `encode_node` and `decode_node` are public (the store module
#   imports them) and `encode_node` takes the record by reference as Rust does.
# - A map of text is an `OrderedMap`; `Shape` holds its capabilities in js_types'
#   `TextMap`, which is converted at the edge.
# - `Fields.opt` and `Fields.need` closures are the typed methods of
#   `core.mojo` (`opt_u64`, `take_raw` plus a private reader, ...). The reads
#   keep the order of the Rust code, so the error that wins and the tags left
#   carried are the same.
# - The session digest is made by `SessionDigest.new(bytes)` of 32 bytes and
#   read by `as_bytes()` (a `List[UInt8]`).
# =============================================================================

from js_state import StoreTime
from js_types import JobId, Resources, Shape, TextMap
from js_wire import Phase

from .._ordered import OrderedMap
from ..error import JobStoreError
from ..node import (
    AppliedBeat,
    LoadReading,
    NodeRecord,
    NodeState,
    Orphan,
    SessionDigest,
    StartStreak,
)
from .core import (
    Fields,
    Writer,
    be_u32,
    be_u64,
    list_value,
    pairs_of,
    text_bytes,
    text_of,
    texts_value,
    time_bytes,
    time_of,
    u32_of,
    u64_of,
)
from .error import DecodeError
from .value_of import host_of

# ---- the tags of a host's row ----------------------------------------------

# The host (text).
comptime NODE_HOST: UInt16 = 1
# The epoch of the last hello (u64).
comptime NODE_EPOCH: UInt16 = 2
# The digest of the last hello's secret (32 bytes).
comptime NODE_SESSION: UInt16 = 3
# The pool (text).
comptime NODE_POOL: UInt16 = 4
# When the row was last heard (time).
comptime NODE_HEARD_AT: UInt16 = 5
# The phase (text, as on the wire).
comptime NODE_PHASE: UInt16 = 6
# The labels (map of text).
comptime NODE_LABELS: UInt16 = 7
# Present (empty) while the first listing since the hello is to be applied.
comptime NODE_FIRST_LISTING_PENDING: UInt16 = 8
# Present (empty) when the last listing was not clean.
comptime NODE_LISTING_UNCLEAN: UInt16 = 9
# The epoch of the last applied beat (u64).
comptime NODE_BEAT_EPOCH: UInt16 = 10
# The highest sequence applied in that epoch (u64).
comptime NODE_BEAT_SEQ: UInt16 = 11
# The confirmed containers left out by applied beats in a row (map of job id to u32).
comptime NODE_MISSING: UInt16 = 12
# The agent process whose hello wrote the row (text); absent for an agent that sent none.
comptime NODE_AGENT_PROCESS: UInt16 = 13
# The agent version of the hello that began the row's epoch: that epoch (u64), then the version (text).
comptime NODE_AGENT_VERSION: UInt16 = 14
# The orphans of the host, each with when it was first listed (map of text to time).
comptime NODE_ORPHANS: UInt16 = 15
# The orphans an operator asked the host to stop (list of text); absent when there is none.
comptime NODE_ORPHANS_ENDING: UInt16 = 16
# The swap size of the hello that began the row's epoch: that epoch (u64), then the size in bytes (u64).
comptime NODE_SWAP_BYTES: UInt16 = 17
# The start time of the agent program of the hello that began the row's epoch: that epoch, then whole seconds.
comptime NODE_AGENT_START_SECS: UInt16 = 18
# The silence limit of the welcome of the hello that began the row's epoch: that epoch, then milliseconds.
comptime NODE_SILENCE_LIMIT_MS: UInt16 = 19
# The starts the host refused in a row for a cause of its own (u32); absent for none.
comptime NODE_STARTS_FAILED: UInt16 = 50
# When the host may next be sent a job while the server holds it back (time).
comptime NODE_NEXT_PROBE: UInt16 = 51
# The probes of the held-back host that were refused (u32); absent for none.
comptime NODE_PROBES_REFUSED: UInt16 = 52
# Present (empty) when the row holds the host's announced shape, in the six tags after.
comptime NODE_CLAIM: UInt16 = 20
# Present (empty) when the row holds the shape the pool books, in the six tags after.
comptime NODE_SHAPE: UInt16 = 30
# Present (empty) when the row holds a load, in the six tags after.
comptime NODE_LOAD: UInt16 = 40

# The offsets from a shape's marker tag of its fields.
comptime _SHAPE_CPU_MILLIS: UInt16 = 1
comptime _SHAPE_MEMORY_BYTES: UInt16 = 2
comptime _SHAPE_GPUS: UInt16 = 3
comptime _SHAPE_GPU_CLASS: UInt16 = 4
comptime _SHAPE_DISK_BYTES: UInt16 = 5
comptime _SHAPE_CAPABILITIES: UInt16 = 6

# The offsets from the load's marker tag of its fields.
comptime _LOAD_SEQ: UInt16 = 1
comptime _LOAD_MONO_USEC: UInt16 = 2
comptime _LOAD_CPU_USAGE_USEC: UInt16 = 3
comptime _LOAD_WORKING_SET_BYTES: UInt16 = 4
comptime _LOAD_ACTIVE_FILE_BYTES: UInt16 = 5
comptime _LOAD_CPU_LIMITED: UInt16 = 6


# ---- small helpers ---------------------------------------------------------


@fieldwise_init
struct _EpochText(Copyable, Movable):
    """An epoch and the text the hello of that epoch gave."""

    var epoch: UInt64
    var text: String


@fieldwise_init
struct _EpochNumber(Copyable, Movable):
    """An epoch and the number the hello of that epoch gave."""

    var epoch: UInt64
    var number: UInt64


def _or_zero(value: Optional[UInt64]) -> UInt64:
    if value:
        return value.value()
    return 0


def _ordered(map: TextMap) -> OrderedMap[String, String]:
    """The entries of `map` in an `OrderedMap`."""
    var out = OrderedMap[String, String]()
    var keys = map.keys()
    var values = map.values()
    for i in range(len(keys)):
        _ = out.insert(keys[i], values[i])
    return out^


def _text_map(map: OrderedMap[String, String]) -> TextMap:
    """The entries of `map` in a `TextMap`."""
    var out = TextMap()
    for i in range(len(map)):
        _ = out.insert(map.key_at(i), map.value_at(i))
    return out^


def _resources(
    cpu_millis: UInt64,
    memory_bytes: UInt64,
    gpus: UInt64,
    var gpu_class: Optional[String],
    disk_bytes: UInt64,
) -> Optional[Resources]:
    """The resources, or nothing when the GPU class and the count disagree."""
    try:
        var made = Resources.new(cpu_millis, memory_bytes, gpus, gpu_class^)
        return Optional[Resources](made^.with_disk_bytes(disk_bytes))
    except:
        return None


def _job_id_of(tag: UInt16, text: String) raises DecodeError -> JobId:
    try:
        return JobId.parse(text)
    except:
        raise DecodeError.bad_value(tag)


# ---- shapes and loads ------------------------------------------------------


def _put_shape(mut row: Writer, at: UInt16, shape: Optional[Shape]):
    """Puts `shape`, if any, at the marker `at` and the tags after it."""
    if not shape:
        return
    var resources = shape.value().resources()
    row.put_marker(at)
    row.put_u64(at + _SHAPE_CPU_MILLIS, resources.cpu_millis())
    row.put_u64(at + _SHAPE_MEMORY_BYTES, resources.memory_bytes())
    row.put_u64(at + _SHAPE_GPUS, resources.gpus())
    row.put_opt_text(at + _SHAPE_GPU_CLASS, resources.gpu_class())
    row.put_u64(at + _SHAPE_DISK_BYTES, resources.disk_bytes())
    row.put_map(at + _SHAPE_CAPABILITIES, _ordered(shape.value().capabilities()))


def _take_shape(mut fields: Fields, at: UInt16) raises DecodeError -> Optional[Shape]:
    """The shape at the marker `at`, nothing when the row has no marker there.
    The six tags after an absent marker are left in the row."""
    if not fields.has(at):
        return None
    var cpu_millis = _or_zero(fields.opt_u64(at + _SHAPE_CPU_MILLIS))
    var memory_bytes = _or_zero(fields.opt_u64(at + _SHAPE_MEMORY_BYTES))
    var gpus = _or_zero(fields.opt_u64(at + _SHAPE_GPUS))
    var gpu_class = fields.opt_text(at + _SHAPE_GPU_CLASS)
    var disk_bytes = _or_zero(fields.opt_u64(at + _SHAPE_DISK_BYTES))
    var capabilities = OrderedMap[String, String]()
    var read = fields.opt_text_map(at + _SHAPE_CAPABILITIES)
    if read:
        capabilities = read.take()
    var resources = _resources(
        cpu_millis, memory_bytes, gpus, gpu_class^, disk_bytes
    )
    if not resources:
        raise DecodeError.bad_value(at + _SHAPE_GPUS)
    return Optional[Shape](Shape(resources.take(), _text_map(capabilities)))


def _put_load(mut row: Writer, load: Optional[LoadReading]):
    """Puts `load`, if any, at `NODE_LOAD` and the tags after it."""
    if not load:
        return
    var reading = load.value().copy()
    row.put_marker(NODE_LOAD)
    row.put_u64(NODE_LOAD + _LOAD_SEQ, reading.seq)
    row.put_u64(NODE_LOAD + _LOAD_MONO_USEC, reading.mono_usec)
    row.put_u64(NODE_LOAD + _LOAD_CPU_USAGE_USEC, reading.cpu_usage_usec)
    row.put_u64(NODE_LOAD + _LOAD_WORKING_SET_BYTES, reading.working_set_bytes)
    row.put_u64(NODE_LOAD + _LOAD_ACTIVE_FILE_BYTES, reading.active_file_bytes)
    if reading.actions_cpu_limited:
        row.put_marker(NODE_LOAD + _LOAD_CPU_LIMITED)


def _take_load(mut fields: Fields) raises DecodeError -> Optional[LoadReading]:
    """The load at `NODE_LOAD`, nothing when the row has no marker there."""
    if not fields.has(NODE_LOAD):
        return None
    var seq = _or_zero(fields.opt_u64(NODE_LOAD + _LOAD_SEQ))
    var mono_usec = _or_zero(fields.opt_u64(NODE_LOAD + _LOAD_MONO_USEC))
    var cpu_usage_usec = _or_zero(fields.opt_u64(NODE_LOAD + _LOAD_CPU_USAGE_USEC))
    var working_set_bytes = _or_zero(
        fields.opt_u64(NODE_LOAD + _LOAD_WORKING_SET_BYTES)
    )
    var active_file_bytes = _or_zero(
        fields.opt_u64(NODE_LOAD + _LOAD_ACTIVE_FILE_BYTES)
    )
    var limited = fields.has(NODE_LOAD + _LOAD_CPU_LIMITED)
    return Optional[LoadReading](
        LoadReading(
            seq=seq,
            mono_usec=mono_usec,
            cpu_usage_usec=cpu_usage_usec,
            working_set_bytes=working_set_bytes,
            active_file_bytes=active_file_bytes,
            actions_cpu_limited=limited,
        )
    )


# ---- missed containers and orphans ------------------------------------------


def _missing_value(missing: OrderedMap[JobId, UInt32]) -> List[UInt8]:
    """The value of the missed containers: each job id and its count (four
    bytes), in turn."""
    var parts = List[List[UInt8]]()
    for i in range(len(missing)):
        parts.append(text_bytes(missing.key_at(i).as_str()))
        parts.append(be_u32(missing.value_at(i)))
    return list_value(parts)


def _missing_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> OrderedMap[JobId, UInt32]:
    """The missed containers of a row, no job twice. A count that is not four
    bytes is `BadLength`, a key that is not UTF-8 `NotUtf8`, a key written twice
    or that is no job id `BadValue` (the job ids are judged after the repeat)."""
    var pairs = pairs_of(tag, value)
    var by_job = OrderedMap[String, UInt32]()
    for i in range(len(pairs)):
        if len(pairs[i].value) != 4:
            raise DecodeError.bad_length(tag)
        var job = text_of(tag, pairs[i].key)
        _ = by_job.insert(job^, u32_of(tag, pairs[i].value))
    if len(by_job) != len(pairs):
        raise DecodeError.bad_value(tag)
    var out = OrderedMap[JobId, UInt32]()
    for i in range(len(by_job)):
        var id = _job_id_of(tag, by_job.key_at(i))
        _ = out.insert(id^, by_job.value_at(i))
    return out^


def _orphans_value(orphans: OrderedMap[String, Orphan]) -> List[UInt8]:
    """The value of `NODE_ORPHANS`: each orphan's job id and when it was first
    listed, in turn."""
    var parts = List[List[UInt8]]()
    for i in range(len(orphans)):
        parts.append(text_bytes(orphans.key_at(i)))
        parts.append(time_bytes(orphans.value_at(i).first_seen))
    return list_value(parts)


def _orphans_of(
    seen: Optional[List[UInt8]], ending: Optional[List[String]]
) raises DecodeError -> OrderedMap[String, Orphan]:
    """The orphans of a row from the values of `NODE_ORPHANS` and
    `NODE_ORPHANS_ENDING`, no job twice; an ending job that is no orphan is
    passed by, as data another build may write is."""
    var raw = List[UInt8]()
    if seen:
        raw = seen.value().copy()
    var pairs = pairs_of(NODE_ORPHANS, raw)
    var by_job = OrderedMap[String, Orphan]()
    for i in range(len(pairs)):
        var first_seen = time_of(NODE_ORPHANS, pairs[i].value)
        var job = text_of(NODE_ORPHANS, pairs[i].key)
        _ = by_job.insert(job^, Orphan(first_seen=first_seen, end_asked=False))
    if len(by_job) != len(pairs):
        raise DecodeError.bad_value(NODE_ORPHANS)
    if ending:
        var names = ending.value().copy()
        for i in range(len(names)):
            var found = by_job.get(names[i])
            if found:
                var orphan = found.value().copy()
                orphan.end_asked = True
                _ = by_job.insert(names[i], orphan^)
    return by_job^


def _ending_value(orphans: OrderedMap[String, Orphan]) -> Optional[List[UInt8]]:
    """The value of `NODE_ORPHANS_ENDING`: the orphans an operator asked the
    host to stop, nothing when there is none."""
    var ending = List[String]()
    for i in range(len(orphans)):
        if orphans.value_at(i).end_asked:
            ending.append(orphans.key_at(i))
    if len(ending) == 0:
        return None
    return Optional[List[UInt8]](texts_value(ending))


# ---- epoch-tagged values ---------------------------------------------------


def _version_value(epoch: UInt64, version: String) -> List[UInt8]:
    """The value of `NODE_AGENT_VERSION`: the epoch of the hello that gave
    `version`, then `version`."""
    var out = be_u64(epoch)
    out.extend(Span(version.as_bytes()))
    return out^


def _version_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> _EpochText:
    """The epoch and the agent version a value of `NODE_AGENT_VERSION` holds:
    `BadLength` under eight bytes, `NotUtf8` for a version that is not text."""
    if len(value) < 8:
        raise DecodeError.bad_length(tag)
    var epoch = u64_of(tag, List[UInt8](value[0:8]))
    return _EpochText(epoch, text_of(tag, List[UInt8](value[8:])))


def _epoch_u64(epoch: UInt64, number: UInt64) -> List[UInt8]:
    """The value of `NODE_SWAP_BYTES`, `NODE_AGENT_START_SECS` or
    `NODE_SILENCE_LIMIT_MS`: the epoch of the hello that gave `number`, then
    `number`."""
    var out = be_u64(epoch)
    out.extend(Span(be_u64(number)))
    return out^


def _epoch_u64_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> _EpochNumber:
    """The epoch and the number such a value holds: two u64, so exactly 16
    bytes (`BadLength` for any other length)."""
    if len(value) != 16:
        raise DecodeError.bad_length(tag)
    return _EpochNumber(u64_of(tag, List[UInt8](value[0:8])), u64_of(tag, List[UInt8](value[8:16])))


def _gated_number(
    mut fields: Fields, tag: UInt16, epoch: UInt64
) raises DecodeError -> Optional[UInt64]:
    """The number of the epoch-tagged field `tag`, when it was given at
    `epoch`. A value of another epoch reads as nothing but is consumed, and a
    value that does not parse is still refused."""
    var raw = fields.take_raw(tag)
    if not raw:
        return None
    var read = _epoch_u64_of(tag, raw.value())
    if read.epoch == epoch:
        return Optional[UInt64](read.number)
    return None


# ---- the row ---------------------------------------------------------------


def encode_node(node: NodeRecord) raises JobStoreError -> List[UInt8]:
    """The row of `node`. `TooLarge` when a field is over 4 GiB."""
    var row = Writer()
    row.put_text(NODE_HOST, node.host.as_str())
    row.put_u64(NODE_EPOCH, node.epoch)
    if node.session:
        row.put(NODE_SESSION, node.session.value().as_bytes())
    row.put_text(NODE_POOL, node.pool)
    row.put_time(NODE_HEARD_AT, node.heard_at)
    row.put_text(NODE_PHASE, String(node.state.phase.name()))
    row.put_map(NODE_LABELS, node.labels)
    if node.state.first_listing_pending:
        row.put_marker(NODE_FIRST_LISTING_PENDING)
    if not node.state.last_listing_clean:
        row.put_marker(NODE_LISTING_UNCLEAN)
    if node.last_beat:
        row.put_u64(NODE_BEAT_EPOCH, node.last_beat.value().epoch)
        row.put_opt_u64(NODE_BEAT_SEQ, node.last_beat.value().seq)
    row.put(NODE_MISSING, _missing_value(node.state.missing_in_a_row))
    if len(node.state.orphans) > 0:
        row.put(NODE_ORPHANS, _orphans_value(node.state.orphans))
    row.put_opt(NODE_ORPHANS_ENDING, _ending_value(node.state.orphans))
    if node.state.starts.failed > 0:
        row.put_u32(NODE_STARTS_FAILED, node.state.starts.failed)
    row.put_opt_time(NODE_NEXT_PROBE, node.state.starts.next_probe)
    if node.state.starts.probes > 0:
        row.put_u32(NODE_PROBES_REFUSED, node.state.starts.probes)
    row.put_opt_text(NODE_AGENT_PROCESS, node.agent_process)
    if node.agent_version:
        row.put(NODE_AGENT_VERSION, _version_value(node.epoch, node.agent_version.value()))
    if node.swap_bytes:
        row.put(NODE_SWAP_BYTES, _epoch_u64(node.epoch, node.swap_bytes.value()))
    if node.agent_start_secs:
        row.put(
            NODE_AGENT_START_SECS,
            _epoch_u64(node.epoch, node.agent_start_secs.value()),
        )
    if node.silence_limit_ms:
        row.put(
            NODE_SILENCE_LIMIT_MS,
            _epoch_u64(node.epoch, node.silence_limit_ms.value()),
        )
    _put_shape(row, NODE_CLAIM, node.claim)
    _put_shape(row, NODE_SHAPE, node.shape)
    _put_load(row, node.state.load)
    return row.finish(node.carried)


def decode_node(row: List[UInt8]) raises DecodeError -> NodeRecord:
    """The host's record a row holds. `Newer` for a row a later build wrote;
    another `DecodeError` for one that does not parse. The reads are in the
    order of the Rust code, so the error that wins is the same."""
    var fields = Fields.of(row)
    var host = host_of(NODE_HOST, fields.need_raw(NODE_HOST))
    var epoch = fields.need_u64(NODE_EPOCH)
    var session: Optional[SessionDigest] = None
    var session_raw = fields.take_raw(NODE_SESSION)
    if session_raw:
        if len(session_raw.value()) != 32:
            raise DecodeError.bad_length(NODE_SESSION)
        session = Optional[SessionDigest](SessionDigest.new(session_raw.take()))
    var pool = fields.need_text(NODE_POOL)
    var heard_at = fields.need_time(NODE_HEARD_AT)
    var phase = Phase.Quarantined
    var phase_text = fields.opt_text(NODE_PHASE)
    if phase_text:
        phase = Phase.parse(phase_text.value())
    var labels = OrderedMap[String, String]()
    var read_labels = fields.opt_text_map(NODE_LABELS)
    if read_labels:
        labels = read_labels.take()
    var first_listing_pending = fields.has(NODE_FIRST_LISTING_PENDING)
    var last_listing_clean = not fields.has(NODE_LISTING_UNCLEAN)
    var beat_seq = fields.opt_u64(NODE_BEAT_SEQ)
    var beat_epoch = fields.opt_u64(NODE_BEAT_EPOCH)
    var last_beat: Optional[AppliedBeat] = None
    if beat_epoch:
        last_beat = Optional[AppliedBeat](AppliedBeat(epoch=beat_epoch.value(), seq=beat_seq))
    elif beat_seq:
        raise DecodeError.missing(NODE_BEAT_EPOCH)
    var missing_in_a_row = OrderedMap[JobId, UInt32]()
    var missing_raw = fields.take_raw(NODE_MISSING)
    if missing_raw:
        missing_in_a_row = _missing_of(NODE_MISSING, missing_raw.value())
    var seen = fields.take_raw(NODE_ORPHANS)
    var ending = fields.opt_texts(NODE_ORPHANS_ENDING)
    var orphans = _orphans_of(seen^, ending^)
    var failed = fields.opt_u32(NODE_STARTS_FAILED)
    var probes = fields.opt_u32(NODE_PROBES_REFUSED)
    var next_probe = fields.opt_time(NODE_NEXT_PROBE)
    var starts = StartStreak(
        failed=failed.value() if failed else UInt32(0),
        probes=probes.value() if probes else UInt32(0),
        next_probe=next_probe,
    )
    var agent_process = fields.opt_text(NODE_AGENT_PROCESS)
    # A version another epoch's hello gave is not that of the agent in this
    # epoch's session; it is consumed and checked all the same.
    var agent_version: Optional[String] = None
    var version_raw = fields.take_raw(NODE_AGENT_VERSION)
    if version_raw:
        var given = _version_of(NODE_AGENT_VERSION, version_raw.value())
        if given.epoch == epoch:
            agent_version = Optional[String](given.text.copy())
    # So is a swap size, the start time of the agent program and the silence
    # limit.
    var swap_bytes = _gated_number(fields, NODE_SWAP_BYTES, epoch)
    var agent_start_secs = _gated_number(fields, NODE_AGENT_START_SECS, epoch)
    var silence_limit_ms = _gated_number(fields, NODE_SILENCE_LIMIT_MS, epoch)
    var claim = _take_shape(fields, NODE_CLAIM)
    var shape = _take_shape(fields, NODE_SHAPE)
    var load = _take_load(fields)
    return NodeRecord(
        host=host^,
        epoch=epoch,
        session=session^,
        pool=pool^,
        claim=claim^,
        shape=shape^,
        labels=labels^,
        agent_process=agent_process^,
        agent_version=agent_version^,
        swap_bytes=swap_bytes,
        agent_start_secs=agent_start_secs,
        silence_limit_ms=silence_limit_ms,
        state=NodeState(
            phase=phase,
            load=load^,
            first_listing_pending=first_listing_pending,
            last_listing_clean=last_listing_clean,
            missing_in_a_row=missing_in_a_row^,
            orphans=orphans^,
            starts=starts^,
        ),
        last_beat=last_beat^,
        heard_at=heard_at,
        carried=fields.carried(),
    )
