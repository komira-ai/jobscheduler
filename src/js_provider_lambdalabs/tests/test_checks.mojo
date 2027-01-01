# =============================================================================
# test_checks.mojo: the live checks of the provider over the in-memory account:
# each one holds and fails with the design's words, and none of them writes.
#
# The port of crates/js-provider-lambdalabs/tests/offline/checks.rs, all seven
# tests by name. `a_types_row_the_catalog_drops_is_logged_by_name` read the
# warning from a captured `tracing` subscriber; here the words the provider
# logs are the data `select.offers` returns in `Offered.faults` (the provider
# logs each of them), and the catalog of the provider is asserted beside it
# (the log line itself is not captured: komira's log writes to stderr). The
# clock of the rig is a manual one that no check reads.
# =============================================================================

from std.testing import assert_equal, assert_true

from async_api.token import CancellationToken

from js_elastic import CheckResult, SchedulerId, block_on

from js_provider_lambdalabs import ApiError, Architecture, Call, ErrorCode, FakeLambda
from js_provider_lambdalabs.config import ElasticConfig
from js_provider_lambdalabs.options import OptionTable
from js_provider_lambdalabs.rig import SCHEDULER, TABLE, Rig, config, offer, offers, rig, rig_with
from js_provider_lambdalabs.select import offers as select_offers

comptime _RULESET = "js-sched-one-noinbound"


def _account_key() raises -> ElasticConfig:
    return ElasticConfig.with_account_key(SchedulerId.new(SCHEDULER), 5)


def _named(results: List[CheckResult], name: String) raises -> CheckResult:
    """The one result named `name` among `results`."""
    var found = List[CheckResult]()
    for result in results:
        if result.name == name:
            found.append(result.copy())
    assert_equal(len(found), 1, name + " in " + String(len(results)) + " results")
    return found[0].copy()


def _failed(name: String, reason: String) -> CheckResult:
    return CheckResult.failed(name, reason)


def _api_error() -> ApiError:
    return ApiError.Api(403, ErrorCode.Forbidden(), Optional[String]())


def _writes(fake: FakeLambda) -> Int:
    """How many calls that write to the account were made: key and ruleset
    creations."""
    return fake.count(Call.CreateSshKey) + fake.count(Call.CreateFirewallRuleset)


def _check(r: Rig, name: String) raises -> CheckResult:
    return _named(r.provider.checks(), name)


def test_a_ready_account_passes_every_check() raises:
    """A ready account passes the three checks, in the design's order (types,
    ssh_key, firewall), with no note, and the checks made list calls only."""
    var r = rig(config(5))
    r.fake.add_ssh_key("fixture-key")
    _ = r.fake.add_firewall_ruleset(_RULESET, "region-a", 0)
    _ = r.fake.add_firewall_ruleset(_RULESET, "region-b", 0)
    var results = r.provider.checks()
    assert_equal(len(results), 3)
    assert_true(results[0] == CheckResult.held("types"))
    assert_true(results[1] == CheckResult.held("ssh_key"))
    assert_true(results[2] == CheckResult.held("firewall"))
    assert_equal(_writes(r.fake), 0)


