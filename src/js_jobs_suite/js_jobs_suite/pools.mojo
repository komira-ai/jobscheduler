# =============================================================================
# pools.mojo: the checks of the admission of a host to a pool of a bounded
# size (`JobStore.hello_node_in_pool`, `JobStore.pool_admits`).
#
# The port of crates/js-jobs/src/suite/pools.rs: its four checks
# (`a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always`,
# `an_admission_that_loses_the_pool_row_counts_again`,
# `two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one`,
# `pool_admits_judges_as_the_admission_does_and_writes_nothing`) and its `GRACE`
# and `full`. `hello_in` of the same file is in common_pools.mojo.
#
# Differences from the Rust code:
# - A hook that builds a second writer in Rust (`rig.other()` moved into a
#   `before_next` closure) is `Hook.hello_node_in_pool(..)`, which opens its
#   own second writer when it runs (HOOKS.md, suite/pools.rs:157 and :173).
# - The two racing hellos of the third check are the two bodies of a
#   `fork_join` of two threads, which wait on a `SpinBarrier`; their answers
#   are kept in a slot each. The message of the round names the answers as
#   `[Ok(()), Err(<error>)]`, where Rust writes the `Debug` form of the
#   errors.
# - The answers of `pool_admits` are compared as text (`Ok(true)`,
#   `Ok(false)`, `Err(<error>)`), as Rust compares `Result<bool, _>`.
# - A `Duration` is a `UInt64` of nanoseconds (`GRACE_NS`).
# - An assertion that Rust writes with `.expect(..)` raises
#   `"<check name>: <the expect text>: <the error>"`.
# =============================================================================

from std.memory import Pointer

from fork_join import ForkJoinBody, fork_join
from js_state_conformance import Backend
from js_types import HostId

from js_jobs.codec.core import FORMAT
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.node import NodeHello, NodeRow
from js_jobs.store.job_store import JobStore
from js_jobs.store.nodes import NodesRead
from js_state import Store

from .common_pools import hello_in
from .common_whole import injected
from .fixtures import host
from .harness import Rig, rig
from .hooks import Hook
from .say import SpinBarrier, check, expect_eq, expect_opt_eq

# The grace the hellos of this module are judged with: a host that says hello
# again here names the agent process its row names, so it is admitted within
# it.
comptime GRACE_NS: UInt64 = 10 * 1_000_000_000


def _full(host_name: String, pool: String) -> JobStoreError:
    """The refusal of the host `host_name`'s hello to the pool `pool`."""
    return JobStoreError.pool_full(host(host_name), pool)


def _admit[
    B: Backend
](
    r: Rig[B],
    name: String,
    why: String,
    host_name: String,
    hello: NodeHello,
    cap: Int,
) raises -> NodeRow:
    """The hello of `host_name` to its pool, which must be admitted
    (`.expect(why)`)."""
    try:
        return r.jobs.hello_node_in_pool(host(host_name), hello, cap, GRACE_NS)
    except e:
        raise Error(name + ": " + why + ": " + String(e))


def _refusal[
    B: Backend
](
    r: Rig[B], host_name: String, hello: NodeHello, cap: Int
) -> Optional[JobStoreError]:
    """The error the hello of `host_name` answers; nothing when it is
    admitted (`.map(drop)`)."""
    try:
        _ = r.jobs.hello_node_in_pool(host(host_name), hello, cap, GRACE_NS)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _node_rows[B: Backend](r: Rig[B], name: String) raises -> NodesRead:
    """Every node row (`jobs.nodes().expect("reads")`)."""
    try:
        return r.jobs.nodes()
    except e:
        raise Error(name + ": reads: " + String(e))


def _read_node[
    B: Backend
](r: Rig[B], name: String, host_name: String) raises -> Optional[NodeRow]:
    """The row of `host_name` (`read_node`)."""
    try:
        return r.jobs.read_node(host(host_name))
    except e:
        raise Error(name + ": reads: " + String(e))


def _admits_text[
    B: Backend
](r: Rig[B], host_name: String, cap: Int) -> String:
    """What `pool_admits` answers for `host_name` and `pool-a`, written as
    Rust writes the `Result`: `Ok(true)`, `Ok(false)` or `Err(<error>)`."""
    try:
        var admitted = r.jobs.pool_admits(host(host_name), "pool-a", cap)
        if admitted:
            return String("Ok(true)")
        return String("Ok(false)")
    except e:
        return String("Err(") + String(e) + ")"


