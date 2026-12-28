# =============================================================================
# session.mojo: the session with the server: say hello, heartbeat, say hello
# again when the server lost the session.
#
# The port of crates/js-agent/src/session.rs and session/beat.rs. `Session`
# is a state machine over a `Transport`. It does one exchange per `tick` and
# answers with a `Step`: how long to wait before the next tick, or that the
# server's answer ends the agent. It never sleeps; the loop around it
# (drive.mojo) owns time and a test owns the loop.
#
# The states. Unregistered sends a hello. A welcome makes the session
# registered with the epoch, the heartbeat interval and the session secret the
# server chose. Registered sends a heartbeat that names the epoch and carries
# the secret, once per interval; after a reply that says `beat_now` it sends
# the next one at once. Every heartbeat carries `seq`, raised for every one (a
# retry included) and started again at 1 after each welcome.
#
# What an answer does (verdict.mojo says which is which):
# - 200: the work went through. A welcome or a reply that does not decode or
#   validate is a failed exchange, not trusted.
# - Fatal: the session ends with the status and the server's code (`Fatal`).
# - 409 to a heartbeat, and 403 `session-mismatch`: the server no longer holds
#   the session. The agent says hello again at once, but only when its last
#   heartbeat was accepted; a heartbeat refused straight after a hello backs
#   off like any failure.
# - Everything else (403 `pool-full`, 409 to a hello, 408, 429, 5xx, every 4xx
#   that is not fatal, a server that cannot be reached): wait (`Backoff`: at
#   least the `Retry-After` the server gave, up to its bound) and send the same
#   message again.
#
# The run of failures ends with an accepted heartbeat and with a welcome,
# except a welcome after a session lost before one heartbeat of it was
# accepted: that run goes on.
#
# The session secret goes into the body of every heartbeat and, through the
# dispatch `Cell`, of every poll, and into nothing else.
#
# Jobs. A session given a worker (`set_jobs`) carries what it publishes: every
# heartbeat carries the worker's `Snapshot` (the jobs with their results, the
# retired job ids, the taint, and `tainted`); the heartbeat's `held` and
# `results` lists are always empty. Every accepted reply that says anything is
# handed to the worker without waiting; one it has no room for is dropped and
# noted (`Note.busy`): the server sends it again, and the next heartbeat waits
# a backoff of its own (up to `BUSY_CAP_MS`, never past the interval). A
# `taint_ack` counts only when the heartbeat it answers carried the taint.
# Every answer to a hello or a heartbeat whose body is a JSON object is
# contact for the silence bound, whatever its status, stamped on the
# worker's `Contact` before it is read. A worker that has ended ends the
# session (`Step.failed`), and so does one found gone by a delivery. Without a
# worker the session carries nothing and counts the commands it ignores.
#
# A session given the dispatch `Cell` (`set_dispatch`) tells it every welcome
# and closes it at a drain.
#
# Differences from Rust, each part of a later step: the session does not
# follow a whole-node lease (Rust's session without a `Quiesce` host does
# not either); it sends no free disk, swap facts, providers down, load or
# log-grant state, and tells no health route (their gauges and the health
# route are ported with their own steps); the job bound of the welcome's
# silence limit, the stall check of the worker and the bell that ends a wait
# early come with the lifecycle parts they read.
# =============================================================================

from clock import Clock

from js_wire import Heartbeat, HeartbeatReply, Hello, Phase, ValidationError, Welcome
from js_wire.refusal import INVALID_REPLY, INVALID_WELCOME

from .backoff import Backoff, Jitter
from .contact import Contact
from .dispatch import Cell
from .transport import Answer, Transport
from .verdict import Fatal, Note, Reason, Verdict, code_of, field_of, reason_of, supported_of, verdict
from .worker import Handoff, Snapshot, WorkerHandle


comptime HELLO_PATH: StaticString = "/v1/agent/hello"
"""The route of the hello."""
comptime HEARTBEAT_PATH: StaticString = "/v1/agent/heartbeat"
"""The route of the heartbeat."""
comptime BUSY_CAP_MS: UInt64 = 60_000
"""The cap of the wait while the worker is full, which the heartbeat interval
bounds too."""
comptime WORKER_ENDED: StaticString = "the job worker stopped: the agent cannot supervise its jobs"
"""What the agent says when its job worker has ended."""


struct _Live(Copyable, Movable):
    """A session the server granted."""

    var epoch: UInt64
    var secret: String
    var interval_ms: UInt64

    def __init__(out self, epoch: UInt64, var secret: String, interval_ms: UInt64):
        self.epoch = epoch
        self.secret = secret^
        self.interval_ms = interval_ms


