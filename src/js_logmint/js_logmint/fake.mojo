# =============================================================================
# fake.mojo: a minter and a transport for tests of code that mints.
#
# The port of crates/js-logmint/src/fake.rs, as far as it stands alone. The Rust `FakeMinter` issues credentials from
# js-logstore's fake store; that store is not ported, so the Mojo `FakeMinter` issues credentials of its own that carry
# the policy text `policy()` builds for the request's host prefix (a test of a credential's scope reads it): the n-th
# credential issued (from 1; a failed mint does not count) has the access key id `FAKEMINT<n>`, the secret
# `fake-secret-<n>`, that policy as its session token and the clock's now plus the lifetime as its expiry. It counts the
# mints per host and records each request, and a test scripts it: `fail_next` answers the next mints with an error.
#
# Not ported: `block`, `release` and `wait_for_held` (a held mint needs a detached thread, which komira has not),
# `expire_all` and `store` (they act on the fake store).
#
# `ScriptedTransport` stands for the STS: it answers what it was given, in order, and records every request it is sent.
#
# Both are handles: a copy shares what the original keeps, so a test keeps one copy and hands another to the code under
# test. A test fake keeps what it is told, in memory, for the length of the test.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from sync import SpinMutex

from ._rules import checked_expiry
from .credential import Credential, MintRequest, Minter
from .error import MintError, TransportError
from .policy import policy
from .sts import StsAnswer, StsRequest, StsTransport


struct _Step(Copyable, Movable):
    """One scripted outcome of `ScriptedTransport`: an answer, or a failure."""

    var failed: Bool
    var status: Int
    var body: List[UInt8]
    var failure: TransportError

    def __init__(out self, status: Int, var body: List[UInt8]):
        self.failed = False
        self.status = status
        self.body = body^
        self.failure = TransportError.Exchange

    def __init__(out self, failure: TransportError):
        self.failed = True
        self.status = 0
        self.body = List[UInt8]()
        self.failure = failure


struct _ScriptState(Movable):
    """What a `ScriptedTransport` and its copies share, under a lock."""

    var mutex: SpinMutex
    var steps: List[_Step]
    var next: Int
    var sent: List[StsRequest]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.steps = List[_Step]()
        self.next = 0
        self.sent = List[StsRequest]()


struct ScriptedTransport(StsTransport, Copyable, Movable):
    """A transport that answers what it was given, in the order given, and records each request it is sent. When it is
    asked for more than it was given, it raises `TransportError.Exchange`."""

    var _state: ArcPointer[_ScriptState]

    def __init__(out self):
        """A transport with nothing to answer."""
        self._state = ArcPointer[_ScriptState](_ScriptState())

    def __init__(out self, *, copy: Self):
        """A handle on the same script and record."""
        self._state = copy._state

    def push_text(self, status: Int, body: String):
        """Adds an answer of `status` with the bytes of `body`."""
        self.push_bytes(status, List[UInt8](body.as_bytes()))

    def push_bytes(self, status: Int, body: List[UInt8]):
        """Adds an answer of `status` with `body`."""
        ref state = self._state[]
        state.mutex.lock()
        state.steps.append(_Step(status, body.copy()))
        state.mutex.unlock()

    def push_failure(self, failure: TransportError):
        """Adds a failure: the call at that place in the script raises `failure`."""
        ref state = self._state[]
        state.mutex.lock()
        state.steps.append(_Step(failure))
        state.mutex.unlock()

    def sent(self) -> List[StsRequest]:
        """Every request sent so far, in order, those no answer was left for included."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.sent.copy()
        state.mutex.unlock()
        return out^

    def send(mut self, request: StsRequest) raises TransportError -> StsAnswer:
        """Records `request` and answers the next scripted answer, or raises the next scripted failure, or
        `TransportError.Exchange` when the script is spent."""
        ref state = self._state[]
        state.mutex.lock()
        state.sent.append(request.copy())
        if state.next >= len(state.steps):
            state.mutex.unlock()
            raise TransportError.Exchange
        var step = state.steps[state.next].copy()
        state.next += 1
        state.mutex.unlock()
        if step.failed:
            raise step.failure
        return StsAnswer(step.status, step.body.copy())


struct _MinterState(Movable):
    """What a `FakeMinter` and its copies share, under a lock."""

    var mutex: SpinMutex
    var hosts: List[String]
    var counts: List[Int]
    var requests: List[MintRequest]
    var failures: List[MintError]
    var next_failure: Int
    var issued: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.hosts = List[String]()
        self.counts = List[Int]()
        self.requests = List[MintRequest]()
        self.failures = List[MintError]()
        self.next_failure = 0
        self.issued = 0


struct FakeMinter[C: Clock & Copyable](Minter, Copyable, Movable):
    """The fake minter: it issues credentials that carry the session policy, counts the mints per host, records each
    request, and fails on demand."""

    var _clock: Self.C
    var _state: ArcPointer[_MinterState]

    def __init__(out self, var clock: Self.C):
        """A minter that issues at the times `clock` reads."""
        self._clock = clock^
        self._state = ArcPointer[_MinterState](_MinterState())

    def __init__(out self, *, copy: Self):
        """A handle on the same record, script and numbering."""
        self._clock = copy._clock.copy()
        self._state = copy._state

    def fail_next(self, n: Int, error: MintError):
        """Answers the next `n` mints with `error`; they issue nothing."""
        ref state = self._state[]
        state.mutex.lock()
        for _ in range(n):
            state.failures.append(error)
        state.mutex.unlock()

    def calls(self, host: String) -> Int:
        """How many mints were asked for `host`, failed ones included."""
        ref state = self._state[]
        state.mutex.lock()
        var count = 0
        for i in range(len(state.hosts)):
            if state.hosts[i] == host:
                count = state.counts[i]
        state.mutex.unlock()
        return count

    def requests(self) -> List[MintRequest]:
        """Every request asked, in order."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.requests.copy()
        state.mutex.unlock()
        return out^

    def mint(mut self, request: MintRequest) raises MintError -> Credential:
        """Records and counts `request`, then answers the next scripted failure if there is one, and otherwise issues the
        next credential. Raises a refused `MintError` when the host's prefix is longer than the layout allows."""
        ref state = self._state[]
        state.mutex.lock()
        state.requests.append(request.copy())
        var seen = False
        for i in range(len(state.hosts)):
            if state.hosts[i] == request.host:
                state.counts[i] += 1
                seen = True
        if not seen:
            state.hosts.append(request.host.copy())
            state.counts.append(1)
        var scripted = Optional[MintError]()
        if state.next_failure < len(state.failures):
            scripted = Optional[MintError](state.failures[state.next_failure])
            state.next_failure += 1
        state.mutex.unlock()
        if scripted:
            raise scripted.take()
        var text = policy(request.bucket, request.host_prefix())
        state.mutex.lock()
        state.issued += 1
        var n = state.issued
        state.mutex.unlock()
        var expires = checked_expiry(self._clock.now_ns(), request.ttl_secs)
        return Credential(
            "FAKEMINT" + String(n),
            "fake-secret-" + String(n),
            Optional[String](text^),
            expires.or_else(UInt64.MAX),
        )
