# =============================================================================
# config_shape.mojo: the shape a host is placed on, and the scratch default a
# host reports.
#
# The port of `placement_shape`, `REPORTED_KEYS` and `quota_default` of
# crates/js-registry/src/config.rs. They sit apart from `config` so that the
# pool settings and the host view both import them.
#
# Differences from Rust:
#   - `ACCEL_KEYS` is the function `js_types.accel_keys()`.
#   - `quota_default` reads the gibibytes as Rust's `str::parse::<u64>` does:
#     decimal digits with an optional leading `+`, no sign `-`, no space.
# =============================================================================

from js_caps import (
    COMPRESSOR,
    LOCAL_MOUNTS,
    MEMORY_CAP_BYTES,
    SCRATCH_DEFAULT_GIB,
    SCRATCH_QUOTA,
    SCRATCH_QUOTA_PROJECT,
    SWAP_BYTES,
    UNIX_SOCKETS,
    VM_MOUNTS,
    ZSWAP,
)
from js_types import OS_VERSION_KEY, Shape, TextMap, accel_keys
from js_wire.limits import MAX_DISK_BYTES


def reported_keys() -> List[String]:
    """The capabilities only a host's own claim sets: the memory cap, the swap
    facts, the compressor, the socket and mount facts and the VM's."""
    var out = List[String]()
    out.append(String(MEMORY_CAP_BYTES))
    out.append(String(SWAP_BYTES))
    out.append(String(ZSWAP))
    out.append(String(COMPRESSOR))
    out.append(String(UNIX_SOCKETS))
    out.append(String(LOCAL_MOUNTS))
    out.append(String(VM_MOUNTS))
    out.append(String("vm.image"))
    out.append(String("vm.slots"))
    return out^


def _listed(keys: List[String], key: String) -> Bool:
    for known in keys:
        if known == key:
            return True
    return False


def placement_shape(booked: Shape, claim: Optional[Shape], by_hello: Bool) -> Shape:
    """The shape a host is placed on: `booked`'s resources, and its
    capabilities with the accelerator and the reported keys taken from the
    host's `claim` and never the pool's (a key the claim does not report is
    dropped), and the claim's `os_version`; with `by_hello`, every other key
    the claim reports and the pool does not name as well. For a key both
    name, the pool's value stands."""
    var from_claim = accel_keys()
    for key in reported_keys():
        from_claim.append(key.copy())
    var capabilities = booked.capabilities()
    for key in capabilities.keys():
        if _listed(from_claim, key):
            _ = capabilities.remove(key)
    var added_keys = List[String]()
    var added_values = List[String]()
    if claim:
        var claimed = claim.value().capabilities()
        var keys = claimed.keys()
        var values = claimed.values()
        for i in range(len(keys)):
            var key = keys[i].copy()
            var replaced = _listed(from_claim, key) or key == String(OS_VERSION_KEY)
            if replaced or (by_hello and not capabilities.contains(key)):
                added_keys.append(key^)
                added_values.append(values[i].copy())
    for i in range(len(added_keys)):
        _ = capabilities.insert(added_keys[i].copy(), added_values[i].copy())
    return Shape.new(booked.resources(), capabilities^)


def _parse_u64(text: String) -> Optional[UInt64]:
    """`text` as a `u64` as Rust's `parse` reads it: digits with an optional
    leading `+`; none for an empty text, another character, or a value past
    `UInt64.MAX`."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == 0x2B:
        at = 1
    if at >= len(bytes):
        return Optional[UInt64]()
    var acc = UInt64(0)
    while at < len(bytes):
        var b = bytes[at]
        if b < 0x30 or b > 0x39:
            return Optional[UInt64]()
        var d = UInt64(b - 0x30)
        if acc > (UInt64.MAX - d) // 10:
            return Optional[UInt64]()
        acc = acc * 10 + d
        at += 1
    return Optional[UInt64](acc)


def quota_default(capabilities: TextMap) -> Optional[UInt64]:
    """The scratch disk, in bytes, a host that enforces a project scratch quota
    gives each job by default: its `scratch-default-gib` in bytes. None unless
    the host reports `scratch-quota` as `project` and a whole number of
    gibibytes whose bytes are above 0 and within the wire's most disk."""
    var mode = capabilities.get(String(SCRATCH_QUOTA))
    var quota = Bool(mode) and mode.value() == String(SCRATCH_QUOTA_PROJECT)
    var said = capabilities.get(String(SCRATCH_DEFAULT_GIB))
    if not said:
        return Optional[UInt64]()
    var gib = _parse_u64(said.value())
    if not gib:
        return Optional[UInt64]()
    if gib.value() > (UInt64.MAX >> 30):
        return Optional[UInt64]()
    var bytes = gib.value() << 30
    var counts = bytes >= 1 and bytes <= MAX_DISK_BYTES
    if quota and counts:
        return Optional[UInt64](bytes)
    return Optional[UInt64]()
