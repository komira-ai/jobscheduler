# =============================================================================
# test_disk.mojo: scratch disk in the scaler's view: a request that books disk is
# covered by a host that books enough, and by a machine whose offer has it, and by
# nothing else.
#
# The port of crates/js-lease-server/tests/scaler/disk.rs (two tests) over the
# recording fake of `js_scaler_shell.testing`. In production only agent pools can
# book disk today, and the registry refuses a request for disk in an elastic pool
# before the scaler sees it, so these tests pin the scaler's own rule (defence in
# depth) for a state not yet reachable. Time is a `ManualClock`; nothing sleeps.
#
# Catches: a scaler that launches for a request no machine could serve (a launch
# loop that ends only at the pool's cap), a control that does not prove the request
# is otherwise launchable, and a host reported with unbounded disk, which covers
# every request and leaves one the scheduler refuses waiting with nothing launched
# for it.
# =============================================================================

from std.testing import assert_equal

from js_jobs import JobRecord, Needs
from js_registry import HostView
from js_scaler import Records
from js_scaler_shell.testing import (
    a10_share,
    count_prefix,
    job_with,
    live,
    rig,
    secs,
    spec_of,
    view,
)
from js_types import Capabilities, Shape

comptime GIB: UInt64 = 1 << 30


def _wants(id: String, disk: UInt64) raises -> List[JobRecord]:
    """A queued job like `job` that books `disk` bytes of scratch disk."""
    var needs = Needs.shape(a10_share().with_disk_bytes(disk))
    var out = List[JobRecord]()
    out.append(job_with(id, spec_of(needs^)))
    return out^


def _host(name: String, disk: UInt64) raises -> HostView:
    """A free live host of the pool that the pool books `disk` bytes of scratch
    disk for."""
    var host = view(name)
    var booked = host.shape.resources().with_disk_bytes(disk)
    host.shape = Shape.new(booked^, Capabilities())
    return host^


def test_a_request_for_more_disk_than_every_offer_has_launches_nothing() raises:
    """(ported) A request for more disk than every offer has launches nothing, on
    the first tick and on the ones after it, while the same request for an amount
    an offer has launches once."""
    var big = rig(Records(), live())
    big.world[].queued = _wants("big", 512 * GIB + 1)
    for _ in range(4):
        big.tick()
        big.advance(secs(5))
    assert_equal(count_prefix(big.log(), "acquire:"), 0)
    assert_equal(len(big.scaler.state().records.instances), 0)

    var fits = rig(Records(), live())
    fits.world[].queued = _wants("fits", 512 * GIB)
    fits.tick()
    assert_equal(count_prefix(fits.log(), "acquire:"), 1)


def test_a_host_covers_a_request_only_if_it_books_the_disk() raises:
    """(ported) A free host the pool books enough scratch disk for covers a
    request for it (nothing is launched), and one that books less does not (a
    machine is launched)."""
    var roomy = rig(Records(), live())
    roomy.world[].hosts = [_host("h-roomy", 20 * GIB)]
    roomy.world[].queued = _wants("r1", 10 * GIB)
    roomy.tick()
    assert_equal(count_prefix(roomy.log(), "acquire:"), 0)

    var small = rig(Records(), live())
    small.world[].hosts = [_host("h-small", 5 * GIB)]
    small.world[].queued = _wants("r2", 10 * GIB)
    small.tick()
    assert_equal(count_prefix(small.log(), "acquire:"), 1)

    var none = rig(Records(), live())
    none.world[].hosts = [_host("h-none", 0)]
    none.world[].queued = _wants("r3", 1)
    none.tick()
    assert_equal(count_prefix(none.log(), "acquire:"), 1)


def main() raises:
    test_a_request_for_more_disk_than_every_offer_has_launches_nothing()
    print("test_a_request_for_more_disk_than_every_offer_has_launches_nothing: PASS")
    test_a_host_covers_a_request_only_if_it_books_the_disk()
    print("test_a_host_covers_a_request_only_if_it_books_the_disk: PASS")
