# =============================================================================
# test_callbacks_start.mojo: the cluster's own addresses and the start of the
# delivery (js_server.callbacks: `store_addresses`, `start_callbacks`).
#
# Step J31 of docs/design/mojo-jobscheduler.md. The port of
# `each_store_host_is_resolved_and_one_that_is_not_is_logged` and
# `a_start_denies_the_servers_own_addresses_and_delivers_only_with_job_tables`
# of crates/js-lease-server/src/callbacks_tests.rs, with the Rust `start`
# (crates/js-lease-server/src/callbacks.rs) as a function of its inputs: the
# Rust start reads the cluster's addresses and the job tables from the agent
# registry (`Agents`), which is a later step, so `start_callbacks` takes the
# address rule, the listen addresses, the store hosts, the resolver, the job
# tables (when the server holds them), the send and the claimer's name.
# The cases:
#   * a store host given as an address is taken as written and never reaches
#     the resolver; a name is resolved, within the send limit (10 s), to every
#     address it has, in order; a name that does not resolve adds nothing and
#     does not stop the rest; no hosts add nothing;
#   * a start makes its listen addresses (an IPv4-mapped one as its IPv4
#     form) and its store hosts' addresses (a literal, and a name through the
#     resolver) the cluster's own, denied to every callback while an address
#     of neither stays admitted; with no store hosts only the listen
#     addresses are denied;
#   * a start with the job tables starts 8 delivery threads, which deliver a
#     due callback exactly once between them and stop; a start without them
#     starts none, the addresses denied all the same.
#
# Not ported, with the reason: the log line of a store host that did not
# resolve (it has no subscriber in this port yet); the `Agents` registry's
# peer addresses are the agent service's step.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_callback import (
    Address,
    AddressRule,
    CallbackUrl,
    Resolve,
    ResolveError,
)
from js_jobs.callback import (
    CallbackClaim,
    CallbackKey,
    CallbackState,
    JobCallback,
)
from js_jobs.ids import RandomIds
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs_suite import Interfere, full_spec, signing_key
from js_state import Fake, Flaw
from js_types import CallbackAnswer, JobId

from js_server.callbacks import (
    CallbackSend,
    IDLE_NS,
    SEND_LIMIT_NS,
    THREADS,
    start_callbacks,
    store_addresses,
)

comptime _SEC: UInt64 = 1_000_000_000
comptime _Store = Interfere[Fake]
comptime _Jobs = JobStore[_Store, RandomIds]


def _addr(text: String) raises -> Address:
    var parsed = Address.parse(text)
    assert_true(Bool(parsed), text)
    return parsed.take()


struct _Asked(Movable):
    """The names a resolver was asked for, and the limit of each ask."""

    var hosts: List[String]
    var withins: List[UInt64]

    def __init__(out self):
        self.hosts = List[String]()
        self.withins = List[UInt64]()


struct _Named(Resolve, Copyable, Movable):
    """A resolver of fixed answers by name; a name it does not hold does not
    resolve (the lookup timed out)."""

    var names: List[String]
    var answers: List[List[Address]]
    var asked: ArcPointer[_Asked]

    def __init__(out self):
        self.names = List[String]()
        self.answers = List[List[Address]]()
        self.asked = ArcPointer[_Asked](_Asked())

    def holding(var self, name: String, var answer: List[Address]) -> _Named:
        self.names.append(name.copy())
        self.answers.append(answer^)
        return self^

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[Address]:
        self.asked[].hosts.append(host.copy())
        self.asked[].withins.append(within_ns)
        for i in range(len(self.names)):
            if self.names[i] == host:
                return self.answers[i].copy()
        raise ResolveError.TimedOut()


struct _Delivered(CallbackSend, Copyable, Movable):
    """A send that answers delivered and counts its calls."""

    var calls: ArcPointer[List[Int]]

    def __init__(out self):
        self.calls = ArcPointer[List[Int]](List[Int]())

    def send(
        mut self, url: CallbackUrl, claim: CallbackClaim, timestamp: UInt64
    ) -> CallbackAnswer:
        self.calls[].append(1)
        return CallbackAnswer.Delivered()


