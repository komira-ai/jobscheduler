# =============================================================================
# test_checks.mojo: the live checks of an elastic pool: what the checks have
# found (`Health`), when the next pass is due (`Schedule`), what one pass asks of
# the provider and of the network mode, and the loop step that runs it.
#
# The port of the unit tests of crates/js-lease-server/src/checks.rs (the
# backoff, the scaler's reading of the state, the state-to-health mapping) and
# of the parts of the server tests that call the checks by name (the order of
# the reasons, the catalog notes, a failed catalog, a network mode that could not
# be built, the pass made only when the injected clock says it is due, the log
# line of a change of state). The provider's own checks over a real provider and
# its in-memory account are `test_checks_provider.mojo`.
#
# The provider is `_Cloud`, a stand-in that answers the catalog it is told to (or
# fails it), says which of its calls were made and gives the checks it is told to;
# the network mode is `_Mode`. Time is komira's `ManualClock`: nothing sleeps.
#
# The API assumed of `js_scaler_shell.checks` (all names exported):
#   - `HEALTHY_EVERY_NS` (60 s), `RETRY_FIRST_NS` (10 s), `RETRY_MAX_NS` (300 s).
#   - `struct State`: `State.Checking`, `State.Available`, `State.Unavailable`,
#     `Equatable`, written `checking`, `available`, `unavailable`.
#   - `struct Verdict`: `reason: Optional[String]`, `at: Timestamp`.
#   - `struct Checked`: `name: String`, `verdict: Verdict`, `note: Optional[String]`.
#   - `struct Health(Copyable, Movable)`: fields `passes: UInt64`, `credentials:
#     Optional[Verdict]`, `network: Optional[Verdict]`, `provider: List[Checked]`,
#     `notes: List[String]`, `offers: List[Offer]`; `Health()` is the empty one;
#     `state()`, `for_scaler() -> js_scaler.Health`, `reasons() -> List[String]`,
#     `record(mut self, var pass: Pass, at: Timestamp)`.
#   - `struct Provided`: `credentials: Optional[String]` (the failure's whole text,
#     none when it held), `notes`, `offers`, `checks: List[CheckResult]`.
#   - `struct Pass`: `provider: Provided`, `network: Optional[String]`.
#   - `provider_checks[P: CapacityProvider](provider: P, floor: Floor, pins:
#     Optional[AgentPins], cancel: CancellationToken) -> Provided`.
#   - `catalog_notes(offers: List[Offer], floor: Floor, pins: Optional[AgentPins])
#     -> List[String]`.
#   - `struct AgentPins`: `AgentPins(archs: List[String])`.
#   - `struct Schedule`: fields `due: Timestamp`, `failures: UInt32`;
#     `Schedule.first(now)`, `is_due(now)`, `after(mut self, now, held: Bool)`,
#     `Schedule.delay(failures: UInt32) -> UInt64` (nanoseconds).
#   - `struct SharedHealth` (a handle: a copy shares the value): `SharedHealth()`
#     and `snapshot() -> Health`.
#   - `struct Checker[P: CapacityProvider, N: NetworkMode & Copyable & Deinitable, C: Clock]` made with
#     keywords `pool`, `provider`, `mode: Optional[N]`, `mode_error:
#     Optional[NetworkError]` (why the mode could not be built; `mode` is then
#     empty), `floor`, `pins`, `clock`, `health: SharedHealth`, `journal`; its
#     `step(self, mut schedule: Schedule)` and `once(self) -> Bool` (whether every
#     check held). Its log lines are `INFO the pool passed its checks (pool <name>)`
#     and `WARN the pool fails its checks (pool <name>): <reasons joined by "; ">`,
#     written only when the state changes.
# `Floor` is `js_scaler_shell.kinds.Floor`.
#
# Not ported: the panic texts (`the check panicked`), which Rust has for a check
# that panics; a check here that raises is a failed check, and
# `test_a_failed_catalog_is_the_credentials_reason_and_runs_no_provider_checks`
# covers it.
#
# Catches: a backoff that overflows, never stops growing or is not reset by a
# pass that holds, a pass due a tick early or late, an unavailable pool read as
# available (which would launch through a refused key), a state mapped onto the
# wrong health, reasons out of the documented order or repeated, a catalog that
# could not be had that empties the offers a status page plans with, a defect of
# the catalog said twice or not at all, provider checks run behind a refused key,
# a mode that could not be built that passes, a pass run at every tick, and a
# change of state that is not logged.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken
from clock import ManualClock

