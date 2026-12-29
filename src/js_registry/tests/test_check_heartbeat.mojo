# Ported from crates/js-registry/tests/check_heartbeat.rs: every test. The
# snapshot holds the listing, the bindings and the registry's own row of each
# host (`own_host`).

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Binding, Credential, HeartbeatCheck, HostView, MIN_LOST_RETENTION_MS, OwnHost, PoolConfig, Refusal
from js_registry.ordered import OrderedMap
from js_registry.testing import Fixture, config, cred, fixture, fixture_of, heartbeat, host
from js_types import HostId, HostState
from js_types.cordon import Asker
from js_wire import (
    DEFAULT_GRACE_MS,
    ExclusiveRefusal,
    Heartbeat,
    HeldRun,
    HeldState,
    NodeLoad,
    Outcome,
    Phase,
    RefusalReason,
    RunResult,
    Taint,
)
from js_wire import refusal as wire_refusal


def report(reason: String) -> Taint:
    return Taint(reason.copy(), Optional[String](), Optional[String]("leftovers"))


def tainted_start(run: String) -> Taint:
    return Taint(String("host-tainted"), Optional[String](run.copy()), Optional[String]())


def result(run: String, outcome: Outcome, detail: String) -> RunResult:
    return RunResult(run.copy(), "1-1", outcome, None, Optional[String](detail.copy()), None)


def taint_is(taint: Optional[Taint], want: Optional[Taint]) -> Bool:
    if Bool(taint) != Bool(want):
        return False
    if not taint:
        return True
    ref a = taint.value()
    ref b = want.value()
    return a.reason == b.reason and Bool(a.run_id) == Bool(b.run_id) and Bool(a.check) == Bool(b.check) and (
        (not a.run_id) or a.run_id.value() == b.run_id.value()
    ) and ((not a.check) or a.check.value() == b.check.value())


struct Snapshot(Movable):
    var hosts: List[HostView]
    var ids: List[HostId]
    var bound: List[Binding]
    var own: List[Optional[OwnHost]]

    def __init__(out self, fx: Fixture):
        self.hosts = fx.registry.hosts()
        self.own = List[Optional[OwnHost]]()
        for listed in self.hosts:
            self.own.append(fx.registry.own_host(listed.id))
        self.ids = List[HostId]()
        self.bound = List[Binding]()
        var bindings = fx.registry.bindings()
        for id in bindings.keys():
            self.ids.append(id.copy())
            self.bound.append(bindings.get(id).value().copy())

    def same(self, other: Snapshot) -> Bool:
        if not (self.hosts == other.hosts):
            return False
        if len(self.ids) != len(other.ids) or len(self.own) != len(other.own):
            return False
        for i in range(len(self.own)):
            if Bool(self.own[i]) != Bool(other.own[i]):
                return False
            if self.own[i] and self.own[i].value() != other.own[i].value():
                return False
        for i in range(len(self.ids)):
            if self.ids[i] != other.ids[i] or self.bound[i] != other.bound[i]:
                return False
        return True


def view(fx: Fixture, name: String) raises -> HostView:
    for v in fx.registry.hosts():
        if v.id == host(name):
            return v.copy()
    raise Error("no such host")


def refusal_of_check(fx: Fixture, message: Heartbeat, credential: Credential) raises -> Refusal:
    try:
        _ = fx.registry.check_heartbeat(message, credential)
    except e:
        return e^
    raise Error("the check took the heartbeat")


# (ported)
def test_check_heartbeat_changes_nothing() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.join("b", "t")
    fx.beat("b", 1)
    fx.pass_grace()
    var message = fx.heartbeat("a", 1)
    message.phase = Phase.Draining
    message.taint = Optional[Taint](report("residue"))
    var before = Snapshot(fx)
    assert_true(view(fx, "a").state == HostState.Lost)

    var check = fx.registry.check_heartbeat(message, cred("t"))
    assert_true(check == HeartbeatCheck(host("a"), Optional[Taint](report("residue")), False))
    assert_true(Snapshot(fx).same(before))
    var stale = message.copy()
    stale.epoch = 2
    assert_true(refusal_of_check(fx, stale, cred("t")) == Refusal.StaleEpoch())
    assert_true(Snapshot(fx).same(before))

    _ = fx.registry.heartbeat(message, cred("t"))
    var after = view(fx, "a")
    assert_true(after.state == HostState.Live)
    assert_true(after.phase == Phase.Draining)
    assert_true(after.heard_since_hello)
    assert_true(taint_is(after.taint, Optional[Taint](report("residue"))))
    assert_true(view(fx, "b").state == HostState.Lost)


