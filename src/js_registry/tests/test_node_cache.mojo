# =============================================================================
# test_node_cache.mojo: the registry as a cache of the store's `node/<host>`
# rows: a session another server's hello wrote is adopted (`Registry.adopt`), a
# hello admitted here is numbered by the store (`Registry.renumber`) or given up
# (`Registry.abandon`), and a hello from the process that holds a live host
# replaces its session. The registry is driven on a manual clock.
#
# The port of crates/js-registry/tests/node_cache.rs: every test. Differences:
# `silent_for` is `UInt64` nanoseconds (`UInt64.MAX` for `Duration::MAX`); the
# adoption answers an `Adoption` whose `adopted` member is the Rust `Adopted`;
# the placer that lists hosts is `TestPlacer`.
#
# Catches: a takeover that refuses the process that already holds the host or
# lets another replace a live session, a record that forgets the process of a
# hello that sent none, an adopted session no heartbeat matches or listed
# without the version its row keeps, a last-heard that ignores the row, an
# adoption that drops what the registry knows of a host, a cache that moves
# back, an adoption of an unknown pool that installs a record, an adopted host
# the placer never hears of or that escapes a release under way, a renumber of
# another epoch, an abandon that leaves the session usable, a tick that skips
# the housekeeping, a keeping window that differs from the registry's, and a
# beat count carried over from an old session.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import (
    Adopted,
    Binding,
    DEFAULT_LOST_RETENTION_MS,
    NodeSession,
    Refusal,
    session_digest,
)
from js_registry.testing import (
    Fixture,
    bound_taint,
    config,
    cred,
    fixture,
    fixture_of,
    hello,
    host,
    host_view,
    map,
    mark_text,
    same_taint,
    taint_of,
)
from js_types import CordonHolder, HostState, Shape
from js_types.cordon import Cordon
from js_wire import DEFAULT_GRACE_MS, Heartbeat, Hello, Phase, Taint


def ms(n: UInt64) -> UInt64:
    return n * 1_000_000


def node(epoch: UInt64, secret: String) raises -> NodeSession:
    """A session of epoch `epoch` whose secret is `secret`, in pool
    `builders`, heard just now, bound to the credential `t`."""
    var pairs = List[Tuple[String, String]]()
    pairs.append(("rack", "r9"))
    return NodeSession(
        epoch=epoch,
        session=Optional[List[UInt8]](session_digest(secret)),
        pool="builders",
        claim=Optional[Shape](hello("a").to_shape()),
        labels=map(pairs),
        phase=Phase.Serving,
        agent_process=Optional[String]("proc-1"),
        agent_version=Optional[String]("2.4.6"),
        swap_bytes=Optional[UInt64](),
        agent_start_secs=Optional[UInt64](),
        silent_for=0,
        binding=Optional[Binding](Binding(cred("t"), None)),
    )


def hello_from(process: Optional[String]) -> Hello:
    var out = hello("a")
    out.agent_process = process
    return out^


def beat_of(fx: Fixture, secret: String, epoch: UInt64, seq: Optional[UInt64], tainted: Optional[Bool]) -> Heartbeat:
    var beat = fx.heartbeat("a", epoch)
    beat.session = secret
    beat.seq = seq
    beat.tainted = tainted
    return beat^


def registry_beat(fx: Fixture, secret: String, epoch: UInt64) raises -> Optional[Refusal]:
    """What the registry refuses a beat of `a` with, or none when it takes it."""
    var beat = beat_of(fx, secret, epoch, Optional[UInt64](), Optional[Bool]())
    try:
        _ = fx.registry.heartbeat(beat, cred("t"))
    except e:
        return Optional[Refusal](e^)
    return Optional[Refusal]()


def refused_with(got: Optional[Refusal], want: Refusal) -> Bool:
    return Bool(got) and got.value() == want


def adopted_of(fx: Fixture, name: String, var session: NodeSession) raises -> Adopted:
    return fx.registry.adopt(host(name), session^)


def hello_refusal(fx: Fixture, claim: Hello) raises -> Refusal:
    return fx.refused_hello(claim, cred("t"))


