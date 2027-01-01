# =============================================================================
# recorder.mojo: the sink of a server with `--metrics-listen`: the events
# counted since it started.
#
# The port of `MetricsSink`, `Recorder` and its implementation of the trait, of
# `code_label` and of `take_oldest_queued` of
# crates/js-lease-server/src/metrics.rs, with `AbsentBrake::held` (absent.rs),
# `Streaks::note` (streak.rs), `Ends::count` (ends.rs), `Requests` (requests.rs)
# and `ClassWaits::observe` (class.rs).
#
# Every method is a call of the Rust trait. A `Recorder` is a handle: a copy
# tells the same counters, as a copy of `PassMetrics` does, so the passes, the
# job service, the agent service, the scaler, the callback delivery and the
# scrape each hold one. The counters are under a komira `SpinMutex`, which a
# method holds for a few integer updates (nothing blocks, nothing calls back).
#
# Differences from the Rust code:
# - `MetricsSink` is a trait object in Rust, with a no-op default for most of
#   its methods and the implementations `NoMetrics` and `Recorder`. Mojo has no
#   trait object, so there is one concrete type; a caller with nothing to tell
#   holds a `Recorder()` nobody scrapes, which is `NoMetrics`.
# - The package sits below `js_jobs`, `js_elastic` and the placer, so an event
#   is told in the words the text uses: a start failure by its code, an ended
#   job by its state and reason (`job_ended`), a launch's answer by whether it
#   fails over (`acquire_answered`), a duration in nanoseconds, and the bill of
#   a request as its two numbers.
# - `job_ended` is told the two memory outcomes its caller worked out from the
#   job's record (`ends::memory_labels`).
# - A pair of state and reason that is not one of the fourteen ways a job ends
#   is not counted (Rust adds a series for it, which no caller makes).
# - Every map keyed by a name from outside is held to `TALLY_KEYS` keys.
# =============================================================================

from std.memory import ArcPointer

from js_types import CallbackAnswer, FailureClass, Os

from .kinds import (
    AgentRoute,
    MemoryEnd,
    PlacedClass,
    PlacementPass,
    RetryOutcome,
    StreakChange,
    SubmitPhase,
    TablesFrom,
)
from .histogram import Histogram, request_bounds
from .recorder_cells import (
    RecorderCells,
    RouteSeen,
    end_reasons,
    end_states,
    failure_codes,
)
from .recorder_text import write_cells
from .tally import TALLY_KEYS, lower_bound

comptime CODE_LABEL_MAX = 64
"""The longest refusal code of an agent that is kept as a metric label value."""


def code_label(detail: String) -> String:
    """The label value an agent's refusal `detail` is counted under: its code,
    the part before the first `:` (an `input-unavailable`, `provider-refused`
    or `provider-failed` refusal carries its reason after it), when that is 1
    to `CODE_LABEL_MAX` characters of `a-z`, `0-9` and `-`, and `other`
    otherwise."""
    var bytes = detail.as_bytes()
    var end = len(bytes)
    for i in range(len(bytes)):
        if bytes[i] == 58:
            end = i
            break
    if end < 1 or end > CODE_LABEL_MAX:
        return String("other")
    for i in range(end):
        var byte = bytes[i]
        var plain = (byte >= 97 and byte <= 122) or (byte >= 48 and byte <= 57) or byte == 45
        if not plain:
            return String("other")
    return String(StringSlice(unsafe_from_utf8=bytes[0:end]))


def _add(mut value: UInt64, by: UInt64):
    """Adds `by` to `value`, stopping at `UInt64.MAX`."""
    if by > UInt64.MAX - value:
        value = UInt64.MAX
    else:
        value += by


