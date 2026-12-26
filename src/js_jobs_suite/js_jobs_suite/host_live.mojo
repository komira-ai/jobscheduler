# =============================================================================
# host_live.mojo: the hello of a host whose row is live, judged on the row in
# the hello's own write (design `multi-instance.md`, sections 3.3 and 5, G5).
#
# The port of crates/js-jobs/src/suite/host_live.rs: its two checks and its
# helpers `hello_by` and `live`. A hello of another agent process than the
# row's is refused while the row was heard within the grace by the store's
# clock, and the row's own process takes the host over at once.
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; a failed assertion
#   raises an `Error` whose text starts with the check's name.
# - A hello that a check expects to be refused is called in a `try` that keeps
#   the `JobStoreError` (`_hello_refusal`), compared with `expect_refused`.
# - The grace is `GRACE_NS` nanoseconds; `GRACE * 2` is `secs(20)`.
# - The racing hellos of the second check are `Hook.hello_node_in_pool`, which
#   opens its own second writer when the hook runs, where Rust builds
#   `rig.other()` and moves it into the closure.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.node import NodeHello, NodeRow
from js_state_conformance import Backend
from js_types import HostId

from .common_marks import now
from .common_pools import hello_in
from .common_whole import injected
from .fixtures import host, secs
from .harness import Rig, rig
from .hooks import Hook
from .host_support import (
    debug_process,
    expect_answered,
    expect_any_refusal,
    expect_refused,
)
from .say import check, expect_eq, expect_opt_eq

# The grace the hellos of this module are judged with, in nanoseconds.
comptime GRACE_NS: UInt64 = 10 * 1_000_000_000

# The cap of the pool the hellos of this module say hello to: never reached.
comptime CAP: Int = 100


def hello_by(process: Optional[String]) -> NodeHello:
    """The hello of a host of `pool-a` by the agent process `process` (none:
    an agent that names none)."""
    var hello = hello_in("pool-a")
    hello.agent_process = process.copy()
    return hello^


def live(name: String) -> JobStoreError:
    """The refusal of the host `name`'s hello as live."""
    return JobStoreError.host_live(host(name))


def _hello[
    B: Backend
](
    rig: Rig[B], node: HostId, process: Optional[String]
) raises JobStoreError -> NodeRow:
    return rig.jobs.hello_node_in_pool(node, hello_by(process), CAP, GRACE_NS)