def _hosts(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def test_each_store_host_is_resolved_and_one_that_is_not_adds_nothing() raises:
    """Asserts a store host given as an address is taken as written and never
    sent to the resolver, a name is resolved to every address it has (here
    an IPv4 and an IPv6 one), in the order of the hosts, within the send
    limit, and a name that does not resolve adds nothing and does not stop
    the hosts after it. Catches an address sent to the resolver, a name's
    later addresses dropped, a wrong limit and a failed lookup that stops the
    rest."""
    var answer = List[Address]()
    answer.append(_addr("10.0.0.8"))
    answer.append(_addr("fd00::8"))
    var resolver = _Named().holding("db.example", answer^)
    var found = store_addresses(
        _hosts("10.0.0.7", "gone.example", "db.example"), resolver
    )
    assert_equal(len(found), 3)
    assert_true(found[0] == _addr("10.0.0.7"))
    assert_true(found[1] == _addr("10.0.0.8"))
    assert_true(found[2] == _addr("fd00::8"))
    var asked = resolver.asked[].hosts.copy()
    assert_equal(len(asked), 2)
    assert_equal(asked[0], "gone.example")
    assert_equal(asked[1], "db.example")
    for within in resolver.asked[].withins:
        assert_equal(within, SEND_LIMIT_NS)


def test_hosts_that_give_no_address_add_nothing() raises:
    """Asserts no hosts, and a name that does not resolve alone, give no
    address; an IPv6 literal is taken as written. Catches an address invented
    for a failed lookup."""
    var resolver = _Named()
    assert_equal(len(store_addresses(List[String](), resolver)), 0)
    assert_equal(len(store_addresses(_hosts("gone.example"), resolver)), 0)
    var literal = store_addresses(_hosts("fd00::9"), resolver)
    assert_equal(len(literal), 1)
    assert_true(literal[0] == _addr("fd00::9"))
    assert_equal(len(resolver.asked[].hosts), 1)


struct _Rig(Movable):
    """The job tables on a manual clock, and the clock."""

    var clock: ManualClock
    var jobs: ArcPointer[_Jobs]

    def __init__(out self) raises:
        var clock = ManualClock()
        clock.advance_ns(1_000_000 * _SEC)
        var store = ArcPointer[_Store](
            _Store(Fake.with_flaw(clock, Flaw.NONE))
        )
        var jobs = ArcPointer[_Jobs](_Jobs.new(store.copy(), RandomIds()))
        self.clock = clock^
        self.jobs = jobs^

    def ended(self, id: String) raises -> JobId:
        """Records the job `id` with a callback and ends it by a cancel, so
        its callback is due now."""
        var spec = full_spec()
        spec.callback = Optional[JobCallback](
            JobCallback(
                url=String("https://hooks.test/x"),
                key=CallbackKey.Key(signing_key()),
                deadline_seconds=Optional[UInt32](3600),
            )
        )
        var made = self.jobs[].insert_queued(
            NewJob(
                id=Optional[JobId](JobId.parse(id)),
                spec=spec^,
                priority=0,
                client=None,
            )
        )
        var job = made.record.id.copy()
        _ = self.jobs[].request_cancel(job)
        return job^


def _admits(rule: AddressRule, text: String, expected: Bool, label: String) raises:
    assert_equal(rule.admits(_addr(text)), expected, label + ": " + text)


def test_a_start_denies_the_servers_own_addresses_and_delivers_only_with_job_tables() raises:
    """Asserts a start makes its listen addresses (an IPv4-mapped one as its
    IPv4 form) and its store hosts' addresses (a literal, and a name through
    the resolver) the cluster's own, denied to every callback while an
    address of neither stays admitted; that it starts the 8 delivery threads
    when the server holds the job tables, which then stop; and that it starts
    none without them, the addresses denied all the same. Catches a start
    that leaves the server's own or its store's address open to a callback,
    and threads started with no tables to deliver from."""
    var listening = List[Address]()
    listening.append(_addr("10.1.2.3"))
    listening.append(_addr("::ffff:10.1.2.4"))
    for tables in [True, False]:
        var rig = _Rig()
        var rule = AddressRule(List[Address]())
        var answer = List[Address]()
        answer.append(_addr("10.0.0.8"))
        var resolver = _Named().holding("db.example", answer^)
        var jobs = Optional[ArcPointer[_Jobs]]()
        if tables:
            jobs = Optional[ArcPointer[_Jobs]](rig.jobs.copy())
        var started = start_callbacks(
            rule,
            listening,
            Optional[List[String]](_hosts("10.0.0.7", "db.example")),
            resolver,
            jobs^,
            _Delivered(),
            String("server-a"),
            rig.clock.copy(),
        )
        var label = String("with tables") if tables else String("bare")
        _admits(rule, "10.1.2.3", False, label)
        _admits(rule, "10.1.2.4", False, label)
        _admits(rule, "10.0.0.7", False, label)
        _admits(rule, "10.0.0.8", False, label)
        _admits(rule, "10.1.2.5", True, label)
        assert_equal(Bool(started), tables, label)
        if tables:
            var threads = started.take()
            assert_equal(threads.thread_count(), THREADS)
            threads.wait_passes(THREADS)
            assert_equal(threads^.stop(), UInt64(THREADS))


def test_a_start_without_store_hosts_denies_only_the_listen_addresses() raises:
    """Asserts a start given no store hosts denies the listen addresses and
    nothing else, and asks the resolver for nothing. Catches a start that
    invents a store address."""
    var rig = _Rig()
    var rule = AddressRule(List[Address]())
    var listening = List[Address]()
    listening.append(_addr("10.1.2.3"))
    var resolver = _Named()
    var started = start_callbacks(
        rule,
        listening,
        Optional[List[String]](),
        resolver,
        Optional[ArcPointer[_Jobs]](),
        _Delivered(),
        String("server-a"),
        rig.clock.copy(),
    )
    assert_false(Bool(started))
    _admits(rule, "10.1.2.3", False, "listen")
    _admits(rule, "10.0.0.7", True, "no store host")
    assert_equal(len(resolver.asked[].hosts), 0)


def test_the_started_threads_deliver_a_due_callback_exactly_once() raises:
    """Asserts the 8 threads a start makes, woken by the idle time passing on
    the clock they were given, deliver one due callback exactly once between
    them: one send, the callback delivered, 17 passes in all (8 first
    passes, 8 after the clock moved, and the one that claimed passes again).
    Catches two threads claiming one callback and threads that never wake."""
    var rig = _Rig()
    var rule = AddressRule(List[Address]())
    var send = _Delivered()
    var resolver = _Named()
    var started = start_callbacks(
        rule,
        List[Address](),
        Optional[List[String]](),
        resolver,
        Optional[ArcPointer[_Jobs]](rig.jobs.copy()),
        send.copy(),
        String("server-a"),
        rig.clock.copy(),
    )
    var threads = started.take()
    threads.wait_passes(THREADS)
    var id = rig.ended("st-1")
    rig.clock.advance_ns(IDLE_NS)
    threads.wait_passes(2 * THREADS + 1)
    assert_equal(len(send.calls[]), 1)
    var found = rig.jobs[].callback_status(id)
    assert_true(found.take().state == CallbackState.Delivered)
    assert_equal(threads^.stop(), UInt64(2 * THREADS + 1))


def main() raises:
    test_each_store_host_is_resolved_and_one_that_is_not_adds_nothing()
    test_hosts_that_give_no_address_add_nothing()
    test_a_start_denies_the_servers_own_addresses_and_delivers_only_with_job_tables()
    test_a_start_without_store_hosts_denies_only_the_listen_addresses()
    test_the_started_threads_deliver_a_due_callback_exactly_once()
    print("test_callbacks_start: PASS")
