# =============================================================================
# beat.mojo: what the registry does with a heartbeat.
#
# The port of crates/js-registry/src/registry/beat.rs. `parse` and `admitted`
# decide whether a heartbeat is taken (the refusals change nothing); the rest
# work out what the host's record keeps of it: the taint, the mount providers
# down, the listing a changed swap fact reshapes, the memory of the jobs.
# `apply_beat` is the part of `Registry::heartbeat` that runs on the tables
# under the lock; the registry tells the placer what it answers.
#
# Differences from Rust:
#   - `admitted` is generic over a `Deref<Target = Record>` in Rust so that one
#     body serves the `&mut Record` of a heartbeat and the `&Record` of a
#     check. Here it checks the record at an index of the records and raises
#     the refusal; the callers keep their own handle on the record.
#   - A `BTreeSet<String>` is a sorted `List[String]`; `jobs_memory` answers an
#     `OrderedMap`.
#   - `check_heartbeat` is a method of the registry (`registry.mojo`), since it
#     asks the placer.
# =============================================================================

from js_hostbook import HostBook
from js_types import HostId, Shape, Timestamp
from js_types.sched.usage import NodeLoad
from js_wire import Heartbeat, HeartbeatReply, HeldState, Outcome, Taint, swap_claim
from js_wire.refusal import HOST_TAINTED

from ._eq import opt_taint_eq, taint_eq
from .config import PoolConfig
from .credential import Credential
from .ordered import OrderedMap, set_of
from .record import Record
from .refusal import Refusal
from .state import _Records, _State, pool_slot_of
from .whole import prepare_taint

# The taint reason a job of the host's own leaves.
comptime HOST_JOB: StaticString = "host-job"


@fieldwise_init
struct HeartbeatCheck(Copyable, Movable, Equatable):
    """What a heartbeat would do, without doing it (`Registry.check_heartbeat`):
    the host, the taint the beat would record (none when it records none) and
    whether it would clear the host's taint."""

    # The host.
    var host: HostId
    # The taint the heartbeat would record.
    var taint: Optional[Taint]
    # Whether the heartbeat would clear the taint the host holds.
    var cleared: Bool

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and opt_taint_eq(self.taint, other.taint) and self.cleared == other.cleared

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def reshape(
    host: HostId,
    mut record: Record,
    mut book: HostBook,
    heartbeat: Heartbeat,
    config: PoolConfig,
) -> Optional[Shape]:
    """Applies the swap facts of `heartbeat` to the claim of `record`: when
    they change it, lists the host again for the new claim, keeps the claim,
    and answers the shape the placer is told; none when they change nothing."""
    if not record.claim:
        return Optional[Shape]()
    var after = swap_claim(record.claim.value(), heartbeat.swap_bytes, heartbeat.zswap)
    if not after:
        return Optional[Shape]()
    if heartbeat.swap_bytes:
        record.swap_bytes = heartbeat.swap_bytes
    config.list_claimed(book, host, after)
    var told = config.told_shape(after)
    record.claim = after^
    return Optional[Shape](told^)


def agent_made(taint: Taint) -> Bool:
    """Whether `taint` is one an agent reported, and not one the server made
    (a job of the host's own, or a failed prepare)."""
    return taint.reason != String(HOST_JOB) and taint.reason != prepare_taint().reason


def overtaken(record: Record, heartbeat: Heartbeat) -> Bool:
    """Whether `heartbeat` is older than one the session took: both carry a
    `seq` and this one is not above the last."""
    if Bool(heartbeat.seq) and Bool(record.last_seq):
        return heartbeat.seq.value() <= record.last_seq.value()
    return False


def providers_down_after(record: Record, heartbeat: Heartbeat) -> List[String]:
    """The mount providers down once `heartbeat` is taken: the list it
    carries, unless it is overtaken or carries none, in which case what the
    record holds."""
    if Bool(heartbeat.providers_down) and not overtaken(record, heartbeat):
        return set_of(heartbeat.providers_down.value())
    return record.providers_down.copy()


def jobs_memory(heartbeat: Heartbeat) -> OrderedMap[String, UInt64]:
    """The memory of each running job the heartbeat gives a figure for, by job
    id."""
    var out = OrderedMap[String, UInt64]()
    for job in heartbeat.jobs:
        if job.state == HeldState.Running and Bool(job.memory_bytes):
            out.insert(job.job_id.copy(), job.memory_bytes.value())
    return out^


def clears(record: Record, heartbeat: Heartbeat) -> Bool:
    """Whether `heartbeat` clears the taint `record` holds: the agent says it
    holds none (and the beat is not overtaken) and the taint is one an agent
    made, or the agent reports the taint cleared (the taint itself, or any
    taint when the held one is `host-tainted`)."""
    if not record.taint:
        return False
    ref held = record.taint.value()
    var says_none = Bool(heartbeat.tainted) and not heartbeat.tainted.value() and not overtaken(record, heartbeat)
    var holds_none = says_none and agent_made(held)
    var reported = False
    if heartbeat.taint_cleared:
        reported = taint_eq(held, heartbeat.taint_cleared.value()) or held.reason == String(HOST_TAINTED)
    return holds_none or reported


