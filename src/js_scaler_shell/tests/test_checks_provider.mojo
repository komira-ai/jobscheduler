# =============================================================================
# test_checks_provider.mojo: the provider's own live checks behind the pool's
# check loop: the Lambda provider over the in-memory account, with time a manual
# clock. Nothing reaches a real cloud, and no check writes to the account.
#
# The port of crates/js-lease-server/tests/server/pools_provider_checks.rs (all
# four tests by name, less the status page and JSON the Rust server renders,
# which are the server's, steps J29 and J32). The pool is a `Checker` over the
# provider of the lambdalabs package's rig (`js_provider_lambdalabs.rig`: the
# account of the lambdalabs tests, its key `fixture-key`, its two regions and its
# ruleset `js-sched-one-noinbound`), and a network mode that always holds. What
# the status route showed as the pool's `state`, `reasons` and `provider_checks`
# is read from the shared `Health` the checker fills.
#
# The API assumed of the rig is the one `js_provider_lambdalabs/tests/test_checks.mojo`
# uses: `rig(config)`, `rig_with(config, table)`, `config(max)`, the constants
# `SCHEDULER` and `TABLE`, and `Rig.fake` and `Rig.provider`
# (`LambdaProvider[FakeLambda, ManualClock]`). The checker's API is the one of
# `test_checks.mojo`.
#
# Catches: a ruleset with rules that only shows on the first launch, a failure
# that never clears, a typo in the `types` table that the pool silently ignores,
# a check that makes what a launch would make (a key, a ruleset, a launch), a
# note that does not reach the pool's health, and a provider that has to be
# retried at the wrong time.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_elastic import BootStep, HostName, SchedulerId
from js_network import Contribution, LaunchCtx, NetworkError, NetworkMode
from js_provider_lambdalabs import ApiError, Call, ErrorCode, FakeLambda, LambdaProvider
from js_provider_lambdalabs.config import ElasticConfig
from js_provider_lambdalabs.rig import SCHEDULER, TABLE, Rig, config, rig, rig_with
from js_scaler_shell.checks import (
    AgentPins,
    Checked,
    Checker,
    Health,
    Schedule,
    SharedHealth,
    State,
)
from js_scaler_shell.journal import Journal
from js_scaler_shell.kinds import Floor
from js_types import Model, Timestamp

comptime _RULESET = "js-sched-one-noinbound"
comptime _SECOND_NS: UInt64 = 1_000_000_000
comptime _MS_NS: UInt64 = 1_000_000


struct _Holds(NetworkMode, Copyable, Movable):
    """A network mode whose check always holds."""

    def __init__(out self):
        pass

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        return Contribution.empty()

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        return List[BootStep]()

    def check(self) raises NetworkError:
        pass

    def forget(self, host: HostName) raises NetworkError:
        pass


comptime _Pool = Checker[LambdaProvider[FakeLambda, ManualClock], _Holds, ManualClock]


def _account_key() raises -> ElasticConfig:
    return ElasticConfig.with_account_key(SchedulerId.new(SCHEDULER), 5)


def _api_error() -> ApiError:
    return ApiError.Api(403, ErrorCode.Forbidden(), Optional[String]())


def _writes(fake: FakeLambda) -> Int:
    """How many calls that write to the account were made: key and ruleset
    creations."""
    return fake.count(Call.CreateSshKey) + fake.count(Call.CreateFirewallRuleset)


def _pool(r: Rig, clock: ManualClock, health: SharedHealth) raises -> _Pool:
    return _Pool(
        pool=String("provider-checks"),
        provider=r.provider.copy(),
        mode=Optional[_Holds](_Holds()),
        mode_error=Optional[NetworkError](),
        floor=Floor(gpus=0, gpu_class=Optional[Model]()),
        pins=Optional[AgentPins](),
        clock=clock.copy(),
        health=health.copy(),
        journal=Journal.recording(),
    )


