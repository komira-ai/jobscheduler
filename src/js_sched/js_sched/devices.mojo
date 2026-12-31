# =============================================================================
# devices.mojo: iOS device bookings (docs/design/ios-devices.md, section 5.4).
#
# The port of crates/js-sched/src/devices.rs: `DEVICE_LEASES_PER_WORKER` and
# `Worker.free_device`.
#
# A request with `ios.device=1` books one device of its worker, by id,
# together with its CPU and memory: the first device, by id, that satisfies
# every device attribute of the request (`js_caps.Request.devices`) and that no
# lease holds. A worker holds at most `DEVICE_LEASES_PER_WORKER` device leases
# at a time: until the sandbox is shown to keep one lease from reaching
# another lease's device, two device leases on one Mac could each reach both
# devices.
#
# Differences from the Rust code:
# - `free_device` is a free function over the worker's capabilities and its
#   booked device ids (a sorted `List`, as `ordered.set_insert` keeps it)
#   instead of a method of `Worker`, which comes with the scheduler; the
#   method forwards to it. It answers a copy of the id.
# =============================================================================

from js_caps import NodeCaps
from js_caps import Request as Needs
from js_sched.ordered import set_contains

# How many device leases one worker may hold at a time.
comptime DEVICE_LEASES_PER_WORKER: Int = 1


def free_device(
    caps: NodeCaps, booked: List[String], needs: Needs
) -> Optional[String]:
    """The device a lease asking for `needs` would book on a worker that
    offers `caps` and holds the devices `booked` now: the first by id that
    satisfies it and is not booked, while the worker holds fewer than
    `DEVICE_LEASES_PER_WORKER` device leases. None if there is none, and for a
    request that asks for no device."""
    if len(booked) >= DEVICE_LEASES_PER_WORKER:
        return Optional[String]()
    var ids = needs.devices(caps)
    for device in ids:
        if not set_contains(booked, device):
            return Optional[String](device.copy())
    return Optional[String]()
