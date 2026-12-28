# =============================================================================
# dispatch_support.mojo: the helpers of the dispatch checks (dispatch_a.mojo,
# dispatch_b.mojo) and the two threads that claim one host's messages at once.
#
# The port of the private helpers of crates/js-jobs/src/suite/dispatch.rs
# (`LEASE`, `queue`, `of_job`, `allocations`, `placed_on`, `claim_all`,
# `one_share`) and of the `std::thread::scope` of its first check.
#
# Differences from the Rust code:
# - `LEASE` is `LEASE_NS`, nanoseconds. `of_job` is `messages_of` of
#   common_attempts.mojo (attempts.rs uses it too). The set of allocations is an
#   `OrderedSet[AllocationId]`.
# - A call whose answer Rust takes with `.expect(..)` raises an `Error` whose
#   text is that message and the refusal.
# - The two claiming threads are `fork_join` threads that meet at a
#   `SpinBarrier` and write their answers to cells of their own; one thread
#   claims through the check's job store, the other through a second server
#   (`rig.other()`), as the two closures of Rust's scope do.
# =============================================================================

from std.memory import Pointer

from fork_join import ForkJoinBody, fork_join

from js_jobs._ordered import OrderedSet
from js_jobs.ids import AllocationId, IdSource, RandomIds
from js_jobs.record import Capacity
from js_jobs.record_rows import DispatchMessage
from js_jobs.states import DispatchKind
from js_jobs.store.job_store import JobStore
from js_state import Store
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_attempts import MessageOf
from .fixtures import host, share
from .harness import Rig
from .interfere import Interfere
from .shared import Shared
from .say import SpinBarrier, check

# How long a claim holds a message in these checks, in nanoseconds.
comptime LEASE_NS: UInt64 = 10 * 1_000_000_000


def queue[B: Backend](rig: Rig[B], on: String) raises -> List[DispatchMessage]:
    """The messages queued for `on`, as the store reads them."""
    try:
        return rig.jobs.dispatch_queue(host(on))
    except e:
        raise Error("reads the queue: " + String(e))


def allocations(messages: List[DispatchMessage]) -> OrderedSet[AllocationId]:
    """The allocations of `messages`."""
    var found = OrderedSet[AllocationId]()
    for i in range(len(messages)):
        _ = found.insert(messages[i].allocation_id)
    return found^


def show_ids(ids: OrderedSet[AllocationId]) -> String:
    """`ids` as Rust's `{:?}` writes a `BTreeSet<AllocationId>`."""
    var out = String("{")
    for i in range(len(ids)):
        if i > 0:
            out += ", "
        out += String(ids.key_at(i))
    out += "}"
    return out^