def taint_after(record: Record, heartbeat: Heartbeat) -> Optional[Taint]:
    """The taint the host holds once `heartbeat` is taken: the one it held
    unless the beat clears it; else the one the beat reports, or a
    `host-tainted` taint naming the first start the host refused as tainted
    (unless the beat reports a taint cleared); else a `host-tainted` taint the
    beat's `tainted` flag mirrors."""
    var reported = heartbeat.taint.copy()
    if not reported and not heartbeat.taint_cleared:
        for result in heartbeat.results:
            if Bool(result.detail) and result.detail.value() == String(HOST_TAINTED) and result.outcome == Outcome.FailedToStart:
                reported = Optional[Taint](Taint(String(HOST_TAINTED), Optional[String](result.run_id.copy()), Optional[String]()))
                break
    var says_tainted = Bool(heartbeat.tainted) and heartbeat.tainted.value() and not overtaken(record, heartbeat)
    var mirror = Optional[Taint]()
    if says_tainted and not heartbeat.taint_cleared:
        mirror = Optional[Taint](Taint(String(HOST_TAINTED), Optional[String](), Optional[String]()))
    if Bool(record.taint) and not clears(record, heartbeat):
        return record.taint.copy()
    if reported:
        return reported^
    return mirror^


def answer(heartbeat: Heartbeat, var held: Optional[Taint]) -> HeartbeatReply:
    """The reply to a heartbeat: no command, acknowledgements of the taint
    reports it carried, and the taint the registry holds."""
    return HeartbeatReply(
        taint_ack=Bool(heartbeat.taint),
        taint_cleared_ack=Bool(heartbeat.taint_cleared),
        host_taint=held^,
    )


def _heartbeat_host(text: String) raises Refusal -> HostId:
    try:
        return HostId.new(text)
    except e:
        raise Refusal.BadHeartbeatHostId(e^)


def parse(heartbeat: Heartbeat) raises Refusal -> HostId:
    """The host a heartbeat names, when its host id is one and the message
    keeps the wire rules."""
    var host = _heartbeat_host(heartbeat.host_id)
    try:
        heartbeat.validate()
    except e:
        raise Refusal.Invalid(e)
    return host^


def admitted(records: _Records, at: Int, heartbeat: Heartbeat, credential: Credential) raises Refusal:
    """Checks that `heartbeat` is for the session of the record at `at` (a
    negative `at` is no record): the host has a session, the credential is the
    one it is bound to, the epoch is current and the session secret is the one
    issued. The refusals come in that order and change nothing."""
    if at < 0 or not records.items[at].heard:
        raise Refusal.UnknownHost()
    ref record = records.items[at]
    if Bool(record.binding) and record.binding.value().credential() != credential:
        raise Refusal.HostBound()
    if record.epoch != heartbeat.epoch:
        raise Refusal.StaleEpoch()
    var issued = False
    if record.session:
        issued = record.session.value().matches(heartbeat.session)
    if not issued:
        raise Refusal.SessionMismatch()


def forgotten(book: HostBook, host: HostId, record: Record, now: Timestamp, config: PoolConfig) -> Bool:
    """Whether the registry would forget the host at `now`: it is out of
    retention and still listed."""
    var silent = record.out_of_retention(now, config.grace_ms(), config.lost_retention_ms())
    return silent and book.contains(host)


struct Beaten(Movable):
    """What `apply_beat` did, for the registry to tell the placer: the shape a
    reshaped host is now told, the load reading kept, whether the beat was
    overtaken, the memory of the jobs and the reply."""

    var reshaped: Optional[Shape]
    var reading: Optional[NodeLoad]
    var late: Bool
    var jobs: OrderedMap[String, UInt64]
    var reply: HeartbeatReply

    def __init__(
        out self,
        var reshaped: Optional[Shape],
        var reading: Optional[NodeLoad],
        late: Bool,
        var jobs: OrderedMap[String, UInt64],
        var reply: HeartbeatReply,
    ):
        self.reshaped = reshaped^
        self.reading = reading^
        self.late = late
        self.jobs = jobs^
        self.reply = reply^


def apply_beat(
    pools: List[PoolConfig],
    mut state: _State,
    host: HostId,
    heartbeat: Heartbeat,
    credential: Credential,
    now: Timestamp,
) raises Refusal -> Beaten:
    """Takes `heartbeat` of `host` into the tables: after the checks of
    `admitted` (a refusal changes nothing), notes the time, phase, count and
    `seq`; unless the beat is overtaken reshapes the listing for changed swap
    facts; takes the load; and records the run ids held, the taint and the
    providers down."""
    var at = state.records.find(host)
    admitted(state.records, at, heartbeat, credential)
    var taint = taint_after(state.records.items[at], heartbeat)
    var down = providers_down_after(state.records.items[at], heartbeat)
    var late = overtaken(state.records.items[at], heartbeat)
    ref record = state.records.items[at]
    record.heard = Optional[Timestamp](now)
    record.phase = heartbeat.phase
    if record.beats != UInt64.MAX:
        record.beats += 1
    if heartbeat.seq:
        if not Bool(record.last_seq) or record.last_seq.value() < heartbeat.seq.value():
            record.last_seq = heartbeat.seq
    var reshaped = Optional[Shape]()
    if not late:
        ref config = pools[pool_slot_of(pools, record)]
        reshaped = reshape(host, record, state.book, heartbeat, config)
    var reading = record.load.take(heartbeat.load)
    var runs = List[String]()
    for run in heartbeat.held:
        runs.append(run.run_id.copy())
    record.held = set_of(runs)
    record.taint = taint^
    record.providers_down = down^
    var jobs = OrderedMap[String, UInt64]()
    if not late:
        jobs = jobs_memory(heartbeat)
    return Beaten(reshaped^, reading^, late, jobs^, answer(heartbeat, record.taint.copy()))
