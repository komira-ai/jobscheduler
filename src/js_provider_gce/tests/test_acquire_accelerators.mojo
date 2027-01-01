# =============================================================================
# test_acquire_accelerators.mojo: the accelerators of an insert, end to end: the
# catalog's offers over the in-memory project, an acquire of each, and the
# insert the project records. An attached accelerator (an N1 type with a Tesla
# GPU) is on the insert; one a machine type carries is not.
#
# The port of the five tests of crates/js-provider-gce/tests/offline/
# accelerators.rs, by name (the part of test_acquire_refusals.mojo split off to
# keep each file under 1000 lines). The rig is described in test_acquire.mojo;
# these tests also assume of js_provider_gce/testing.mojo:
#   rig_settings(account: Account, settings: GceCatalogSettings, config:
#     GceConfig) -> Rig[GoogleIdentityVerifier]: a provider over `account`
#     whose catalog is read with `settings` (the rig's own are `settings()`).
#   machine(name, vcpus: UInt32, accelerators: List[AttachedAccelerator], arch:
#     String) -> MachineTypeInfo, in ZONE, 4 GiB per vCPU.
# and of the project, `add_accelerator_type(name: String, zone: Zone,
# max_per_instance: UInt32)`. The catalog is read by `block_on(provider.
# catalog(), CancellationToken.never())` (js_elastic).
#
# Catches: a family whose catalog id does not read back into the insert (the
# wrong accelerator type or count attached), an accelerator attached to a type
# that carries its own, and one attached to a type with none.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import Offer, block_on

from js_provider_gce.catalog import GceCatalogSettings
from js_provider_gce.identity import GoogleIdentityVerifier
from js_provider_gce.launch import InsertRequest
from js_provider_gce.model import AcceleratorTypeName, AttachedAccelerator
from js_provider_gce.testing import OTHER_ZONE, PROJECT, ZONE, Account, Rig, ask, live, machine, rig_settings, zone

comptime _N1_TYPE = "n1-standard-8"


def _built_in_names() -> List[String]:
    """The accelerator-optimized types of the project, each with the
    accelerator it carries (see `_built_in_accelerator`): one per accelerator
    the crate translates by name."""
    return ["a2-highgpu-1g", "a2-ultragpu-1g", "a3-highgpu-8g", "a3-megagpu-8g", "a4-highgpu-8g"]


def _built_in_accelerators() -> List[String]:
    return ["nvidia-tesla-a100", "nvidia-a100-80gb", "nvidia-h100-80gb", "nvidia-h100-mega-80gb", "nvidia-b200"]


def _built_in_kinds() -> List[String]:
    """How each is sold: A4 is sold on Spot only."""
    return ["on-demand", "on-demand", "on-demand", "on-demand", "spot"]


def _one(name: String, count: UInt32) -> List[AttachedAccelerator]:
    var out = List[AttachedAccelerator]()
    out.append(AttachedAccelerator(type_name=AcceleratorTypeName(name), count=count))
    return out^


def _world() raises -> Rig[GoogleIdentityVerifier]:
    """A project with the N1 type, the accelerator-optimized types and the three
    attachable accelerator types in the zone, with a provider over it that
    offers every one of the types, on demand and on Spot."""
    var account = Account()
    account.fake.add_machine_type(machine(_N1_TYPE, 8, List[AttachedAccelerator](), "X86_64"))
    var names = _built_in_names()
    var accelerators = _built_in_accelerators()
    for i in range(len(names)):
        account.fake.add_machine_type(machine(names[i], 24, _one(accelerators[i], 1), "X86_64"))
    var attachable: List[String] = ["nvidia-tesla-t4", "nvidia-tesla-p4", "nvidia-tesla-v100"]
    for name in attachable:
        account.fake.add_accelerator_type(name, zone(ZONE), 8)
    var allowed: List[String] = [_N1_TYPE]
    for name in names:
        allowed.append(name)
    var zones: List[String] = [ZONE, OTHER_ZONE]
    var purchase: List[String] = ["on-demand", "spot"]
    var settings = GceCatalogSettings.new(PROJECT, zones, purchase, Optional[List[String]](allowed^))
    return rig_settings(account, settings, live(40))


