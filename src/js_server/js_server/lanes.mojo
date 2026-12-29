# =============================================================================
# js_server/lanes.mojo -- the sizes of the server's lanes, and its start line
# =============================================================================
#
# The server's threads come in fixed lanes (docs/design/mojo-jobscheduler.md,
# section 3.2): the workers of the work-stealing runtime, the store lane, the
# Listen lane and the Pass lane. Each has its size from the start on, and the
# start line names them, so an operator reads off the line what the process
# runs on. The Rust server prints no such line: its runtime is tokio's, with
# its defaults (crates/js-lease-server/src/program.rs).
# =============================================================================

comptime LISTEN_LANE = "js-listen"
"""The Listen lane's name: its one thread holds the store's `LISTEN`
connection, which wakes this server when another one writes."""

comptime PASS_LANE = "js-pass"
"""The Pass lane's name: its one thread runs the placement pass, one pass at
a time, as the Rust server's poller does (crates/js-lease-server/src/poller.rs)."""

comptime SERVICE_TASKS: Int = 32
"""The tasks the server runs beside one per connection: the listeners and
the readiness route (5), the tick loop, the elastic checks, the 8 callback
deliverers, the 8 log-credential mints, and room for the provider calls."""


@fieldwise_init
struct LaneSizes(Copyable, Movable):
    """The size of each of the server's lanes."""

    var workers: Int
    """The work-stealing runtime's worker threads."""
    var store: Int
    """The store lane's threads, one per session."""
    var listen: Int
    """The Listen lane's threads."""
    var placement: Int
    """The Pass lane's threads."""


def start_line(version: String, sizes: LaneSizes) -> String:
    """The line a start writes: `js-lease-server: starting <version>: workers
    <n>, store <n>, listen <n>, pass <n>`."""
    return (
        "js-lease-server: starting "
        + version
        + ": workers "
        + String(sizes.workers)
        + ", store "
        + String(sizes.store)
        + ", listen "
        + String(sizes.listen)
        + ", pass "
        + String(sizes.placement)
    )
