# =============================================================================
# testing.mojo: stand-ins and helpers the scheduler's tests share.
#
# Not a port of a Rust file: it holds what the Rust integration tests keep in
# `tests/digest/mod.rs` (`work_key`, and the result identity a digest bridges
# to) and the helpers their files repeat (a Linux node, a Mac, a request, the
# outcome of a run, the checks of an operation's state).
#
# Differences from the Rust code:
# - A digest is a hash of 32 equal bytes `n` (or the first 8 bytes the number
#   `n`) and a size; `work_key` writes its text form `<64 hex digits>/<size>`
#   and `result_ref_of` the `ResultRef` it bridges to.
# - Every helper that parses a platform report `raises`, as the parser does.
# =============================================================================

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_caps import Request as Needs
from js_caps import request_from_platform
from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.input import Event, Input, Request
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.state import OpState
from js_types.sched import (
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    Outcome,
    Qos,
    Resources,
    ResultRef,
    WorkKey,
    WorkerId,
)

comptime GIB: UInt64 = 1 << 30


def _hex_digit(x: Int) -> String:
    """The lowercase hex digit of `x`, 0 to 15."""
    if x < 10:
        return chr(48 + x)
    return chr(87 + x)


def _hex_byte(b: UInt8) -> String:
    """`b` as two lowercase hex digits."""
    return _hex_digit(Int(b >> 4)) + _hex_digit(Int(b & 15))


def digest_text(hash: List[UInt8], size: UInt64) -> String:
    """The text form of a digest: `<64 lowercase hex digits>/<size>`."""
    var out = String()
    for b in hash:
        out += _hex_byte(b)
    return out + "/" + String(size)


def _same_bytes(n: UInt8) -> List[UInt8]:
    """32 bytes, each `n`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(n)
    return out^


def _be_bytes(n: UInt64) -> List[UInt8]:
    """32 bytes: `n` big endian in the first 8, then zeros."""
    var out = List[UInt8]()
    for i in range(8):
        out.append(UInt8((n >> UInt64(56 - 8 * i)) & 255))
    for _ in range(24):
        out.append(0)
    return out^


def work_key(instance: String, n: UInt8) -> WorkKey:
    """The key of the action of digest (32 bytes `n`, size `n`) on `instance`:
    the instance is the key's class and the digest's text its dedup text."""
    return WorkKey.new(instance, digest_text(_same_bytes(n), UInt64(n)))


def work_key_sized(instance: String, n: UInt8, size: UInt64) -> WorkKey:
    """The key of the action of digest (32 bytes `n`, size `size`)."""
    return WorkKey.new(instance, digest_text(_same_bytes(n), size))


def work_key_of(instance: String, n: UInt64) -> WorkKey:
    """The key of the action of digest (`n` big endian in the first 8 bytes,
    size `n`)."""
    return WorkKey.new(instance, digest_text(_be_bytes(n), n))


def result_ref_of(n: UInt8, size: UInt64) -> ResultRef:
    """The `ResultRef` of the digest (32 bytes `n`, size `size`)."""
    return ResultRef.new(_same_bytes(n), size)


def result_ref_u64(n: UInt64) -> ResultRef:
    """The `ResultRef` of the digest (`n` big endian in the first 8 bytes, size
    `n`)."""
    return ResultRef.new(_be_bytes(n), n)


def ok(n: UInt8) -> Outcome:
    """A completed run whose result is the digest (32 bytes `100 + n`, size
    `100 + n`)."""
    return Outcome.Completed(result_ref_of(UInt8(100) + n, UInt64(100) + UInt64(n)))


def request_kind(key: WorkKey, kind: LeaseKind, resources: Resources) -> Request:
    """A CI request for `key` of `kind` taking `resources`."""
    var request = Request.new(key.copy(), kind, resources.copy())
    request.qos = Qos.Ci()
    return request^


def request_of(n: UInt8) -> Request:
    """The request of the work numbered `n`: an action of 1 core and 1 GiB, CI
    urgency, in instance `main`."""
    return request_kind(work_key("main", n), LeaseKind.Action, Resources.new(1_000, GIB))


def sized(n: UInt8, memory: UInt64) -> Request:
    """The request of work `n` taking 1 core and `memory` bytes."""
    return request_kind(work_key("main", n), LeaseKind.Action, Resources.new(1_000, memory))


def linux_caps() raises -> NodeCaps:
    """A Linux x86-64 node with the container driver, as its report says."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    var drivers = List[String]()
    drivers.append("container")
    return node_caps_from_report(entries).with_drivers(drivers)


