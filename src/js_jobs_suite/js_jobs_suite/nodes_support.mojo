# =============================================================================
# nodes_support.mojo: the helpers that only the node checks use (the checks
# are in nodes_a.mojo and nodes_b.mojo).
#
# The port of the private items of crates/js-jobs/src/suite/nodes.rs: `hello`,
# `announced`, `stored`, `seen`, `literal` and `time_bytes`, with the wrappers
# that give each `JobStore` call the answer the Rust checks `expect`, and the
# ones that give back the error a call refused with. The `pub(super)` items of
# nodes.rs (`kind`, `row_of`, `applied_row`) are in common_nodes.mojo and
# `counted` and `count_of` are in beats.mojo.
#
# Differences from the Rust code:
# - Rust's `Announced` tuple is not built: `announced_is` and `announced_same`
#   compare the eight fields it holds one by one.
# - `Seen` is the tuple `seen` returns (the answer's name, the count and the
#   last applied beat) as a struct that compares and writes itself.
# - `literal_row` takes the fields in tag order (Rust sorts them) and writes
#   them one at a time with `push_field`.
# - A wrapper that Rust ends in `.expect(..)` raises an `Error` with the same
#   words and the refused error; a wrapper whose name ends in `_error` answers
#   the error the call raised, or nothing when it succeeded.
# =============================================================================

from std.os import abort

from js_state import Store, StoreTime, Version
from js_types import HostId, Resources, Shape, TextMap
from js_wire import Phase

from js_jobs._eq import _opt_eq
from js_jobs._ordered import OrderedMap, map_eq
from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.node import (
    AppliedBeat,
    Beat,
    NodeHello,
    NodeRow,
    SessionDigest,
)
from js_jobs.store.job_store import JobStore
from js_jobs.store.nodes import NodeUpdate

from .beats import CountedBeat, count_of
from .common_nodes import kind, row_of
from .say import debug_list


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _resources(
    cpu_millis: UInt64,
    memory_bytes: UInt64,
    gpus: UInt64,
    gpu_class: Optional[String],
) -> Resources:
    """A resource vector the checks own the inputs of; aborts when refused."""
    try:
        return Resources.new(cpu_millis, memory_bytes, gpus, gpu_class)
    except:
        abort("nodes: resources")


