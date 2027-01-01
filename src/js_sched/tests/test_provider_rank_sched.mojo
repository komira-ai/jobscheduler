# =============================================================================
# test_provider_rank_sched.mojo: pass 1 over the machine providers of a platform,
# in order: of the workers that could take a request now, those of the first
# provider take it and the score decides among them alone; a whole-machine
# request's mark is chosen by drain cost across every provider, the provider
# telling apart only workers that cost the same, and a quiet worker of the first
# provider takes one at once. Every time is farm time fed to the scheduler.
#
# The port of crates/js-sched/tests/provider_rank.rs: the tests
# the_first_provider_in_order_wins_among_free_hosts,
# a_free_worker_of_a_later_provider_takes_what_the_first_cannot_now,
# within_one_provider_load_decides, a_rank_is_kept_for_a_registered_worker_only
# and whole_host_tail_cost_picks_across_providers. (`test_provider_rank.mojo`
# holds the unit tests of the `ProviderRank` struct.)
#
# Differences from the Rust tests: the rank of a worker is an
# `Optional[ProviderRank]`; the setups of the second test are cases numbered
# in a helper; the three rigs of the third are a mode number; the rigs are
# `js_sched.testing_load` and `js_sched.testing_whole`.
#
# Catches: a rank that is ignored, or added to the score as a weight; an earlier
# provider that keeps the action waiting for its own workers; a score that crosses
# providers, or a changed order within one; a rank lost when the agent says hello
# again; provider order put before the tail, or a tie broken by the name alone.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.input import Event
from js_sched.provider_rank import ProviderRank
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.view import provider_rank, set_provider_rank
from js_sched.scheduler.whole_api import whole_mark
from js_sched.testing_load import GIB, Rig, w, warm
from js_sched.testing_whole import Farm, booked, secs
from js_types import ProviderId
from js_types.sched import FarmTime, NodePhase, OperationId, Resources, StartLease, WorkerId
from js_whole import WholeNodeConfig


def _node() -> Resources:
    return Resources.new(8_000, 32 * GIB)


def _on(starts: List[StartLease]) -> List[String]:
    var out = List[String]()
    for s in starts:
        out.append(s.worker.as_str())
    return out^


def _rank(provider: String, position: UInt32) raises -> Optional[ProviderRank]:
    """The rank of `provider`, listed at `position`."""
    return Optional[ProviderRank](ProviderRank.new(ProviderId.new(provider), position))


def _none() -> Optional[ProviderRank]:
    return Optional[ProviderRank]()


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def _load(mut r: Rig, worker: String, others: List[String], count: Int) raises:
    """Loads `worker` with `count` one-core actions by cordoning the others for
    the round."""
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))
    for _ in range(count):
        _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    var placed = _on(r.tick())
    assert_equal(len(placed), count)
    for p in placed:
        assert_equal(p, worker)
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))


def _two_free(loaded: String) raises -> Rig:
    """`static-1` and `cloud-1`, both free, the one named `loaded` holding three
    one-core actions: the one the score prefers (it fills before it opens)."""
    var r = Rig.on()
    r.up("static-1", _node())
    r.up("cloud-1", _node())
    var other = String("static-1")
    if loaded == "static-1":
        other = "cloud-1"
    _load(r, loaded, _names(other), 3)
    return r^


def test_the_first_provider_in_order_wins_among_free_hosts() raises:
    for which in range(2):
        var loaded = String("static-1")
        if which == 1:
            loaded = "cloud-1"
        var unranked = _two_free(loaded)
        _ = unranked.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
        # The score alone.
        var alone = _on(unranked.tick())
        assert_equal(len(alone), 1)
        assert_equal(alone[0], loaded)
        for order in range(2):
            var static_at = UInt32(order)
            var cloud_at = UInt32(1 - order)
            var first = String("static-1")
            if order == 1:
                first = "cloud-1"
            var r = _two_free(loaded)
            set_provider_rank(r.s, w("static-1"), _rank("static", static_at))
            set_provider_rank(r.s, w("cloud-1"), _rank("cloud", cloud_at))
            _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
            var got = _on(r.tick())
            assert_equal(len(got), 1)
            assert_equal(got[0], first)


def _setup(mut r: Rig, kase: Int) raises:
    if kase == 0:
        # Full under the CPU slack.
        _load(r, "static-1", _names("cloud-1"), 8)
    elif kase == 1:
        # Draining.
        _ = r.feed(Event.Drain(w("static-1"), FarmTime.from_millis(600_000)))
    elif kase == 2:
        # Tainted.
        _ = r.feed(Event.Phase(w("static-1"), NodePhase.Quarantined("taint")))


def test_a_free_worker_of_a_later_provider_takes_what_the_first_cannot_now() raises:
    # full, draining, tainted, too small
    for kase in range(4):
        var r = Rig.on()
        var small = Resources.new(500, 32 * GIB)
        if kase == 3:
            r.up("static-1", small)
        else:
            r.up("static-1", _node())
        r.up("cloud-1", _node())
        _setup(r, kase)
        set_provider_rank(r.s, w("static-1"), _rank("static", 0))
        set_provider_rank(r.s, w("cloud-1"), _rank("cloud", 1))
        _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
        var got = _on(r.tick())
        assert_equal(len(got), 1)
        assert_equal(got[0], "cloud-1")