# (ported)
def test_the_same_agent_process_takes_over_its_live_host_and_no_other_does() raises:
    var fx = fixture(2)
    var first = fx.hello(hello_from(Optional[String]("p1")), cred("t"))
    assert_equal(first.epoch, UInt64(1))
    assert_true(hello_refusal(fx, hello_from(Optional[String]("p2"))) == Refusal.HostLive())
    assert_true(hello_refusal(fx, hello_from(Optional[String]())) == Refusal.HostLive())
    var again = fx.hello(hello_from(Optional[String]("p1")), cred("t"))
    assert_equal(again.epoch, UInt64(2))
    assert_true(refused_with(registry_beat(fx, first.session, 1), Refusal.StaleEpoch()))
    assert_false(Bool(registry_beat(fx, again.session, 2)))


# (ported)
def test_a_host_admitted_without_a_process_id_is_not_taken_over_by_a_named_process() raises:
    var fx = fixture(2)
    _ = fx.hello(hello_from(Optional[String]()), cred("t"))
    assert_true(hello_refusal(fx, hello_from(Optional[String]("p1"))) == Refusal.HostLive())


# (ported)
def test_an_adopted_session_takes_the_heartbeat_that_carries_its_secret() raises:
    var fx = fixture(2)
    assert_true(adopted_of(fx, "a", node(5, "sekret")) == Adopted.Installed)
    var adopted = host_view(fx, "a")
    assert_equal(adopted.epoch, UInt64(5))
    assert_true(adopted.state == HostState.Live)
    assert_equal(adopted.labels.get("rack").value(), "r9")
    assert_equal(len(adopted.labels), 1)
    assert_true(refused_with(registry_beat(fx, "other", 5), Refusal.SessionMismatch()))
    assert_true(refused_with(registry_beat(fx, "sekret", 4), Refusal.StaleEpoch()))
    assert_false(Bool(registry_beat(fx, "sekret", 5)))


# (ported)
def test_an_adopted_session_lists_the_agent_version_its_row_keeps() raises:
    var fx = fixture(2)
    assert_true(adopted_of(fx, "a", node(5, "sekret")) == Adopted.Installed)
    assert_equal(host_view(fx, "a").agent_version.value(), "2.4.6")
    assert_false(Bool(registry_beat(fx, "sekret", 5)))
    assert_equal(host_view(fx, "a").agent_version.value(), "2.4.6")

    var unversioned = node(6, "later")
    unversioned.agent_version = Optional[String]()
    assert_true(adopted_of(fx, "a", unversioned^) == Adopted.Installed)
    assert_false(Bool(host_view(fx, "a").agent_version))


# (ported)
def test_an_adopted_host_counts_as_heard_when_the_row_was() raises:
    var fx = fixture(3)
    var names = List[String]()
    var silences = List[UInt64]()
    var states = List[HostState]()
    names.append("a")
    silences.append(ms(DEFAULT_GRACE_MS + 1))
    states.append(HostState.Lost)
    names.append("b")
    silences.append(ms(DEFAULT_GRACE_MS))
    states.append(HostState.Live)
    names.append("c")
    silences.append(UInt64.MAX)
    states.append(HostState.Lost)
    for i in range(len(names)):
        var session = node(1, "s")
        session.silent_for = silences[i]
        assert_true(adopted_of(fx, names[i], session^) == Adopted.Installed)
        assert_true(host_view(fx, names[i]).state == states[i], names[i])


# (ported)
def test_adopting_a_newer_session_keeps_taint_cordon_mark_and_binding() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var a = host("a")
    var taint = taint_of("disk")
    assert_true(fx.registry.taint_host(a, taint.copy()))
    var cordon = Cordon[UInt64](until=ms(600_000), holder=Optional[CordonHolder]())
    _ = fx.registry.set_cordon(a, Optional[Cordon[UInt64]](cordon^))
    fx.registry.drain(a)
    var newer = node(2, "sekret")
    newer.binding = Optional[Binding](Binding(cred("other"), None))
    assert_true(adopted_of(fx, "a", newer^) == Adopted.Installed)
    var after = host_view(fx, "a")
    assert_equal(after.epoch, UInt64(2))
    assert_true(same_taint(after.taint, Optional[Taint](taint^)))
    assert_equal(mark_text(fx, "a"), "Draining")
    assert_true(Bool(after.cordon_until))
    var bindings = fx.registry.bindings()
    assert_true(bindings.get(a).value().credential() == cred("t"))
    assert_false(Bool(registry_beat(fx, "sekret", 2)))