def test_a_typod_types_row_is_named() raises:
    """A `types` row that names no type of the catalog is named with the
    design's words; a type the API offers and the catalog table does not know
    is named; one whose GPU count in the API contradicts the table is named; a
    failed catalog call fails the check with the error, and then a ruleset with
    rules in any region counts (the regions are not known)."""
    var typo = String(TABLE) + '\n[[option]]\ninstance_type = "gpu_9x_x"\n'
    var first = rig_with(config(5), typo)
    assert_true(_check(first, "types") == _failed("types", "catalog: gpu_9x_x is not offered"))

    var unknown = String(TABLE) + '\n[[option]]\ninstance_type = "gpu_1x_rtx6000"\n'
    var second = rig_with(config(5), unknown)
    var types = offers()
    types.append(offer("gpu_1x_rtx6000", 50, 1, Architecture.X86_64(), ["region-a"]))
    second.fake.set_offers(types^)
    assert_true(
        _check(second, "types") == _failed("types", "catalog: gpu_1x_rtx6000 is not in the catalog table")
    )

    var third = rig_with(config(5), TABLE)
    var contradicted = offers()
    contradicted[1].gpus = 4
    third.fake.set_offers(contradicted^)
    assert_true(
        _check(third, "types") == _failed("types", "catalog: gpu_8x_h100_sxm5 has 4 gpus in the catalog, not 8")
    )

    var fourth = rig(config(5))
    _ = fourth.fake.add_firewall_ruleset(_RULESET, "region-z", 2)
    fourth.fake.fail_next(Call.InstanceTypes, _api_error())
    var results = fourth.provider.checks()
    assert_true(_named(results, "types") == _failed("types", "catalog: " + String(_api_error())))
    assert_true(
        _named(results, "firewall")
        == _failed(
            "firewall",
            "firewall: the ruleset " + _RULESET + " holds 2 rules; it must hold none (region region-z)",
        )
    )


def test_the_ssh_key_check_applies_the_rule_of_a_launch_and_makes_nothing() raises:
    """A configured key must be on the account; with none configured the key
    named for the scheduler wins among several, the only key passes, several
    with none of our name fail with the design's words, an account with none
    passes with a note that a launch will make one, a failed list fails with the
    error; nothing is made."""
    var r = rig(config(5))
    assert_true(
        _check(r, "ssh_key") == _failed("ssh_key", "provider.ssh_key: key fixture-key is not on the account")
    )
    r.fake.add_ssh_key("fixture-key")
    assert_true(_check(r, "ssh_key") == CheckResult.held("ssh_key"))

    var keyless = rig(_account_key())
    assert_true(
        _check(keyless, "ssh_key")
        == CheckResult.held_noting("ssh_key", "account has 0 keys; a launch will create js-sched-one")
    )
    assert_equal(len(keyless.fake.ssh_keys()), 0)
    assert_equal(_writes(keyless.fake), 0)
    keyless.fake.add_ssh_key("only")
    assert_true(_check(keyless, "ssh_key") == CheckResult.held("ssh_key"))
    keyless.fake.add_ssh_key("second")
    keyless.fake.add_ssh_key("third")
    assert_true(
        _check(keyless, "ssh_key") == _failed("ssh_key", "provider.ssh_key: account has 3 keys; name one")
    )
    keyless.fake.add_ssh_key("js-sched-one")
    assert_true(_check(keyless, "ssh_key") == CheckResult.held("ssh_key"))

    var broken = rig(_account_key())
    broken.fake.fail_next(Call.ListSshKeys, _api_error())
    assert_true(_check(broken, "ssh_key") == _failed("ssh_key", "provider.ssh_key: " + String(_api_error())))
    assert_equal(_writes(broken.fake), 0)


def test_the_firewall_check_lists_rulesets_per_region_and_makes_nothing() raises:
    """An absent ruleset passes with a note naming the regions it will be made
    in; an empty one passes; one that holds rules fails naming the ruleset, the
    count and the region; rules in a region the pool does not use are not looked
    at when regions are configured; a failed list fails the check; nothing is
    created."""
    var r = rig(config(5))
    assert_true(
        _check(r, "firewall") == CheckResult.held_noting("firewall", _RULESET + " will be created in region-a, region-b")
    )
    assert_equal(len(r.fake.firewall_rulesets()), 0)
    assert_equal(_writes(r.fake), 0)
    _ = r.fake.add_firewall_ruleset(_RULESET, "region-a", 0)
    assert_true(
        _check(r, "firewall") == CheckResult.held_noting("firewall", _RULESET + " will be created in region-b")
    )
    var id = r.fake.add_firewall_ruleset(_RULESET, "region-b", 0)
    assert_true(_check(r, "firewall") == CheckResult.held("firewall"))
    r.fake.set_firewall_rules(id, 2)
    assert_true(
        _check(r, "firewall")
        == _failed(
            "firewall",
            "firewall: the ruleset " + _RULESET + " holds 2 rules; it must hold none (region region-b)",
        )
    )
    assert_equal(_writes(r.fake), 0)

    var only_a = rig(config(5).regions(["region-a"]))
    _ = only_a.fake.add_firewall_ruleset(_RULESET, "region-a", 0)
    _ = only_a.fake.add_firewall_ruleset(_RULESET, "region-b", 3)
    assert_true(_check(only_a, "firewall") == CheckResult.held("firewall"))

    var broken = rig(config(5))
    broken.fake.fail_next(Call.ListFirewallRulesets, _api_error())
    assert_true(_check(broken, "firewall") == _failed("firewall", "firewall: " + String(_api_error())))


