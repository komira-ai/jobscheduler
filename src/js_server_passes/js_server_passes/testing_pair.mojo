# =============================================================================
# testing_pair.mojo: two servers over one set of job tables, for the tests of
# what the rows decide: each server has its own registry, placer, clock and
# store handle (so a hook of one handle runs before its next commit alone), and
# a host says hello to one of them through the route.
#
# The port of `Server`, `server`, `say_hello` and `placement_of` of
# crates/js-lease-server/src/sched/jobs_rows_two_tests.rs.
#
# Differences from the Rust code:
# - The tables are the in-memory store of the rig, not a Postgres database: the
#   first server opens it (`first_server`) and the second takes a handle of its
#   own on the same store (`server_beside`), as a second process opens the
#   database.
# - A server is a `Rig` of `testing_engine` over the pool of up to four hosts
#   of eight cores and 16 GiB of `engine_rig`'s `pool` (no GPU class), placing
#   with `--placement js-sched`; the hello says one GPU, as Rust's does.
# - The route is `beat.serve_hello`; a refusal is `Said.refused`, with the
#   status and the code the agent reads (Rust answers the JSON body of the
#   refusal).
# - A `Duration` is a number of milliseconds or nanoseconds.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_jobs import JobId, JobState, RandomIds
from js_jobs_suite.shared import Shared
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_registry.credential import Credential
from js_registry.testing import hello as said_hello
from js_types import ProviderId, TextMap
from js_wire import HOST_JOBS_CAPABILITY, PER_JOB_CAPABILITY, Phase, Welcome

from .beat import Refused, serve_hello
from .testing_engine import JOIN, Rig, T0, config_of, pool, rig_over
from .testing_place import state
from .testing_rig import Tables, Under


struct Server(Movable):
    """One server of the pair: its rig (registry, placer and agent side) over
    the job tables, with the store handle of its own."""

    var rig: Rig
    """The server's rig."""

    def __init__(out self, var rig: Rig):
        """A server of `rig`."""
        self.rig = rig^


struct Said(Movable):
    """The answer to a hello: the welcome, or the refusal."""

    var welcome: Optional[Welcome]
    """The welcome the server gave."""
    var refused: Optional[Refused]
    """The refusal the route answered."""

    def __init__(out self, var welcome: Optional[Welcome], var refused: Optional[Refused]):
        """An answer of `welcome` or `refused`."""
        self.welcome = welcome^
        self.refused = refused^

    def is_welcome(self) -> Bool:
        """Whether the hello was welcomed."""
        return Bool(self.welcome)

    def code(self) -> String:
        """The code of the refusal; empty for a welcome."""
        if self.refused:
            return self.refused.value().code.copy()
        return String()


def _flags() -> List[String]:
    var extra = List[String]()
    extra.append("--placement")
    extra.append("js-sched")
    return extra^


def first_server() raises -> Server:
    """A server that opens a database of its own: the pool `burst` of up to four
    hosts, placing with `js-sched`, on a clock at `T0` milliseconds."""
    var config = config_of(pool(4, 8000, ""), _flags())
    var store_clock = ManualClock()
    var wrapped = Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(store_clock)))
    var store = ArcPointer[Under](wrapped^)
    var jobs = ArcPointer[Tables](Tables.new(store.copy(), RandomIds()))
    return Server(rig_over(config, Optional[List[ProviderId]](), ManualClock(T0 * 1_000_000), store^, store_clock^, jobs^))


def server_beside(first: Server) raises -> Server:
    """A server over the database of `first`, as a second process opens it: its
    own registry, placer, clock and store handle, and no host that said hello to
    `first`."""
    var config = config_of(pool(4, 8000, ""), _flags())
    var wrapped = Under(first.rig.store[].inner()[].copy())
    var store = ArcPointer[Under](wrapped^)
    var jobs = ArcPointer[Tables](Tables.new(store.copy(), RandomIds()))
    return Server(
        rig_over(
            config,
            Optional[List[ProviderId]](),
            ManualClock(T0 * 1_000_000),
            store^,
            first.rig.store_clock.copy(),
            jobs^,
        )
    )


def say_hello(mut server: Server, host: String, extra: List[Tuple[String, String]]) raises -> Said:
    """`host` says hello to `server` through the route, reporting `extra`
    capabilities beside `per-job`, `arch` and `host-jobs`: the welcome, or the
    refusal."""
    var said = said_hello(host)
    said.pool = String("burst")
    said.agent_version = String("0.1.0")
    said.shape.cpu_millis = 8000
    said.shape.memory_bytes = 17179869184
    said.shape.gpus = 1
    said.shape.gpu_class = Optional[String](String("nvidia-a100"))
    var caps = TextMap()
    _ = caps.insert(String(PER_JOB_CAPABILITY), "true")
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert(String(HOST_JOBS_CAPABILITY), "true")
    for pair in extra:
        _ = caps.insert(pair[0].copy(), pair[1].copy())
    said.capabilities = caps^
    said.labels = TextMap()
    said.phase = Phase.Serving
    try:
        var welcome = serve_hello(server.rig.agents.server, said, Credential.of_token(JOIN))
        server.rig.sessions.append((host.copy(), welcome.epoch, welcome.session.copy()))
        return Said(Optional[Welcome](welcome^), Optional[Refused]())
    except refused:
        return Said(Optional[Welcome](), Optional[Refused](refused^))


def placement_of(server: Server, id: String) raises -> Tuple[JobState, Optional[String]]:
    """The state of the job `id` and the host of its allocation, when it has
    one."""
    var allocation = server.rig.jobs[].get_allocation(JobId.parse(id))
    var host = Optional[String]()
    if allocation:
        host = Optional[String](String(allocation.value().host.as_str()))
    return (state(server.rig.jobs[], id), host^)