# (ported)
def test_adopting_the_same_or_an_older_epoch_changes_nothing() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    fx.pass_grace()
    var current = fx.join("a", "t")
    assert_equal(current, UInt64(2))
    var before = fx.registry.hosts()
    assert_true(adopted_of(fx, "a", node(2, "x")) == Adopted.Kept)
    assert_true(adopted_of(fx, "a", node(1, "x")) == Adopted.Kept)
    var after = fx.registry.hosts()
    assert_equal(len(after), len(before))
    for i in range(len(before)):
        assert_true(after[i] == before[i])
    fx.beat("a", 2)


# (ported)
def test_adopting_over_an_awaiting_host_installs_and_keeps_its_binding() raises:
    var fx = fixture(2)
    var a = host("a")
    var taint = taint_of("disk")
    var bound = Binding(cred("kept"), None).with_taint(Optional[Taint](taint.copy()))
    fx.registry.restore_tainted(a, bound^)
    assert_true(host_view(fx, "a").state == HostState.Awaiting)
    assert_true(adopted_of(fx, "a", node(1, "s")) == Adopted.Installed)
    assert_true(host_view(fx, "a").state == HostState.Live)
    assert_true(same_taint(host_view(fx, "a").taint, Optional[Taint](taint^)))
    assert_true(fx.registry.bindings().get(a).value().credential() == cred("kept"))
    assert_true(adopted_of(fx, "a", node(1, "s")) == Adopted.Kept)


# (ported)
def test_adopting_a_session_of_an_unknown_pool_changes_nothing() raises:
    var fx = fixture(2)
    var session = node(1, "s")
    session.pool = "elsewhere"
    assert_true(adopted_of(fx, "a", session^) == Adopted.UnknownPool)
    assert_equal(len(fx.registry.hosts()), 0)


# An adopt of a pool the registry has answers before any housekeeping, as in
# crates/js-registry/src/registry/adopt.rs (the pool is looked up first).
def test_an_adopt_of_an_unknown_pool_changes_nothing() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    fx.advance_ms(DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS + 1)
    var session = node(1, "s")
    session.pool = "elsewhere"
    assert_true(adopted_of(fx, "b", session^) == Adopted.UnknownPool)
    # The lost host out of retention is still held, and the placer was told nothing.
    assert_equal(len(fx.placer.gone_hosts()), 0)
    # The next call that runs the housekeeping forgets it, and only then is the placer told.
    assert_equal(len(fx.registry.hosts()), 0)
    var told = fx.placer.gone_hosts()
    assert_equal(len(told), 1)
    assert_equal(told[0].as_str(), "a")


# (ported)
def test_adopting_runs_no_admission_check() raises:
    var fx = fixture(1)
    _ = fx.join("b", "t")
    assert_true(adopted_of(fx, "a", node(1, "s")) == Adopted.Installed)
    assert_equal(len(fx.registry.hosts()), 2)


# (ported)
def test_adopting_lists_the_host_for_the_placer() raises:
    var fx = fixture_of(config(2))
    _ = adopted_of(fx, "a", node(1, "s"))
    var told = fx.placer.ups()
    assert_equal(len(told), 1)
    assert_equal(told[0].as_str(), "a")


# (ported)
def test_an_adopted_host_marked_ending_is_releasing() raises:
    var fx = fixture(2)
    fx.registry.mark_ending(host("a"))
    _ = adopted_of(fx, "a", node(1, "s"))
    assert_equal(mark_text(fx, "a"), "Releasing")


# (ported)
def test_renumber_moves_the_record_at_from_and_nothing_else() raises:
    var fx = fixture(2)
    var a = host("a")
    assert_equal(fx.join("a", "t"), UInt64(1))
    assert_false(fx.registry.renumber(a, 4, 9))
    assert_false(fx.registry.renumber(host("none"), 1, 9))
    assert_equal(host_view(fx, "a").epoch, UInt64(1))
    assert_true(fx.registry.renumber(a, 1, 7))
    assert_equal(host_view(fx, "a").epoch, UInt64(7))
    fx.beat("a", 7)