@fieldwise_init
struct Drain(ImplicitlyCopyable, Copyable, Movable):
    """How a drain treats the jobs that are running."""

    # How long the jobs may go on before they are stopped, in milliseconds.
    var wait_ms: UInt64
    # How long after the stop the agent goes on heartbeating, so the results
    # of the stopped jobs reach the server.
    var settle_ms: UInt64


struct Step(Copyable, Movable):
    """What one `tick` decided: wait `after_ms` (with a note worth a log line),
    the server refused the host for good (`fatal`), or the agent cannot go on
    (`why`)."""

    var _v: UInt8
    var after_ms: UInt64
    var note: Optional[Note]
    var fatal: Optional[Fatal]
    var why: String

    def __init__(
        out self, *, _v: UInt8, after_ms: UInt64, var note: Optional[Note], var fatal: Optional[Fatal], var why: String
    ):
        """The step of the given parts."""
        self._v = _v
        self.after_ms = after_ms
        self.note = note^
        self.fatal = fatal^
        self.why = why^

    @staticmethod
    def wait(after_ms: UInt64, var note: Optional[Note]) -> Step:
        """Wait this long, then tick again."""
        return Step(_v=0, after_ms=after_ms, note=note^, fatal=None, why=String())

    @staticmethod
    def refused(var fatal: Fatal) -> Step:
        """The agent ends: the server refused the host for good."""
        return Step(_v=1, after_ms=0, note=None, fatal=fatal^, why=String())

    @staticmethod
    def failed(var why: String) -> Step:
        """The agent ends: the job worker is gone."""
        return Step(_v=2, after_ms=0, note=None, fatal=None, why=why^)

    def is_wait(self) -> Bool:
        """Whether the loop waits and ticks again."""
        return self._v == 0

    def is_fatal(self) -> Bool:
        """Whether the server refused the host for good."""
        return self._v == 1

    def is_failed(self) -> Bool:
        """Whether the agent cannot go on."""
        return self._v == 2


def _says_nothing(reply: HeartbeatReply) -> Bool:
    """Whether a reply (with `beat_now` and `host_taint` cleared) equals the
    empty reply."""
    return (
        len(reply.commands) == 0
        and len(reply.result_acks) == 0
        and not reply.taint_ack
        and not reply.taint_cleared_ack
        and not reply.host_taint
        and not reply.exclusive
        and len(reply.job_acks) == 0
        and len(reply.retired_acks) == 0
        and len(reply.unknown_jobs) == 0
        and not reply.log_grant
        and not reply.beat_now
    )


def drain_waits(snapshot: Snapshot) -> Bool:
    """Whether a drain waits on what `snapshot` holds: a job that is not
    blocked (`Snapshot.blocked`), a job's result or a retired job id the
    server has not acknowledged. A blocked job's container and scratch are
    gone and it leaves only when the taint clears, which no wait of the drain
    brings about: a tainted agent that holds nothing else leaves at once."""
    if len(snapshot.retired) > 0:
        return True
    for job in snapshot.jobs:
        if job.result or not _listed(snapshot.blocked, job.job_id):
            return True
    return False


def _listed(ids: List[String], id: String) -> Bool:
    for listed in ids:
        if listed == id:
            return True
    return False


