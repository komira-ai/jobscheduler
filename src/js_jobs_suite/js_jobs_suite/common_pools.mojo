# =============================================================================
# common_pools.mojo: the helper of the pool checks that other check files use.
#
# The port of the `pub(super)` item of crates/js-jobs/src/suite/pools.rs:
# `hello_in` (bounded.rs, host_live.rs, retire.rs and silence.rs use it).
# =============================================================================

from js_jobs._ordered import OrderedMap
from js_jobs.node import NodeHello
from js_wire import Phase


def hello_in(pool: String) -> NodeHello:
    """The hello of a host of the pool `pool`, by the agent process
    `proc-1`."""
    return NodeHello(
        session=None,
        pool=pool.copy(),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=Optional[String]("proc-1"),
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )
