# =============================================================================
# drive.mojo: the loop around a `Session`: tick, log, wait, and when the wait
# is cut short by a stop request, drain and end.
#
# The port of the drive loop and the drain of crates/js-agent/src/run.rs.
#
# A stop request (SIGTERM or SIGINT, which the `Sleeper` reports) ends a
# session with no jobs with one heartbeat of the phase `draining`, so the
# server leases the host no more.
#
# A session with jobs drains like this: the worker takes no new job from then
# on; the next heartbeat says `draining` at once and carries what the worker
# holds; the loop goes on heartbeating, every interval, while a run or a
# result the server has not acknowledged is left. When `Drain.wait_ms` has
# passed it asks the worker to stop what still runs, and keeps heartbeating
# for `Drain.settle_ms` more. It ends when a heartbeat that listed nothing has
# been sent, when that time has passed, or at a second stop request. Time
# passes only in the sleeper, and is counted as the waits asked for.
#
# A refusal for good ends the loop with `Exit.fatal`: the worker is closed and
# asked to stop every run, as Rust does for a session whose runs no next
# process can adopt. A worker that is gone ends it with `Exit.failed`. Rust
# then waits, up to a bound, for the stops to land and rescues the runs it
# could not stop; here the stops are queued on the worker, which carries them
# out before its owner's `shutdown` joins it, and the rescue comes with the
# container runtime it reads (below).
#
# Every note, and every line the session's worker and dispatch poller want
# printed, goes to `log` as one line that starts `js-agent: `.
#
# Differences from Rust, each part of a later step: the hand-over to the next
# process (the handover file, the replace request, parking the worker), the
# drain bound of an update, the cordon of a held host, and stopping the
# containers without the worker after it ended come with the state-root
# files, the update hook and the container runtime they read. Two more
# change what this loop does:
#
# - No bell. Rust's wait after a heartbeat the server accepted, whose reply
#   the worker took, ends as soon as the worker has news for the server (a
#   job taken, that runs, or ended: `Session::beats_on_news`, which picks
#   `Sleeper::sleep_or_bell` over `Sleeper::sleep`). Here the `Sleeper` has
#   only `sleep`, and every wait runs its whole length: the news goes out on
#   the heartbeat after it.
# - A refusal for good always stops the runs. Rust leaves the runs of a
#   session the next process can adopt (one given a state root to hand over
#   in, `Session::adoptable`) to that process: the worker takes no new job
#   and is asked to park, and nothing is stopped. Only a session with no
#   drain plan, or one no next process can adopt, winds its runs down
#   (`Session::wind_down_jobs`). Here no session can hand over yet, so the
#   loop takes the wind-down path every time: it closes the worker and asks
#   it to stop every run.
# =============================================================================

from clock import Clock
from js_types.accel_vocab import same_optional

from .backoff import Jitter
from .session import Drain, Session
from .transport import Transport
from .verdict import Fatal