from js_elastic import (
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    CheckResult,
    Held,
    Hello,
    HostName,
    HostRef,
    NoEvents,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ReadyCatalog,
    Released,
)
from js_network import Contribution, LaunchCtx, NetworkError, NetworkMode
from js_scaler import Health as ScalerHealth
from js_scaler.fixtures import accel, offer as fixture_offer
from js_scaler_shell.checks import (
    AgentPins,
    Checked,
    Checker,
    HEALTHY_EVERY_NS,
    Health,
    Pass,
    Provided,
    RETRY_FIRST_NS,
    RETRY_MAX_NS,
    Schedule,
    SharedHealth,
    State,
    Verdict,
    catalog_notes,
    provider_checks,
)
from js_scaler_shell.journal import Journal
from js_scaler_shell.kinds import Floor
from js_types import Accelerator, Model, ProviderId, Timestamp

comptime _SECOND_NS: UInt64 = 1_000_000_000
comptime _MS_NS: UInt64 = 1_000_000


# What the stand-in provider was asked and what it answers.
struct _State(Movable):
    var offers: List[Offer]
    var catalog_error: Optional[String]
    var checks: List[CheckResult]
    var catalog_calls: Int
    var checks_calls: Int

    def __init__(out self):
        self.offers = List[Offer]()
        self.catalog_error = Optional[String]()
        self.checks = List[CheckResult]()
        self.catalog_calls = 0
        self.checks_calls = 0


struct _Cloud(CapacityProvider, Copyable, Movable):
    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var state: ArcPointer[_State]

    def __init__(out self):
        self.state = ArcPointer[_State](_State())

    def id(self) -> ProviderId:
        return ProviderId(_checked="checked")

    def can_launch(self) -> Bool:
        return True

    def capabilities(self) -> ProviderCaps:
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        self.state[].catalog_calls += 1
        if self.state[].catalog_error:
            return ReadyCatalog.failed(ProviderError(self.state[].catalog_error.value()))
        return ReadyCatalog.offers(self.state[].offers.copy())

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def checks(self) -> List[CheckResult]:
        self.state[].checks_calls += 1
        return self.state[].checks.copy()

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 1 << 20

    def acquire(self, request: AcquireRequest) -> Acquired:
        return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        return Released.Unknown()

    def observe(self, id: HostRef) -> Observed:
        return Observed.Unknown()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return Optional[HostRef]()


struct _Checks(Movable):
    var asked: Int
    var failure: Optional[String]

    def __init__(out self):
        self.asked = 0
        self.failure = Optional[String]()


struct _Mode(NetworkMode, Copyable, Movable):
    """A network mode whose check fails with `failure` when it is set."""

    var seen: ArcPointer[_Checks]

    def __init__(out self):
        self.seen = ArcPointer[_Checks](_Checks())

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        return Contribution.empty()

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        return List[BootStep]()

    def check(self) raises NetworkError:
        self.seen[].asked += 1
        if self.seen[].failure:
            raise NetworkError.Misconfigured(self.seen[].failure.value())

    def forget(self, host: HostName) raises NetworkError:
        pass


def _floor(gpus: UInt64, class_: String = "") raises -> Floor:
    if gpus == 0:
        return Floor(gpus=0, gpu_class=Optional[Model]())
    return Floor(gpus=gpus, gpu_class=Optional[Model](Model.parse(class_)))


def _priced(id: String) raises -> Offer:
    return fixture_offer(id, 129)


def _at(ms: UInt64) -> Timestamp:
    return Timestamp.from_millis(ms)


