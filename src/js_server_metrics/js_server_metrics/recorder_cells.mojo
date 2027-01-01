# =============================================================================
# recorder_cells.mojo: what a `Recorder` keeps: every counter and histogram of
# the events the metrics count, and the tables that name them.
#
# The port of the fields of `Recorder`, `Ends`, `AbsentBrake` and `Requests` of
# crates/js-lease-server/src/metrics.rs, ends.rs, absent.rs and requests.rs, and
# of the constant tables of those files (`FAILURE_CODES`, `TABLES_FROM`,
# `CALLBACK_RESULTS`, `RETRY_OUTCOMES`, `SUBMIT_PHASES`, `AGENT_ROUTES`, `ENDS`,
# `KINDS`, `OUTCOMES`, `START_OS`, `PLACEMENT_PASSES`).
#
# Differences from the Rust code:
# - Rust keeps each counter in an atomic and each map under its own lock; here
#   the whole of it is one value under the recorder's lock.
# - A map of keys that come from outside (hosts, pools, routes) is a `Tally`
#   or a sorted list held to `TALLY_KEYS` keys.
# =============================================================================

from .histogram import (
    Histogram,
    job_pass_bounds,
    job_start_bounds,
    queue_wait_bounds,
    request_bounds,
    submit_phase_bounds,
)
from .tally import Tally
from sync import SpinMutex


def failure_codes() -> List[String]:
    """The start failure codes, in the order they are written, as the job
    service spells them."""
    var out = List[String]()
    out.append("no-capacity")
    out.append("start-timeout")
    out.append("exclusive-not-ready")
    out.append("agent-refused")
    out.append("input-unavailable")
    return out^


def tables_from_labels() -> List[String]:
    """Where a pass took the job tables from, in the order they are written."""
    var out = List[String]()
    out.append("store")
    out.append("kept")
    out.append("submitted")
    out.append("changed")
    return out^


def callback_results() -> List[String]:
    """The results of a callback's try, in the order they are written: a 2xx, a
    410, a failure, and an address the rule refused."""
    var out = List[String]()
    out.append("delivered")
    out.append("abandoned")
    out.append("failed")
    out.append("refused-address")
    return out^


def retry_outcomes() -> List[String]:
    """The retry outcomes, in the order they are written."""
    var out = List[String]()
    out.append("start-failed")
    out.append("host-lost")
    out.append("memory")
    out.append("host-memory")
    return out^


def submit_phases() -> List[String]:
    """The phases of a submit, in the order they are written."""
    var out = List[String]()
    out.append("validation")
    out.append("get")
    out.append("admission")
    out.append("insert-checkout")
    out.append("insert-transaction")
    out.append("note-inserted")
    return out^


def agent_routes() -> List[String]:
    """The agent routes, in the order they are written."""
    var out = List[String]()
    out.append("hello")
    out.append("heartbeat")
    return out^


def start_os() -> List[String]:
    """The operating systems a start is counted under, in the order they are
    written: the two a host reports, and `unknown`."""
    var out = List[String]()
    out.append("linux")
    out.append("macos")
    out.append("unknown")
    return out^


def placement_passes() -> List[String]:
    """The kinds of placement pass, in the order they are written."""
    var out = List[String]()
    out.append("always")
    out.append("if-changed")
    return out^


def end_states() -> List[String]:
    """The state of each pair of `end_reasons`, in the order of the pairs."""
    var out = List[String]()
    out.append("cancelled")
    out.append("failed")
    out.append("failed")
    out.append("failed")
    out.append("failed")
    out.append("failed")
    out.append("failed-to-start")
    out.append("failed-to-start")
    out.append("failed-to-start")
    out.append("failed-to-start")
    out.append("failed-to-start")
    out.append("lost")
    out.append("lost")
    out.append("succeeded")
    return out^


def end_reasons() -> List[String]:
    """The reason of each pair of `end_states`: the fourteen ways a job ends,
    in the byte order of the pair."""
    var out = List[String]()
    out.append("cancelled")
    out.append("exit")
    out.append("host-memory")
    out.append("input-failed")
    out.append("memory")
    out.append("wall-limit")
    out.append("agent-refused")
    out.append("exclusive-not-ready")
    out.append("input-unavailable")
    out.append("no-capacity")
    out.append("start-timeout")
    out.append("host-lost")
    out.append("host-silent")
    out.append("exit")
    return out^