def test_a_pass_of_checks_on_an_empty_account_only_reads() raises:
    """On an empty account where every check has something to make, a pass of
    the checks makes no key, no ruleset and no launch, and the only calls are
    the instance types, the keys list and the rulesets list."""
    var r = rig(_account_key())
    var results = r.provider.checks()
    assert_equal(len(results), 3)
    for result in results:
        assert_true(not result.failure, String(result))
    assert_equal(_writes(r.fake), 0)
    assert_equal(r.fake.launched(), 0)
    assert_equal(len(r.fake.ssh_keys()), 0)
    assert_equal(len(r.fake.firewall_rulesets()), 0)
    for call in r.fake.calls():
        assert_true(
            call == Call.InstanceTypes or call == Call.ListSshKeys or call == Call.ListFirewallRulesets,
            String(call),
        )


def test_a_types_row_the_catalog_drops_is_named_in_the_faults() raises:
    """A typo'd `types` row is left out of the catalog with its name in the
    faults the offers carry (the words the provider logs), and the offers of
    the good rows (three: the 1-GPU type in two regions and the 8-GPU type in
    one) are still returned."""
    var typo = String(TABLE) + '\n[[option]]\ninstance_type = "gpu_9x_x"\n'
    var r = rig_with(config(5), typo)
    var catalog = block_on(r.provider.catalog(), CancellationToken.never())
    assert_equal(len(catalog), 3)
    var found = select_offers(OptionTable.parse(typo), offers(), Optional[List[String]]())
    assert_equal(len(found.faults), 1)
    assert_equal(found.faults[0], "gpu_9x_x is not offered")
    assert_equal(len(found.offers), 3)


def test_a_scheduler_id_too_long_to_name_a_key_or_a_ruleset_fails_both_checks() raises:
    """A scheduler id of 62 bytes fails both checks with the words a launch
    refuses with and nothing is made."""
    var long = String("")
    for _ in range(62):
        long += "s"
    var r = rig(ElasticConfig.with_account_key(SchedulerId.new(long), 5))
    var results = r.provider.checks()
    assert_true(
        _named(results, "ssh_key")
        == _failed("ssh_key", "provider.ssh_key: the scheduler id is too long to name a key; name one")
    )
    assert_true(
        _named(results, "firewall")
        == _failed("firewall", "firewall: the scheduler id is too long for a ruleset name of 64 characters")
    )
    assert_equal(_writes(r.fake), 0)


def main() raises:
    test_a_ready_account_passes_every_check()
    test_a_typod_types_row_is_named()
    test_the_ssh_key_check_applies_the_rule_of_a_launch_and_makes_nothing()
    test_the_firewall_check_lists_rulesets_per_region_and_makes_nothing()
    test_a_pass_of_checks_on_an_empty_account_only_reads()
    test_a_types_row_the_catalog_drops_is_named_in_the_faults()
    test_a_scheduler_id_too_long_to_name_a_key_or_a_ruleset_fails_both_checks()
    print("test_checks: PASS")