def hello() -> NodeHello:
    """What a host's hello announces in these checks: a session digest, a pool,
    a claimed shape and a smaller booked one (so the two cannot be swapped
    unseen), labels and the phase `serving`."""
    var claimed = _resources(
        8000, UInt64(32) << 30, 1, Optional[String]("accel-a")
    ).with_disk_bytes(UInt64(1) << 40)
    var booked = _resources(4000, UInt64(16) << 30, 0, None)
    var capabilities = TextMap()
    _ = capabilities.insert("os", "linux")
    var digest = List[UInt8]()
    for _ in range(32):
        digest.append(7)
    var labels = OrderedMap[String, String]()
    _ = labels.insert("rack", "r1")
    return NodeHello(
        session=Optional[SessionDigest](SessionDigest.new(digest^)),
        pool=String("pool-a"),
        claim=Optional[Shape](Shape.new(claimed^, capabilities^)),
        shape=Optional[Shape](Shape.new(booked^, TextMap())),
        labels=labels^,
        phase=Phase.Serving,
        agent_process=Optional[String]("proc-a"),
        agent_version=Optional[String]("1.2.3"),
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


def announced_is(
    row: NodeRow, node: HostId, epoch: UInt64, said: NodeHello
) -> Bool:
    """Whether `row` holds what `said` announced under the epoch `epoch` of
    `node`: the host, the epoch, the session digest, the pool, the claimed and
    booked shapes, the labels and the agent version."""
    ref record = row.record
    return (
        record.host == node
        and record.epoch == epoch
        and _opt_eq(record.session, said.session)
        and record.pool == said.pool
        and _opt_eq(record.claim, said.claim)
        and _opt_eq(record.shape, said.shape)
        and map_eq(record.labels, said.labels)
        and _opt_eq(record.agent_version, said.agent_version)
    )


def announced_same(a: NodeRow, b: NodeRow) -> Bool:
    """Whether two rows hold the same of their hello: the host, the epoch, the
    session digest, the pool, the claimed and booked shapes, the labels and the
    agent version."""
    return announced_is(a, b.record.host, b.record.epoch, _hello_of(b))


def _hello_of(row: NodeRow) -> NodeHello:
    """The hello that `row` announces."""
    ref record = row.record
    return NodeHello(
        session=record.session.copy(),
        pool=record.pool.copy(),
        claim=record.claim.copy(),
        shape=record.shape.copy(),
        labels=record.labels.copy(),
        phase=record.state.phase,
        agent_process=record.agent_process.copy(),
        agent_version=record.agent_version.copy(),
        swap_bytes=record.swap_bytes.copy(),
        agent_start_secs=record.agent_start_secs.copy(),
        silence_limit_ms=record.silence_limit_ms.copy(),
    )


def applied_at(epoch: UInt64, seq: Optional[UInt64]) -> Optional[AppliedBeat]:
    """The beat `AppliedBeat { epoch, seq }`, as a row's `last_beat` holds it."""
    return Optional[AppliedBeat](AppliedBeat(epoch=epoch, seq=seq))


struct Seen(Copyable, Movable, Equatable, Writable):
    """What a check reads of a beat: its answer by name, the count
    `CountedBeat` keeps on its row and the row's last applied beat."""

    # The answer: `applied`, `superseded`, `stale-epoch` or `no-session`.
    var kind: String
    # How many beats `CountedBeat` counted on the row.
    var count: UInt32
    # The row's last applied beat.
    var last: Optional[AppliedBeat]

    def __init__(
        out self, kind: String, count: UInt32, var last: Optional[AppliedBeat]
    ):
        """What was seen."""
        self.kind = kind.copy()
        self.count = count
        self.last = last^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.count == other.count
            and _opt_eq(self.last, other.last)
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `(<kind>, <count>, <last beat>)`."""
        writer.write("(", self.kind, ", ", self.count, ", ")
        if self.last is None:
            writer.write("None")
        else:
            var beat = self.last.value().copy()
            writer.write("Some(AppliedBeat { epoch: ", beat.epoch, ", seq: ")
            if beat.seq is None:
                writer.write("None")
            else:
                writer.write("Some(", beat.seq.value(), ")")
            writer.write(" })")
        writer.write(")")


def seen(beat: Beat) raises -> Seen:
    """What a check reads of `beat`: its answer, the count `CountedBeat` kept
    on its row and the row's last applied beat."""
    var name = kind(beat)
    var row = row_of(beat)
    if row is None:
        raise Error("a row")
    var taken = row.take()
    return Seen(name, count_of(taken), taken.record.last_beat.copy())


def stored[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId) raises -> NodeRow:
    """The row of `node` as the store holds it."""
    var read_: Optional[NodeRow]
    try:
        read_ = jobs.read_node(node)
    except e:
        raise Error("reads: " + String(e))
    if read_ is None:
        raise Error("a row")
    return read_.take()


def hello_row[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId, said: NodeHello) raises -> NodeRow:
    """The row `node`'s hello `said` wrote."""
    try:
        return jobs.hello_node(node, said)
    except e:
        raise Error("a hello: " + String(e))


def beat_of[
    S: Store, I: IdSource, U: NodeUpdate
](
    jobs: JobStore[S, I],
    node: HostId,
    epoch: UInt64,
    seq: Optional[UInt64],
    mut update: U,
) raises -> Beat:
    """The answer to a beat of `node`."""
    try:
        return jobs.beat_node(node, epoch, seq, update)
    except e:
        raise Error("answers: " + String(e))


def seen_beat[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    node: HostId,
    epoch: UInt64,
    seq: Optional[UInt64],
    mut tally: CountedBeat,
) raises -> Seen:
    """What `seen` reads of the answer to a counted beat of `node`."""
    return seen(beat_of(jobs, node, epoch, seq, tally))


def hello_error[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId, said: NodeHello) -> Optional[JobStoreError]:
    """The error `node`'s hello refused with; nothing when it was taken."""
    try:
        _ = jobs.hello_node(node, said)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def beat_error[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    node: HostId,
    epoch: UInt64,
    seq: Optional[UInt64],
) -> Optional[JobStoreError]:
    """The error a counted beat of `node` refused with; nothing when it
    answered."""
    var update = CountedBeat()
    try:
        _ = jobs.beat_node(node, epoch, seq, update)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def read_error[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId) -> Optional[JobStoreError]:
    """The error a read of `node`'s row refused with; nothing when it read."""
    try:
        _ = jobs.read_node(node)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def forget_error[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId, at: Version) -> Optional[JobStoreError]:
    """The error forgetting `node` at `at` refused with; nothing when the call
    answered."""
    try:
        _ = jobs.forget_node(node, at)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def forgot[
    S: Store, I: IdSource
](jobs: JobStore[S, I], node: HostId, at: Version) raises -> Bool:
    """Whether forgetting `node` at `at` deleted its row; raises the error the
    call refused with."""
    try:
        return jobs.forget_node(node, at)
    except e:
        raise Error("forgets: " + String(e))


def push_field(mut row: List[UInt8], tag: UInt16, value: List[UInt8]):
    """Appends the field `tag` holding `value` to `row`: the tag, the length
    and the bytes, big-endian."""
    row.append(UInt8(tag >> 8))
    row.append(UInt8(tag & 0xFF))
    var length = UInt32(len(value))
    for shift in range(4):
        row.append(UInt8((length >> UInt32(24 - 8 * shift)) & 0xFF))
    row.extend(value.copy())


def u64_bytes(value: UInt64) -> List[UInt8]:
    """`value` as eight bytes, big-endian."""
    var out = List[UInt8]()
    for shift in range(8):
        out.append(UInt8((value >> UInt64(56 - 8 * shift)) & 0xFF))
    return out^


def time_bytes(at: StoreTime) -> List[UInt8]:
    """A store time as a row holds it: whole seconds and nanoseconds."""
    var out = u64_bytes(at.ns // 1_000_000_000)
    var nanos = UInt32(at.ns % 1_000_000_000)
    for shift in range(4):
        out.append(UInt8((nanos >> UInt32(24 - 8 * shift)) & 0xFF))
    return out^


def live_error[
    S: Store, I: IdSource
](jobs: JobStore[S, I], grace_ns: UInt64) -> Optional[JobStoreError]:
    """The error a list of the nodes heard within `grace_ns` refused with;
    nothing when it answered."""
    try:
        _ = jobs.live_nodes(grace_ns)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def live_hosts[
    S: Store, I: IdSource
](jobs: JobStore[S, I], grace_ns: UInt64) raises -> List[String]:
    """The host of every node heard within `grace_ns`, as text."""
    var rows: List[NodeRow]
    try:
        rows = jobs.live_nodes(grace_ns)
    except e:
        raise Error("reads: " + String(e))
    var out = List[String]()
    for i in range(len(rows)):
        out.append(rows[i].record.host.as_str())
    return out^


def expect_names(
    got: List[String], want: List[String], name: String, what: String
) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")` of two lists of text."""
    var same = len(got) == len(want)
    if same:
        for i in range(len(got)):
            if got[i] != want[i]:
                same = False
    if not same:
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + debug_list(got)
            + ", right: "
            + debug_list(want)
            + ")"
        )


def live_rows[
    S: Store, I: IdSource
](jobs: JobStore[S, I], grace_ns: UInt64) raises -> List[NodeRow]:
    """The node rows heard within `grace_ns`."""
    try:
        return jobs.live_nodes(grace_ns)
    except e:
        raise Error("reads: " + String(e))
