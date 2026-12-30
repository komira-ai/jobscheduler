# =============================================================================
# callbacks.mojo: the delivery of jobs' completion callbacks (step J31 of
# docs/design/mojo-jobscheduler.md; sections 5.3 to 5.5 of
# docs/design/job-retry-and-completion-callback.md).
#
# The port of crates/js-lease-server/src/callbacks.rs: `THREADS` threads per
# server, off the tick's path, each trying one due callback at a time.
#
#   * One try (`pass_with`, which `Delivery.pass_once` makes): claim one due
#     callback from the store at its clock (`JobStore.claim_callbacks`, which
#     holds it for this server for 30 s and expires one past its deadline
#     instead), check its URL, send it, and record the answer at the store's
#     clock (`JobStore.answer_callback`): delivered, abandoned, or due again
#     after a doubling wait. The `webhook-timestamp` is the claim's instant, in
#     seconds. A claim that lapsed before its answer (another server took the
#     row) records nothing: the other try counts. A store that fails records
#     nothing either, and the row is tried again when its claim lapses. A URL
#     this build refuses is never sent: the try fails.
#   * The threads (`Deliverers`): each tries again at once after a try that
#     claimed, and otherwise waits `IDLE_NS` on the clock it was given for the
#     next due callback. A stop ends each after its try in flight, which takes
#     at most `SEND_LIMIT_NS` past its lookup. They run whether or not the job service takes
#     callbacks, so a server of this release delivers the callback of a job
#     another server took.
#   * Where a call may go (`AddressRule`): the rule of section 5.3, with the
#     cluster's own addresses denied besides: this server's listen addresses
#     and its store hosts' (`store_addresses`).
#
# What differs from Rust: the send is the `CallbackSend` trait, whose
# production form is `SenderSend` over js_callback's `Sender`; the metrics
# recorder is `CallbackCounts`; nothing is logged yet; the cluster's addresses
# are given to `start_callbacks` and not read from the agent registry (a later
# step), which also makes the peer address of each host's heartbeat a later
# step's. The threads are komira `NamedThread`s named `js-callbacks`, with an
# idle `Condvar` of their own each, so a stop or a wake reaches every one.
# =============================================================================

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from clock import Clock, MonotonicClock
from http_client import TlsTrust
from js_callback import (
    AddressRule,
    CallbackUrl,
    IpAddr,
    KernelTcpSource,
    Resolve,
    ResolveError,
    Sender,
    SystemResolver,
    TcpSource,
    check_url,
)
from js_jobs.callback import CallbackClaim
from js_jobs.ids import IdSource, InstanceId
from js_jobs.store.job_store import JobStore
from js_state import Store, StoreTime
from js_types import CallbackAnswer, FailureClass
from std.memory import ArcPointer, OwnedPointer
from sync import Condvar, SpinMutex

comptime THREADS: Int = 8
"""How many delivery threads a server runs (fixed in code, not a setting)."""

comptime SEND_LIMIT_NS: UInt64 = 10_000_000_000
"""The longest the request and TLS handshake of one try may take, in
nanoseconds. The lookup before it is bounded only by the system resolver's
own limits (js_callback's `SystemResolver`)."""

comptime IDLE_NS: UInt64 = 1_000_000_000
"""How long a thread whose last pass found nothing waits before it looks
again, in nanoseconds."""

comptime THREAD_NAME = "js-callbacks"
"""The name the delivery threads run under."""

comptime _NS_PER_SEC: UInt64 = 1_000_000_000


trait CallbackSend(Copyable, Movable, Deinitable):
    """What tries one callback: the production form is `SenderSend`, a test's
    is a fake. A thread makes its tries through its own copy."""

    def send(
        mut self, url: CallbackUrl, claim: CallbackClaim, timestamp: UInt64
    ) -> CallbackAnswer:
        """Tries `claim` once at `url` (the claim's URL, checked), with
        `timestamp`, the claim's instant in seconds, as its
        `webhook-timestamp`, and says what the answer means."""
        ...


struct SystemLookup(Resolve, Copyable, Movable):
    """The system's resolver (`SystemResolver`), which a copy makes anew: it
    holds nothing."""

    def __init__(out self):
        """The system's resolver."""
        pass

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[IpAddr]:
        """The addresses the system gives `host`, as `SystemResolver` gives
        them."""
        var system = SystemResolver()
        return system.resolve(host, within_ns)


