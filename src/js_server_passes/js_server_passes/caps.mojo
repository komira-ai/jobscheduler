# =============================================================================
# caps.mojo: what a host's hello says of what its agent can do, read from the
# capabilities it reported, and the state of a host in the admission views.
#
# The port of the pure part of crates/js-lease-server/src/admit.rs:
# `reports_host_jobs`, `reports_held_beat`, `reports_load_admission`,
# `reports_start_fence`, `reports_silence_bound`, `reports_dispatch_poll`,
# `reports_layered_rootfs`, `reports_vm_mounts`, `reports_egress_target`,
# `reported_os`, `reported_mount_providers`, `reported_xcodes`,
# `reported_vm_images` and `state_of`.
#
# Each `reports_*` function answers whether one capability holds exactly the
# value the agent reports it with: `true` for every flag but `host-jobs`, which
# is also `true`, and `yes` for `egress-target`. A capability that is absent,
# of another case, padded or of another value is not reported. The
# `reported_*` functions read the lists a hello carries: the operating system,
# the node-local mount providers, the Xcode builds and the guest images.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - The capabilities are a `TextMap` where Rust's are a `BTreeMap<String,
#   String>`; a list is a `List`.
# - `state_of` is here and not with the views of `admit.rs` (`row_host`,
#   `provider_view`, ...), which are not ported by this module.
# - `vm.slots` is read as `u64::from_str` reads it: an optional `+` and digits
#   that fit, nothing else.
# =============================================================================

from js_caps import (
    FLAG_SET,
    LAYERED_ROOTFS,
    VM_MOUNTS,
    XCODE,
    is_mount_provider_key,
)
from js_sched.admission_ever import HostState
from js_types import Os, TextMap, VmImage
from js_wire import (
    DISPATCH_CAPABILITY,
    EGRESS_TARGET_CAPABILITY,
    HELD_BEAT_CAPABILITY,
    HOST_JOBS_CAPABILITY,
    LOAD_ADMISSION_CAPABILITY,
    SILENCE_BOUND_CAPABILITY,
    START_FENCE_CAPABILITY,
)

# The value a host's agent reports `egress-target` with.
comptime EGRESS_TARGET_VALUE: StaticString = "yes"

# The capability a host's agent reports its operating system under.
comptime OS_CAPABILITY: StaticString = "os"


def _holds(capabilities: TextMap, key: String, value: String) -> Bool:
    """Whether `capabilities` hold `key` with exactly `value`."""
    var found = capabilities.get(key)
    return Bool(found) and found.value() == value


def reports_host_jobs(capabilities: TextMap) -> Bool:
    """Whether `capabilities`, those a host's hello reported, say its agent
    runs host jobs (`HOST_JOBS_CAPABILITY` is exactly `true`)."""
    return _holds(capabilities, String(HOST_JOBS_CAPABILITY), "true")