# (ported)
def test_abandon_ends_the_session_as_if_no_hello_since_a_restart() raises:
    var fx = fixture(2)
    var a = host("a")
    var welcome = fx.hello(hello("a"), cred("t"))
    assert_false(fx.registry.abandon(a, 2))
    assert_false(fx.registry.abandon(host("none"), 1))
    fx.beat("a", 1)
    assert_true(fx.registry.abandon(a, 1))
    assert_false(fx.registry.abandon(a, 1), "the session is already ended")
    assert_true(refused_with(registry_beat(fx, welcome.session, 1), Refusal.UnknownHost()))
    assert_true(host_view(fx, "a").state == HostState.Awaiting)
    var kept = DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS
    fx.advance_ms(kept)
    assert_equal(len(fx.registry.hosts()), 1)
    fx.advance_ms(1)
    assert_equal(len(fx.registry.hosts()), 0)
    assert_equal(fx.join("a", "t"), UInt64(1))


# (ported)
def test_abandon_keeps_the_taint_and_binding_and_the_next_hello_is_admitted() raises:
    var fx = fixture(2)
    var a = host("a")
    _ = fx.join("a", "t")
    var taint = taint_of("disk")
    assert_true(fx.registry.taint_host(a, taint.copy()))
    assert_true(fx.registry.abandon(a, 1))
    assert_true(same_taint(host_view(fx, "a").taint, Optional[Taint](taint^)))
    assert_true(fx.registry.bindings().get(a).value().credential() == cred("t"))
    assert_equal(fx.join("a", "t"), UInt64(2))


# (ported)
def test_advance_forgets_an_adopted_host_silent_past_the_retention() raises:
    var fx = fixture(2)
    # The manual clock starts near zero, so move it past the silence the row
    # reports.
    fx.advance_ms(DEFAULT_LOST_RETENTION_MS * 2)
    var session = node(1, "s")
    session.silent_for = ms(DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS + 1)
    assert_true(adopted_of(fx, "a", session^) == Adopted.Installed)
    fx.registry.advance()
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_a_pool_keeps_a_silent_host_for_its_grace_and_retention() raises:
    var fx = fixture(2)
    assert_equal(fx.registry.kept_for("builders").value(), ms(DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS))
    assert_false(Bool(fx.registry.kept_for("elsewhere")))


# (ported)
def test_an_adopted_session_starts_the_beat_numbering_over() raises:
    var fx = fixture(2)
    var a = host("a")
    assert_true(adopted_of(fx, "a", node(1, "s1")) == Adopted.Installed)
    _ = fx.registry.heartbeat(beat_of(fx, "s1", 1, Optional[UInt64](5), Optional[Bool](True)), cred("t"))
    assert_true(Bool(host_view(fx, "a").taint))

    assert_true(adopted_of(fx, "a", node(2, "s2")) == Adopted.Installed)
    assert_true(Bool(host_view(fx, "a").taint))
    _ = fx.registry.heartbeat(beat_of(fx, "s2", 2, Optional[UInt64](1), Optional[Bool](False)), cred("t"))
    assert_false(Bool(host_view(fx, "a").taint))
    assert_false(Bool(bound_taint(fx, "a")))


def main() raises:
    test_the_same_agent_process_takes_over_its_live_host_and_no_other_does()
    test_a_host_admitted_without_a_process_id_is_not_taken_over_by_a_named_process()
    test_an_adopted_session_takes_the_heartbeat_that_carries_its_secret()
    test_an_adopted_session_lists_the_agent_version_its_row_keeps()
    test_an_adopted_host_counts_as_heard_when_the_row_was()
    test_adopting_a_newer_session_keeps_taint_cordon_mark_and_binding()
    test_adopting_the_same_or_an_older_epoch_changes_nothing()
    test_adopting_over_an_awaiting_host_installs_and_keeps_its_binding()
    test_adopting_a_session_of_an_unknown_pool_changes_nothing()
    test_an_adopt_of_an_unknown_pool_changes_nothing()
    test_adopting_runs_no_admission_check()
    test_adopting_lists_the_host_for_the_placer()
    test_an_adopted_host_marked_ending_is_releasing()
    test_renumber_moves_the_record_at_from_and_nothing_else()
    test_abandon_ends_the_session_as_if_no_hello_since_a_restart()
    test_abandon_keeps_the_taint_and_binding_and_the_next_hello_is_admitted()
    test_advance_forgets_an_adopted_host_silent_past_the_retention()
    test_a_pool_keeps_a_silent_host_for_its_grace_and_retention()
    test_an_adopted_session_starts_the_beat_numbering_over()
    print("test_node_cache: PASS")