def _check(health: Health, name: String) raises -> Checked:
    """The one check `name` of the provider in `health`."""
    var found = List[Checked]()
    for each in health.provider:
        if each.name == name:
            found.append(each.copy())
    assert_equal(len(found), 1, name + " in " + String(len(health.provider)) + " checks")
    return found[0].copy()


def test_a_ruleset_with_a_rule_makes_the_pool_unavailable_before_any_acquire() raises:
    """(ported) A ruleset that holds a rule makes the pool unavailable on its
    first pass, before any acquire: the one reason is the design's `firewall: ...`
    line, the firewall check failed with it, the other two held, and nothing was
    launched or made. Emptying the ruleset makes the pool available at the retry
    10 s later by the injected clock, and not before."""
    var r = rig(config(5))
    r.fake.add_ssh_key("fixture-key")
    var id = r.fake.add_firewall_ruleset(_RULESET, "region-a", 1)
    _ = r.fake.add_firewall_ruleset(_RULESET, "region-b", 0)
    var clock = ManualClock(1_000_000 * _MS_NS)
    var health = SharedHealth()
    var pool = _pool(r, clock, health)
    var schedule = Schedule.first(Timestamp.from_millis(1_000_000))

    pool.step(schedule)
    var seen = health.snapshot()
    var reason = String(
        "firewall: the ruleset " + _RULESET + " holds 1 rules; it must hold none (region region-a)"
    )
    assert_true(seen.state() == State.Unavailable)
    assert_equal(len(seen.reasons()), 1)
    assert_equal(seen.reasons()[0], reason)
    assert_equal(_check(seen, "firewall").verdict.reason.value(), reason)
    assert_false(Bool(_check(seen, "types").verdict.reason))
    assert_false(Bool(_check(seen, "ssh_key").verdict.reason))
    assert_equal(r.fake.launched(), 0)
    assert_equal(_writes(r.fake), 0)

    r.fake.set_firewall_rules(id, 0)
    clock.advance_ns(10 * _SECOND_NS - _MS_NS)
    pool.step(schedule)
    assert_equal(health.snapshot().passes, UInt64(1))
    assert_true(health.snapshot().state() == State.Unavailable)
    clock.advance_ns(_MS_NS)
    pool.step(schedule)
    var cleared = health.snapshot()
    assert_equal(cleared.passes, UInt64(2))
    assert_true(cleared.state() == State.Available)
    assert_false(Bool(_check(cleared, "firewall").verdict.reason))
    assert_equal(len(cleared.reasons()), 0)
    assert_equal(r.fake.launched(), 0)


def test_a_typod_types_row_is_named_in_the_pool_reasons() raises:
    """(ported) A typo'd `types` row is named in the pool's reasons and on its
    check, in the design's words, and the pool stays unavailable until the row is
    right (the second pass, the schedule's retry, reads the same account)."""
    var typo = String(TABLE) + '\n[[option]]\ninstance_type = "gpu_9x_x"\n'
    var r = rig_with(config(5), typo)
    r.fake.add_ssh_key("fixture-key")
    var clock = ManualClock(1_000_000 * _MS_NS)
    var health = SharedHealth()
    var pool = _pool(r, clock, health)
    var schedule = Schedule.first(Timestamp.from_millis(1_000_000))
    pool.step(schedule)
    var seen = health.snapshot()
    var reason = String("catalog: gpu_9x_x is not offered")
    assert_true(seen.state() == State.Unavailable)
    assert_equal(len(seen.reasons()), 1)
    assert_equal(seen.reasons()[0], reason)
    assert_equal(_check(seen, "types").verdict.reason.value(), reason)
    clock.advance_ns(10 * _SECOND_NS)
    pool.step(schedule)
    assert_equal(health.snapshot().passes, UInt64(2))
    assert_true(health.snapshot().state() == State.Unavailable)
    assert_equal(health.snapshot().reasons()[0], reason)