def reports_held_beat(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent beats again at once after a held
    reply (`HELD_BEAT_CAPABILITY` is exactly `FLAG_SET`), so its heartbeat's
    reply may be held open."""
    return _holds(capabilities, String(HELD_BEAT_CAPABILITY), String(FLAG_SET))


def reports_load_admission(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent admits a job start by the job
    service's load placement for CPU and memory (`LOAD_ADMISSION_CAPABILITY`
    is exactly `FLAG_SET`), so the host is packed by measured load, not by
    summed bookings."""
    return _holds(
        capabilities, String(LOAD_ADMISSION_CAPABILITY), String(FLAG_SET)
    )


def reports_start_fence(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent tells two placements of one job
    apart by their allocations (`START_FENCE_CAPABILITY` is exactly
    `FLAG_SET`), so a later attempt of a job may be placed on it after an
    earlier one ran there."""
    return _holds(
        capabilities, String(START_FENCE_CAPABILITY), String(FLAG_SET)
    )


def reports_silence_bound(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent stops its own jobs before the
    silence limit the welcome carries (`SILENCE_BOUND_CAPABILITY` is exactly
    `FLAG_SET`), so the server may end that host's jobs at the limit it
    sent."""
    return _holds(
        capabilities, String(SILENCE_BOUND_CAPABILITY), String(FLAG_SET)
    )


def reports_dispatch_poll(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent polls for its starts and stops
    (`DISPATCH_CAPABILITY` is exactly `FLAG_SET`), so a server that serves the
    poll leaves out of its heartbeat replies what the dispatch queue
    carries."""
    return _holds(capabilities, String(DISPATCH_CAPABILITY), String(FLAG_SET))


def reports_layered_rootfs(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent gives a job layers, mounts and
    host ports (`LAYERED_ROOTFS` is exactly `FLAG_SET`)."""
    return _holds(capabilities, String(LAYERED_ROOTFS), String(FLAG_SET))


def reports_vm_mounts(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent makes a VM job's mounts in its
    guest (`VM_MOUNTS` is exactly `FLAG_SET`)."""
    return _holds(capabilities, String(VM_MOUNTS), String(FLAG_SET))


def reports_egress_target(capabilities: TextMap) -> Bool:
    """Whether `capabilities` say its agent keeps the allow-list of the egress
    class `target` apart from the host's (`EGRESS_TARGET_CAPABILITY` is
    exactly `yes`), so a start naming that class may be sent to it."""
    return _holds(
        capabilities, String(EGRESS_TARGET_CAPABILITY), String(EGRESS_TARGET_VALUE)
    )


def reported_os(capabilities: TextMap) -> Optional[Os]:
    """The operating system `capabilities` name under `OS_CAPABILITY`: `linux`
    or `macos`, exactly; nothing for a host that reported none, or another
    word."""
    var found = capabilities.get(String(OS_CAPABILITY))
    if not found:
        return Optional[Os]()
    try:
        return Optional[Os](Os.parse(found.value()))
    except _:
        return Optional[Os]()


def reported_mount_providers(capabilities: TextMap) -> List[String]:
    """The keys `mount-provider.<name>` of `capabilities` that hold exactly
    `FLAG_SET`, in key order: the node-local providers its agent was given."""
    var out = List[String]()
    var keys = capabilities.keys()
    for i in range(len(keys)):
        if not is_mount_provider_key(keys[i]):
            continue
        var value = capabilities.get(keys[i])
        if value and value.value() == String(FLAG_SET):
            out.append(keys[i].copy())
    return out^


def _pieces(text: String) -> List[String]:
    """`text` split on every comma: an empty piece where two commas meet or
    where the text begins or ends with one, and one empty piece for the empty
    text."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var piece = List[UInt8]()
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord(",")):
            out.append(String(unsafe_from_utf8=Span(piece)))
            piece = List[UInt8]()
        else:
            piece.append(bytes[i])
    out.append(String(unsafe_from_utf8=Span(piece)))
    return out^


def reported_xcodes(capabilities: TextMap) -> List[String]:
    """The builds of the Xcodes `capabilities` list under `XCODE`: the value
    split on `,`, empty pieces skipped, in the order given."""
    var out = List[String]()
    var found = capabilities.get(String(XCODE))
    if not found:
        return out^
    var pieces = _pieces(found.value())
    for i in range(len(pieces)):
        if pieces[i].byte_length() > 0:
            out.append(pieces[i].copy())
    return out^


def _slots_of(text: String) -> UInt64:
    """The whole number `text` is, as `u64::from_str` reads it (an optional
    `+`, then digits that fit in 64 bits); 0 for any other text."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return 0
    var total = UInt64(0)
    for i in range(at, len(bytes)):
        var digit = bytes[i]
        if digit < UInt8(ord("0")) or digit > UInt8(ord("9")):
            return 0
        var value = UInt64(digit - UInt8(ord("0")))
        if total > (UInt64.MAX - value) // 10:
            return 0
        total = total * 10 + value
    return total


def reported_vm_images(capabilities: TextMap) -> List[VmImage]:
    """The guest images `capabilities` list under `vm.image`: the value split
    on `,` (one reference, or a list), each piece that parses as a `VmImage`,
    in the order given; none unless `vm.slots` is a whole number of at least
    one, since a host with no VM slot is never sent a VM start."""
    var out = List[VmImage]()
    var slots = UInt64(0)
    var slot_text = capabilities.get("vm.slots")
    if slot_text:
        slots = _slots_of(slot_text.value())
    var images = capabilities.get("vm.image")
    if not images or slots < 1:
        return out^
    var pieces = _pieces(images.value())
    for i in range(len(pieces)):
        try:
            out.append(VmImage.parse(pieces[i]))
        except _:
            pass
    return out^


def state_of(lost: Bool, cordoned: Bool, busy: Bool) -> HostState:
    """The state of a host that is `lost`, `cordoned` and `busy`, in that
    order of precedence."""
    if lost:
        return HostState.Lost
    if cordoned:
        return HostState.Cordoned
    if busy:
        return HostState.Busy
    return HostState.Serving