def _within(static_2: Int, mode: Int) raises -> List[String]:
    """`cloud-1` holds three actions and `static-2` holds `static_2`; mode 0 is
    ranked, 1 is unranked and 2 is unranked with `cloud-1` cordoned."""
    var r = Rig.on()
    r.up("static-1", _node())
    r.up("static-2", _node())
    r.up("cloud-1", _node())
    _load(r, "cloud-1", _names("static-1", "static-2"), 3)
    _load(r, "static-2", _names("static-1", "cloud-1"), static_2)
    if mode == 0:
        set_provider_rank(r.s, w("static-1"), _rank("static", 0))
        set_provider_rank(r.s, w("static-2"), _rank("static", 0))
        set_provider_rank(r.s, w("cloud-1"), _rank("cloud", 1))
    if mode == 2:
        _ = r.feed(Event.Cordon(w("cloud-1")))
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    return _on(r.tick())


def test_within_one_provider_load_decides() raises:
    var alone = _within(2, 1)
    assert_equal(len(alone), 1)
    # The score alone.
    assert_equal(alone[0], "cloud-1")
    var ranked = _within(2, 0)
    assert_equal(len(ranked), 1)
    assert_equal(ranked[0], "static-2")
    # Equal: the tie-break between the two, the same lease asked, as the score
    # gives it with the later provider's worker out of the way.
    var tied = _within(0, 0)
    var cordoned = _within(0, 2)
    assert_equal(len(tied), len(cordoned))
    for i in range(len(tied)):
        assert_equal(tied[i], cordoned[i])


def test_a_rank_is_kept_for_a_registered_worker_only() raises:
    var r = Rig.on()
    r.up("cloud-1", _node())
    set_provider_rank(r.s, w("cloud-1"), _rank("cloud", 1))
    r.up("cloud-1", _node())
    var kept = provider_rank(r.s, w("cloud-1"))
    assert_true(Bool(kept))
    assert_equal(kept.value().position(), UInt32(1))
    assert_true(kept.value().provider() == ProviderId.new("cloud"))
    set_provider_rank(r.s, w("cloud-1"), _none())
    assert_true(not provider_rank(r.s, w("cloud-1")))
    set_provider_rank(r.s, w("nobody"), _rank("cloud", 1))
    assert_true(not provider_rank(r.s, w("nobody")))


def _with_settings() -> Farm:
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    cfg.max_draining = 1
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, cfg^)
    return Farm(s^)


def _busy(wall_a: UInt64, wall_b: UInt64, var a: Optional[ProviderRank], var b: Optional[ProviderRank]) raises -> Farm:
    """A farm of `a` and `b` with settings, each holding one lease of the walls
    (seconds), ranked as the ranks say, the clock past the start."""
    var f = _with_settings()
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("a", secs(wall_a))
    _ = f.lease_on("b", secs(wall_b))
    set_provider_rank(f.s, WorkerId.new("a"), a^)
    set_provider_rank(f.s, WorkerId.new("b"), b^)
    f.at(5_000)
    f.beat()
    return f^


def _marked(f: Farm, op: OperationId) -> String:
    """The worker the mark of `op` is on, or empty."""
    var mark = whole_mark(f.s, op)
    if mark:
        return mark.value().worker.as_str()
    return String("")


def test_whole_host_tail_cost_picks_across_providers() raises:
    var f = _busy(3_600, 60, _rank("static", 0), _rank("cloud", 1))
    var op = f.whole()
    assert_equal(_marked(f, op), "b")

    var f2 = _busy(60, 60, _none(), _none())
    var op2 = f2.whole()
    # No ranks: the name.
    assert_equal(_marked(f2, op2), "a")
    var f3 = _busy(60, 60, _rank("cloud", 1), _rank("static", 0))
    var op3 = f3.whole()
    # Equal tails: the provider.
    assert_equal(_marked(f3, op3), "b")

    for pass_ in range(2):
        var f4 = _with_settings()
        f4.worker("a")
        f4.worker("b")
        var quiet = String("a")
        if pass_ == 0:
            set_provider_rank(f4.s, WorkerId.new("a"), _none())
            set_provider_rank(f4.s, WorkerId.new("b"), _none())
        else:
            quiet = "b"
            set_provider_rank(f4.s, WorkerId.new("a"), _rank("cloud", 1))
            set_provider_rank(f4.s, WorkerId.new("b"), _rank("static", 0))
        _ = f4.submit_whole(None)
        var grants = f4.grants()
        assert_equal(len(grants), 1)
        assert_equal(grants[0].worker.as_str(), quiet)


def main() raises:
    test_the_first_provider_in_order_wins_among_free_hosts()
    test_a_free_worker_of_a_later_provider_takes_what_the_first_cannot_now()
    test_within_one_provider_load_decides()
    test_a_rank_is_kept_for_a_registered_worker_only()
    test_whole_host_tail_cost_picks_across_providers()
    print("test_provider_rank_sched: PASS")
