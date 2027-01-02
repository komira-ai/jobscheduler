# =============================================================================
# hosts.mojo: a host the job store knows, written by the test before a submit.
#
# Admission refuses a job no known host could run (`no-capable-host`), as the
# Rust server's does; a test that submits a job first writes the row of a host
# of the pool's shape, as an agent's hello would, through a job store of its
# own over the program's database.
# =============================================================================

from std.memory import ArcPointer

from js_jobs import IdSource, JobStore, NodeHello, RandomIds
from js_jobs._ordered import OrderedMap
from js_server_passes.testing_rows import shape_with
from js_state import Store, SystemClock
from js_state.postgres import PostgresConfig, PostgresStore
from js_types import HostId, Shape
from js_wire import Phase


def known_host[S: Store, I: IdSource](jobs: JobStore[S, I], host: String) raises:
    """Writes the row of `host`: the pool `burst`'s shape on `x86_64`,
    serving."""
    var pairs = List[Tuple[String, String]]()
    pairs.append(("arch", "x86_64"))
    _ = jobs.hello_node(
        HostId.new(host),
        NodeHello(
            session=None,
            pool=String("burst"),
            claim=Optional[Shape](shape_with(pairs)),
            shape=Optional[Shape](shape_with(pairs)),
            labels=OrderedMap[String, String](),
            phase=Phase.Serving,
            agent_process=None,
            agent_version=None,
            swap_bytes=None,
            agent_start_secs=None,
            silence_limit_ms=None,
        ),
    )


def known_host_in(url: String, host: String) raises:
    """Writes the row of `host` (`known_host`) into the state database at
    `url`, through a job store of the test's on the wall clock."""
    var opened: PostgresStore[SystemClock]
    try:
        opened = PostgresStore[SystemClock].open(PostgresConfig.parse(url))
    except e:
        raise Error("the test's store: " + String(e))
    var store = ArcPointer[PostgresStore[SystemClock]](opened^)
    var jobs = JobStore[PostgresStore[SystemClock], RandomIds].new(store, RandomIds())
    known_host(jobs, host)