struct Session[T: Transport, J: Jitter, C: Clock & Copyable](Movable):
    """The agent's side of one host's session."""

    var _transport: Self.T
    var _jitter: Self.J
    var _clock: Self.C
    var _hello: Hello
    var _live: Optional[_Live]
    var _phase: Phase
    var _backoff: Backoff
    var _busy: Backoff
    var _proven: Bool
    var _lost_young: Bool
    var _jobs: Optional[WorkerHandle]
    var _drain: Drain
    var _contact: Contact
    var _carried: Bool
    var _worker_gone: Bool
    var _seq: UInt64
    var _dispatch: Optional[Cell]

    def __init__(out self, var hello: Hello, var transport: Self.T, var jitter: Self.J, clock: Self.C):
        """A session that has not said hello. The hello is checked before every
        send, and a hello that breaks a rule of the wire is never sent: the
        tick reports it as an unusable message and retries. `clock` stamps the
        contact of a session given a worker."""
        self._phase = hello.phase
        self._hello = hello^
        self._transport = transport^
        self._jitter = jitter^
        self._clock = clock.copy()
        self._live = None
        self._backoff = Backoff()
        self._busy = Backoff.up_to(BUSY_CAP_MS)
        self._proven = False
        self._lost_young = False
        self._jobs = None
        self._drain = Drain(0, 0)
        self._contact = Contact()
        self._carried = False
        self._worker_gone = False
        self._seq = 0
        self._dispatch = None

    def set_agent_process(mut self, var id: Optional[String]):
        """Says hello as agent process `id` in every hello it sends, or names
        no process when `id` is none."""
        self._hello.agent_process = id^

    def set_jobs(mut self, var worker: WorkerHandle, drain: Drain, var contact: Contact):
        """Carries the jobs of `worker`, with `drain` saying how a drain treats
        them, and stamps the server's contact on `contact` (the one the
        worker's lifecycle reads its silence from)."""
        self._jobs = worker^
        self._drain = drain
        self._contact = contact^

    def set_dispatch(mut self, var cell: Cell):
        """Tells `cell` the route of each welcome and closes it at a drain."""
        self._dispatch = cell^

    def tick(mut self) -> Step:
        """Does one exchange: a hello when there is no session, a heartbeat
        when there is."""
        if self._worker_gone or (self._jobs and self._jobs.value().ended()):
            return Step.failed(String(WORKER_ENDED))
        if not self._live:
            return self._hello_step()
        var live = self._live.take()
        return self._beat_step(live^)

    def drain(mut self) -> Optional[Note]:
        """Announces that the host is draining, once: one heartbeat with the
        phase `draining`, answered or not. Nothing is sent, and none returned,
        when there is no session. This is the whole drain of an agent with no
        jobs."""
        self._phase = Phase.Draining
        var snapshot = self._snapshot()
        if not self._live:
            return None
        var live = self._live.take()
        var body = Optional[String]()
        try:
            body = self._beat_body(live, snapshot^)
        except:
            pass
        var told = False
        if body:
            try:
                told = self._transport.post(String(HEARTBEAT_PATH), body.value()).status == 200
            except:
                pass
        return Note.draining(told)

    def begin_drain(mut self):
        """Starts a drain with jobs: the phase is `draining` in every heartbeat
        and in a hello that may follow, the worker takes no new job, and the
        dispatch cell is closed."""
        self._phase = Phase.Draining
        self._hello.phase = Phase.Draining
        if self._jobs:
            _ = self._jobs.value().close()
        if self._dispatch:
            self._dispatch.value().close()

    def drain_plan(self) -> Optional[Drain]:
        """How the drain treats the jobs, when the session has a worker."""
        if self._jobs:
            return self._drain
        return None

    def drain_left(self) -> Bool:
        """Whether a drain still waits: the worker holds a job, a job's result
        or a retired job id the server has not acknowledged."""
        return Bool(self._jobs) and drain_waits(self._jobs.value().snapshot())

    def jobs_left(self) -> Bool:
        """Whether the worker holds or owes anything at all, blocked runs
        included."""
        return Bool(self._jobs) and not self._jobs.value().snapshot().is_empty()

    def stop_jobs(mut self):
        """Asks the worker to stop every run it holds."""
        if self._jobs:
            _ = self._jobs.value().stop_all()

    def job_lines(self) -> List[String]:
        """The lines to print since the last call: the worker's and the
        dispatch poller's."""
        var lines = List[String]()
        if self._jobs:
            lines.extend(self._jobs.value().take_lines())
        if self._dispatch:
            lines.extend(self._dispatch.value().take_lines())
        return lines^

    # ---- the exchanges ------------------------------------------------------

    def _snapshot(mut self) -> Snapshot:
        """What the worker publishes (nothing, for a session with no worker),
        noting whether the heartbeat that carries it carries the taint."""
        var snapshot = Snapshot()
        if self._jobs:
            snapshot = self._jobs.value().snapshot()
        self._carried = Bool(snapshot.taint)
        return snapshot^

    def _hello_step(mut self) -> Step:
        try:
            self._hello.validate()
        except e:
            return self._retry("hello", Reason.unusable(String(e.code)), None)
        var answer: Answer
        try:
            answer = self._transport.post(String(HELLO_PATH), self._hello.encode())
        except e:
            return self._retry("hello", Reason.unreachable(String(e)), None)
        return self._after_hello(answer)

    def _after_hello(mut self, answer: Answer) -> Step:
        self._heard_in(answer)
        var code = code_of(answer.body)
        var said = verdict(answer.status, code)
        if said != Verdict.Done:
            return self._refused("hello", said, answer, code)
        var decoded = Optional[Welcome]()
        if answer.body:
            try:
                decoded = Welcome.from_json(answer.body.value())
            except:
                pass
        if not decoded:
            return self._retry("hello", Reason.unusable(String(INVALID_WELCOME)), None)
        var welcome = decoded.take()
        try:
            welcome.validate()
        except e:
            return self._retry("hello", Reason.unusable(String(e.code)), None)
        return self._registered(welcome)

    def _registered(mut self, welcome: Welcome) -> Step:
        if self._dispatch:
            self._dispatch.value().publish(self._hello.host_id, welcome)
        self._live = _Live(welcome.epoch, welcome.session.copy(), welcome.heartbeat_interval_ms)
        self._proven = False
        self._seq = 0
        if not self._lost_young:
            self._backoff.reset()
        var interval = welcome.heartbeat_interval_ms
        return Step.wait(interval, Note.registered(welcome.epoch, interval))

    def _beat_body(mut self, live: _Live, var snapshot: Snapshot) raises ValidationError -> String:
        """The JSON of the next heartbeat of `live`, carrying `snapshot`, once
        it passed its checks. Raises the check that failed: such a beat is
        never sent."""
        self._seq += 1
        var beat = Heartbeat(self._hello.host_id.copy(), live.epoch, live.secret.copy(), self._phase)
        beat.taint = snapshot.taint.copy()
        if self._jobs:
            beat.tainted = snapshot.tainted
        beat.jobs = snapshot.jobs.copy()
        beat.retired_jobs = snapshot.retired.copy()
        beat.seq = self._seq
        beat.validate()
        return beat.encode()

    def _beat_step(mut self, var live: _Live) -> Step:
        var snapshot = self._snapshot()
        var body: String
        try:
            body = self._beat_body(live, snapshot^)
        except e:
            self._live = live^
            return self._retry("heartbeat", Reason.unusable(String(e.code)), None)
        var answer: Answer
        try:
            answer = self._transport.post(String(HEARTBEAT_PATH), body)
        except e:
            self._live = live^
            return self._retry("heartbeat", Reason.unreachable(String(e)), None)
        return self._after_beat(live^, answer)

    def _after_beat(mut self, var live: _Live, answer: Answer) -> Step:
        self._heard_in(answer)
        var code = code_of(answer.body)
        var said = verdict(answer.status, code)
        var interval = live.interval_ms
        if said != Verdict.Conflict:
            self._live = live^
        if said == Verdict.Done:
            return self._beat_done(answer, interval)
        if said == Verdict.Conflict:
            return self._rehello(code^)
        return self._refused("heartbeat", said, answer, code)

    def _beat_done(mut self, answer: Answer, interval_ms: UInt64) -> Step:
        var decoded = Optional[HeartbeatReply]()
        if answer.body:
            try:
                decoded = HeartbeatReply.from_json(answer.body.value())
            except:
                pass
        if not decoded:
            return self._retry("heartbeat", Reason.unusable(String(INVALID_REPLY)), None)
        var reply = decoded.take()
        self._proven = True
        self._lost_young = False
        self._backoff.reset()
        var beat_now = reply.beat_now
        reply.beat_now = False
        var accepted = self._accept(reply^)
        var busy = Bool(accepted) and accepted.value().is_busy()
        if not busy:
            self._busy.reset()
        var after = interval_ms
        if busy:
            after = min(self._busy.next(self._jitter, None), interval_ms)
        elif beat_now:
            after = 0
        return Step.wait(after, accepted^)

    def _heard_in(self, answer: Answer):
        """Stamps contact when `answer` is the server's own: its body is a JSON
        object, whatever the status. A session with no worker stamps
        nothing."""
        if self._jobs and answer.body and answer.body.value().is_object():
            self._contact.heard(self._clock.now_ns() // 1_000_000)

    def _accept(mut self, var reply: HeartbeatReply) -> Optional[Note]:
        """What a decoded reply does: handed to the worker, or counted as
        ignored when there is none."""
        if not self._jobs:
            var check = reply.validate()
            var commands = len(check.commands) + len(check.refused)
            if commands > 0:
                return Note.ignored(commands)
            return None
        reply.taint_ack = reply.taint_ack and self._carried
        reply.taint_cleared_ack = False
        reply.host_taint = None
        if _says_nothing(reply):
            return None
        var handoff = self._jobs.value().try_deliver(reply^)
        if handoff == Handoff.Full:
            return Note.busy()
        if handoff == Handoff.Gone:
            self._worker_gone = True
        return None

    def _rehello(mut self, var code: String) -> Step:
        """The session is gone on the server: say hello again now when the
        heartbeat before was accepted, after a backoff when it was not."""
        var proven = self._proven
        self._proven = False
        self._lost_young = not proven
        var after: UInt64 = 0
        if not proven:
            after = self._backoff.next(self._jitter, None)
        return Step.wait(after, Note.lost(code^))

    def _refused(mut self, what: StaticString, said: Verdict, answer: Answer, code: String) -> Step:
        """An answer that is not a success and not the loss of a session."""
        if said == Verdict.Fatal:
            return Step.refused(
                Fatal(
                    String(what),
                    answer.status,
                    code.copy(),
                    supported_of(answer.body, code),
                    field_of(answer.body, code),
                    reason_of(answer.body, code),
                )
            )
        return self._retry(what, Reason.of_status(answer.status, code.copy()), answer.retry_after_ms)

    def _retry(mut self, what: StaticString, var reason: Reason, retry_after_ms: Optional[UInt64]) -> Step:
        return Step.wait(self._backoff.next(self._jitter, retry_after_ms), Note.retrying(String(what), reason^))