def a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always[
    B: Backend
](backend: B) raises:
    """A pool admits a host new to it while it holds fewer than `cap` rows and
    refuses it at the cap, writing nothing; a host that has a row is admitted
    again whatever the count (its epoch moves on); a cap of 0 admits no new
    host; the rows of another pool and the rows this build cannot read are not
    counted; a failed commit writes nothing."""
    var name = String(
        "a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always"
    )
    var r = rig(backend)
    var hello = hello_in("pool-a")
    var first = _admit(r, name, "below the cap", "host-1", hello, 2)
    check(
        first.record.epoch == 1 and first.record.pool == "pool-a",
        name,
        "the first admission",
    )
    var read_ = _read_node(r, name, "host-1")
    check(
        read_ is not None and read_.value() == first,
        name,
        "the row written is the row returned",
    )
    _ = _admit(r, name, "one below the cap", "host-2", hello, 2)

    var before = r.snapshot()
    expect_opt_eq(
        _refusal(r, "host-3", hello, 2),
        Optional[JobStoreError](_full("host-3", "pool-a")),
        name,
        "at the cap",
    )
    check(r.snapshot().rows == before.rows, name, "a refusal wrote")

    var again = _admit(
        r, name, "a host with a row is admitted at the cap", "host-1", hello, 2
    )
    expect_eq(again.record.epoch, UInt64(2), name, "the known host's epoch")
    again = _admit(
        r,
        name,
        "a host with a row is admitted whatever the cap",
        "host-2",
        hello,
        0,
    )
    expect_eq(again.record.epoch, UInt64(2), name, "the known host, cap 0")

    expect_opt_eq(
        _refusal(r, "host-4", hello_in("pool-empty"), 0),
        Optional[JobStoreError](_full("host-4", "pool-empty")),
        name,
        "a cap of 0",
    )
    _ = _admit(
        r,
        name,
        "another pool's rows are not counted",
        "host-5",
        hello_in("pool-b"),
        1,
    )
    expect_opt_eq(
        _refusal(r, "host-6", hello_in("pool-b"), 1),
        Optional[JobStoreError](_full("host-6", "pool-b")),
        name,
        "the other pool at its cap",
    )

    r.put_raw("node/host-later", [LATER_FORMAT])
    r.put_raw("node/host-junk", [FORMAT])
    _ = _admit(
        r,
        name,
        "rows that cannot be read are not counted",
        "host-7",
        hello_in("pool-c"),
        1,
    )

    before = r.snapshot()
    r.store[].fail_next()
    expect_opt_eq(
        _refusal(r, "host-8", hello_in("pool-d"), 5),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit",
    )
    check(r.snapshot().rows == before.rows, name, "a failed commit wrote")


def an_admission_that_loses_the_pool_row_counts_again[
    B: Backend
](backend: B) raises:
    """A hello whose commit loses the pool's admission row to another server's
    admission counts the pool again: with the other's row there and the pool
    at its cap it is refused, and with room left it is admitted on the second
    round."""
    var name = String("an_admission_that_loses_the_pool_row_counts_again")
    var r = rig(backend)
    var hello = hello_in("pool-a")
    _ = _admit(r, name, "admitted", "host-1", hello, 3)

    r.store[].before_next(
        Hook.hello_node_in_pool(host("host-2"), hello, 3, GRACE_NS)
    )
    _ = _admit(
        r, name, "room is left after the other's admission", "host-3", hello, 3
    )
    expect_eq(
        len(_node_rows(r, name).rows), 3, name, "the pool's rows"
    )

    r.store[].before_next(
        Hook.hello_node_in_pool(host("host-4"), hello, 4, GRACE_NS)
    )
    var before = len(_node_rows(r, name).rows)
    expect_opt_eq(
        _refusal(r, "host-5", hello, 4),
        Optional[JobStoreError](_full("host-5", "pool-a")),
        name,
        "the pool filled while the hello committed",
    )
    expect_eq(
        len(_node_rows(r, name).rows),
        before + 1,
        name,
        "only the other's row was added",
    )


struct _Answer(Copyable, Movable):
    """What one racing hello answered."""

    # Whether it was admitted.
    var admitted: Bool
    # Whether it was refused as `PoolFull`.
    var refused: Bool
    # The answer as Rust's `Debug` writes a `Result<(), _>`.
    var text: String

    def __init__(out self):
        """No answer yet."""
        self.admitted = False
        self.refused = False
        self.text = String("none")


struct _Answers(Movable):
    """The answers of the two racing hellos, a slot each."""

    var first: _Answer
    var second: _Answer

    def __init__(out self):
        """No answers yet."""
        self.first = _Answer()
        self.second = _Answer()


def _answered(error: JobStoreError) -> _Answer:
    """The answer of a hello that raised `error`."""
    var answer = _Answer()
    answer.refused = error.is_pool_full()
    answer.text = String("Err(") + String(error) + ")"
    return answer^


def _admitted() -> _Answer:
    """The answer of a hello that was admitted."""
    var answer = _Answer()
    answer.admitted = True
    answer.text = String("Ok(())")
    return answer^