def test_the_ssh_key_and_firewall_checks_show_and_make_nothing() raises:
    """(ported) An account with three keys and none of ours makes the pool
    unavailable with `provider.ssh_key: account has 3 keys; name one`, the check
    with no note; an account with none leaves the pool available, the key check
    says a launch will create the key and the firewall check says the ruleset will
    be made, and the account is left as it was: no key, no ruleset, no create
    call, no launch."""
    var crowded = rig(_account_key())
    for key in ["a", "b", "c"]:
        crowded.fake.add_ssh_key(key)
    var crowded_health = SharedHealth()
    var crowded_pool = _pool(crowded, ManualClock(1_000_000 * _MS_NS), crowded_health)
    var crowded_schedule = Schedule.first(Timestamp.from_millis(1_000_000))
    crowded_pool.step(crowded_schedule)
    var seen = crowded_health.snapshot()
    var reason = String("provider.ssh_key: account has 3 keys; name one")
    assert_true(seen.state() == State.Unavailable)
    assert_equal(len(seen.reasons()), 1)
    assert_equal(seen.reasons()[0], reason)
    assert_equal(_check(seen, "ssh_key").verdict.reason.value(), reason)
    assert_false(Bool(_check(seen, "ssh_key").note))
    assert_equal(_writes(crowded.fake), 0)

    var empty = rig(_account_key())
    var empty_health = SharedHealth()
    var empty_pool = _pool(empty, ManualClock(1_000_000 * _MS_NS), empty_health)
    var empty_schedule = Schedule.first(Timestamp.from_millis(1_000_000))
    empty_pool.step(empty_schedule)
    var held = empty_health.snapshot()
    assert_true(held.state() == State.Available)
    assert_equal(
        _check(held, "ssh_key").note.value(),
        "account has 0 keys; a launch will create js-sched-one",
    )
    assert_equal(
        _check(held, "firewall").note.value(),
        _RULESET + " will be created in region-a, region-b",
    )
    assert_equal(len(empty.fake.ssh_keys()), 0)
    assert_equal(len(empty.fake.firewall_rulesets()), 0)
    assert_equal(_writes(empty.fake), 0)
    assert_equal(empty.fake.launched(), 0)


def test_the_health_shows_the_providers_checks_in_its_order_and_none_behind_a_refused_key() raises:
    """(new) The names of the provider's checks in the pool's health are exactly
    the provider's, in its order: types, ssh_key, firewall; a failed catalog call
    (the account's key refused) shows none of them and the credentials reason
    instead."""
    var r = rig(config(5))
    r.fake.add_ssh_key("fixture-key")
    var health = SharedHealth()
    var pool = _pool(r, ManualClock(1_000_000 * _MS_NS), health)
    assert_true(pool.once())
    var seen = health.snapshot()
    assert_equal(len(seen.provider), 3)
    assert_equal(seen.provider[0].name, "types")
    assert_equal(seen.provider[1].name, "ssh_key")
    assert_equal(seen.provider[2].name, "firewall")
    assert_true(seen.state() == State.Available)

    var broken = rig(config(5))
    broken.fake.fail_next(Call.InstanceTypes, _api_error())
    var broken_health = SharedHealth()
    var broken_pool = _pool(broken, ManualClock(1_000_000 * _MS_NS), broken_health)
    assert_false(broken_pool.once())
    var refused = broken_health.snapshot()
    assert_equal(len(refused.provider), 0)
    assert_equal(len(refused.reasons()), 1)
    assert_true(refused.reasons()[0].startswith("credentials: failed ("))


def main() raises:
    test_a_ruleset_with_a_rule_makes_the_pool_unavailable_before_any_acquire()
    print("test_a_ruleset_with_a_rule_makes_the_pool_unavailable_before_any_acquire: PASS")
    test_a_typod_types_row_is_named_in_the_pool_reasons()
    print("test_a_typod_types_row_is_named_in_the_pool_reasons: PASS")
    test_the_ssh_key_and_firewall_checks_show_and_make_nothing()
    print("test_the_ssh_key_and_firewall_checks_show_and_make_nothing: PASS")
    test_the_health_shows_the_providers_checks_in_its_order_and_none_behind_a_refused_key()
    print("test_the_health_shows_the_providers_checks_in_its_order_and_none_behind_a_refused_key: PASS")