def mac_caps() raises -> NodeCaps:
    """An Apple silicon Mac with the native and whole-machine drivers."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("arm64")))
    entries.append(CapEntry(String("os"), String("macos")))
    var drivers = List[String]()
    drivers.append("native")
    drivers.append("native-whole-machine")
    return node_caps_from_report(entries).with_drivers(drivers)


def mac_native_caps() raises -> NodeCaps:
    """An Apple silicon Mac with the native driver only."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("arm64")))
    entries.append(CapEntry(String("os"), String("macos")))
    var drivers = List[String]()
    drivers.append("native")
    return node_caps_from_report(entries).with_drivers(drivers)


def needs_os(os: String) raises -> Needs:
    """What an action asks of a node that runs on operating system `os`."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("OSFamily"), os.copy()))
    return request_from_platform(entries)


def at_ms(millis: UInt64) -> FarmTime:
    """Farm time `millis` milliseconds in."""
    return FarmTime.from_millis(millis)


def apply_at(mut s: Scheduler, millis: UInt64, var event: Event) -> List[Effect]:
    """Applies `event` to `s` at farm time `millis` milliseconds."""
    return apply(s, Input.new(FarmTime.from_millis(millis), event^))


def lease_grant_of(effect: Effect) -> LeaseGrant:
    """The grant `effect` proposes; stops the test when it is not a lease commit."""
    return effect.record.value().lease.value().copy()


def is_lease_commit(effect: Effect) -> Bool:
    """Whether `effect` is a commit of a lease grant."""
    return effect.is_commit() and effect.record.value().is_lease()


def is_running(state: Optional[OpState]) -> Bool:
    """Whether `state` is `Running`."""
    if not state:
        return False
    var holding = state.value().holding()
    if not holding:
        return False
    return state.value() == OpState.Running(
        holding.value().lease, holding.value().worker.copy()
    )


def is_leased(state: Optional[OpState], committed: Bool) -> Bool:
    """Whether `state` is `Leased` with `committed` as given."""
    if not state:
        return False
    var holding = state.value().holding()
    if not holding:
        return False
    return state.value() == OpState.Leased(
        holding.value().lease, holding.value().worker.copy(), committed=committed
    )


def is_queued(state: Optional[OpState]) -> Bool:
    """Whether `state` is `Queued`."""
    return Bool(state) and state.value() == OpState.Queued()


def is_done(state: Optional[OpState]) -> Bool:
    """Whether `state` is a finished one."""
    return Bool(state) and state.value().is_done()


def lease_list(*leases: LeaseId) -> List[LeaseId]:
    """The leases given, in order."""
    var out = List[LeaseId]()
    for lease in leases:
        out.append(lease.copy())
    return out^


def same_leases(got: List[LeaseId], want: List[LeaseId]) -> Bool:
    """Whether `got` and `want` hold the same leases in the same order."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def booked_config() -> LoadConfig:
    """The settings that place by the booked rule (the rollback switch)."""
    var config = LoadConfig()
    config.mode = PlacementLoad.Off
    return config^


def is_booked(config: LoadConfig) -> Bool:
    """Whether `config` places by the booked rule."""
    return config.mode == PlacementLoad.Off
