# =============================================================================
# checks.mojo: the live checks of the provider: what only the account can say,
# asked with reads and never with a write. A key or a ruleset that a launch
# would make is reported as a note, not made.
#
# The port of `provider/checks.rs` of the Rust crate js-provider-lambdalabs.
# =============================================================================

from js_elastic import CheckResult

from .api import LambdaApi
from .config import ElasticConfig
from .error import ApiError
from .model import FirewallRuleset, InstanceTypeOffer, SshKey
from .options import OptionTable
from .prepare import PrepareError, pick_key, ruleset_name
from .select import row_faults


def live_checks[A: LambdaApi](api: A, config: ElasticConfig, options: OptionTable) -> List[CheckResult]:
    """The checks of one pass, in the order of the design: the `types` rows
    against the catalog, the ssh key, the firewall. Each calls the API with list
    calls only."""
    var types = Optional[List[InstanceTypeOffer]]()
    var types_error = Optional[ApiError]()
    try:
        types = Optional[List[InstanceTypeOffer]](api.instance_types())
    except error:
        types_error = Optional[ApiError](error^)
    var checks = List[CheckResult]()
    checks.append(_types_check(options, types, types_error))
    checks.append(_ssh_key_check(api, config))
    checks.append(_firewall_check(api, config, options, types))
    return checks^


def _types_check(
    options: OptionTable, types: Optional[List[InstanceTypeOffer]], types_error: Optional[ApiError]
) -> CheckResult:
    """Each `types` row names a type Lambda offers and the crate's catalog table
    knows, and Lambda gives it the table's GPU count."""
    var faults = List[String]()
    if types:
        faults = row_faults(options, types.value())
    else:
        faults.append(String(types_error.value()))
    if len(faults) == 0:
        return CheckResult.held("types")
    return CheckResult.failed("types", "catalog: " + String("; ").join(faults))


def _ssh_key_check[A: LambdaApi](api: A, config: ElasticConfig) -> CheckResult:
    """The key a launch would hold exists, by the rule of `settle_key` but with
    a list and nothing else: an account with no key passes with a note, and the
    key is not made."""
    var keys = List[SshKey]()
    try:
        keys = api.list_ssh_keys()
    except error:
        return CheckResult.failed("ssh_key", "provider.ssh_key: " + String(error))
    if config.ssh_key:
        var name = config.ssh_key.value()
        for key in keys:
            if key.name == name:
                return CheckResult.held("ssh_key")
        return CheckResult.failed("ssh_key", "provider.ssh_key: key " + name + " is not on the account")
    try:
        var picked = pick_key(config, keys)
        if picked.make:
            return CheckResult.held_noting(
                "ssh_key", "account has 0 keys; a launch will create " + picked.name
            )
        return CheckResult.held("ssh_key")
    except why:
        return CheckResult.failed("ssh_key", String(why))


def _firewall_check[
    A: LambdaApi
](
    api: A, config: ElasticConfig, options: OptionTable, types: Optional[List[InstanceTypeOffer]]
) -> CheckResult:
    """In each region the pool launches into, the ruleset `js-<scheduler>-noinbound`
    is absent (a launch will make it) or holds no rule. Which regions: the
    configured ones, else those that offer a type with a `types` row, else any
    region."""
    var name = ruleset_name(config)
    if name.byte_length() > 64:
        return CheckResult.failed("firewall", String(PrepareError.FirewallName()))
    var rulesets = List[FirewallRuleset]()
    try:
        rulesets = api.list_firewall_rulesets()
    except error:
        return CheckResult.failed("firewall", "firewall: " + String(error))
    var regions = _firewall_regions(config, options, types)
    var ours = List[FirewallRuleset]()
    for ruleset in rulesets:
        if ruleset.name != name:
            continue
        if len(regions) == 0 or _has(regions, ruleset.region):
            ours.append(ruleset.copy())
    for ruleset in ours:
        if ruleset.rules > 0:
            var refusal = PrepareError.FirewallRules(name, ruleset.rules)
            return CheckResult.failed("firewall", String(refusal) + " (region " + ruleset.region + ")")
    var missing = List[String]()
    for region in regions:
        var present = False
        for ruleset in ours:
            if ruleset.region == region:
                present = True
        if not present:
            missing.append(region.copy())
    if len(missing) == 0:
        return CheckResult.held("firewall")
    return CheckResult.held_noting("firewall", name + " will be created in " + String(", ").join(missing))


def _has(values: List[String], value: String) -> Bool:
    for each in values:
        if each == value:
            return True
    return False


def _put(mut values: List[String], value: String):
    var at = 0
    while at < len(values) and values[at] < value:
        at += 1
    if at < len(values) and values[at] == value:
        return
    values.insert(at, value.copy())


def _firewall_regions(
    config: ElasticConfig, options: OptionTable, types: Optional[List[InstanceTypeOffer]]
) -> List[String]:
    """The regions a launch can go to, sorted: empty when they are not known."""
    var found = List[String]()
    if config.region_codes:
        for code in config.region_codes.value():
            _put(found, code)
        return found^
    if not types:
        return found^
    for kind in types.value():
        if options.get(kind.name):
            for region in kind.regions:
                _put(found, region.name)
    return found^
