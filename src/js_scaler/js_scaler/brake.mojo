# =============================================================================
# brake.mojo: the failure brake of a pool: a cooldown that doubles with each
# failure in a row, and a trip to `Plan` after too many, which only an
# operator's reset ends.
#
# The port of crates/js-scaler/src/brake.rs (`Records.tripped` is in `records`).
# The brake only removes launches. It never drains, retires or releases a
# machine, and it reads no clock but the step's. Its state is `Records.brake`,
# written with the record of the failure that changed it, so a restart finds the
# count and the trip as they were.
#
# Differences from Rust: the rules are free functions over a `Pass`; durations
# are `UInt64` nanoseconds, saturating at the largest `UInt64` where Rust's
# `Duration` saturates far above it.
# =============================================================================

from .input import PoolInput
from .millis import Millis
from .ordered import set_insert
from .passes import Pass
from .record import Phase
from .records import Brake, Cooldown, CooldownReason
from .settings import Settings


def backoff(settings: Settings, failures: UInt32) -> UInt64:
    """How long the pool waits after its `failures`-th failure in a row:
    `boot_fail_cooldown` doubled for each failure after the first, and never
    more than `boot_fail_cooldown_max` (or `boot_fail_cooldown`, if that is
    longer)."""
    var base = settings.boot_fail_cooldown
    var doubled = UInt64(0)
    if failures > 0:
        doubled = UInt64(failures - 1)
    if doubled > 30:
        doubled = 30
    var factor = UInt64(1) << doubled
    var grown = UInt64.MAX
    if base == 0 or base <= UInt64.MAX // factor:
        grown = base * factor
    var most = settings.boot_fail_cooldown_max
    if most < base:
        most = base
    if grown < most:
        return grown
    return most


def strike(mut p: Pass, settings: Settings) -> UInt32:
    """Counts a failure of the pool: toward the trip, and toward the length of
    the next cooldown. A pool is struck at most once in a step, however many
    machines failed in it (a wave of preemptions, several refused launches of
    one step), so one bad step cannot trip a pool alone. Returns the count."""
    var again = not set_insert(p.struck, settings.pool.copy())
    var brake = Brake.default()
    var held = p.records.brake.get(settings.pool)
    if held:
        brake = held.value()
    if not again:
        if brake.failures < UInt32.MAX:
            brake.failures += 1
    var trip = settings.boot_fail_trip_after
    if trip < 1:
        trip = 1
    if brake.failures >= trip:
        if not brake.tripped_at:
            brake.tripped_at = Optional[Millis](p.now)
    p.records.brake.insert(settings.pool.copy(), brake)
    return brake.failures


def cool(mut p: Pass, settings: Settings, reason: CooldownReason):
    """The pool launches nothing until its cooldown has run. This is a failure:
    it counts toward the trip, and the cooldown is `backoff` of the count. A
    cooldown already running is never shortened.

    Each caller is the one step that moves a record into the state that is the
    failure (a refused acquire, a boot given up on), so a failure is counted
    once however many steps see its record afterward."""
    var failures = strike(p, settings)
    var until = p.now.plus(backoff(settings, failures))
    var running = p.records.cooldowns.get(settings.pool)
    if running:
        if running.value().until > until:
            until = running.value().until
    p.records.cooldowns.insert(settings.pool.copy(), Cooldown(until, reason))


def credit(mut p: Pass, pool: PoolInput, i: Int, heard: Bool):
    """Notes that the host of record `i` was heard from at this step, and ends
    the count of failures in a row once the host has been heard from at every
    step for `boot_fail_reset_after`. A host that came up short does not. The
    time is not written to disk, so a restart only delays the end of the
    count."""
    var phase = p.records.instances[i].phase
    var held = phase == Phase.Registered or phase == Phase.Draining
    if not (heard and held and not p.records.instances[i].condemned):
        return
    var name = p.records.instances[i].name.copy()
    var since = p.now
    var earlier = p.heard.get(name)
    if earlier:
        since = earlier.value()
    p.heard_now.insert(name.copy(), since)
    var long = p.now.since(since) >= pool.settings.boot_fail_reset_after
    if long and set_insert(p.credited, name^):
        _succeeded(p, pool.settings.pool)


def _succeeded(mut p: Pass, pool: String):
    """The count of failures in a row starts again. A trip stays: only a reset
    ends it."""
    var held = p.records.brake.get(pool)
    if held:
        var brake = held.value()
        brake.failures = 0
        if brake.tripped_at:
            p.records.brake.insert(pool.copy(), brake)
        else:
            _ = p.records.brake.remove(pool)


def reset_brakes(mut p: Pass, brake_resets: List[String]):
    """Clears the brake of each pool an operator asked to reset: the count, the
    trip and the cooldown, so the pool launches at this step if it is live. A
    pool with none of them changes nothing, so a request that arrives twice is
    the same as one."""
    for pool in brake_resets:
        _ = p.records.brake.remove(pool)
        _ = p.records.cooldowns.remove(pool)