def memory_kinds() -> List[String]:
    """The kinds of memory kill, in the order they are written."""
    var out = List[String]()
    out.append("host-memory")
    out.append("own-limit")
    return out^


def memory_outcomes() -> List[String]:
    """How a job that met a memory kill came out, in the order they are
    written."""
    var out = List[String]()
    out.append("final")
    out.append("retried-failed")
    out.append("retried-succeeded")
    return out^


def zeros(count: Int) -> List[UInt64]:
    """`count` counters at zero."""
    var out = List[UInt64]()
    for _ in range(count):
        out.append(0)
    return out^


def histograms(count: Int, kind: Int) -> List[Histogram]:
    """`count` empty histograms over the bounds `kind` names: 0 the queue wait,
    1 a job pass, 2 a phase of a submit, 3 a job start, 4 a request."""
    var out = List[Histogram]()
    for _ in range(count):
        if kind == 0:
            out.append(Histogram(queue_wait_bounds()))
        elif kind == 1:
            out.append(Histogram(job_pass_bounds()))
        elif kind == 2:
            out.append(Histogram(submit_phase_bounds()))
        elif kind == 3:
            out.append(Histogram(job_start_bounds()))
        else:
            out.append(Histogram(request_bounds()))
    return out^


struct RouteSeen(Copyable, Movable):
    """What the requests of one route cost: how long each took, the store
    statements they sent and the tasks they handed off."""

    var took: Histogram
    """How long each request took."""
    var statements: UInt64
    """The store statements the requests sent."""
    var hand_offs: UInt64
    """The tasks the requests ran on the pool for blocking calls."""

    def __init__(out self):
        """A route with nothing seen."""
        self.took = Histogram(request_bounds())
        self.statements = 0
        self.hand_offs = 0


struct RecorderCells(Movable):
    """The counters and histograms of a `Recorder`, and the lock over them."""

    var mutex: SpinMutex
    var placed: UInt64
    var queue_wait: Histogram
    var class_waits: List[Histogram]
    var job_start: List[Histogram]
    var start_failures: List[UInt64]
    var lost: UInt64
    var store_write_failures: UInt64
    var job_pass: Histogram
    var job_tables: List[UInt64]
    var acquires: Tally
    var failed_over: Tally
    var refusals: Tally
    var start_refusals: Tally
    var streaks: Tally
    var retries: List[UInt64]
    var attempts_exhausted: UInt64
    var ended: List[UInt64]
    var memory_ends: List[UInt64]
    var callbacks: List[UInt64]
    var submit_phases: List[Histogram]
    var bodies_too_large: List[UInt64]
    var unknown_found: Tally
    var unknown_guarded: Tally
    var absent_passes: UInt64
    var absent_hosts: UInt64
    var queue_status_writes: UInt64
    var oldest_queued: List[UInt64]
    var route_keys: List[String]
    var routes: List[RouteSeen]
    var abandoned_keys: List[String]
    var abandoned: List[Histogram]
    var passes: List[Histogram]
    var examined: List[UInt64]
    var placed_by_pass: List[UInt64]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.placed = 0
        self.queue_wait = Histogram(queue_wait_bounds())
        self.class_waits = histograms(3, 0)
        self.job_start = histograms(3, 3)
        self.start_failures = zeros(5)
        self.lost = 0
        self.store_write_failures = 0
        self.job_pass = Histogram(job_pass_bounds())
        self.job_tables = zeros(4)
        self.acquires = Tally()
        self.failed_over = Tally()
        self.refusals = Tally()
        self.start_refusals = Tally()
        self.streaks = Tally()
        self.retries = zeros(4)
        self.attempts_exhausted = 0
        self.ended = zeros(14)
        self.memory_ends = zeros(6)
        self.callbacks = zeros(4)
        self.submit_phases = histograms(6, 2)
        self.bodies_too_large = zeros(2)
        self.unknown_found = Tally()
        self.unknown_guarded = Tally()
        self.absent_passes = 0
        self.absent_hosts = 0
        self.queue_status_writes = 0
        self.oldest_queued = zeros(2)
        self.route_keys = List[String]()
        self.routes = List[RouteSeen]()
        self.abandoned_keys = List[String]()
        self.abandoned = List[Histogram]()
        self.passes = histograms(2, 4)
        self.examined = zeros(2)
        self.placed_by_pass = zeros(2)