struct _Hellos[
    FA: Store,
    FB: Store,
    ao: Origin[mut=False],
    bo: Origin[mut=False],
    wo: Origin[mut=True],
](ForkJoinBody):
    """Two servers' hellos of one new host each to one pool, released
    together: thread 0 over the first job store, thread 1 over the second."""

    var first: Pointer[JobStore[Self.FA, RandomIds], Self.ao]
    var second: Pointer[JobStore[Self.FB, RandomIds], Self.bo]
    var one: HostId
    var two: HostId
    var hello: NodeHello
    var barrier: SpinBarrier
    var answers: Pointer[_Answers, Self.wo]

    def __init__(
        out self,
        first: Pointer[JobStore[Self.FA, RandomIds], Self.ao],
        second: Pointer[JobStore[Self.FB, RandomIds], Self.bo],
        var one: HostId,
        var two: HostId,
        var hello: NodeHello,
        var barrier: SpinBarrier,
        answers: Pointer[_Answers, Self.wo],
    ):
        self.first = first
        self.second = second
        self.one = one^
        self.two = two^
        self.hello = hello^
        self.barrier = barrier^
        self.answers = answers

    def run(self, tid: Int) raises:
        self.barrier.wait()
        ref answers = self.answers[]
        if tid == 0:
            try:
                _ = self.first[].hello_node_in_pool(
                    self.one, self.hello, 3, GRACE_NS
                )
                answers.first = _admitted()
            except e:
                answers.first = _answered(e)
        else:
            try:
                _ = self.second[].hello_node_in_pool(
                    self.two, self.hello, 3, GRACE_NS
                )
                answers.second = _admitted()
            except e:
                answers.second = _answered(e)


def _race_round[
    FA: Store, FB: Store
](
    first: JobStore[FA, RandomIds],
    second: JobStore[FB, RandomIds],
    var one: HostId,
    var two: HostId,
    hello: NodeHello,
) raises -> _Answers:
    """Runs the two hellos of one round on two threads released together and
    answers what each said."""
    var answers = _Answers()
    var body = _Hellos(
        Pointer(to=first),
        Pointer(to=second),
        one^,
        two^,
        hello.copy(),
        SpinBarrier(2),
        Pointer(to=answers),
    )
    fork_join(body, 2)
    return answers^


def two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one[
    B: Backend
](backend: B) raises:
    """Two servers that admit new hosts to a pool one slot from its cap at the
    same moment admit exactly one, whatever order their commits land in: one
    hello is a row, the other is refused as full, and the pool holds its cap
    and no more. Run over many pools, with the two hellos released together."""
    var name = String(
        "two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one"
    )
    var r = rig(backend)
    var other = r.other()
    for round in range(40):
        var pool = String("pool-") + String(round)
        var hello = hello_in(pool)
        for member in range(2):
            _ = _admit(
                r,
                name,
                "below the cap",
                String("m-") + String(round) + "-" + String(member),
                hello,
                3,
            )
        var answers = _race_round(
            r.jobs,
            other,
            host(String("n-") + String(round) + "-1"),
            host(String("n-") + String(round) + "-2"),
            hello,
        )
        var admitted = Int(answers.first.admitted) + Int(
            answers.second.admitted
        )
        var refused = Int(answers.first.refused) + Int(answers.second.refused)
        check(
            admitted == 1 and refused == 1,
            name,
            "round "
            + String(round)
            + ": ["
            + answers.first.text
            + ", "
            + answers.second.text
            + "]",
        )
        var held = 0
        var rows = _node_rows(r, name).rows.copy()
        for i in range(len(rows)):
            if rows[i].record.pool == pool:
                held += 1
        expect_eq(
            held,
            3,
            name,
            "round " + String(round) + ": the pool's rows",
        )


def pool_admits_judges_as_the_admission_does_and_writes_nothing[
    B: Backend
](backend: B) raises:
    """`JobStore.pool_admits` answers what `hello_node_in_pool` would, writing
    nothing: a host new to the pool while the pool holds fewer than `cap`
    rows, not at the cap, and a host that has a row whatever the count; the
    rows of another pool are not counted, and a read that fails is the
    store's error."""
    var name = String(
        "pool_admits_judges_as_the_admission_does_and_writes_nothing"
    )
    var r = rig(backend)
    var hello = hello_in("pool-a")
    expect_eq(
        _admits_text(r, "host-1", 1), String("Ok(true)"), name, "an empty pool"
    )
    expect_eq(
        _admits_text(r, "host-1", 0), String("Ok(false)"), name, "a cap of 0"
    )
    _ = _admit(r, name, "below the cap", "host-1", hello, 1)
    _ = _admit(
        r, name, "another pool", "elsewhere-1", hello_in("pool-b"), 9
    )
    var before = r.snapshot()
    expect_eq(
        _admits_text(r, "host-2", 1), String("Ok(false)"), name, "at the cap"
    )
    expect_eq(
        _admits_text(r, "host-2", 2),
        String("Ok(true)"),
        name,
        "one below the cap",
    )
    expect_eq(
        _admits_text(r, "host-1", 1),
        String("Ok(true)"),
        name,
        "a known host at the cap",
    )
    expect_eq(r.snapshot(), before, name, "a judgement wrote")
    r.store[].fail_read_after(0)
    check(
        _admits_text(r, "host-2", 2).startswith("Err("),
        name,
        "a failed read",
    )