struct Wake(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How a wait ended: the time passed, or the process was asked to stop."""

    var _v: UInt8

    comptime Elapsed = Wake(_v=0)
    """The time passed."""
    comptime Stop = Wake(_v=1)
    """The process was asked to stop (SIGTERM or SIGINT)."""

    def __init__(out self, *, _v: UInt8):
        """The wake of the given byte."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


trait Sleeper(Movable, Deinitable):
    """Lets time pass, and tells the loop when the process is asked to stop.
    A test counts the waits and decides when to stop."""

    def sleep(mut self, ms: UInt64) -> Wake:
        """Waits `ms` milliseconds, or until a stop request arrives, whichever
        is first. A stop request that arrived earlier ends the wait at once."""
        ...


struct Exit(Copyable, Movable, Equatable, Writable):
    """How the loop ended: a stop request (the host announced that it drains),
    the server refused the host for good, or the agent cannot go on."""

    var _v: UInt8
    var fatal: Optional[Fatal]
    var why: String

    def __init__(out self, *, _v: UInt8, var fatal: Optional[Fatal], var why: String):
        """The end of the given parts."""
        self._v = _v
        self.fatal = fatal^
        self.why = why^

    @staticmethod
    def stopped() -> Exit:
        """A stop request: the host announced that it drains."""
        return Exit(_v=0, fatal=None, why=String())

    @staticmethod
    def refused(var fatal: Fatal) -> Exit:
        """The server refused the host for good."""
        return Exit(_v=1, fatal=fatal^, why=String())

    @staticmethod
    def failed(var why: String) -> Exit:
        """The agent cannot go on: its job worker is gone."""
        return Exit(_v=2, fatal=None, why=why^)

    def is_stopped(self) -> Bool:
        """Whether a stop request ended the loop."""
        return self._v == 0

    def is_fatal(self) -> Bool:
        """Whether a refusal for good ended the loop."""
        return self._v == 1

    def is_failed(self) -> Bool:
        """Whether the worker's end ended the loop."""
        return self._v == 2

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v and same_optional(self.fatal, other.fatal) and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `stopped`, the refusal's line, or the reason."""
        if self._v == 0:
            writer.write("stopped")
        elif self._v == 1:
            writer.write(self.fatal.value())
        else:
            writer.write(self.why)


struct _Beat(Movable):
    """One heartbeat of a drain: the wait it asks for, or the end it makes."""

    var after_ms: UInt64
    var exit: Optional[Exit]

    def __init__(out self, after_ms: UInt64, var exit: Optional[Exit]):
        self.after_ms = after_ms
        self.exit = exit^


def _add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, saturating."""
    return a + b if b <= UInt64.MAX - a else UInt64.MAX


def _print[T: Transport, J: Jitter, C: Clock & Copyable, W: Writer](session: Session[T, J, C], mut log: W):
    """The lines the session wants printed: its worker's and its poller's."""
    for line in session.job_lines():
        log.write("js-agent: ", line, "\n")


def drive[
    T: Transport, J: Jitter, C: Clock & Copyable, S: Sleeper, W: Writer
](mut session: Session[T, J, C], mut sleeper: S, mut log: W) -> Exit:
    """Runs `session` until the server refuses the host for good, the worker
    ends, or `sleeper` reports a stop."""
    while True:
        var step = session.tick()
        _print(session, log)
        if step.is_fatal():
            return _refused(session, step.fatal.take(), log)
        if step.is_failed():
            return Exit.failed(step.why.copy())
        if step.note:
            log.write("js-agent: ", step.note.value(), "; next in ", step.after_ms, "ms\n")
        if sleeper.sleep(step.after_ms) == Wake.Stop:
            return _stop(session, sleeper, log)


def _refused[
    T: Transport, J: Jitter, C: Clock & Copyable, W: Writer
](mut session: Session[T, J, C], var fatal: Fatal, mut log: W) -> Exit:
    """The end after a refusal for good: the worker takes no new job and is
    asked to stop every run."""
    if session.drain_plan():
        session.begin_drain()
        session.stop_jobs()
    _print(session, log)
    return Exit.refused(fatal^)


def _stop[
    T: Transport, J: Jitter, C: Clock & Copyable, S: Sleeper, W: Writer
](mut session: Session[T, J, C], mut sleeper: S, mut log: W) -> Exit:
    """The end after a stop request."""
    var plan = session.drain_plan()
    if plan:
        return _drain_jobs(session, plan.value(), sleeper, log)
    var note = session.drain()
    if note:
        log.write("js-agent: ", note.value(), "\n")
    return Exit.stopped()


def _drain_jobs[
    T: Transport, J: Jitter, C: Clock & Copyable, S: Sleeper, W: Writer
](mut session: Session[T, J, C], plan: Drain, mut sleeper: S, mut log: W) -> Exit:
    """The drain of a session with jobs (see the header)."""
    session.begin_drain()
    var end = _add(plan.wait_ms, plan.settle_ms)
    var waited: UInt64 = 0
    while True:
        # What this heartbeat lists is what the server then believes: the
        # drain is done when a heartbeat that listed nothing has been sent.
        var idle = not session.drain_left()
        var beat = _beat(session, log)
        if beat.exit:
            return beat.exit.take()
        waited = _add(waited, beat.after_ms)
        if idle or waited >= end:
            return _leave(session, log)
        if waited >= plan.wait_ms:
            session.stop_jobs()
        if sleeper.sleep(beat.after_ms) == Wake.Stop:
            return _leave(session, log)


def _beat[T: Transport, J: Jitter, C: Clock & Copyable, W: Writer](mut session: Session[T, J, C], mut log: W) -> _Beat:
    """One heartbeat of a drain, and the lines it makes."""
    var step = session.tick()
    _print(session, log)
    if step.is_fatal():
        return _Beat(0, _refused(session, step.fatal.take(), log))
    if step.is_failed():
        return _Beat(0, Exit.failed(step.why.copy()))
    if step.note:
        log.write("js-agent: ", step.note.value(), "\n")
    return _Beat(step.after_ms, None)


def _leave[T: Transport, J: Jitter, C: Clock & Copyable, W: Writer](session: Session[T, J, C], mut log: W) -> Exit:
    """The end of a drain, with a line when something is left."""
    if session.drain_left():
        log.write("js-agent: draining: a run or a result is left; the next start adopts what still exists\n")
    elif session.jobs_left():
        log.write(
            "js-agent: draining: only the runs whose checks found the taint are left; they leave with the taint,"
            " which the next start reads from the marker again\n"
        )
    return Exit.stopped()
