# =============================================================================
# work.mojo: the families of the server's own work, written after those of the
# snapshot and the process: the tasks it ran on the runtime's pool for blocking
# calls, the queue statuses its passes wrote one commit each and, over a
# Postgres store, the statements the store sent, the threads it started for its
# calls and how long its transactions held its commit head, by the name the
# server opened each under.
#
# The port of `Work::write` and `head_holds` of
# crates/js-lease-server/src/metrics/work.rs.
#
# Differences from the Rust code:
# - `Work` is the plain figures. The program reads them (the recorder's queue
#   status writes, the runtime's count of blocking tasks, the store's tally and
#   holds) and hands them here; `Work::now`, which reads the server's `Shared`,
#   is the program's.
# =============================================================================

from .help import (
    JS_BLOCKING_TASKS_TOTAL_HELP,
    JS_QUEUE_STATUS_WRITES_TOTAL_HELP,
    JS_STORE_CALL_THREADS_TOTAL_HELP,
    JS_STORE_HEAD_HOLD_SECONDS_HELP,
    JS_STORE_STATEMENTS_TOTAL_HELP,
)
from .text import counter, family, label, seconds_ns


@fieldwise_init
struct HeadHoldBucket(Copyable, Movable):
    """One bucket of the holds of the commit head: its bound and the holds at
    or below it, cumulative."""

    var bound_ns: UInt64
    """The bound, in nanoseconds."""
    var seen: UInt64
    """The holds at or below the bound."""


@fieldwise_init
struct HeadHolds(Copyable, Movable):
    """How long the transactions opened under one name held the commit head."""

    var name: String
    """The name the server opened the transactions under."""
    var buckets: List[HeadHoldBucket]
    """The buckets, smallest bound first."""
    var count: UInt64
    """The transactions that held it."""
    var sum_ns: UInt64
    """The time they held it, summed, in nanoseconds."""


@fieldwise_init
struct StoreTally(Copyable, Movable):
    """What a Postgres store sent."""

    var statements: UInt64
    """The messages carrying statements it sent."""
    var threads: UInt64
    """The threads it started to make a call away from the runtime."""


struct Work(Copyable, Movable):
    """The server's own work as a scrape reads it."""

    var blocking_tasks: UInt64
    """The tasks run on the pool for blocking calls."""
    var queue_status_writes: UInt64
    """The queue statuses of unplaced jobs the passes wrote."""
    var store: Optional[StoreTally]
    """The store's tally; none unless the store is Postgres."""
    var holds: List[HeadHolds]
    """The holds of the commit head, by name."""

    def __init__(
        out self,
        blocking_tasks: UInt64,
        queue_status_writes: UInt64,
        var store: Optional[StoreTally],
        var holds: List[HeadHolds],
    ):
        """The work of the figures given."""
        self.blocking_tasks = blocking_tasks
        self.queue_status_writes = queue_status_writes
        self.store = store^
        self.holds = holds^


def write_work(mut out: String, work: Work):
    """Appends the families of `work`: the two of every server, and over a
    Postgres store the three of the store."""
    counter(out, "js_blocking_tasks_total", JS_BLOCKING_TASKS_TOTAL_HELP, work.blocking_tasks)
    counter(
        out,
        "js_queue_status_writes_total",
        JS_QUEUE_STATUS_WRITES_TOTAL_HELP,
        work.queue_status_writes,
    )
    if work.store:
        counter(
            out,
            "js_store_statements_total",
            JS_STORE_STATEMENTS_TOTAL_HELP,
            work.store.value().statements,
        )
        counter(
            out,
            "js_store_call_threads_total",
            JS_STORE_CALL_THREADS_TOTAL_HELP,
            work.store.value().threads,
        )
        _head_holds(out, work.holds)


def _head_holds(mut out: String, holds: List[HeadHolds]):
    """The histogram of the holds of the commit head, a series of each name."""
    var name = "js_store_head_hold_seconds"
    family(out, name, "histogram", JS_STORE_HEAD_HOLD_SECONDS_HELP)
    for h in range(len(holds)):
        var txn = label(holds[h].name)
        for b in range(len(holds[h].buckets)):
            var le = seconds_ns(holds[h].buckets[b].bound_ns)
            out += name + '_bucket{txn="' + txn + '",le="' + le + '"} ' + String(holds[h].buckets[b].seen) + "\n"
        var count = String(holds[h].count)
        out += name + '_bucket{txn="' + txn + '",le="+Inf"} ' + count + "\n"
        out += name + '_sum{txn="' + txn + '"} ' + seconds_ns(holds[h].sum_ns) + "\n"
        out += name + '_count{txn="' + txn + '"} ' + count + "\n"