def _texts(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _same(got: List[String], want: List[String]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _text(lines: List[String]) -> String:
    var out = String("[")
    for line in lines:
        out += line + "; "
    return out + "]"


def _held(offers: List[Offer]) -> Provided:
    """A provider half of a pass that found no fault."""
    return Provided(
        credentials=Optional[String](),
        notes=List[String](),
        offers=offers.copy(),
        checks=List[CheckResult](),
    )


def _pass(var provided: Provided, network: Optional[String]) -> Pass:
    return Pass(provider=provided^, network=network.copy())


def test_a_failing_pool_backs_off_to_five_minutes_and_a_pass_that_holds_resets_it() raises:
    """(ported) A healthy pool waits 60 s, a failing one 10 s and then twice as
    long each time up to 5 min, one pass that holds starts it over, a pass is due
    exactly at its time, and a count of failures at the top of its range stays
    there."""
    var start = _at(1_000)
    var schedule = Schedule.first(start)
    assert_true(schedule.is_due(start))
    schedule.after(start, True)
    assert_false(schedule.is_due(start.plus(59 * _SECOND_NS)))
    assert_true(schedule.is_due(start.plus(60 * _SECOND_NS)))
    var expected: List[UInt64] = [10, 20, 40, 80, 160, 300, 300, 300, 300]
    for i in range(9):
        schedule.after(start, False)
        var wait = (schedule.due.millis() - start.millis()) * _MS_NS
        assert_equal(wait, expected[i] * _SECOND_NS, "failure " + String(i + 1))
    schedule.after(start, True)
    assert_equal(schedule.failures, UInt32(0))
    schedule.failures = UInt32.MAX
    schedule.after(start, False)
    assert_equal(schedule.failures, UInt32.MAX)
    assert_true(schedule.is_due(start.plus(300 * _SECOND_NS)))
    assert_equal(HEALTHY_EVERY_NS, 60 * _SECOND_NS)
    assert_equal(RETRY_FIRST_NS, 10 * _SECOND_NS)
    assert_equal(RETRY_MAX_NS, 300 * _SECOND_NS)
    assert_equal(Schedule.delay(0), HEALTHY_EVERY_NS)
    assert_equal(Schedule.delay(1), RETRY_FIRST_NS)
    assert_equal(Schedule.delay(7), RETRY_MAX_NS)


def test_the_scaler_reads_the_state_of_the_checks() raises:
    """(ported) Before any pass the scaler reads the pool as still being checked;
    a pass with no failed check makes it available; a pass whose check failed
    makes it unavailable, so that it never launches through a refused key."""
    var health = Health()
    assert_true(health.for_scaler() == ScalerHealth.Checking)
    health.passes = 1
    assert_true(health.for_scaler() == ScalerHealth.Available)
    health.notes = _texts("catalog: no offers")
    assert_true(health.for_scaler() == ScalerHealth.Unavailable)


def test_for_scaler_maps_every_state_to_the_same_named_health() raises:
    """(ported) Each state of the checks maps to the scaler health of the same
    name, and `state` reports it, a pool with a note but no pass still being
    checked."""
    var checking = Health()
    checking.notes = _texts("catalog: no offers")
    var available = Health()
    available.passes = 1
    var unavailable = Health()
    unavailable.passes = 1
    unavailable.notes = _texts("catalog: no offers")
    assert_true(checking.state() == State.Checking)
    assert_true(checking.for_scaler() == ScalerHealth.Checking)
    assert_true(available.state() == State.Available)
    assert_true(available.for_scaler() == ScalerHealth.Available)
    assert_true(unavailable.state() == State.Unavailable)
    assert_true(unavailable.for_scaler() == ScalerHealth.Unavailable)
    assert_equal(String(State.Checking), "checking")
    assert_equal(String(State.Available), "available")
    assert_equal(String(State.Unavailable), "unavailable")


def test_a_pool_is_checking_until_one_pass_is_recorded() raises:
    """(new) A pool with nothing recorded is checking, has no verdicts and no
    reasons; recording a pass that held makes it available, stamps both verdicts
    with the pass's time and keeps the provider's checks with their notes."""
    var health = Health()
    assert_true(health.state() == State.Checking)
    assert_equal(len(health.reasons()), 0)
    assert_false(Bool(health.credentials))
    assert_false(Bool(health.network))
    var checks = List[CheckResult]()
    checks.append(CheckResult.held("types"))
    checks.append(CheckResult.held_noting("ssh_key", "account has 0 keys; a launch will create js-sched"))
    var provided = _held(List[Offer]())
    provided.checks = checks^
    health.record(_pass(provided^, Optional[String]()), _at(1_000_000))
    assert_true(health.state() == State.Available)
    assert_equal(health.passes, UInt64(1))
    assert_equal(len(health.reasons()), 0)
    assert_false(Bool(health.credentials.value().reason))
    assert_true(health.credentials.value().at == _at(1_000_000))
    assert_true(health.network.value().at == _at(1_000_000))
    assert_equal(len(health.provider), 2)
    assert_equal(health.provider[0].name, "types")
    assert_false(Bool(health.provider[0].note))
    assert_equal(health.provider[1].name, "ssh_key")
    assert_equal(
        health.provider[1].note.value(),
        "account has 0 keys; a launch will create js-sched",
    )
    assert_false(Bool(health.provider[1].verdict.reason))


def test_reasons_come_in_the_order_credentials_notes_provider_network() raises:
    """(new) The reasons of a pass are listed credentials first, then the
    catalog's notes, then the provider's own checks that failed in the order they
    were given, then the network's, each once; a check that held adds none."""
    var health = Health()
    var checks = List[CheckResult]()
    checks.append(CheckResult.failed("ssh_key", "provider.ssh_key: account has 3 keys; name one"))
    checks.append(CheckResult.held("types"))
    checks.append(CheckResult.failed("firewall", "firewall: the ruleset js-sched holds 2 rules; it must hold none (region region-a)"))
    var provided = Provided(
        credentials=Optional[String]("credentials: failed (the key was refused)"),
        notes=_texts("catalog: no offers", "catalog: gpu-1 has no price"),
        offers=List[Offer](),
        checks=checks^,
    )
    health.record(_pass(provided^, Optional[String]("network: no key can be made")), _at(5))
    assert_true(health.state() == State.Unavailable)
    var want = _texts(
        "credentials: failed (the key was refused)",
        "catalog: no offers",
        "catalog: gpu-1 has no price",
        "provider.ssh_key: account has 3 keys; name one",
        "firewall: the ruleset js-sched holds 2 rules; it must hold none (region region-a)",
        "network: no key can be made",
    )
    var got = health.reasons()
    assert_true(_same(got, want), _text(got))
    assert_equal(
        health.credentials.value().reason.value(),
        "credentials: failed (the key was refused)",
    )
    assert_equal(health.network.value().reason.value(), "network: no key can be made")
    assert_equal(health.provider[0].verdict.reason.value(), "provider.ssh_key: account has 3 keys; name one")
    assert_false(Bool(health.provider[1].verdict.reason))


def test_a_catalog_that_could_not_be_had_keeps_the_last_offers() raises:
    """(new) A pass whose catalog could not be had (no offers, a failed
    credential) keeps the offers of the last one that could, so a status page
    still has offers to plan with, and drops the notes and the provider's checks
    of the earlier pass; a later catalog that is had replaces the offers."""
    var health = Health()
    var first = List[Offer]()
    first.append(_priced("gpu-a"))
    health.record(_pass(_held(first), Optional[String]()), _at(1))
    assert_equal(len(health.offers), 1)
    assert_equal(health.offers[0].id, "gpu-a")

    var failed = Provided(
        credentials=Optional[String]("credentials: failed (the key was refused)"),
        notes=List[String](),
        offers=List[Offer](),
        checks=List[CheckResult](),
    )
    health.record(_pass(failed^, Optional[String]()), _at(2))
    assert_true(health.state() == State.Unavailable)
    assert_equal(health.passes, UInt64(2))
    assert_equal(len(health.offers), 1)
    assert_equal(health.offers[0].id, "gpu-a")
    assert_equal(len(health.notes), 0)
    assert_equal(len(health.provider), 0)

    var second = List[Offer]()
    second.append(_priced("gpu-b"))
    second.append(_priced("gpu-c"))
    health.record(_pass(_held(second), Optional[String]()), _at(3))
    assert_true(health.state() == State.Available)
    assert_equal(len(health.offers), 2)
    assert_equal(health.offers[0].id, "gpu-b")


def test_the_catalog_notes_say_each_defect_once() raises:
    """(new) The notes of a catalog name each defect once, for the first offer
    that has it, in this order and in these words: no offers, an offer with no
    price, an offer with fewer GPUs than the pool's floor, an offer with GPUs of
    another class, an offer of an architecture with no agent pin (spelled in the
    pin's own spelling); a catalog with none of them has no note, and neither does
    one against no pins."""
    var none = _floor(0)
    var none_notes = catalog_notes(List[Offer](), none, Optional[AgentPins]())
    assert_true(_same(none_notes, _texts("catalog: no offers")))

    var unpriced = List[Offer]()
    unpriced.append(_priced("gpu-1"))
    unpriced.append(_priced("gpu-2"))
    unpriced.append(_priced("gpu-3"))
    unpriced[1].price_cents_per_hour = Optional[UInt64]()
    unpriced[2].price_cents_per_hour = Optional[UInt64]()
    var priced_notes = catalog_notes(unpriced, none, Optional[AgentPins]())
    assert_true(_same(priced_notes, _texts("catalog: gpu-2 has no price")))

    var short = List[Offer]()
    short.append(_priced("gpu-1"))
    short.append(_priced("gpu-2"))
    short[0].accelerator = accel("nvidia-a10", 2)
    short[1].accelerator = Optional[Accelerator]()
    var floor_two = _floor(2, "nvidia-a10")
    var short_notes = catalog_notes(short, floor_two, Optional[AgentPins]())
    assert_true(
        _same(short_notes, _texts("catalog: gpu-2 has 0 gpus, below the pool floor of 2"))
    )
    var one_gpu = List[Offer]()
    one_gpu.append(_priced("gpu-1"))
    var below = catalog_notes(one_gpu, floor_two, Optional[AgentPins]())
    assert_true(
        _same(below, _texts("catalog: gpu-1 has 1 gpus, below the pool floor of 2"))
    )

    var other = List[Offer]()
    other.append(_priced("gpu-1"))
    other.append(_priced("gpu-2"))
    other[0].accelerator = accel("nvidia-h100", 1)
    other[1].accelerator = accel("nvidia-h100", 1)
    var floor_a10 = _floor(1, "nvidia-a10")
    var other_notes = catalog_notes(other, floor_a10, Optional[AgentPins]())
    assert_true(
        _same(
            other_notes,
            _texts("catalog: gpu-1 has gpus of another class than the pool's"),
        )
    )
    # A floor of no GPUs asks for no class.
    assert_equal(len(catalog_notes(other, none, Optional[AgentPins]())), 0)
    # A floor named by a variant of the family is the family.
    var variant = _floor(1, "nvidia-a100-sxm4-80gb")
    var family = List[Offer]()
    family.append(_priced("gpu-1"))
    family[0].accelerator = accel("nvidia-a100", 1)
    assert_equal(len(catalog_notes(family, variant, Optional[AgentPins]())), 0)

    var pins = List[String]()
    pins.append("x86_64")
    var unpinned = List[Offer]()
    unpinned.append(_priced("gpu-1"))
    unpinned.append(_priced("gpu-2"))
    unpinned.append(_priced("gpu-3"))
    unpinned[1].arch = "aarch64"
    unpinned[2].arch = "arm64"
    var pinned_notes = catalog_notes(unpinned, none, Optional[AgentPins](AgentPins(pins.copy())))
    assert_true(
        _same(
            pinned_notes,
            _texts(
                "catalog: gpu-2 is for the architecture arm64, which has no agent pin (agent.arm64)"
            ),
        )
    )
    var arm_pin = List[String]()
    arm_pin.append("arm64")
    arm_pin.append("x86_64")
    assert_equal(
        len(catalog_notes(unpinned, none, Optional[AgentPins](AgentPins(arm_pin^)))), 0
    )

    var all = List[Offer]()
    all.append(_priced("gpu-1"))
    all[0].price_cents_per_hour = Optional[UInt64]()
    all[0].accelerator = accel("nvidia-h100", 1)
    all[0].arch = "arm64"
    var every = catalog_notes(all, floor_two, Optional[AgentPins](AgentPins(pins^)))
    assert_true(
        _same(
            every,
            _texts(
                "catalog: gpu-1 has no price",
                "catalog: gpu-1 has 1 gpus, below the pool floor of 2",
                "catalog: gpu-1 has gpus of another class than the pool's",
                "catalog: gpu-1 is for the architecture arm64, which has no agent pin (agent.arm64)",
            ),
        ),
        _text(every),
    )


def test_a_failed_catalog_is_the_credentials_reason_and_runs_no_provider_checks() raises:
    """(new) The provider half of a pass whose catalog cannot be had fails the
    credentials with `credentials: failed (<the provider's words>)`, has no
    offers and no notes, and does not run the provider's own checks (a refused key
    would fail each of them the same way); a catalog that is had gives its offers,
    its notes and the provider's checks, as they came."""
    var cloud = _Cloud()
    cloud.state[].catalog_error = Optional[String]("the key was refused")
    cloud.state[].checks.append(CheckResult.held("types"))
    var failed = provider_checks(
        cloud.copy(), _floor(0), Optional[AgentPins](), CancellationToken.never()
    )
    assert_equal(failed.credentials.value(), "credentials: failed (the key was refused)")
    assert_equal(len(failed.offers), 0)
    assert_equal(len(failed.notes), 0)
    assert_equal(len(failed.checks), 0)
    assert_equal(cloud.state[].catalog_calls, 1)
    assert_equal(cloud.state[].checks_calls, 0)

    cloud.state[].catalog_error = Optional[String]()
    cloud.state[].offers.append(_priced("gpu-1"))
    var unpriced = _priced("gpu-2")
    unpriced.price_cents_per_hour = Optional[UInt64]()
    cloud.state[].offers.append(unpriced^)
    var held = provider_checks(
        cloud.copy(), _floor(0), Optional[AgentPins](), CancellationToken.never()
    )
    assert_false(Bool(held.credentials))
    assert_equal(len(held.offers), 2)
    assert_true(_same(held.notes, _texts("catalog: gpu-2 has no price")))
    assert_equal(len(held.checks), 1)
    assert_true(held.checks[0] == CheckResult.held("types"))
    assert_equal(cloud.state[].catalog_calls, 2)
    assert_equal(cloud.state[].checks_calls, 1)


def test_a_provider_with_no_checks_of_its_own_shows_none() raises:
    """(ported) A provider that keeps the default of the hook passes on its
    catalog alone: the pass has no provider checks, the pool is available and the
    offers are the catalog's."""
    var cloud = _Cloud()
    cloud.state[].offers.append(_priced("gpu-1"))
    var health = SharedHealth()
    var clock = ManualClock(1_000 * _MS_NS)
    var checker = Checker[_Cloud, _Mode, ManualClock](
        pool=String("burst"),
        provider=cloud.copy(),
        mode=Optional[_Mode](_Mode()),
        mode_error=Optional[NetworkError](),
        floor=_floor(0),
        pins=Optional[AgentPins](),
        clock=clock.copy(),
        health=health.copy(),
        journal=Journal.recording(),
    )
    assert_true(checker.once())
    var seen = health.snapshot()
    assert_true(seen.state() == State.Available)
    assert_equal(len(seen.provider), 0)
    assert_equal(len(seen.reasons()), 0)
    assert_equal(len(seen.offers), 1)
    assert_true(seen.credentials.value().at == _at(1_000))


def _checker(
    cloud: _Cloud,
    mode: _Mode,
    clock: ManualClock,
    health: SharedHealth,
    journal: Journal,
) raises -> Checker[_Cloud, _Mode, ManualClock]:
    return Checker[_Cloud, _Mode, ManualClock](
        pool=String("burst"),
        provider=cloud.copy(),
        mode=Optional[_Mode](mode.copy()),
        mode_error=Optional[NetworkError](),
        floor=_floor(0),
        pins=Optional[AgentPins](),
        clock=clock.copy(),
        health=health.copy(),
        journal=journal.copy(),
    )


def test_step_runs_a_pass_only_when_due_by_the_manual_clock() raises:
    """(new) A step runs a pass at once for a new schedule and not again until
    the healthy period (60 s) has passed by the injected clock; after a failed
    pass the next is due 10 s later, the one after that 20 s later; nothing
    reads the system clock."""
    var cloud = _Cloud()
    cloud.state[].offers.append(_priced("gpu-1"))
    var mode = _Mode()
    var clock = ManualClock(1_000 * _MS_NS)
    var health = SharedHealth()
    var checker = _checker(cloud, mode, clock, health, Journal.recording())
    var schedule = Schedule.first(_at(1_000))
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 1)
    assert_equal(mode.seen[].asked, 1)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 1)
    clock.advance_ns(60 * _SECOND_NS - _MS_NS)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 1)
    clock.advance_ns(_MS_NS)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 2)
    assert_equal(health.snapshot().passes, UInt64(2))

    cloud.state[].catalog_error = Optional[String]("the key was refused")
    clock.advance_ns(60 * _SECOND_NS)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 3)
    clock.advance_ns(10 * _SECOND_NS - _MS_NS)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 3)
    clock.advance_ns(_MS_NS)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 4)
    clock.advance_ns(20 * _SECOND_NS - _MS_NS)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 4)
    clock.advance_ns(_MS_NS)
    checker.step(schedule)
    assert_equal(cloud.state[].catalog_calls, 5)
    assert_equal(health.snapshot().passes, UInt64(5))