struct Recorder(Copyable, Movable):
    """The events the metrics count, since the server started. A copy is a
    handle on the same counters."""

    var _cells: ArcPointer[RecorderCells]

    def __init__(out self):
        """A recorder with nothing counted."""
        self._cells = ArcPointer[RecorderCells](RecorderCells())

    # --- jobs ----------------------------------------------------------------

    def job_placed(self, waited_ns: UInt64):
        """A queued job was placed, `waited_ns` after it was submitted."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.placed += 1
        cells.queue_wait.observe(waited_ns)
        cells.mutex.unlock()

    def job_placed_as(self, waited_ns: UInt64, class_: PlacedClass):
        """`job_placed` for a job of `class_`: the wait is also counted in the
        family of the class, when it has one."""
        self.job_placed(waited_ns)
        if class_.slot() >= 3:
            return
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.class_waits[class_.slot()].observe(waited_ns)
        cells.mutex.unlock()

    def job_started(self, os: Optional[Os], took_ns: UInt64):
        """A job first reached running on a host that reported `os` (nothing
        for one that reported no operating system the server knows), `took_ns`
        after its placement."""
        var slot = 2
        if os:
            slot = Int(os.value()._v)
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.job_start[slot].observe(took_ns)
        cells.mutex.unlock()

    def start_failed(self, code: String):
        """A job failed to start, for the failure code `code` (`no-capacity`,
        `start-timeout`, `exclusive-not-ready`, `agent-refused` or
        `input-unavailable`); another text is not counted."""
        var codes = failure_codes()
        for i in range(len(codes)):
            if codes[i] == code:
                ref cells = self._cells[]
                cells.mutex.lock()
                _add(cells.start_failures[i], 1)
                cells.mutex.unlock()
                return

    def job_lost(self):
        """A job was lost."""
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.lost, 1)
        cells.mutex.unlock()

    def store_write_failed(self):
        """A pass the server made over the job tables failed, so its write did
        not commit."""
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.store_write_failures, 1)
        cells.mutex.unlock()

    def job_pass_took(self, took_ns: UInt64):
        """A job pass took `took_ns`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.job_pass.observe(took_ns)
        cells.mutex.unlock()

    def job_tables(self, from_: TablesFrom):
        """A pass over the queued jobs took the job tables from `from_`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.job_tables[from_.slot()], 1)
        cells.mutex.unlock()

    def job_retried(self, outcome: RetryOutcome):
        """An attempt of a job ended as `outcome` says and the job's next
        attempt was queued."""
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.retries[outcome.slot()], 1)
        cells.mutex.unlock()

    def attempts_exhausted(self):
        """A job ended in a way that retries while its retry policy had no
        attempt left."""
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.attempts_exhausted, 1)
        cells.mutex.unlock()

    def absent_brake(self, held: Int):
        """A job pass's brake on mass absence held `held` hosts, 0 when it did
        not hold: a pass that held is counted, and the gauge is set to `held`
        either way."""
        ref cells = self._cells[]
        cells.mutex.lock()
        if held > 0:
            _add(cells.absent_passes, 1)
        cells.absent_hosts = UInt64(held) if held > 0 else 0
        cells.mutex.unlock()

    def job_ended(
        self,
        state: String,
        reason: String,
        host_memory: MemoryEnd,
        own_limit: MemoryEnd,
    ):
        """A commit of the job store ended a job in `state` for `reason` (the
        labels of `js_jobs_ended_total`), and the job met a kernel kill for its
        host's memory and for its own limit and came out as the two outcomes
        say (`MemoryEnd.Never` for a kind it never met)."""
        var states = end_states()
        var reasons = end_reasons()
        ref cells = self._cells[]
        cells.mutex.lock()
        for i in range(len(states)):
            if states[i] == state and reasons[i] == reason:
                _add(cells.ended[i], 1)
                break
        if host_memory.slot() >= 0:
            _add(cells.memory_ends[host_memory.slot()], 1)
        if own_limit.slot() >= 0:
            _add(cells.memory_ends[3 + own_limit.slot()], 1)
        cells.mutex.unlock()

    # --- the passes over the queue and the hosts -----------------------------

    def acquire_answered(self, pool: String, fails_over: Bool):
        """The scaler ran a launch of a machine for the pool `pool`; it
        `fails_over` when it was refused for capacity or quota, after which the
        next pass tries another offer."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.acquires.add(pool, String(), 1)
        cells.failed_over.add(pool, String(), UInt64(1) if fails_over else UInt64(0))
        cells.mutex.unlock()

    def placement_refused(self, host: String, reason: String):
        """The placement refused `host` a queued job for `reason`, one of the
        names of `js_sched.RefusalKind.as_str`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.refusals.add(host, reason, 1)
        cells.mutex.unlock()

    def start_refused(self, host: String, code: String):
        """The agent of `host` refused a job's start with the refusal code
        `code`, or with none (`code` is then `none`). The recorder counts it
        under the code when it is 1 to 64 characters of `a-z`, `0-9` and `-`,
        and under `other` otherwise, so an agent's text never makes a label
        value of its own choosing."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.start_refusals.add(host, code_label(code), 1)
        cells.mutex.unlock()

    def host_start_streak(self, host: String, change: StreakChange):
        """`host`'s start streak changed as `change` says."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.streaks.add(host, change.label(), 1)
        cells.mutex.unlock()

    def queue_status_written(self):
        """A pass wrote the queue status of a job it did not place, in a commit
        of its own."""
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.queue_status_writes, 1)
        cells.mutex.unlock()

    def callback_answered(self, answer: CallbackAnswer):
        """A try of a job's completion callback was answered `answer`, and the
        answer recorded."""
        var slot = 0
        if answer.is_abandoned():
            slot = 1
        elif answer.is_failed():
            slot = 3 if answer.value == FailureClass.RefusedAddress else 2
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.callbacks[slot], 1)
        cells.mutex.unlock()

    def submit_phase(self, phase: SubmitPhase, took_ns: UInt64):
        """The phase `phase` of a `SubmitJob` call took `took_ns`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.submit_phases[phase.slot()].observe(took_ns)
        cells.mutex.unlock()

    def agent_body_too_large(self, route: AgentRoute):
        """An agent's request on `route` was refused 413 `body-too-large`, its
        body over the cap."""
        ref cells = self._cells[]
        cells.mutex.lock()
        _add(cells.bodies_too_large[route.slot()], 1)
        cells.mutex.unlock()

    def unknown_jobs_found(self, host: String, count: UInt64):
        """A beat of `host` listed `count` jobs the store holds no record of
        that its row did not hold as orphans yet (each counted once, at the
        beat that first listed it)."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.unknown_found.add(host, String(), count)
        cells.mutex.unlock()

    def unknown_listing_guarded(self, host: String):
        """A beat of `host` listed more jobs the store holds no record of than
        it knows, so the host was told to stop nothing but an operator's
        orphans."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.unknown_guarded.add(host, String(), 1)
        cells.mutex.unlock()

    def request_served(
        self, route: String, took_ns: UInt64, statements: UInt64, hand_offs: UInt64
    ):
        """A request of `route` was answered: it took `took_ns` and spent a
        bill of `statements` store statements and `hand_offs` tasks on the
        pool for blocking calls."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var at = lower_bound(cells.route_keys, route)
        if not at[1] and len(cells.route_keys) >= TALLY_KEYS:
            cells.mutex.unlock()
            return
        if not at[1]:
            cells.route_keys.insert(at[0], route)
            cells.routes.insert(at[0], RouteSeen())
        cells.routes[at[0]].took.observe(took_ns)
        _add(cells.routes[at[0]].statements, statements)
        _add(cells.routes[at[0]].hand_offs, hand_offs)
        cells.mutex.unlock()

    def request_abandoned(self, route: String, took_ns: UInt64):
        """A request of `route` was dropped before its answer (its client went
        away) after it had run `took_ns`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var at = lower_bound(cells.abandoned_keys, route)
        if not at[1] and len(cells.abandoned_keys) >= TALLY_KEYS:
            cells.mutex.unlock()
            return
        if not at[1]:
            cells.abandoned_keys.insert(at[0], route)
            cells.abandoned.insert(at[0], Histogram(request_bounds()))
        cells.abandoned[at[0]].observe(took_ns)
        cells.mutex.unlock()

    def placement_pass_took(
        self, pass_: PlacementPass, took_ns: UInt64, examined: UInt64, placed: UInt64
    ):
        """A placement pass of kind `pass_` took `took_ns`, and examined
        `examined` queued jobs and placed `placed`."""
        ref cells = self._cells[]
        cells.mutex.lock()
        cells.passes[pass_.slot()].observe(took_ns)
        _add(cells.examined[pass_.slot()], examined)
        _add(cells.placed_by_pass[pass_.slot()], placed)
        cells.mutex.unlock()

    def oldest_queued(self, waited_ns: UInt64, cpu_room: Bool):
        """A pass over the queued jobs found the oldest job of the queue it
        read had waited `waited_ns`, before it placed any; `cpu_room` says the
        pass found an open host with CPU room for that job."""
        var micros = waited_ns // 1000
        ref cells = self._cells[]
        cells.mutex.lock()
        if micros > cells.oldest_queued[0]:
            cells.oldest_queued[0] = micros
        if cpu_room and micros > cells.oldest_queued[1]:
            cells.oldest_queued[1] = micros
        cells.mutex.unlock()

    def take_oldest_queued(self) -> Tuple[UInt64, UInt64]:
        """The longest wait of the oldest queued job the passes found since
        this was last taken, of every pass and of the passes that found room on
        the CPU for it, in nanoseconds, each set back to zero as it is read."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var longest = cells.oldest_queued[0]
        var with_room = cells.oldest_queued[1]
        cells.oldest_queued[0] = 0
        cells.oldest_queued[1] = 0
        cells.mutex.unlock()
        return (longest * 1000, with_room * 1000)

    # --- what was counted ----------------------------------------------------

    def queue_status_writes(self) -> UInt64:
        """The queue statuses of unplaced jobs the passes wrote, served with
        the server's own work."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = cells.queue_status_writes
        cells.mutex.unlock()
        return out

    def absent_brakes(self) -> Tuple[UInt64, UInt64]:
        """The job passes the brake held and the hosts it held at the last
        pass."""
        ref cells = self._cells[]
        cells.mutex.lock()
        var out = (cells.absent_passes, cells.absent_hosts)
        cells.mutex.unlock()
        return out^

    def write(self, mut out: String):
        """Appends the families of the events counted, in the order a scrape
        writes them (from `js_job_placements_total` to the placement passes)."""
        ref cells = self._cells[]
        cells.mutex.lock()
        write_cells(cells, out)
        cells.mutex.unlock()