def expect_ids(
    got: OrderedSet[AllocationId],
    want: OrderedSet[AllocationId],
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")` of two sets of
    allocations."""
    if not (got == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + show_ids(got)
            + ", right: "
            + show_ids(want)
            + ")"
        )


def only(id: AllocationId) -> OrderedSet[AllocationId]:
    """The set of the one allocation `id`."""
    var found = OrderedSet[AllocationId]()
    _ = found.insert(id)
    return found^


def show_messages(items: List[MessageOf]) -> String:
    """`items` as Rust's `{:?}` writes a `Vec<(DispatchKind, bool)>`."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += String(items[i])
    out += "]"
    return out^


def expect_messages(
    got: List[MessageOf], want: List[MessageOf], name: String, what: String
) raises:
    """Rust's `assert_eq!(of_job(..), [..], "{name}: {what}")`."""
    if not (got == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + show_messages(got)
            + ", right: "
            + show_messages(want)
            + ")"
        )


def messages(kind: DispatchKind, handed_out: Bool) -> List[MessageOf]:
    """The list of the one message `(kind, handed_out)`."""
    var items = List[MessageOf]()
    items.append(MessageOf(kind, handed_out))
    return items^


def no_messages() -> List[MessageOf]:
    """The empty list of messages."""
    return List[MessageOf]()


def placed_on[
    B: Backend
](rig: Rig[B], text: String, on: String) raises -> Tuple[JobId, AllocationId]:
    """Places the job `text` on `on` with a share and returns its id and
    allocation id."""
    var id = rig.queue(text)
    try:
        var placed = rig.jobs.place(id, host(on), share())
        return Tuple[JobId, AllocationId](id^, placed[1].allocation_id)
    except e:
        raise Error("a queued job is placed: " + String(e))


def claim_by[
    S: Store, I: IdSource
](jobs: JobStore[S, I], on: HostId, claimer: String) raises -> List[DispatchMessage]:
    """Hands out every due message of `on` as `claimer`."""
    try:
        return jobs.claim_dispatch(on, claimer, LEASE_NS)
    except e:
        raise Error("claims: " + String(e))


def claim_all[B: Backend](rig: Rig[B]) raises -> List[DispatchMessage]:
    """Hands out every due message of `host-a` as `server-1`."""
    return claim_by(rig.jobs, host("host-a"), "server-1")


def start(allocation: AllocationId) -> Tuple[AllocationId, DispatchKind]:
    """The acknowledgement of the start of `allocation`."""
    return Tuple[AllocationId, DispatchKind](allocation, DispatchKind.Start)


def acks_none() -> List[Tuple[AllocationId, DispatchKind]]:
    """No acknowledgement."""
    return List[Tuple[AllocationId, DispatchKind]]()


def acks_of(
    first: Tuple[AllocationId, DispatchKind],
) -> List[Tuple[AllocationId, DispatchKind]]:
    """The one acknowledgement `first`, as a list."""
    var acks = List[Tuple[AllocationId, DispatchKind]]()
    acks.append(first)
    return acks^


def acks_of_two(
    first: Tuple[AllocationId, DispatchKind],
    second: Tuple[AllocationId, DispatchKind],
) -> List[Tuple[AllocationId, DispatchKind]]:
    """The acknowledgements `first` and `second`, as a list."""
    var acks = List[Tuple[AllocationId, DispatchKind]]()
    acks.append(first)
    acks.append(second)
    return acks^


def ack[
    B: Backend
](
    rig: Rig[B], on: HostId, acks: List[Tuple[AllocationId, DispatchKind]]
) raises -> Int:
    """`ack_dispatch` on `rig`: how many messages it deleted."""
    try:
        return rig.jobs.ack_dispatch(on, acks)
    except e:
        raise Error("acks: " + String(e))


def cancel[B: Backend](rig: Rig[B], id: JobId, what: String) raises:
    """Asks for the cancel of the job `id`; raises `what` and the refusal
    when it is refused."""
    try:
        _ = rig.jobs.request_cancel(id)
    except e:
        raise Error(what + ": " + String(e))


def one_share() -> Capacity:
    """The capacity of one `share`."""
    return Capacity(
        cpu_millis=2000,
        memory_bytes=UInt64(1) << 30,
        disk_bytes=UInt64(1) << 32,
        accelerators=1,
        open_files=Optional[UInt64](),
    )


def unknown_allocation() -> AllocationId:
    """The allocation `[9; 16]`, which no placement made."""
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(9)
    return AllocationId.from_bits(bits)


# ---- two servers claiming at once ---------------------------------------------


struct _Claimed(Movable):
    """What the two claiming threads answered, or why they could not."""

    var first: List[DispatchMessage]
    var second: List[DispatchMessage]

    def __init__(out self):
        self.first = List[DispatchMessage]()
        self.second = List[DispatchMessage]()


struct _Claimers[
    S: Store,
    mo: Origin[mut=False],
    oo: Origin[mut=False],
    co: Origin[mut=True],
](ForkJoinBody):
    """Two threads that each wait at the barrier and then claim the messages of
    one host: thread 0 as `server-1` through the check's own job store, thread
    1 as `server-2` through a second server."""

    var main: Pointer[JobStore[Interfere[Shared[Self.S]], RandomIds], Self.mo]
    var other: Pointer[JobStore[Shared[Self.S], RandomIds], Self.oo]
    var cells: Pointer[_Claimed, Self.co]
    var on: HostId
    var barrier: SpinBarrier

    def __init__(
        out self,
        main: Pointer[JobStore[Interfere[Shared[Self.S]], RandomIds], Self.mo],
        other: Pointer[JobStore[Shared[Self.S], RandomIds], Self.oo],
        cells: Pointer[_Claimed, Self.co],
        var on: HostId,
        var barrier: SpinBarrier,
    ):
        self.main = main
        self.other = other
        self.cells = cells
        self.on = on^
        self.barrier = barrier^

    def run(self, tid: Int) raises:
        self.barrier.wait()
        ref cells = self.cells[]
        if tid == 0:
            ref jobs = self.main[]
            cells.first = claim_by(jobs, self.on, "server-1")
        else:
            ref jobs = self.other[]
            cells.second = claim_by(jobs, self.on, "server-2")


def claim_at_once[
    S: Store
](
    main: JobStore[Interfere[Shared[S]], RandomIds],
    other: JobStore[Shared[S], RandomIds],
    on: HostId,
) raises -> Tuple[List[DispatchMessage], List[DispatchMessage]]:
    """What two servers that claim the messages of `on` at the same moment (two
    threads let go by one barrier) were handed: `main` as `server-1` and
    `other` as `server-2`."""
    var cells = _Claimed()
    var body = _Claimers(
        Pointer(to=main),
        Pointer(to=other),
        Pointer(to=cells),
        on.copy(),
        SpinBarrier(2),
    )
    fork_join(body, 2)
    return Tuple[List[DispatchMessage], List[DispatchMessage]](
        cells.first.copy(), cells.second.copy()
    )


def held_by(stored: List[DispatchMessage], claimer: String) -> Int:
    """How many of `stored` the server `claimer` last handed out."""
    var held = 0
    for i in range(len(stored)):
        if stored[i].claimed_by is not None and stored[i].claimed_by.value() == claimer:
            held += 1
    return held


def expect_claimed_by(
    messages: List[DispatchMessage], claimer: String, name: String
) raises:
    """Asserts that every one of `messages` says `claimer` handed it out."""
    for i in range(len(messages)):
        check(
            messages[i].claimed_by is not None
            and messages[i].claimed_by.value() == claimer,
            name,
            "a message is not marked with the server that handed it out",
        )