struct KernelDial(TcpSource, Copyable, Movable):
    """The kernel's TCP dial (`KernelTcpSource`), which a copy makes anew: it
    holds nothing."""

    comptime Tcp = KernelTcpSource.Tcp

    def __init__(out self):
        """The kernel's TCP dial."""
        pass

    def make(mut self) raises -> Self.Tcp:
        """A kernel TCP connector."""
        var source = KernelTcpSource()
        return source.make()


struct SenderSend[R: Resolve & Copyable, S: TcpSource & Copyable](CallbackSend):
    """The production send: one `Sender` try of js_callback for each call (no
    proxy, no redirect, no body read, a time limit on the request), made from copies of what
    this send holds, so a copy of this send is a sender of its own."""

    var _limit_ns: UInt64
    var _rule: AddressRule
    var _resolver: Self.R
    var _trust: ArcPointer[TlsTrust]
    var _source: Self.S

    def __init__(
        out self,
        limit_ns: UInt64,
        var rule: AddressRule,
        var resolver: Self.R,
        var trust: TlsTrust,
        var source: Self.S,
    ):
        """A send whose tries each take at most `limit_ns` nanoseconds, that
        connects only where `rule` admits (a copy of it shares its cluster
        addresses), asks `resolver` for a name's addresses, trusts what
        chains to `trust` and dials through `source`."""
        self._limit_ns = limit_ns
        self._rule = rule^
        self._resolver = resolver^
        self._trust = ArcPointer[TlsTrust](trust^)
        self._source = source^

    def __init__(out self, *, copy: Self):
        """A send of its own that tries as this one does and shares its rule's
        cluster addresses."""
        self._limit_ns = copy._limit_ns
        self._rule = copy._rule.copy()
        self._resolver = copy._resolver.copy()
        self._trust = copy._trust
        self._source = copy._source.copy()

    def send(
        mut self, url: CallbackUrl, claim: CallbackClaim, timestamp: UInt64
    ) -> CallbackAnswer:
        """One try of `claim` at `url`: the POST with the claim's key and
        `webhook-id` and `timestamp`."""
        var sender = Sender[Self.R, Self.S](
            self._limit_ns,
            self._rule.copy(),
            self._resolver.copy(),
            self._trust[].copy(),
            self._source.copy(),
        )
        return sender.send(url, claim.key, claim.webhook_id, timestamp)


comptime SystemSend = SenderSend[SystemLookup, KernelDial]
"""The send a server tries callbacks with."""


def system_sender(var rule: AddressRule) raises -> SystemSend:
    """The send a server tries callbacks with: `SEND_LIMIT_NS`, `rule`, the
    system's resolver, the bundled roots and the kernel's TCP dial. Raises
    when the bundled roots cannot be read."""
    return SystemSend(
        SEND_LIMIT_NS,
        rule^,
        SystemLookup(),
        TlsTrust.bundled(),
        KernelDial(),
    )


struct _Tally(Movable):
    """The answers counted, under the lock."""

    var mutex: SpinMutex
    var delivered: UInt64
    var abandoned: UInt64
    var failed: UInt64
    var refused: UInt64

    def __init__(out self):
        self.mutex = SpinMutex()
        self.delivered = 0
        self.abandoned = 0
        self.failed = 0
        self.refused = 0


