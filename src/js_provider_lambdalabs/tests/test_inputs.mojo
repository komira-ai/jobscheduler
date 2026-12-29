# =============================================================================
# test_inputs.mojo: what a launch carries besides its type and name: the
# payload as user data, the no-inbound firewall ruleset of its region and one
# ssh key.
#
# The port of crates/js-provider-lambdalabs/tests/offline/inputs.rs, all
# nineteen tests by name. `PrepareError` has the kinds `Api(ApiError)`,
# `FirewallName`, `FirewallRules(name, rules)`, `KeyName` and `SshKeys(count)`
# (static constructors of those names, `Equatable`, `Writable` as the sentence
# the Rust `Display` gives); `LambdaProvider.ensure_firewall(region)` and
# `ssh_key()` raise it. The Rust `catalog` helper that awaits the provider's
# catalog is `block_on(provider.catalog(), CancellationToken.never())`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import (
    Acquired,
    BootPayload,
    Reason,
    Refusal,
    RefusalCode,
    SchedulerId,
    block_on,
)

from js_provider_lambdalabs import ApiError, Call, ErrorCode
from js_provider_lambdalabs.config import ElasticConfig
from js_provider_lambdalabs.prepare import PrepareError
from js_provider_lambdalabs.rig import (
    INTERVAL_MS,
    KEY,
    SCHEDULER,
    Rig,
    ask,
    ask_as,
    candidate,
    live,
    rig,
)

comptime _MS: UInt64 = 1_000_000


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _ruleset_name() -> String:
    return "js-" + String(SCHEDULER) + "-noinbound"


def _key_name() -> String:
    return "js-" + String(SCHEDULER)


def _keyless_for(scheduler: String) raises -> ElasticConfig:
    """A live config that names no ssh key."""
    return ElasticConfig.with_account_key(SchedulerId.new(scheduler), 5).enable().live().launch_interval_ms(INTERVAL_MS)


def _keyless() raises -> ElasticConfig:
    return _keyless_for(SCHEDULER)


def _down() -> ApiError:
    return ApiError.Transport("down")


def _advance(r: Rig):
    r.clock.advance_ns(INTERVAL_MS * _MS)


def _ensure_firewall(r: Rig, region: String) raises -> Optional[PrepareError]:
    """The error of `ensure_firewall`, none when it answers."""
    try:
        _ = r.provider.ensure_firewall(region)
    except e:
        return Optional[PrepareError](e^)
    return None


def _ssh_key(r: Rig) raises -> Optional[PrepareError]:
    """The error of `ssh_key`, none when it answers."""
    try:
        _ = r.provider.ssh_key()
    except e:
        return Optional[PrepareError](e^)
    return None


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def test_the_payload_is_delivered_as_user_data_and_an_empty_payload_sends_none() raises:
    """A payload reaches the launch as user data, byte for byte; a request with
    no payload sends no user data."""
    var r = rig(live(5))
    var request = ask("a")
    request.payload = BootPayload("#!/bin/sh\necho hello\n")
    assert_true(r.provider.acquire(request).is_accepted())
    _advance(r)
    assert_true(r.provider.acquire(ask("b")).is_accepted())
    var sent = r.fake.launches()
    assert_equal(sent[0].user_data().value(), "#!/bin/sh\necho hello\n")
    assert_false(Bool(sent[1].user_data()))


def test_every_launch_attaches_the_no_inbound_ruleset_of_its_own_region() raises:
    """Each launch attaches the one ruleset of the scheduler's name made in the
    region it launches in, with no rules, and two regions have two rulesets."""
    var r = rig(live(5))
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    _advance(r)
    var elsewhere = ask("b")
    elsewhere.offer = candidate("region-b")
    assert_true(r.provider.acquire(elsewhere).is_accepted())
    var sets = r.fake.firewall_rulesets()
    assert_equal(len(sets), 2)
    assert_equal(sets[0].region, "region-a")
    assert_equal(sets[1].region, "region-b")
    for set in sets:
        assert_equal(set.name, _ruleset_name())
        assert_equal(set.rules, 0)
    assert_true(sets[0].id != sets[1].id)
    var sent = r.fake.launches()
    assert_equal(len(sent[0].firewall_ruleset_ids), 1)
    assert_equal(sent[0].firewall_ruleset_ids[0], sets[0].id)
    assert_equal(len(sent[1].firewall_ruleset_ids), 1)
    assert_equal(sent[1].firewall_ruleset_ids[0], sets[1].id)