def test_a_pass_that_changes_the_state_logs_the_transition() raises:
    """(new) The first pass that holds logs that the pool passed its checks;
    a second pass that holds says nothing; a pass that fails after it logs the
    reasons; a pass that fails again in the same state says nothing; a first
    pass that fails logs the reasons at once."""
    var cloud = _Cloud()
    cloud.state[].offers.append(_priced("gpu-1"))
    var mode = _Mode()
    var clock = ManualClock(1_000 * _MS_NS)
    var journal = Journal.recording()
    var checker = _checker(cloud, mode, clock, SharedHealth(), journal)
    assert_true(checker.once())
    var lines = journal.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "INFO the pool passed its checks (pool burst)")
    assert_true(checker.once())
    assert_equal(len(journal.lines()), 1)

    mode.seen[].failure = Optional[String]("no key can be made")
    cloud.state[].offers = List[Offer]()
    assert_false(checker.once())
    lines = journal.lines()
    assert_equal(len(lines), 2)
    assert_equal(
        lines[1],
        "WARN the pool fails its checks (pool burst): catalog: no offers; network: no key can be made",
    )
    assert_false(checker.once())
    assert_equal(len(journal.lines()), 2)

    var fresh_journal = Journal.recording()
    var fresh = _checker(cloud, mode, clock, SharedHealth(), fresh_journal)
    assert_false(fresh.once())
    var fresh_lines = fresh_journal.lines()
    assert_equal(len(fresh_lines), 1)
    assert_equal(
        fresh_lines[0],
        "WARN the pool fails its checks (pool burst): catalog: no offers; network: no key can be made",
    )