def _inserted_for(r: Rig[GoogleIdentityVerifier], offer_id: String) raises -> InsertRequest:
    """Acquires the offer whose id is `offer_id` in ZONE and returns the insert the
    project recorded for it."""
    var found = Optional[Offer]()
    var offers = block_on(r.provider.catalog(), CancellationToken.never())
    for listed in offers:
        if listed.id == offer_id and listed.zone and listed.zone.value() == ZONE:
            found = Optional[Offer](listed.copy())
    assert_true(Bool(found), "the catalog has no offer " + offer_id + " in " + ZONE)
    var before = len(r.fake.inserts())
    var request = ask("acquire-" + String(before))
    request.offer = found.value().copy()
    var answer = r.provider.acquire(request)
    assert_true(answer.is_accepted(), offer_id + ": " + String(answer))
    var sent = r.fake.inserts()
    assert_equal(len(sent), before + 1, offer_id)
    return sent[len(sent) - 1].copy()


def _attached_family(name: String, counts: List[UInt32]) raises:
    """For every `count` of the attachable accelerator `name`, the catalog
    offers the N1 type with that many on demand, and an acquire of the offer
    inserts the N1 type with exactly that accelerator type and number
    attached."""
    var r = _world()
    for count in counts:
        var offer_id = _N1_TYPE + "+" + name + "x" + String(count) + "/on-demand"
        var sent = _inserted_for(r, offer_id)
        assert_equal(sent.machine_type.as_str(), _N1_TYPE, offer_id)
        assert_true(Bool(sent.accelerators), offer_id)
        assert_true(sent.accelerators.value().type_name == AcceleratorTypeName(name), offer_id)
        assert_equal(sent.accelerators.value().count, count, offer_id)


def test_every_t4_offer_of_the_catalog_attaches_its_count_of_t4() raises:
    """Every T4 offer of the catalog (1, 2 and 4 of them on the N1 type) inserts
    with that many `nvidia-tesla-t4` attached. It catches a family whose catalog
    id does not read back into the insert."""
    var counts: List[UInt32] = [1, 2, 4]
    _attached_family("nvidia-tesla-t4", counts)


def test_every_p4_offer_of_the_catalog_attaches_its_count_of_p4() raises:
    """Every P4 offer of the catalog (1, 2 and 4 of them on the N1 type) inserts
    with that many `nvidia-tesla-p4` attached. It catches a family whose catalog
    id does not read back into the insert."""
    var counts: List[UInt32] = [1, 2, 4]
    _attached_family("nvidia-tesla-p4", counts)


def test_every_v100_offer_of_the_catalog_attaches_its_count_of_v100() raises:
    """Every V100 offer of the catalog (1, 2, 4 and 8 of them on the N1 type)
    inserts with that many `nvidia-tesla-v100` attached. It catches a family
    whose catalog id does not read back into the insert."""
    var counts: List[UInt32] = [1, 2, 4, 8]
    _attached_family("nvidia-tesla-v100", counts)


def test_offers_of_types_that_carry_their_accelerators_attach_none() raises:
    """The offer of each accelerator-optimized type, whose accelerators are part
    of the machine type, inserts that machine type with no accelerator
    attached."""
    var r = _world()
    var names = _built_in_names()
    var kinds = _built_in_kinds()
    for i in range(len(names)):
        var sent = _inserted_for(r, names[i] + "/" + kinds[i])
        assert_equal(sent.machine_type.as_str(), names[i])
        assert_false(Bool(sent.accelerators), names[i])


def test_an_offer_with_no_accelerator_attaches_none() raises:
    """The offer of the N1 type with no accelerator inserts it with none
    attached."""
    var r = _world()
    var sent = _inserted_for(r, _N1_TYPE + "/on-demand")
    assert_equal(sent.machine_type.as_str(), _N1_TYPE)
    assert_false(Bool(sent.accelerators))


def main() raises:
    test_every_t4_offer_of_the_catalog_attaches_its_count_of_t4()
    test_every_p4_offer_of_the_catalog_attaches_its_count_of_p4()
    test_every_v100_offer_of_the_catalog_attaches_its_count_of_v100()
    test_offers_of_types_that_carry_their_accelerators_attach_none()
    test_an_offer_with_no_accelerator_attaches_none()
    print("test_acquire_accelerators: PASS")
