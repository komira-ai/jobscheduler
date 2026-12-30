# =============================================================================
# test_providers_named.mojo: a pool of several providers names the provider on
# each machine it launches, counts each provider's machines against its share,
# and forgets the kind of a pool whose providers are of different kinds.
#
# These are tests of the Mojo port from crates/js-scaler/tests/providers.rs
# (the machines of a pool of several providers), run on the rig of the step.
#
# Catches: a launch in a pool of several providers that names none, a count of
# one provider's machines that reads another's, and a pool of mixed kinds that
# notes a kind.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_scaler import Phase
from js_scaler.fixtures import SECOND, at, request, settings
from js_scaler.input import Waiting
from js_scaler.settings import ProviderSettings
from js_scaler.testing import Rig, acquires
from js_types import ProviderId


def _two_providers(first_kind: String, later_kind: String) raises -> Rig:
    var limits = settings("gpu")
    limits.kind = first_kind
    limits.provider = ProviderId.new("first")
    limits.later.append(ProviderSettings.new(ProviderId.new("second"), later_kind))
    limits.max_step = 2
    var rig = Rig(limits^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    return rig^


# (new)
def test_a_launch_in_a_pool_of_two_providers_names_its_provider() raises:
    var rig = _two_providers("kind-a", "kind-a")
    var plans = acquires(rig.tick(at(0)))
    assert_equal(len(plans), 1)
    assert_equal(rig.record(0).provider.value(), "first")
    rig.input.waiting.append(request("r2"))
    var later = acquires(rig.tick(at(5 * SECOND)))
    assert_equal(len(later), 1)
    assert_equal(len(rig.state.records.instances), 2)
    assert_equal(rig.record(1).provider.value(), "first")


# (new)
def test_a_pool_of_mixed_kinds_notes_no_kind() raises:
    var rig = _two_providers("kind-a", "kind-b")
    _ = rig.tick(at(0))
    assert_true(not rig.state.records.pool_kinds.get("gpu"))
    var same = _two_providers("kind-a", "kind-a")
    _ = same.tick(at(0))
    assert_equal(same.state.records.pool_kinds.get("gpu").value(), "kind-a")


def main() raises:
    test_a_launch_in_a_pool_of_two_providers_names_its_provider()
    test_a_pool_of_mixed_kinds_notes_no_kind()
    print("test_providers_named: PASS")
