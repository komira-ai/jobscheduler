# =============================================================================
# test_node_usage_prune.mojo: two servers sharing one store: both parts of a
# host minute are kept, and only the server that claims the `usage-prune` duty
# deletes in a period.
#
# The port of the tests of crates/js-lease-server/src/usage_js/tests.rs
# two_servers_keep_both_parts_of_a_host_minute,
# only_the_server_that_claims_the_usage_prune_deletes and
# a_prune_whose_claim_fails_deletes_nothing_and_says_so.
#
# Differences from the Rust tests: a server's job store is a `JobStore` over the
# same store on its own id source; the store's clock is komira's `ManualClock`,
# which the store's commits advance a little (so the period is passed by moving it
# by the period); the stored rows are read back with `NodeSeries` and
# `js_usage.minute.decode_hour`.
#
# Catches: a later flush that replaces the minute, which leaves the second part
# alone (300 millicores, not 800); a prune every server runs (the second's first
# prune would delete), and one whose claim also skips the curves' day; a claim whose
# failure is read as claimed (every server would delete while the store fails), and
# one that is swallowed.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import JobStore, RandomIds
from js_state import Fake, Flaw
from js_usage import (
    InstanceTag,
    MappedCurves,
    NODE_RETENTION_MINUTES,
    NodeMinute,
    NodeSeries,
    STALE_DAYS,
)
from js_usage.minute import decode_hour
from js_usage.node_keys import NODE_PREFIX, instance_key, node_key
from js_usage.testkit import Wrapped, fresh_fake, host

from js_server_usage.node_usage import NodeUsage, USAGE_PRUNE_PERIOD_NS
from js_server_usage.open import StoreSetup, sink_over
from js_server_usage.testing import (
    BUDGET,
    ByClass,
    finished,
    limits,
    profile,
    reading,
    work,
)



@fieldwise_init
struct Pair(Movable):
    """Two servers' sinks over one store, each written as its own instance,
    with a job store of its own over the same store for the duty."""

    var clock: ManualClock
    var store: ArcPointer[Fake]
    var first: NodeUsage[Fake, RandomIds]
    var second: NodeUsage[Fake, RandomIds]


def _jobs_over(
    store: ArcPointer[Fake],
) raises -> Optional[ArcPointer[JobStore[Fake, RandomIds]]]:
    return Optional[ArcPointer[JobStore[Fake, RandomIds]]](
        ArcPointer[JobStore[Fake, RandomIds]](
            JobStore[Fake, RandomIds].new(store.copy(), RandomIds())
        )
    )


def _setup(nth: UInt32) -> StoreSetup:
    return StoreSetup(
        db=String(),
        profile_store_bytes=BUDGET,
        history_retention_days=90,
        instance=InstanceTag.started(0, 1, nth),
    )


def _sink(
    store: ArcPointer[Fake], nth: UInt32
) raises -> NodeUsage[Fake, RandomIds]:
    return sink_over[Fake, RandomIds](store, _setup(nth), _jobs_over(store), 0)


def _pair() raises -> Pair:
    var clock = ManualClock()
    var store = ArcPointer[Fake](Fake.with_flaw(clock, Flaw.NONE))
    var first = _sink(store, 0)
    var second = _sink(store, 1)
    return Pair(clock=clock^, store=store^, first=first^, second=second^)


def _rows(sink: NodeUsage[Fake, RandomIds]) raises -> List[NodeMinute]:
    return sink.node_rows(host("h1"), 0, 200, 100)


def _old_minute(store: ArcPointer[Fake]) raises:
    """Writes one stored minute of `h1` at wall minute 0, long past retention at
    the prunes below."""
    var rows = List[NodeMinute]()
    rows.append(NodeMinute(minute=0, cpu_millis=1, ws_max_bytes=1, leases=0))
    NodeSeries[Fake](store.copy()).append(host("h1"), rows)