struct CallbackCounts(Copyable, Movable):
    """How many answers were recorded, by result: a copy is a handle on the
    same counts, which the threads add to and a reader reads (the port of
    `js_callback_deliveries_total{result}`). An answer that was not recorded is
    not counted."""

    var _tally: ArcPointer[_Tally]

    def __init__(out self):
        """Counts of nothing yet."""
        self._tally = ArcPointer[_Tally](_Tally())

    def __init__(out self, *, copy: Self):
        """A handle on the same counts."""
        self._tally = copy._tally

    def record(self, answer: CallbackAnswer):
        """Counts one recorded `answer` under its result; a refused address is
        counted apart from the other failures."""
        ref tally = self._tally[]
        tally.mutex.lock()
        if answer.is_delivered():
            tally.delivered += 1
        elif answer.is_abandoned():
            tally.abandoned += 1
        elif answer.value == FailureClass.RefusedAddress:
            tally.refused += 1
        else:
            tally.failed += 1
        tally.mutex.unlock()

    def delivered(self) -> UInt64:
        """The answers recorded as delivered."""
        return self._read(0)

    def abandoned(self) -> UInt64:
        """The answers recorded as abandoned."""
        return self._read(1)

    def failed(self) -> UInt64:
        """The answers recorded as failed, a refused address apart."""
        return self._read(2)

    def refused_address(self) -> UInt64:
        """The answers recorded as a refused address."""
        return self._read(3)

    def _read(self, which: Int) -> UInt64:
        ref tally = self._tally[]
        tally.mutex.lock()
        var count = tally.delivered
        if which == 1:
            count = tally.abandoned
        elif which == 2:
            count = tally.failed
        elif which == 3:
            count = tally.refused
        tally.mutex.unlock()
        return count