def test_a_network_mode_that_could_not_be_built_fails_the_network_check() raises:
    """(new) A pool whose network mode could not be built fails the network half
    of each pass with the mode's own error (`network: <why>`), whatever the
    provider says, so the pool stays unavailable; a mode whose check fails does
    the same, and a mode whose check holds adds no reason."""
    var cloud = _Cloud()
    cloud.state[].offers.append(_priced("gpu-1"))
    var health = SharedHealth()
    var unbuilt = Checker[_Cloud, _Mode, ManualClock](
        pool=String("burst"),
        provider=cloud.copy(),
        mode=Optional[_Mode](),
        mode_error=Optional[NetworkError](
            NetworkError.Misconfigured(
                String("server.advertise_url is not set, so a launched host has nowhere to dial")
            )
        ),
        floor=_floor(0),
        pins=Optional[AgentPins](),
        clock=ManualClock(1_000 * _MS_NS),
        health=health.copy(),
        journal=Journal.recording(),
    )
    assert_false(unbuilt.once())
    var seen = health.snapshot()
    assert_true(seen.state() == State.Unavailable)
    assert_true(
        _same(
            seen.reasons(),
            _texts(
                "network: server.advertise_url is not set, so a launched host has nowhere to dial"
            ),
        )
    )
    assert_false(Bool(seen.credentials.value().reason))
    assert_equal(
        seen.network.value().reason.value(),
        "network: server.advertise_url is not set, so a launched host has nowhere to dial",
    )

    var mode = _Mode()
    mode.seen[].failure = Optional[String]("no key can be made")
    var failing_health = SharedHealth()
    var failing = _checker(
        cloud, mode, ManualClock(1_000 * _MS_NS), failing_health, Journal.recording()
    )
    assert_false(failing.once())
    assert_true(
        _same(failing_health.snapshot().reasons(), _texts("network: no key can be made"))
    )
    mode.seen[].failure = Optional[String]()
    assert_true(failing.once())
    assert_equal(len(failing_health.snapshot().reasons()), 0)


