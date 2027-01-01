# =============================================================================
# test_prepare_edges.mojo: the two refusals that come before any call: a launch
# with no firewall ruleset, and a machine cap below one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import RefusalCode, SchedulerId, Secret

from js_provider_lambdalabs import ConfigError, ElasticConfig, Tag
from js_provider_lambdalabs.model import LaunchRequest
from js_provider_lambdalabs.prepare import unprotected


def _launch(rulesets: List[String]) -> LaunchRequest:
    return LaunchRequest(
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="key",
        name="box",
        tags=List[Tag](),
        user_data=Optional[Secret](),
        firewall_ruleset_ids=rulesets.copy(),
    )


def test_a_launch_with_no_firewall_ruleset_is_refused_before_it_is_sent() raises:
    """A launch that names no ruleset is refused with the shape code and the
    words `a launch needs a firewall ruleset`; one that names a ruleset is
    not."""
    var none = unprotected(_launch(List[String]()))
    assert_true(Bool(none))
    assert_true(none.value().is_refused())
    assert_equal(none.value().refusal.value().code, RefusalCode.Shape)
    assert_true(String(none.value()).find("a launch needs a firewall ruleset").or_else(-1) >= 0, String(none.value()))
    assert_false(Bool(unprotected(_launch(["fw-1"]))))


def test_a_machine_cap_below_one_is_a_configuration_error() raises:
    """`with_account_key` refuses a cap of zero with the machine-cap sentence
    and accepts a cap of one."""
    var scheduler = SchedulerId.new("sched-a")
    var refused = False
    try:
        _ = ElasticConfig.with_account_key(scheduler.copy(), 0)
    except e:
        refused = e == ConfigError.MaxMachines()
    assert_true(refused)
    _ = ElasticConfig.with_account_key(scheduler^, 1)


def main() raises:
    test_a_launch_with_no_firewall_ruleset_is_refused_before_it_is_sent()
    test_a_machine_cap_below_one_is_a_configuration_error()
    print("test_prepare_edges: PASS")