def check_then_beat(fx: Fixture, message: Heartbeat) raises -> Optional[Taint]:
    var check = fx.registry.check_heartbeat(message, cred("t"))
    assert_true(check.host == host("a"))
    var prior = view(fx, "a").taint.copy()
    _ = fx.registry.heartbeat(message, cred("t"))
    var shown = view(fx, "a").taint.copy()
    var bound = fx.registry.bindings().get(host("a")).value().taint()
    assert_true(taint_is(bound, shown))
    var expected = check.taint.copy()
    if not expected:
        expected = prior.copy()
    assert_true(taint_is(shown, expected))
    return check.taint.copy()


def _case(
    name: String,
    message: Heartbeat,
    expected: Optional[Taint],
) raises:
    var fx = fixture(1)
    _ = fx.join("a", "t")
    var sent = message.copy()
    sent.session = fx.session("a")
    assert_true(taint_is(check_then_beat(fx, sent), expected))


# (ported)
def test_check_heartbeat_returns_the_taint_the_beat_then_records() raises:
    var refused_start = result("r9", Outcome.FailedToStart, String(wire_refusal.HOST_TAINTED))
    _case("no report", heartbeat("a", 1), Optional[Taint]())

    var reported = heartbeat("a", 1)
    reported.taint = Optional[Taint](report("residue"))
    _case("a report", reported, Optional[Taint](report("residue")))

    var start = heartbeat("a", 1)
    start.results.append(refused_start.copy())
    _case("a start refused as host-tainted", start, Optional[Taint](tainted_start("r9")))

    var quota = heartbeat("a", 1)
    quota.results.append(result("r9", Outcome.FailedToStart, String(wire_refusal.QUOTA_UNAVAILABLE)))
    _case("a start refused for quota", quota, Optional[Taint]())

    var killed = heartbeat("a", 1)
    killed.results.append(result("r9", Outcome.Killed, String(wire_refusal.HOST_TAINTED)))
    _case("a killed run with a host-tainted detail", killed, Optional[Taint]())

    var several = heartbeat("a", 1)
    var unnamed = result("r2", Outcome.FailedToStart, "")
    unnamed.detail = Optional[String]()
    several.results.append(result("r1", Outcome.Killed, String(wire_refusal.HOST_TAINTED)))
    several.results.append(unnamed^)
    several.results.append(result("r3", Outcome.FailedToStart, String(wire_refusal.QUOTA_UNAVAILABLE)))
    several.results.append(result("r4", Outcome.FailedToStart, String(wire_refusal.HOST_TAINTED)))
    several.results.append(result("r5", Outcome.FailedToStart, String(wire_refusal.HOST_TAINTED)))
    _case("the first of several starts refused as host-tainted", several, Optional[Taint](tainted_start("r4")))

    var both = heartbeat("a", 1)
    both.taint = Optional[Taint](report("residue"))
    both.results.append(refused_start.copy())
    _case("a report and a refused start", both, Optional[Taint](report("residue")))

    var fx = fixture(1)
    _ = fx.join("a", "t")
    var first = fx.heartbeat("a", 1)
    first.taint = Optional[Taint](report("first"))
    assert_true(taint_is(check_then_beat(fx, first), Optional[Taint](report("first"))))
    var other = fx.heartbeat("a", 1)
    other.taint = Optional[Taint](report("other"))
    other.results.append(refused_start.copy())
    assert_true(taint_is(check_then_beat(fx, other), Optional[Taint]()))
    assert_true(taint_is(view(fx, "a").taint, Optional[Taint](report("first"))))


def refused_alike(fx: Fixture, message: Heartbeat, credential: Credential) raises -> Refusal:
    var before = Snapshot(fx)
    var checked = refusal_of_check(fx, message, credential)
    var beaten = fx.refused_beat(message, credential)
    assert_true(checked == beaten)
    assert_true(Snapshot(fx).same(before))
    return checked^


