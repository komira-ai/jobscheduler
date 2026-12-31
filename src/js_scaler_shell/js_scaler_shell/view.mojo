# =============================================================================
# view.mojo: the registry's words turned into the scaler's: a host as `HostFacts`.
# The queued jobs are the `jobs` module's.
#
# The port of crates/js-lease-server/src/scaler/view.rs, with `open_to_jobs` of
# crates/js-sched-placer/src/jobs.rs, which the shell's effects need to tell which
# hosts a job may be placed on.
# =============================================================================

from js_elastic import Offer, PriceUnit
from js_registry import HostView
from js_scaler import HostFacts
from js_types import ExecMode, HostState, IsaLevel, Shape, Timestamp, normalise_arch
from js_wire import Phase

# Bytes in a GiB, the unit of the `disk-gib` capability.
comptime _GIB: UInt64 = 1 << 30


def _whole_number(text: String) -> Optional[UInt64]:
    """`text` as Rust's `str::parse::<u64>` reads it: ASCII digits, an optional
    leading `+`, no space; none for anything else and for a number that does not
    fit."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return None
    var value = UInt64(0)
    while at < len(bytes):
        var digit = Int(bytes[at]) - ord("0")
        if digit < 0 or digit > 9:
            return None
        var next = value * 10
        if value > UInt64.MAX // 10 or next > UInt64.MAX - UInt64(digit):
            return None
        value = next + UInt64(digit)
        at += 1
    return Optional[UInt64](value)


def _reported_disk(shape: Shape) -> UInt64:
    """The disk the host advertised in its `disk-gib` capability, in bytes: none
    (zero) for text that is not whole GiB or does not fit."""
    var text = shape.capabilities().get("disk-gib")
    if not text:
        return 0
    var gib = _whole_number(text.value())
    if not gib or gib.value() > UInt64.MAX // _GIB:
        return 0
    return gib.value() * _GIB


def offer_of(shape: Shape, booked: Shape, exec: ExecMode) -> Offer:
    """The shape of a host in the form of an offer, so that one rule judges a host
    and an offer alike. The price and availability of a host are not read.

    The offer's one disk number serves two checks of `Offer.fit`: the scratch
    disk a request books and the request's `disk-gib` requirement. It is the
    larger of the scratch disk the pool books for the host (`booked`) and the disk
    the host advertised in its `disk-gib` capability (from its hello, parsed as
    whole GiB; text that is not, or does not fit, counts as none). A host with
    neither offers none. It is never the largest `UInt64`.

    The architecture is the host's `arch` capability in the one spelling
    (`normalise_arch`: an agent that reports `aarch64` offers `arm64`). The ISA
    level is the one the pool books for the host: the highest of the levels the
    `isa_level` capability of `booked` lists (`IsaLevel.highest_listed`); a level
    the host reports above it is not stated.
    """
    var resources = shape.resources()
    var capabilities = shape.capabilities()
    var os = capabilities.get("os").or_else(String())
    var arch = capabilities.get("arch").or_else(String())
    var level = Optional[IsaLevel]()
    var booked_level = booked.capabilities().get("isa_level")
    if booked_level:
        level = IsaLevel.highest_listed(booked_level.value())
    return Offer(
        id=String(),
        zone=Optional[String](),
        cpu_millis=resources.cpu_millis(),
        memory_bytes=resources.memory_bytes(),
        disk_bytes=max(booked.resources().disk_bytes(), _reported_disk(shape)),
        accelerator=shape.accelerator(),
        os=os^,
        arch=normalise_arch(arch),
        isa_level=level^,
        exec=exec,
        price_cents_per_hour=Optional[UInt64](),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def host_facts(host: HostView, pool: String, exec: ExecMode, allocated: Bool) -> HostFacts:
    """`host`, a host of the pool `pool` whose jobs run in `exec` mode, as the
    scaler reads it, where `allocated` says whether a live (booked or releasing)
    job allocation is on it. It is busy when it holds a live allocation (a
    whole-host one included) or the registry still has runs of it to finish
    (`releasing`). A lease the registry books on it does not make it busy. It has
    given up its work when the registry does not hear from it and no live
    allocation is booked on it. Silence frees no allocation, so a silent host that
    holds one stays busy and is kept.

    The shape is the host's claim as an offer, and none for a host that announced
    none: the booked shape is never stood in, since the pool's shape may be below
    any offer and would read as a hello that falls short.
    """
    var shape = Optional[Offer]()
    if host.claim:
        shape = Optional[Offer](offer_of(host.claim.value(), host.shape, exec))
    return HostFacts(
        id=host.id.copy(),
        pool=pool.copy(),
        state=host.state,
        shape=shape^,
        mark=host.mark.copy(),
        busy=allocated or host.releasing,
        lease_given_up=host.state != HostState.Live and not allocated,
        heard_since_hello=host.heard_since_hello,
    )


def open_to_jobs(view: HostView, now: Timestamp) -> Bool:
    """Whether the host `view` may take a job at `now`: the registry hears it, it
    serves, it is not tainted, not set aside (for a whole-node request, or to be
    scaled away), not still clearing its last lease and not cordoned."""
    if view.state != HostState.Live or view.phase != Phase.Serving:
        return False
    if view.taint or view.mark or view.releasing:
        return False
    if view.cordon_until and view.cordon_until.value() > now:
        return False
    return True
