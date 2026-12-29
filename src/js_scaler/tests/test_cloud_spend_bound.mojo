# =============================================================================
# test_cloud_spend_bound.mojo: what the scaler lets a cloud bill, measured from
# the cloud's side, over random scripted outcomes: the elastic fake keeps its
# own bill from its own launch and release times, so this test can fail on an
# accounting bug in the scaler, which a test of the scaler against its own
# arithmetic cannot.
#
# The port of the first test of crates/js-scaler/tests/cloud_spend.rs. For 16
# seeds, three simulated days each at one tick a minute, demand arrives in
# bursts of up to four requests lasting up to 20 minutes with 20 quiet minutes
# after each; the cloud refuses for capacity, quota, denial and shape, loses
# answers, answers 429, fails its list and its release for up to three ticks at
# a time, and preempts a machine now and then. At every acquire call the cloud's
# bill of the 24 hours before it is within the day cap, and at every tick the
# bill of the 24 hours ending then is at most the day cap plus what the machines
# running when the cap stopped the launches can still cost. Every seed must
# have had the cap refuse a launch and launches sent with three quarters of the
# cap spent, every outcome the generator scripts must have happened somewhere,
# and the cloud must have billed more than half the cap in some day. Odd seeds
# bill as AWS does (per second), even ones as Lambda.
#
# Catches: a machine left out of the day's sum, a billed minimum not counted, a
# running machine that stops accruing, an unresolved launch not counted.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import RefusalCode
from js_elastic_fake import Billing, Call, Step, THROTTLE_WAIT_MS
from js_scaler import Blocked
from js_scaler.testing_cloud import DAY_MS, Rng, Sim, pool_name
from js_scaler.testing_spend import (
    BURST,
    DAYS,
    GAP,
    LATENCY_MINUTES,
    acquire_script,
    capped,
    day_bound,
    fault,
)


struct Seen(Movable):
    """How often each outcome the generator scripts really happened."""

    var capacity: Int
    var quota: Int
    var denied: Int
    var shape: Int
    var lost_landed: Int
    var lost_unlanded: Int
    var throttled: Int
    var list_failed: Int
    var release_faults: Int
    var preemptions: Int

    def __init__(out self):
        self.capacity = 0
        self.quota = 0
        self.denied = 0
        self.shape = 0
        self.lost_landed = 0
        self.lost_unlanded = 0
        self.throttled = 0
        self.list_failed = 0
        self.release_faults = 0
        self.preemptions = 0

    def _refused(self, sim: Sim, wanted: RefusalCode) -> Int:
        var n = 0
        for i in range(len(sim.answers)):
            ref answer = sim.answers[i]
            if answer.is_refused() and answer.refusal.value().code == wanted:
                n += 1
        return n

    def add(mut self, sim: Sim):
        """Adds what the answers of `sim` show."""
        self.capacity += self._refused(sim, RefusalCode.Capacity)
        self.quota += self._refused(sim, RefusalCode.Quota)
        self.denied += self._refused(sim, RefusalCode.Denied)
        self.shape += self._refused(sim, RefusalCode.Shape)
        self.lost_landed += sim.lost_landed
        self.lost_unlanded += sim.lost_unlanded
        # Only the 429's own deferral: the hold on an unresolved acquire waits
        # whole minutes.
        for i in range(len(sim.answers)):
            ref answer = sim.answers[i]
            if answer.is_deferred() and answer.wait_ms == THROTTLE_WAIT_MS:
                self.throttled += 1

    def assert_all_happened(self) raises:
        assert_true(self.capacity > 0)
        assert_true(self.quota > 0)
        assert_true(self.denied > 0)
        assert_true(self.shape > 0)
        assert_true(self.lost_landed > 0)
        assert_true(self.lost_unlanded > 0)
        assert_true(self.throttled > 0)
        assert_true(self.list_failed > 0)
        assert_true(self.release_faults > 0)
        assert_true(self.preemptions > 0)