# (ported)
def test_check_heartbeat_refuses_what_heartbeat_refuses() raises:
    var fx = fixture_of(config(3).with_lost_retention(MIN_LOST_RETENTION_MS))
    _ = fx.join("a", "t")
    var ok = cred("t")

    var nameless = heartbeat("", 1)
    assert_true(refused_alike(fx, nameless, ok).is_bad_heartbeat_host_id())

    var broken = fx.heartbeat("a", 1)
    broken.session = "not a secret!"
    assert_true(refused_alike(fx, broken, ok).is_invalid())

    var bad_and_broken = heartbeat("", 1)
    bad_and_broken.session = "not a secret!"
    assert_true(refused_alike(fx, bad_and_broken, ok).is_bad_heartbeat_host_id())
    var unknown_and_broken = broken.copy()
    unknown_and_broken.host_id = "z"
    assert_true(refused_alike(fx, unknown_and_broken, ok).is_invalid())
    var ready_and_refused = fx.heartbeat("a", 1)
    ready_and_refused.exclusive_ready = Optional[String]("1-1")
    ready_and_refused.exclusive_refused = Optional[ExclusiveRefusal](
        ExclusiveRefusal("1-1", RefusalReason.HostUnsafe, "a finding")
    )
    assert_true(refused_alike(fx, ready_and_refused, ok).is_invalid())

    var unknown = fx.heartbeat("a", 1)
    unknown.host_id = "z"
    assert_true(refused_alike(fx, unknown, ok) == Refusal.UnknownHost())

    var tainted = Binding(ok.copy(), None).with_taint(Optional[Taint](report("residue")))
    fx.registry.restore_tainted(host("w"), tainted^)
    var awaiting = fx.heartbeat("a", 1)
    awaiting.host_id = "w"
    assert_true(refused_alike(fx, awaiting, ok) == Refusal.UnknownHost())

    var current = fx.heartbeat("a", 1)
    assert_true(refused_alike(fx, current, cred("other")) == Refusal.HostBound())
    var stale = fx.heartbeat("a", 1)
    stale.epoch = 2
    assert_true(refused_alike(fx, stale, cred("other")) == Refusal.HostBound())
    assert_true(refused_alike(fx, stale, ok) == Refusal.StaleEpoch())
    var stale_and_wrong = stale.copy()
    stale_and_wrong.session = "wrong"
    assert_true(refused_alike(fx, stale_and_wrong, ok) == Refusal.StaleEpoch())
    var wrong = fx.heartbeat("a", 1)
    wrong.session = "wrong"
    assert_true(refused_alike(fx, wrong, ok) == Refusal.SessionMismatch())
    var empty = fx.heartbeat("a", 1)
    empty.session = String()
    assert_true(refused_alike(fx, empty, ok) == Refusal.SessionMismatch())

    # A new hello replaces the session: the old secret, sent with the new
    # epoch, is refused by both.
    var old = fx.heartbeat("a", 1)
    fx.pass_grace()
    assert_equal(fx.join("a", "t"), UInt64(2))
    var earlier = old.copy()
    earlier.epoch = 2
    assert_true(refused_alike(fx, earlier, ok) == Refusal.SessionMismatch())
    var admitted = fx.heartbeat("a", 2)
    var check = fx.registry.check_heartbeat(admitted, ok)
    assert_true(check.host == host("a"))
    _ = fx.registry.heartbeat(admitted, ok)

    # A host lost for longer than the retention that holds nothing is
    # forgotten, and both refuse it as unknown.
    fx.advance_ms(DEFAULT_GRACE_MS + MIN_LOST_RETENTION_MS + 1)
    var forgotten = fx.heartbeat("a", 2)
    assert_true(refused_alike(fx, forgotten, ok) == Refusal.UnknownHost())


def load(seq: UInt64) -> NodeLoad:
    return NodeLoad(seq, 1_000_000 + seq, 0, UInt64(1) << 20)


# (ported)
def test_check_heartbeat_changes_no_held_list_or_load() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var running = fx.heartbeat("a", 1)
    running.held.append(HeldRun("r1", HeldState.Running))
    running.load = Optional[NodeLoad](load(5))
    _ = fx.registry.heartbeat(running, cred("t"))
    assert_true(view(fx, "a").releasing)
    assert_equal(view(fx, "a").load.value().seq, UInt64(5))

    var message = fx.heartbeat("a", 1)
    message.phase = Phase.Draining
    message.load = Optional[NodeLoad](load(9))
    var before = Snapshot(fx)
    var check = fx.registry.check_heartbeat(message, cred("t"))
    assert_false(Bool(check.taint))
    assert_true(Snapshot(fx).same(before))

    _ = fx.registry.heartbeat(message, cred("t"))
    assert_false(view(fx, "a").releasing)
    assert_equal(view(fx, "a").load.value().seq, UInt64(9))
    assert_true(view(fx, "a").phase == Phase.Draining)