def test_a_ruleset_is_found_before_one_is_made_and_read_again_before_each_launch() raises:
    """A ruleset of our name that the region holds with no rules is used and
    none is made; decoys (our name in another region holding rules, another
    name here) are ignored; the list is read again before each launch."""
    var r = rig(live(5))
    var ours = r.fake.add_firewall_ruleset(_ruleset_name(), "region-a", 0)
    _ = r.fake.add_firewall_ruleset(_ruleset_name(), "region-b", 3)
    _ = r.fake.add_firewall_ruleset("web", "region-a", 1)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    _advance(r)
    assert_true(r.provider.acquire(ask("b")).is_accepted())
    for sent in r.fake.launches():
        assert_equal(len(sent.firewall_ruleset_ids), 1)
        assert_equal(sent.firewall_ruleset_ids[0], ours)
    assert_equal(r.fake.count(Call.CreateFirewallRuleset), 0)
    assert_equal(r.fake.count(Call.ListFirewallRulesets), 2)


def _our_ruleset_id(r: Rig) raises -> String:
    for set in r.fake.firewall_rulesets():
        if set.name == _ruleset_name():
            return set.id
    raise Error("no ruleset of our name")


def test_a_rule_added_after_the_first_launch_refuses_the_next_and_sends_no_launch() raises:
    """A rule added to our ruleset after the first launch makes the next
    acquire `Denied`/`Firewall` with the sentence naming the ruleset and its
    rules, and sends no launch; with the rule removed the next goes through
    (nothing was remembered); a decoy ruleset is never touched."""
    var r = rig(live(5))
    _ = r.fake.add_firewall_ruleset("web", "region-a", 0)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    assert_equal(r.fake.count(Call.Launch), 1)
    var id = _our_ruleset_id(r)
    r.fake.set_firewall_rules(id, 1)
    _advance(r)
    var text = "firewall: the ruleset " + _ruleset_name() + " holds 1 rules; it must hold none"
    assert_equal(r.provider.acquire(ask("b")), _refused(RefusalCode.Denied, Reason.Firewall(text)))
    assert_equal(r.fake.count(Call.Launch), 1)
    r.fake.set_firewall_rules(id, 0)
    assert_true(r.provider.acquire(ask("b")).is_accepted())
    assert_equal(r.fake.count(Call.Launch), 2)
    for set in r.fake.firewall_rulesets():
        if set.name == "web":
            assert_equal(set.rules, 0)


def test_a_failed_recheck_after_the_first_launch_is_deferred_and_sends_no_launch() raises:
    """A failed read of the rulesets before the second launch is `Deferred` by
    the interval and sends no launch."""
    var r = rig(live(5))
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    _advance(r)
    r.fake.fail_next(Call.ListFirewallRulesets, _down())
    assert_equal(r.provider.acquire(ask("b")), Acquired.Deferred(INTERVAL_MS))
    assert_equal(r.fake.count(Call.Launch), 1)


def test_a_ruleset_of_our_name_that_holds_rules_is_never_used() raises:
    """Our ruleset holding two rules is refused with the sentence of the rule,
    no launch is sent and none is made in its place; `ensure_firewall` raises
    `FirewallRules` with its name and count."""
    var r = rig(live(5))
    _ = r.fake.add_firewall_ruleset(_ruleset_name(), "region-a", 2)
    var text = "firewall: the ruleset " + _ruleset_name() + " holds 2 rules; it must hold none"
    assert_equal(r.provider.acquire(ask("a")), _refused(RefusalCode.Denied, Reason.Firewall(text)))
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_equal(r.fake.count(Call.CreateFirewallRuleset), 0)
    var error = _ensure_firewall(r, "region-a")
    assert_true(error.value() == PrepareError.FirewallRules(_ruleset_name(), 2))


def test_a_failed_ruleset_call_sends_no_launch_and_a_retry_goes_through() raises:
    """A failed read of the rulesets is a wait (nothing was launched, so not an
    unknown launch) and the retry launches; a ruleset creation the account
    forbids is `Denied` with the code's spelling; an incomplete list is
    `PrepareError.Api`."""
    var r = rig(live(5))
    r.fake.fail_next(Call.ListFirewallRulesets, _down())
    assert_equal(r.provider.acquire(ask("a")), Acquired.Deferred(INTERVAL_MS))
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_true(r.provider.acquire(ask("a")).is_accepted())

    var forbidden = rig(live(5))
    forbidden.fake.fail_next(Call.CreateFirewallRuleset, ApiError.Api(403, ErrorCode.Forbidden(), Optional[String]()))
    assert_equal(
        forbidden.provider.acquire(ask("a")),
        _refused(RefusalCode.Denied, Reason.Api("global/forbidden")),
    )
    assert_equal(forbidden.fake.count(Call.Launch), 0)

    var incomplete = rig(live(5))
    incomplete.fake.fail_next(Call.ListFirewallRulesets, ApiError.Incomplete())
    var error = _ensure_firewall(incomplete, "region-a")
    assert_true(error.value() == PrepareError.Api(ApiError.Incomplete()))