def test_a_pool_with_neither_a_mode_nor_a_reason_adds_no_network_reason() raises:
    """(new) A pool that holds no network mode and no error for it adds no
    reason of the network half: the pass holds when the provider's checks do."""
    var cloud = _Cloud()
    cloud.state[].offers.append(_priced("gpu-1"))
    var health = SharedHealth()
    var bare = Checker[_Cloud, _Mode, ManualClock](
        pool=String("burst"),
        provider=cloud.copy(),
        mode=Optional[_Mode](),
        mode_error=Optional[NetworkError](),
        floor=_floor(0),
        pins=Optional[AgentPins](),
        clock=ManualClock(1_000 * _MS_NS),
        health=health.copy(),
        journal=Journal.recording(),
    )
    assert_true(bare.once())
    assert_equal(len(health.snapshot().reasons()), 0)


def main() raises:
    test_a_failing_pool_backs_off_to_five_minutes_and_a_pass_that_holds_resets_it()
    print("test_a_failing_pool_backs_off_to_five_minutes_and_a_pass_that_holds_resets_it: PASS")
    test_the_scaler_reads_the_state_of_the_checks()
    print("test_the_scaler_reads_the_state_of_the_checks: PASS")
    test_for_scaler_maps_every_state_to_the_same_named_health()
    print("test_for_scaler_maps_every_state_to_the_same_named_health: PASS")
    test_a_pool_is_checking_until_one_pass_is_recorded()
    print("test_a_pool_is_checking_until_one_pass_is_recorded: PASS")
    test_reasons_come_in_the_order_credentials_notes_provider_network()
    print("test_reasons_come_in_the_order_credentials_notes_provider_network: PASS")
    test_a_catalog_that_could_not_be_had_keeps_the_last_offers()
    print("test_a_catalog_that_could_not_be_had_keeps_the_last_offers: PASS")
    test_the_catalog_notes_say_each_defect_once()
    print("test_the_catalog_notes_say_each_defect_once: PASS")
    test_a_failed_catalog_is_the_credentials_reason_and_runs_no_provider_checks()
    print("test_a_failed_catalog_is_the_credentials_reason_and_runs_no_provider_checks: PASS")
    test_a_provider_with_no_checks_of_its_own_shows_none()
    print("test_a_provider_with_no_checks_of_its_own_shows_none: PASS")
    test_step_runs_a_pass_only_when_due_by_the_manual_clock()
    print("test_step_runs_a_pass_only_when_due_by_the_manual_clock: PASS")
    test_a_pass_that_changes_the_state_logs_the_transition()
    print("test_a_pass_that_changes_the_state_logs_the_transition: PASS")
    test_a_network_mode_that_could_not_be_built_fails_the_network_check()
    print("test_a_network_mode_that_could_not_be_built_fails_the_network_check: PASS")
    test_a_pool_with_neither_a_mode_nor_a_reason_adds_no_network_reason()
    print("test_a_pool_with_neither_a_mode_nor_a_reason_adds_no_network_reason: PASS")