def _hello_refusal[
    B: Backend
](rig: Rig[B], node: HostId, process: Optional[String]) -> Optional[
    JobStoreError
]:
    """The refusal of the hello, or none when it was written."""
    try:
        _ = _hello(rig, node, process)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _hello_row[
    B: Backend
](
    rig: Rig[B],
    node: HostId,
    process: Optional[String],
    name: String,
    what: String,
) raises -> NodeRow:
    """The row of a hello that must be written."""
    try:
        return _hello(rig, node, process)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process[
    B: Backend
](backend: B) raises:
    """A hello of a host whose row was heard within the grace is refused,
    writing nothing, when it names another agent process than the row's, or
    none, and when the row names none; a hello that names the row's process is
    written at once with the next epoch; at exactly the grace after the row was
    heard the host is still live, and a moment later any process is admitted.
    A failed clock or commit on the way writes nothing. Catches a hello written
    over a live host's row (two agent processes holding one host), a re-hello
    of the same process refused until the grace runs out, an agent that names
    no process matched to a row that names none, an off-by-one at the grace,
    and a liveness judged by any clock but the store's."""
    var name = String(
        "a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process"
    )
    var r = rig(backend)
    var node = host("host-1")
    var none = Optional[String]()

    var first = _hello_row(
        r, node, Optional[String]("proc-a"), name, "a host with no row"
    )
    expect_eq(first.record.epoch, UInt64(1), name, "the first hello")
    var before = r.snapshot().rows.copy()
    expect_refused(
        _hello_refusal(r, node, Optional[String]("proc-b")),
        live("host-1"),
        name,
        "another process on a live host",
    )
    expect_refused(
        _hello_refusal(r, node, none),
        live("host-1"),
        name,
        "a hello that names no process on a live host",
    )
    check(r.snapshot().rows == before, name, "a refusal wrote")

    var again = _hello_row(
        r, node, Optional[String]("proc-a"), name, "the row's own process"
    )
    expect_eq(
        again.record.epoch,
        UInt64(2),
        name,
        "the row's process takes the host over at once",
    )
    expect_opt_eq(
        again.record.agent_process,
        Optional[String]("proc-a"),
        name,
        "the row's process takes the host over at once",
    )

    var heard = again.record.heard_at
    var at = now(r)
    r.clock.advance_ns(heard.saturating_add(GRACE_NS).since(at))
    expect_refused(
        _hello_refusal(r, node, Optional[String]("proc-b")),
        live("host-1"),
        name,
        "heard the grace ago",
    )
    r.clock.advance_ns(1)
    var taken = _hello_row(
        r, node, Optional[String]("proc-b"), name, "past the grace"
    )
    expect_eq(
        taken.record.epoch,
        UInt64(3),
        name,
        "another process past the grace",
    )
    expect_opt_eq(
        taken.record.agent_process,
        Optional[String]("proc-b"),
        name,
        "another process past the grace",
    )

    var unnamed = host("host-2")
    _ = _hello_row(r, unnamed, none, name, "a host with no row")
    var processes = List[Optional[String]]()
    processes.append(Optional[String]())
    processes.append(Optional[String]("proc-a"))
    for i in range(len(processes)):
        expect_refused(
            _hello_refusal(r, unnamed, processes[i]),
            live("host-2"),
            name,
            "a live row that names no process, a hello naming "
            + debug_process(processes[i]),
        )

    r.clock.advance_ns(secs(20))
    var before_failures = r.snapshot().rows.copy()
    r.store[].fail_clock(True)
    expect_any_refusal(
        _hello_refusal(r, node, Optional[String]("proc-c")),
        name,
        "a hello of a known host without the clock",
    )
    r.store[].fail_clock(False)
    r.store[].fail_next()
    expect_refused(
        _hello_refusal(r, node, Optional[String]("proc-c")),
        injected(),
        name,
        "a failed commit of a known host's hello",
    )
    check(r.snapshot().rows == before_failures, name, "a failure wrote")


def a_hello_that_loses_the_row_to_another_process_is_refused[
    B: Backend
](backend: B) raises:
    """A hello whose write loses the row to another server's hello, of a host
    known or new, reads the row again and is judged on it: refused when the
    other's hello was of another agent process (the host is live now), written
    with the epoch after the other's when it was of the same process. Catches
    a judgement made only on the row read before the write, so that two
    servers each admit a hello of one host by two agent processes at once."""
    var name = String("a_hello_that_loses_the_row_to_another_process_is_refused")
    var r = rig(backend)
    var known = host("host-known")
    _ = _hello_row(
        r, known, Optional[String]("proc-a"), name, "a host with no row"
    )
    r.clock.advance_ns(secs(20))

    var nodes = List[HostId]()
    nodes.append(known.copy())
    nodes.append(host("host-new"))
    var labels = List[String]()
    labels.append("a known host")
    labels.append("a new host")
    for i in range(len(nodes)):
        var node = nodes[i].copy()
        r.store[].before_next(
            Hook.hello_node_in_pool(
                node.copy(),
                hello_by(Optional[String]("proc-b")),
                CAP,
                GRACE_NS,
            )
        )
        expect_refused(
            _hello_refusal(r, node, Optional[String]("proc-c")),
            JobStoreError.host_live(node.copy()),
            name,
            labels[i] + ", another process won the row",
        )
        var stored: Optional[NodeRow]
        try:
            stored = r.jobs.read_node(node)
        except e:
            raise Error(name + ": reads: " + String(e))
        check(stored is not None, name, "a row")
        expect_opt_eq(
            stored.value().record.agent_process,
            Optional[String]("proc-b"),
            name,
            labels[i] + ", the row is the winner's",
        )

    var same = host("host-same")
    r.store[].before_next(
        Hook.hello_node_in_pool(
            same.copy(),
            hello_by(Optional[String]("proc-d")),
            CAP,
            GRACE_NS,
        )
    )
    var row = _hello_row(
        r,
        same,
        Optional[String]("proc-d"),
        name,
        "the same process takes the host over",
    )
    expect_eq(
        row.record.epoch,
        UInt64(2),
        name,
        "the same process, the epoch after the other's",
    )