def test_a_scheduler_id_too_long_for_the_ruleset_name_is_a_shape_refusal_that_calls_nothing() raises:
    """A scheduler id of 52 bytes cannot name a ruleset of 64 characters: the
    refusal is `Shape`/`Firewall` and the account is asked nothing."""
    var long = _repeat("s", 52)
    var config = ElasticConfig.new(SchedulerId.new(long), KEY, 5).enable().live()
    var r = rig(config^)
    assert_equal(
        r.provider.acquire(ask_as(long, "a")),
        _refused(
            RefusalCode.Shape,
            Reason.Firewall("firewall: the scheduler id is too long for a ruleset name of 64 characters"),
        ),
    )
    assert_equal(len(r.fake.calls()), 0)


def test_a_dry_run_makes_no_ruleset_and_no_key() raises:
    """A dry run of a provider that names no key refuses as `DryRun`, makes no
    call and leaves no ruleset and no key in the account."""
    var dry = ElasticConfig.with_account_key(SchedulerId.new(SCHEDULER), 5).enable()
    var r = rig(dry^)
    assert_equal(r.provider.acquire(ask("a")), _refused(RefusalCode.Denied, Reason.DryRun()))
    assert_equal(len(r.fake.calls()), 0)
    assert_equal(len(r.fake.firewall_rulesets()), 0)
    assert_equal(len(r.fake.ssh_keys()), 0)


def test_a_named_key_is_used_as_it_is_without_asking_the_account() raises:
    """A configured key name goes into the launch as it is and the account's
    keys are not listed; `ssh_key()` answers it."""
    var r = rig(live(5))
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    assert_equal(r.fake.launches()[0].ssh_key, KEY)
    assert_equal(r.fake.count(Call.ListSshKeys), 0)
    assert_equal(r.provider.ssh_key(), KEY)


def test_the_accounts_only_key_is_used_and_asked_for_once() raises:
    """With no key named, the account's only key is used for every launch, the
    keys are listed once and none is made."""
    var r = rig(_keyless())
    r.fake.add_ssh_key("mine")
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    _advance(r)
    assert_true(r.provider.acquire(ask("b")).is_accepted())
    for sent in r.fake.launches():
        assert_equal(sent.ssh_key, "mine")
    assert_equal(r.fake.count(Call.ListSshKeys), 1)
    assert_equal(r.fake.count(Call.CreateSshKey), 0)


def test_among_several_keys_the_one_named_for_the_scheduler_is_used() raises:
    """Of three keys the one named `js-<scheduler>` is used and none is made."""
    var r = rig(_keyless())
    r.fake.add_ssh_key("alpha")
    r.fake.add_ssh_key(_key_name())
    r.fake.add_ssh_key("beta")
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    assert_equal(r.fake.launches()[0].ssh_key, _key_name())
    assert_equal(r.fake.count(Call.CreateSshKey), 0)


def test_an_account_with_no_key_gets_one_named_for_the_scheduler_once() raises:
    """An account with no key gets one named for the scheduler, made once and
    remembered for the second launch."""
    var r = rig(_keyless())
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    _advance(r)
    assert_true(r.provider.acquire(ask("b")).is_accepted())
    var keys = r.fake.ssh_keys()
    assert_equal(len(keys), 1)
    assert_equal(keys[0].name, _key_name())
    for sent in r.fake.launches():
        assert_equal(sent.ssh_key, _key_name())
    assert_equal(r.fake.count(Call.ListSshKeys), 1)
    assert_equal(r.fake.count(Call.CreateSshKey), 1)


def test_several_keys_and_none_to_pick_is_refused_until_one_is_named_and_is_not_remembered() raises:
    """Two keys and none named for the scheduler is `Denied`/`SshKey` with the
    sentence naming the count, no launch and no key made; `ssh_key()` raises
    `SshKeys(2)`; once the operator makes the named key the next acquire
    uses it."""
    var r = rig(_keyless())
    r.fake.add_ssh_key("alpha")
    r.fake.add_ssh_key("beta")
    assert_equal(
        r.provider.acquire(ask("a")),
        _refused(RefusalCode.Denied, Reason.SshKey("provider.ssh_key: account has 2 keys; name one")),
    )
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_equal(r.fake.count(Call.CreateSshKey), 0)
    assert_true(_ssh_key(r).value() == PrepareError.SshKeys(2))
    r.fake.add_ssh_key(_key_name())
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    assert_equal(r.fake.launches()[0].ssh_key, _key_name())


def test_a_failed_key_list_is_a_wait_and_launches_nothing() raises:
    """A failed read of the keys is `Deferred` by the interval; no launch is
    sent and no ruleset is made."""
    var r = rig(_keyless())
    r.fake.fail_next(Call.ListSshKeys, _down())
    assert_equal(r.provider.acquire(ask("a")), Acquired.Deferred(INTERVAL_MS))
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_equal(r.fake.count(Call.CreateFirewallRuleset), 0)