struct Walk(Movable):
    """The demand and the faults of one seed, tick to tick."""

    var burst: UInt64
    var quiet: UInt64
    var requests: Int
    var release_run: UInt64
    var list_run: UInt64
    var capped: Bool
    var billed_most: UInt64

    def __init__(out self):
        self.burst = 0
        self.quiet = 0
        self.requests = 0
        self.release_run = 0
        self.list_run = 0
        self.capped = False
        self.billed_most = 0


def _one_tick(mut sim: Sim, mut rng: Rng, mut walk: Walk, mut seen: Seen, bound: UInt64) raises:
    if walk.burst == 0 and walk.quiet == 0 and rng.one_in(10):
        walk.burst = 1 + rng.below(BURST)
        walk.requests = 1 + Int(rng.below(4))
    sim.waiting = walk.requests if walk.burst > 0 else 0
    if walk.burst > 0:
        walk.burst -= 1
        walk.quiet = GAP if walk.burst == 0 else UInt64(0)
    elif walk.quiet > 0:
        walk.quiet -= 1
    var release_step = fault(rng, walk.release_run, 3)
    sim.fake.script_forever(Call.Release, release_step)
    var list_step = fault(rng, walk.list_run, 3)
    sim.fake.script_forever(Call.List, list_step)
    if rng.one_in(500):
        var running = sim.fake.running()
        if len(running) > 0:
            var pick = Int(rng.below(UInt64(len(running))))
            sim.fake.preempt(running[pick])
            seen.preemptions += 1
    var released_before = sim.fake.count(Call.Release)
    _ = sim.tick()
    var released = sim.fake.count(Call.Release) > released_before
    if released and release_step != Step.Pass():
        seen.release_faults += 1
    if sim.is_blocked(Blocked.ListFailed):
        seen.list_failed += 1
    if sim.is_blocked(Blocked.MaxSpendDay):
        walk.capped = True
    var now = sim.clock.now_ms()
    var from_ms = now - DAY_MS if now > DAY_MS else UInt64(0)
    var day = sim.fake.bill_between(from_ms, now).cents_up()
    if day > walk.billed_most:
        walk.billed_most = day
    assert_true(day <= bound)
    assert_true(len(sim.fake.running()) <= sim.rig.input.pools[0].settings.max_instances)


def _one_seed(seed: UInt64, mut seen: Seen, mut billed_most: UInt64, bound: UInt64) raises:
    var rng = Rng(UInt64(0x5EED0000) + seed)
    var billing = Billing.Lambda if seed % 2 == 0 else Billing.Aws
    var sim = Sim(capped(), billing)
    sim.fake.script(Call.Acquire, acquire_script(rng))
    var walk = Walk()
    for _ in range(DAYS * 24 * 60):
        _one_tick(sim, rng, walk, seen, bound)
    if walk.billed_most > billed_most:
        billed_most = walk.billed_most
    var cap = capped().max_spend_per_day
    var peak: UInt64 = 0
    for n in range(len(sim.window_at_acquire)):
        assert_true(sim.window_at_acquire[n] <= cap)
        if sim.window_at_acquire[n] > peak:
            peak = sim.window_at_acquire[n]
    assert_true(sim.sent > 20)
    # The cap must have refused a launch in this very seed, and launches must
    # have been sent with three quarters of the day's cap spent, or this seed
    # never approached the bound.
    assert_true(walk.capped)
    assert_true(peak >= cap * 3 // 4)
    seen.add(sim)


# (ported)
def test_the_clouds_bill_over_any_day_stays_within_the_day_cap_plus_the_release_latency() raises:
    var settings = capped()
    var bound = day_bound(settings, LATENCY_MINUTES)
    var billed_most: UInt64 = 0
    var seen = Seen()
    for seed in range(16):
        _one_seed(UInt64(seed), seen, billed_most, bound)
    assert_true(billed_most > settings.max_spend_per_day // 2)
    seen.assert_all_happened()


def main() raises:
    test_the_clouds_bill_over_any_day_stays_within_the_day_cap_plus_the_release_latency()
    print("test_the_clouds_bill_over_any_day_stays_within_the_day_cap_plus_the_release_latency: PASS")