# (ported)
def test_a_previous_releases_prepare_report_records_no_taint() raises:
    var fx = fixture(1)
    _ = fx.join("a", "t")
    var ready = fx.heartbeat("a", 1)
    ready.exclusive_ready = Optional[String]("1-1")
    var refusing = fx.heartbeat("a", 1)
    refusing.exclusive_refused = Optional[ExclusiveRefusal](
        ExclusiveRefusal("1-1", RefusalReason.HostUnsafe, "a finding")
    )
    var messages = List[Heartbeat]()
    messages.append(ready^)
    messages.append(refusing^)
    for message in messages:
        var before = Snapshot(fx)
        var check = fx.registry.check_heartbeat(message, cred("t"))
        assert_false(Bool(check.taint))
        assert_true(Snapshot(fx).same(before))
        var reply = fx.registry.heartbeat(message, cred("t"))
        assert_false(Bool(reply.exclusive))
        assert_false(reply.taint_ack)
        assert_false(Bool(view(fx, "a").taint))


# (ported)
def test_heartbeat_answers_for_the_registry_as_it_is_after_a_check() raises:
    var fx = fixture(1)
    _ = fx.join("a", "t")
    var tainting = fx.heartbeat("a", 1)
    tainting.taint = Optional[Taint](report("residue"))
    fx.pass_grace()
    var check = fx.registry.check_heartbeat(tainting, cred("t"))
    assert_true(taint_is(check.taint, Optional[Taint](report("residue"))))
    assert_equal(fx.join("a", "t"), UInt64(2))
    assert_true(fx.refused_beat(tainting, cred("t")) == Refusal.StaleEpoch())
    assert_false(Bool(view(fx, "a").taint))

    var fx2 = fixture(1)
    _ = fx2.join("a", "t")
    var second = fx2.heartbeat("a", 1)
    second.taint = Optional[Taint](report("second"))
    var check2 = fx2.registry.check_heartbeat(second, cred("t"))
    assert_true(taint_is(check2.taint, Optional[Taint](report("second"))))
    var first = fx2.heartbeat("a", 1)
    first.taint = Optional[Taint](report("first"))
    _ = fx2.registry.heartbeat(first, cred("t"))
    _ = fx2.registry.heartbeat(second, cred("t"))
    assert_true(taint_is(view(fx2, "a").taint, Optional[Taint](report("first"))))
    var bound = fx2.registry.bindings().get(host("a")).value().taint()
    assert_true(taint_is(bound, Optional[Taint](report("first"))))


def retention_config() raises -> PoolConfig:
    return config(4).with_lost_retention(MIN_LOST_RETENTION_MS)


def retaining() raises -> Fixture:
    var fx = fixture_of(retention_config())
    _ = fx.join("a", "t")
    return fx^


def after_retention(fx: Fixture, past: UInt64):
    fx.advance_ms(DEFAULT_GRACE_MS + MIN_LOST_RETENTION_MS + past)


def admitted_alike(fx: Fixture, message: Heartbeat) raises:
    var check = fx.registry.check_heartbeat(message, cred("t"))
    assert_true(check.host == host("a"))
    _ = fx.registry.heartbeat(message, cred("t"))


# (ported)
def test_check_heartbeat_forgets_a_host_exactly_when_heartbeat_does() raises:
    var fx = retaining()
    var beat = fx.heartbeat("a", 1)
    after_retention(fx, 0)
    admitted_alike(fx, beat)

    var fx2 = retaining()
    var beat2 = fx2.heartbeat("a", 1)
    after_retention(fx2, 1)
    assert_true(refusal_of_check(fx2, beat2, cred("t")) == Refusal.UnknownHost())
    assert_true(fx2.refused_beat(beat2, cred("t")) == Refusal.UnknownHost())

    var fx3 = fixture_of(retention_config())
    _ = fx3.join("a", "t")
    fx3.placer.hold(host("a"))
    after_retention(fx3, 1)
    admitted_alike(fx3, fx3.heartbeat("a", 1))

    var fx4 = retaining()
    var tainting = fx4.heartbeat("a", 1)
    tainting.taint = Optional[Taint](report("residue"))
    _ = fx4.registry.heartbeat(tainting, cred("t"))
    after_retention(fx4, 1)
    admitted_alike(fx4, fx4.heartbeat("a", 1))

    var fx5 = retaining()
    _ = fx5.registry.cordon(host("a"), UInt64(3600) * 1_000_000_000, Asker.Unnamed())
    after_retention(fx5, 1)
    admitted_alike(fx5, fx5.heartbeat("a", 1))


def main() raises:
    test_check_heartbeat_changes_nothing()
    test_check_heartbeat_returns_the_taint_the_beat_then_records()
    test_check_heartbeat_refuses_what_heartbeat_refuses()
    test_check_heartbeat_changes_no_held_list_or_load()
    test_a_previous_releases_prepare_report_records_no_taint()
    test_heartbeat_answers_for_the_registry_as_it_is_after_a_check()
    test_check_heartbeat_forgets_a_host_exactly_when_heartbeat_does()
    print("test_check_heartbeat: PASS")