def test_a_scheduler_id_too_long_to_name_a_key_makes_none_and_still_uses_the_only_key() raises:
    """A scheduler id of 62 bytes cannot name a key: with no key in the account
    `ssh_key()` raises `KeyName` and makes none; with one key it answers that
    key."""
    var r = rig(_keyless_for(_repeat("s", 62)))
    assert_true(_ssh_key(r).value() == PrepareError.KeyName())
    assert_equal(r.fake.count(Call.CreateSshKey), 0)
    r.fake.add_ssh_key("only")
    assert_equal(r.provider.ssh_key(), "only")


def test_the_catalog_and_the_launch_keep_to_the_configured_regions() raises:
    """With the region list `region-a`, the catalog has the two types in
    `region-a` only, and a launch of an offer in `region-b` is `Shape`/
    `NotAllowed` before any ruleset or launch call."""
    var r = rig(live(5).regions(["region-a"]))
    var zones = List[String]()
    for offer in block_on(r.provider.catalog(), CancellationToken.never()):
        if offer.zone:
            zones.append(offer.zone.value())
    assert_equal(len(zones), 2)
    assert_equal(zones[0], "region-a")
    assert_equal(zones[1], "region-a")
    var elsewhere = ask("a")
    elsewhere.offer = candidate("region-b")
    assert_equal(r.provider.acquire(elsewhere), _refused(RefusalCode.Shape, Reason.NotAllowed()))
    assert_equal(r.fake.count(Call.ListFirewallRulesets), 0)
    assert_equal(r.fake.count(Call.Launch), 0)


def test_a_failed_key_creation_is_a_wait_and_launches_nothing() raises:
    """A failed key creation is `Deferred` by the interval with no launch; the
    failure is not kept: the next acquire makes the key and launches."""
    var r = rig(_keyless())
    r.fake.fail_next(Call.CreateSshKey, _down())
    assert_equal(r.provider.acquire(ask("a")), Acquired.Deferred(INTERVAL_MS))
    assert_equal(r.fake.count(Call.CreateSshKey), 1)
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_true(r.provider.acquire(ask("a")).is_accepted())
    assert_equal(len(r.fake.ssh_keys()), 1)


def test_every_prepare_error_says_what_to_do() raises:
    """Each prepare error reads as its sentence, by exact text."""
    assert_equal(String(PrepareError.Api(ApiError.Incomplete())), String(ApiError.Incomplete()))
    assert_equal(
        String(PrepareError.FirewallName()),
        "firewall: the scheduler id is too long for a ruleset name of 64 characters",
    )
    assert_equal(
        String(PrepareError.FirewallRules("n", 4)),
        "firewall: the ruleset n holds 4 rules; it must hold none",
    )
    assert_equal(
        String(PrepareError.KeyName()),
        "provider.ssh_key: the scheduler id is too long to name a key; name one",
    )
    assert_equal(String(PrepareError.SshKeys(3)), "provider.ssh_key: account has 3 keys; name one")


def main() raises:
    test_the_payload_is_delivered_as_user_data_and_an_empty_payload_sends_none()
    test_every_launch_attaches_the_no_inbound_ruleset_of_its_own_region()
    test_a_ruleset_is_found_before_one_is_made_and_read_again_before_each_launch()
    test_a_rule_added_after_the_first_launch_refuses_the_next_and_sends_no_launch()
    test_a_failed_recheck_after_the_first_launch_is_deferred_and_sends_no_launch()
    test_a_ruleset_of_our_name_that_holds_rules_is_never_used()
    test_a_failed_ruleset_call_sends_no_launch_and_a_retry_goes_through()
    test_a_scheduler_id_too_long_for_the_ruleset_name_is_a_shape_refusal_that_calls_nothing()
    test_a_dry_run_makes_no_ruleset_and_no_key()
    test_a_named_key_is_used_as_it_is_without_asking_the_account()
    test_the_accounts_only_key_is_used_and_asked_for_once()
    test_among_several_keys_the_one_named_for_the_scheduler_is_used()
    test_an_account_with_no_key_gets_one_named_for_the_scheduler_once()
    test_several_keys_and_none_to_pick_is_refused_until_one_is_named_and_is_not_remembered()
    test_a_failed_key_list_is_a_wait_and_launches_nothing()
    test_a_scheduler_id_too_long_to_name_a_key_makes_none_and_still_uses_the_only_key()
    test_the_catalog_and_the_launch_keep_to_the_configured_regions()
    test_a_failed_key_creation_is_a_wait_and_launches_nothing()
    test_every_prepare_error_says_what_to_do()
    print("test_inputs: PASS")