def test_two_servers_keep_both_parts_of_a_host_minute() raises:
    var p = _pair()
    var h1 = host("h1")
    _ = p.first.observe(h1, 1, reading(1, 10, 10), limits(), 100)
    _ = p.first.observe(h1, 1, reading(2, 20, 18), limits(), 100)
    _ = p.second.observe(h1, 1, reading(1, 30, 30), limits(), 100)
    _ = p.second.observe(h1, 1, reading(2, 40, 33), limits(), 100)
    assert_equal(p.first.flush(101)[0].minute.cpu_millis, UInt32(800))
    assert_equal(p.second.flush(101)[0].minute.cpu_millis, UInt32(300))

    var read_first = _rows(p.first)
    assert_equal(len(read_first), 1)
    assert_equal(read_first[0].minute, UInt64(100))
    assert_equal(read_first[0].cpu_millis, UInt32(800))
    assert_equal(read_first[0].ws_max_bytes, UInt64(4096))
    var read_second = _rows(p.second)
    assert_equal(len(read_second), 1)
    assert_equal(read_second[0].cpu_millis, UInt32(800))
    var entries = p.store[].scan_prefix(NODE_PREFIX)
    assert_equal(len(entries), 2)
    assert_equal(entries[0].key, node_key(h1, 1))
    assert_equal(entries[1].key, instance_key(h1, 1, InstanceTag.started(0, 1, 1)))
    var pack = decode_hour(1, p.store[].get(node_key(h1, 1)).value().value)
    assert_equal(len(pack), 1)
    assert_equal(pack[0].cpu_millis, UInt32(800))


def test_only_the_server_that_claims_the_usage_prune_deletes() raises:
    var p = _pair()
    var late = NODE_RETENTION_MINUTES + 120
    _old_minute(p.store)
    p.first.prune(late)
    assert_equal(len(_rows(p.first)), 0)

    _old_minute(p.store)
    var key = profile("est.row-1")
    for minute in range(3):
        finished(p.second, key, UInt64(minute))
    var curves = MappedCurves[ByClass](
        p.second.curves().value(), ByClass("Build/Pool-1", "est.row-1")
    )
    assert_true(Bool(curves.curve(work())))
    var stale = 1440 * (STALE_DAYS + 5)
    p.second.prune(stale)
    assert_equal(len(_rows(p.second)), 1)
    assert_false(Bool(curves.curve(work())))

    p.clock.advance_ns(USAGE_PRUNE_PERIOD_NS)
    p.second.prune(stale)
    assert_equal(len(_rows(p.second)), 0)


def test_a_prune_whose_claim_fails_deletes_nothing_and_says_so() raises:
    var flaky = Wrapped[Fake](fresh_fake())
    var store = ArcPointer[Wrapped[Fake]](flaky.copy())
    var jobs = ArcPointer[JobStore[Wrapped[Fake], RandomIds]](
        JobStore[Wrapped[Fake], RandomIds].new(store.copy(), RandomIds())
    )
    var sink = sink_over[Wrapped[Fake], RandomIds](
        store,
        _setup(0),
        Optional[ArcPointer[JobStore[Wrapped[Fake], RandomIds]]](jobs^),
        0,
    )
    var rows = List[NodeMinute]()
    rows.append(NodeMinute(minute=0, cpu_millis=1, ws_max_bytes=1, leases=0))
    NodeSeries[Wrapped[Fake]](store.copy()).append(host("h1"), rows)
    var late = NODE_RETENTION_MINUTES + 120
    flaky.set_fail_batch(True)
    var failed = False
    try:
        sink.prune(late)
    except e:
        failed = True
        assert_true(e.text.find("boom").or_else(-1) >= 0)
    assert_true(failed)
    flaky.set_fail_batch(False)
    assert_equal(len(sink.node_rows(host("h1"), 0, 200, 100)), 1)
    sink.prune(late)
    assert_equal(len(sink.node_rows(host("h1"), 0, 200, 100)), 0)
    assert_true(sink.has_prune_duty())


def main() raises:
    test_two_servers_keep_both_parts_of_a_host_minute()
    test_only_the_server_that_claims_the_usage_prune_deletes()
    test_a_prune_whose_claim_fails_deletes_nothing_and_says_so()
    print("test_node_usage_prune: PASS")
