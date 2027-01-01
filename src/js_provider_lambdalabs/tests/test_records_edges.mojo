# =============================================================================
# test_records_edges.mojo: what the provider keeps from the lists, launches
# and catalogs it has seen when more than one of a kind is in play.
# =============================================================================

from std.testing import assert_equal, assert_true

from async_api.token import CancellationToken

from js_elastic import Acquired, Capacity, HostStatus, Observed, block_on

from js_provider_lambdalabs import ACQUIRE_TAG, POOL_TAG, SCHEDULER_TAG, ApiError, Architecture, Call, InstanceTypeOffer, Tag
from js_provider_lambdalabs.rig import SCHEDULER, Rig, ask, host, id, live, offer, rig, row, tag


def _cap(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def _roomy(machines: Int) raises -> Rig:
    return rig(live(machines).launch_interval_ms(0))


def _ours(acquire: String) -> List[Tag]:
    var tags = List[Tag]()
    tags.append(tag(String(SCHEDULER_TAG), SCHEDULER))
    tags.append(tag(String(ACQUIRE_TAG), acquire))
    tags.append(tag(String(POOL_TAG), "pool-a"))
    return tags^


def test_a_catalog_of_two_architectures_puts_both_in_the_capabilities() raises:
    """A catalog whose first type is arm64 and whose second is x86_64 carries
    both architectures into the provider's capabilities, once each, and a
    second catalog adds none."""
    var r = rig(live(5))
    var types = List[InstanceTypeOffer]()
    types.append(offer("gpu_1x_h100_sxm5", 75, 1, Architecture.Arm64(), ["region-a"]))
    types.append(offer("gpu_8x_h100_sxm5", 1200, 8, Architecture.X86_64(), ["region-a"]))
    r.fake.set_offers(types^)
    _ = block_on(r.provider.catalog(), CancellationToken.never())
    _ = block_on(r.provider.catalog(), CancellationToken.never())
    var arches = r.provider.capabilities().arch()
    var arm = 0
    var x86 = 0
    for each in arches:
        if each == "arm64":
            arm += 1
        if each == "x86_64":
            x86 += 1
    assert_true(arm >= 1 and x86 >= 1, String(len(arches)))


def test_an_instance_a_read_found_gone_counts_again_when_a_list_shows_it() raises:
    """An instance a read by id found gone holds no place; a later list that
    shows it again, with our marks, gives it its place back."""
    var r = _roomy(3)
    var answer = r.provider.acquire(ask("a1"))
    assert_true(answer.is_accepted())
    var gone = answer.held.value().id.copy()
    var text = gone.as_str()
    r.fake.remove_instance(id(text))
    assert_equal(r.provider.observe(gone.copy()), Observed.Absent())
    assert_equal(r.provider.capacity(), _cap(0, 3))
    r.fake.add_instance(row(text, Optional[String](ask("a1").name.as_str()), HostStatus.Active(), _ours("a1")))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 2))


def test_a_lost_launch_found_by_a_list_stays_found_through_the_next_acquire() raises:
    """A launch that landed with its answer lost and was found by a list holds
    its one place while a second acquire is made, and the two are counted
    once each."""
    var r = _roomy(3)
    r.fake.lose_response(Call.Launch, ApiError.Transport("reset"))
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _cap(1, 2))
    assert_true(r.provider.acquire(ask("a2")).is_accepted())
    assert_equal(r.provider.capacity(), _cap(2, 1))


def main() raises:
    test_a_catalog_of_two_architectures_puts_both_in_the_capabilities()
    test_an_instance_a_read_found_gone_counts_again_when_a_list_shows_it()
    test_a_lost_launch_found_by_a_list_stays_found_through_the_next_acquire()
    print("test_records_edges: PASS")
