# =============================================================================
# testing_spend.mojo: the helpers the spend tests share, which run on the
# elastic fake (`Sim`).
#
# The port of the helper functions and constants of
# crates/js-scaler/tests/cloud_spend.rs (`capped`, `aged`, `fault`,
# `acquire_script`, `run_within`, `LATENCY_MINUTES`, `BURST`, `GAP`, `DAYS`). A
# test file cannot export a function, so they live here, in a public module of
# the package; nothing of the library reads it.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from js_elastic import RefusalCode
from js_elastic_fake import Step

from .fixtures import settings
from .settings import Blocked, Settings
from .testing_cloud import DAY_MS, PRICE, Rng, Sim, minutes, pool_name

# How long a machine may outlive the moment the day cap stops the scaler
# launching, in minutes. Stated, not measured: it is the demand left in the
# burst that was being served (at most `BURST` minutes), plus what a machine
# does after its demand has gone (it boots for 2 minutes, is quiet for the 5 of
# `idle`, is drained, marked and released over 3 ticks, and a release may fail
# for 3 ticks in a row), which is under 15, rounded up so that the bound is not
# tight. The quiet gap between bursts (`GAP`) is longer than that, so no machine
# serves two bursts.
comptime LATENCY_MINUTES: UInt64 = 40

# The longest demand burst, in ticks (minutes).
comptime BURST: UInt64 = 20

# The quiet time forced after a burst, in ticks: longer than any machine's life
# after its demand is gone, so every machine is released before the next burst.
comptime GAP: UInt64 = 20

# Days simulated by each seed.
comptime DAYS: Int = 3


def capped() -> Settings:
    """The pool of the spend tests: four machines at most, the day capped at 600
    cents (ten machine-hours at a cent a minute), a host released after 5 quiet
    minutes. The failure brake is out of reach (a trip after a thousand failures
    in a row), and a quota refusal passes the offer over for ten minutes."""
    var made = settings(pool_name())
    made.idle = minutes(5)
    made.max_spend_per_day = 600
    made.boot_fail_trip_after = 1000
    made.quota_backoff = minutes(10)
    return made^


def aged(max_age: UInt64, wall: UInt64) -> Settings:
    """Settings of a GPU pool as the host-lifetime rules ask for one: `max_age`
    set, a short `idle` with a `min_host_lifetime` so that it does not thrash
    against a billed boot, and the server's ceiling on a lease's wall time."""
    var made = capped()
    made.idle = minutes(5)
    made.min_host_lifetime = minutes(5)
    made.max_age = Optional[UInt64](minutes(max_age))
    made.max_lease_wall = Optional[UInt64](minutes(wall))
    return made^


def day_bound(settings: Settings, minutes_of_life: UInt64) -> UInt64:
    """The day cap plus what `max_instances` machines can bill in
    `minutes_of_life` minutes."""
    return settings.max_spend_per_day + UInt64(settings.max_instances) * PRICE * minutes_of_life // 60


def fault(mut rng: Rng, mut run: UInt64, streak: UInt64) -> Step:
    """Draws the fault of a call for one tick: working most of the time, and a
    stream of failures of the kinds a cloud has, never more than `streak` in a
    row."""
    var failing = run < streak and rng.one_in(5)
    run = run + 1 if failing else UInt64(0)
    if not failing:
        return Step.Pass()
    var kind = rng.below(3)
    if kind == 0:
        return Step.Lost(rng.one_in(2))
    if kind == 1:
        return Step.Refuse(RefusalCode.Denied)
    return Step.Throttled()


def acquire_script(mut rng: Rng) -> List[Step]:
    """The acquire outcomes of one run: a long script of refusals for capacity,
    quota, denial and shape, answers that are lost (landed or not), 429s, and
    mostly successes."""
    var steps = List[Step]()
    for _ in range(400):
        var n = rng.below(100)
        if n <= 9:
            steps.append(Step.Refuse(RefusalCode.Capacity))
        elif n <= 13:
            steps.append(Step.Refuse(RefusalCode.Quota))
        elif n <= 16:
            steps.append(Step.Refuse(RefusalCode.Denied))
        elif n <= 19:
            steps.append(Step.Refuse(RefusalCode.Shape))
        elif n <= 24:
            steps.append(Step.Lost(True))
        elif n <= 28:
            steps.append(Step.Lost(False))
        elif n <= 38:
            steps.append(Step.Throttled())
        else:
            steps.append(Step.Pass())
    return steps^


struct Lived(Movable):
    """What `run_within` saw."""

    # The longest any machine lived, in milliseconds.
    var longest: UInt128
    # Whether the day cap refused a launch.
    var capped: Bool

    def __init__(out self):
        """Nothing seen yet."""
        self.longest = 0
        self.capped = False


def run_within(mut sim: Sim, settings: Settings, life_ms: UInt64) raises -> Lived:
    """Runs `sim` for three days and checks, every tick, the two things the
    derivation gives: no machine has billed more than `life_ms` (so none
    outlives the bound on a machine's life), and the cloud's bill over the 24
    hours ending then is at most the day cap plus `max_instances x price x
    life`. Returns the longest any machine lived and whether the cap refused a
    launch."""
    var bound = day_bound(settings, life_ms // 60000)
    var seen = Lived()
    for _ in range(DAYS * 24 * 60):
        _ = sim.tick()
        if sim.is_blocked(Blocked.MaxSpendDay):
            seen.capped = True
        for id in sim.fake.running():
            var lived = sim.fake.bill_of(id).value // UInt128(PRICE)
            if lived > seen.longest:
                seen.longest = lived
            if lived > UInt128(life_ms):
                raise Error("a machine has billed " + String(lived) + " ms, over " + String(life_ms))
        var now = sim.clock.now_ms()
        var from_ms = now - DAY_MS if now > DAY_MS else UInt64(0)
        var day = sim.fake.bill_between(from_ms, now).cents_up()
        if day > bound:
            raise Error(String(day) + " cents over the bound " + String(bound))
    return seen^