def pass_with[
    S: Store, I: IdSource, Snd: CallbackSend
](
    jobs: JobStore[S, I],
    counts: CallbackCounts,
    by: InstanceId,
    mut send: Snd,
) -> Bool:
    """One try of one due callback, when one is due: the claim at the job
    tables' clock as `by`, the check of its URL, `send` (handed the checked
    URL, the claim and the `webhook-timestamp`, the claim's instant in
    seconds), and the recording and the counting of its answer. Whether it
    claimed one. A store that cannot be read claims none."""
    var now = StoreTime.ZERO
    var claims = List[CallbackClaim]()
    try:
        now = jobs.now()
        claims = jobs.claim_callbacks(by, now, 1)
    except _:
        return False
    if len(claims) == 0:
        return False
    var claim = claims.pop(0)
    # A URL this build's submit would refuse (a later build's, or a row
    # written past it) is never sent: the try fails, and is made again until
    # its deadline.
    var answer = CallbackAnswer.Failed(FailureClass.Failed)
    try:
        var url = check_url(claim.url)
        answer = send.send(url, claim, now.ns // _NS_PER_SEC)
    except _:
        pass
    # A claim that lapsed (`Stale`) or a store that fails records and counts
    # nothing; the row is tried again when its claim lapses.
    try:
        jobs.answer_callback(claim, answer, jobs.now())
        counts.record(answer)
    except _:
        pass
    return True


struct Delivery[S: Store, I: IdSource, Snd: CallbackSend](Movable):
    """What one delivery thread tries callbacks with: the job tables, the
    send, the name this server claims callbacks by, and the counts of the
    answers."""

    var _jobs: ArcPointer[JobStore[Self.S, Self.I]]
    var _sender: Self.Snd
    var _by: InstanceId
    var _counts: CallbackCounts

    def __init__(
        out self,
        var jobs: ArcPointer[JobStore[Self.S, Self.I]],
        var sender: Self.Snd,
        var by: InstanceId,
    ):
        """Delivery from `jobs`, sending with `sender` and claiming as `by`,
        its answers counted in counts of its own."""
        self._jobs = jobs^
        self._sender = sender^
        self._by = by^
        self._counts = CallbackCounts()

    def sharing(var self, counts: CallbackCounts) -> Self:
        """This delivery counting its answers in `counts`."""
        self._counts = counts.copy()
        return self^

    def pass_once(mut self) -> Bool:
        """One try of one due callback, when one is due (`pass_with`); whether
        it claimed one."""
        return pass_with(self._jobs[], self._counts, self._by, self._sender)

    def counts(self) -> CallbackCounts:
        """The counts of this delivery's answers."""
        return self._counts.copy()


struct _Gate(Movable):
    """What the threads wait on between passes: whether they are to stop, how
    many passes they have made, the signal that says a pass was made, and the
    idle wait of each thread."""

    var mutex: SpinMutex
    var stop: Bool
    var passes: UInt64
    var progress: Condvar
    var idle: List[ArcPointer[Condvar]]

    def __init__(out self, threads: Int):
        self.mutex = SpinMutex()
        self.stop = False
        self.passes = 0
        self.progress = Condvar()
        self.idle = List[ArcPointer[Condvar]]()
        for _ in range(threads):
            self.idle.append(ArcPointer[Condvar](Condvar()))


# The gate's fields are read and written from several threads, under its mutex.
# These functions reach them through a reference taken from the shared pointer,
# and not through a `mut self` parameter, whose exclusivity the compiler may
# rely on to move a store past the calls that wake a thread.
def _count_pass(gate: ArcPointer[_Gate]):
    ref shared = gate[]
    shared.mutex.lock()
    shared.passes += 1
    shared.mutex.unlock()
    shared.progress.notify()


def _stopped(gate: ArcPointer[_Gate]) -> Bool:
    ref shared = gate[]
    shared.mutex.lock()
    var stop = shared.stop
    shared.mutex.unlock()
    return stop


def _made(gate: ArcPointer[_Gate]) -> UInt64:
    ref shared = gate[]
    shared.mutex.lock()
    var passes = shared.passes
    shared.mutex.unlock()
    return passes


def _wake(gate: ArcPointer[_Gate]):
    ref shared = gate[]
    for ref one in shared.idle:
        one[].notify()


def _request_stop(gate: ArcPointer[_Gate]):
    ref shared = gate[]
    shared.mutex.lock()
    shared.stop = True
    shared.mutex.unlock()
    _wake(gate)


struct _Body[
    S: Store, I: IdSource, Snd: CallbackSend, C: Clock & Copyable
](ThreadBody):
    """What one delivery thread runs."""

    var delivery: Delivery[Self.S, Self.I, Self.Snd]
    var gate: ArcPointer[_Gate]
    var clock: Self.C
    var idle_ns: UInt64
    var index: Int

    def __init__(
        out self,
        var delivery: Delivery[Self.S, Self.I, Self.Snd],
        var gate: ArcPointer[_Gate],
        var clock: Self.C,
        idle_ns: UInt64,
        index: Int,
    ):
        self.delivery = delivery^
        self.gate = gate^
        self.clock = clock^
        self.idle_ns = idle_ns
        self.index = index

    def run(mut self) raises:
        """Passes, again at once after one that claimed and otherwise after
        the idle time (or a wake), until the stop. The idle deadline is read
        before the pass is counted, so whoever sees the count and moves the
        clock moves it past the deadline."""
        while True:
            var busy = self.delivery.pass_once()
            var deadline = UInt64(0)
            if not busy:
                deadline = self.clock.now_ns() + self.idle_ns
            _count_pass(self.gate)
            if _stopped(self.gate):
                break
            # A deadline of 0 takes a wake that came meanwhile and waits no
            # more.
            _ = self.gate[].idle[self.index][].wait_until(self.clock, deadline)
            if _stopped(self.gate):
                break


struct Deliverers[
    S: Store, I: IdSource, Snd: CallbackSend, C: Clock & Copyable
](Movable):
    """The delivery threads of a server: `threads` OS threads named
    `js-callbacks`, because a delivery makes blocking HTTP and store calls,
    which a runtime's worker tasks never do. A value dropped without its stop
    ends its threads after their tries in flight and waits for none."""

    var _gate: ArcPointer[_Gate]
    var _threads: List[OwnedPointer[NamedThread[_Body[Self.S, Self.I, Self.Snd, Self.C]]]]
    var _counts: CallbackCounts

    def __init__(out self, var gate: ArcPointer[_Gate], var counts: CallbackCounts):
        self._gate = gate^
        self._threads = List[OwnedPointer[NamedThread[_Body[Self.S, Self.I, Self.Snd, Self.C]]]]()
        self._counts = counts^

    def __del__(deinit self):
        """Ends the threads after their tries in flight; waits for none."""
        _request_stop(self._gate)

    @staticmethod
    def start(
        jobs: ArcPointer[JobStore[Self.S, Self.I]],
        sender: Self.Snd,
        by: InstanceId,
        threads: Int,
        idle_ns: UInt64,
        clock: Self.C,
    ) raises -> Self:
        """Starts `threads` threads that each try callbacks from `jobs`
        (`pass_with`) as `by`, through a copy of `sender` and reading
        `clock`, waiting `idle_ns` of it after a pass that found nothing due.
        They share one count of answers. Raises when a thread cannot be
        started; the ones started end."""
        var counts = CallbackCounts()
        var gate = ArcPointer[_Gate](_Gate(threads))
        var made = Self(gate.copy(), counts.copy())
        for index in range(threads):
            var delivery = Delivery[Self.S, Self.I, Self.Snd](
                jobs.copy(), sender.copy(), by.copy()
            ).sharing(counts)
            var body = _Body[Self.S, Self.I, Self.Snd, Self.C](
                delivery^, gate.copy(), clock.copy(), idle_ns, index
            )
            made._threads.append(
                OwnedPointer(
                    NamedThread[_Body[Self.S, Self.I, Self.Snd, Self.C]](
                        String(THREAD_NAME), body^
                    )
                )
            )
        return made^

    def thread_count(self) -> Int:
        """How many threads were started."""
        return len(self._threads)

    def name(self) -> String:
        """The name the threads run under."""
        return String(THREAD_NAME)

    def passes(self) -> UInt64:
        """How many passes the threads have made, in all."""
        return _made(self._gate)

    def wait_passes(self, passes: Int):
        """Waits until the threads have made `passes` passes in all. It waits
        for the passes themselves, not for a time, and has one waiter."""
        while _made(self._gate) < UInt64(passes):
            _ = self._gate[].progress.wait_until(MonotonicClock(), UInt64.MAX)

    def wake(self):
        """Ends the idle wait of a waiting thread; a thread not waiting takes
        the wake at its next wait."""
        _wake(self._gate)

    def counts(self) -> CallbackCounts:
        """The counts of the answers the threads recorded."""
        return self._counts.copy()

    def request_stop(self):
        """Ends each thread after its try in flight; joins nothing."""
        _request_stop(self._gate)

    def stop(var self) -> UInt64:
        """Stops the threads, waits for each to end its try in flight, and
        gives the passes made in all."""
        _request_stop(self._gate)
        for index in range(len(self._threads)):
            try:
                _ = self._threads[index][].join()
            except _:
                # A thread that failed has nothing left to stop.
                pass
        return _made(self._gate)


def store_addresses[
    R: Resolve
](hosts: List[String], mut resolver: R) -> List[IpAddr]:
    """The addresses of the store's hosts `hosts` (as its URL names them),
    each of which is one of the cluster's own: an address as written, a name
    as `resolver` resolves it, passed `SEND_LIMIT_NS`. A name that does not
    resolve adds nothing. The system resolver answers IPv4 only, so a store
    host's IPv6 addresses are not among them; komira dials IPv4 only, so no
    callback reaches an IPv6 address either."""
    var found = List[IpAddr]()
    for ref host in hosts:
        var literal = IpAddr.parse(host)
        if literal:
            found.append(literal.value().copy())
            continue
        try:
            for ref one in resolver.resolve(host, SEND_LIMIT_NS):
                found.append(one.copy())
        except _:
            pass
    return found^


def start_callbacks[
    R: Resolve,
    S: Store,
    I: IdSource,
    Snd: CallbackSend,
    C: Clock & Copyable,
](
    rule: AddressRule,
    listening: List[IpAddr],
    store_hosts: Optional[List[String]],
    mut resolver: R,
    var jobs: Optional[ArcPointer[JobStore[S, I]]],
    sender: Snd,
    claimer: String,
    clock: C,
) raises -> Optional[Deliverers[S, I, Snd, C]]:
    """What a server's start does for its callbacks: makes the cluster's own
    addresses known to `rule` (where it listens, `listening`, and the
    addresses of its store's hosts `store_hosts`, resolved by `resolver`),
    and, when it holds the job tables `jobs`, starts `THREADS` delivery
    threads claiming as `claimer`, sending through `sender` and idling on
    `clock`. Raises when a thread cannot be started."""
    var hosts = List[String]()
    if store_hosts:
        hosts = store_hosts.value().copy()
    for ref one in listening:
        rule.add_cluster_address(one)
    for ref one in store_addresses(hosts, resolver):
        rule.add_cluster_address(one)
    if not jobs:
        return None
    return Optional[Deliverers[S, I, Snd, C]](
        Deliverers[S, I, Snd, C].start(
            jobs.value(), sender, InstanceId(claimer), THREADS, IDLE_NS, clock
        )
    )
