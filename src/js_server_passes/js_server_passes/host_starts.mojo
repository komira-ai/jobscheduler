# =============================================================================
# host_starts.mojo: a host whose starts all fail is held back from placement
# until a start of it succeeds.
#
# The port of crates/js-lease-server/src/host_starts.rs: `HELD_BACK_AFTER`,
# `FIRST_PROBE`, `LONGEST_PROBE`, `StartSign`, `Admit`, `after`, `wait`,
# `admit` and `tell`.
#
# A start the host's agent refuses ends at once, and so does its booking within
# two beats: a host that refuses every start always reads as the emptiest, and
# wins most placements while the hosts that run their jobs are busy. So each
# host's row keeps its start streak (`StartStreak`): how many starts its agent
# refused in a row for a cause of the host since it last moved a job to
# running, and while it is held back, when it may next be sent a job. What
# counts comes from the results the host itself lists (`StartSign`): a start
# refused for a cause of the host counts against it (`host_refused`), a refusal
# that sends the job back to the queue by design does not, and a job the
# listing moves to running clears the streak.
#
# Once `HELD_BACK_AFTER` starts in a row were refused, the host is held back
# (`admit`): no pass offers it until its probe time, `FIRST_PROBE` after the
# refusal that held it back. Then a pass offers it for one job (the probe). A
# start refused at or after the probe time sets the next probe time `wait`
# later, the wait doubled for each probe refused, to at most `LONGEST_PROBE`; a
# start refused before it is counted and moves nothing. A probe that starts
# clears the streak. Each change is counted (`tell`): the host held back, a
# probe refused, and the host taking placements again.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - A `Duration` is `UInt64` nanoseconds; `StoreTime` is the store's own
#   nanosecond reading (`js_state.StoreTime`).
# - `tell` counts through a `PassMetrics` (metrics.mojo), passed last; the
#   `tracing` warning and info lines it writes in Rust are not written. The
#   Rust tests assert none of them.
# - `StartSign` and `Admit` are structs of a tag with a constant for each
#   variant.
# =============================================================================

from js_jobs import StartStreak
from js_state import StoreTime
from js_types import HostId

from .metrics import PassMetrics, StreakChange

comptime _SECOND_NS: UInt64 = 1_000_000_000

# How many starts in a row a host's agent refuses for a cause of the host
# before the host is held back.
comptime HELD_BACK_AFTER: UInt32 = 3

# The wait from the refusal that held a host back to its first probe, in
# nanoseconds: 30 seconds.
comptime FIRST_PROBE_NS: UInt64 = 30 * _SECOND_NS

# The longest wait between two probes of a held-back host, in nanoseconds: 300
# seconds.
comptime LONGEST_PROBE_NS: UInt64 = 300 * _SECOND_NS


@fieldwise_init
struct StartSign(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a listing showed of a start on its host."""

    var _v: UInt8

    # The agent refused a start for a cause of the host.
    comptime Refused = StartSign(_v=0)
    # A job moved to running from placed or starting: the host started it.
    comptime Started = StartSign(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Refused")
        else:
            writer.write("Started")


@fieldwise_init
struct Admit(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether a pass may offer a host, by its start streak (`admit`)."""

    var _v: UInt8

    # The host takes placements as any other.
    comptime Open = Admit(_v=0)
    # The host is held back, and its probe time has not come.
    comptime HeldBack = Admit(_v=1)
    # The host is held back, and its probe time has come: it may be sent one
    # job.
    comptime Probe = Admit(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Open")
        elif self._v == 1:
            writer.write("HeldBack")
        else:
            writer.write("Probe")


def _add_one(count: UInt32) -> UInt32:
    """`count` and one, saturating."""
    if count == UInt32.MAX:
        return count
    return count + 1


def wait(probes: UInt32) -> UInt64:
    """The wait, in nanoseconds, before the next probe of a host held back
    whose last `probes` probes were refused: `FIRST_PROBE_NS` doubled `probes`
    times, at most `LONGEST_PROBE_NS`."""
    var doubling = probes
    if doubling > 16:
        doubling = 16
    var doubled = FIRST_PROBE_NS * (UInt64(1) << UInt64(doubling))
    if doubled > LONGEST_PROBE_NS:
        return LONGEST_PROBE_NS
    return doubled


def after(
    streak: StartStreak, signs: List[StartSign], now: StoreTime
) -> StartStreak:
    """The streak after `streak` of a host whose listing, applied at `now` on
    the store's clock, showed `signs` in its order: a start clears it; a
    refusal adds one, and then holds the host back when it makes
    `HELD_BACK_AFTER` refusals in a row (the first probe is `FIRST_PROBE_NS`
    from `now`), counts a probe refused when the host is held back and `now`
    is at or after its probe time (the next probe is `wait` from `now`), and
    moves nothing else."""
    var next = StartStreak(
        failed=streak.failed,
        probes=streak.probes,
        next_probe=streak.next_probe.copy(),
    )
    for i in range(len(signs)):
        if signs[i] == StartSign.Started:
            next = StartStreak.default()
            continue
        next.failed = _add_one(next.failed)
        if not next.next_probe:
            if next.failed >= HELD_BACK_AFTER:
                next.next_probe = Optional[StoreTime](
                    now.saturating_add(FIRST_PROBE_NS)
                )
        elif now >= next.next_probe.value():
            next.probes = _add_one(next.probes)
            next.next_probe = Optional[StoreTime](
                now.saturating_add(wait(next.probes))
            )
    return next^


def admit(streak: StartStreak, now: StoreTime) -> Admit:
    """Whether a pass at `now`, on the store's clock, may offer the host of
    `streak`: open below `HELD_BACK_AFTER` refusals in a row; held back before
    its probe time; a probe from then (and for a streak that holds no probe
    time, which this build never writes)."""
    if streak.failed < HELD_BACK_AFTER:
        return Admit.Open
    if streak.next_probe and streak.next_probe.value() > now:
        return Admit.HeldBack
    return Admit.Probe


def tell(
    host: HostId,
    before: StartStreak,
    after: StartStreak,
    metrics: PassMetrics,
):
    """Counts what changed of `host`'s streak from `before` to `after`: the
    host held back, a probe of it refused, or the host taking placements
    again. Nothing for a change that leaves it open, nor for a refusal that
    moves no probe time."""
    var was = before.failed >= HELD_BACK_AFTER
    var is_held = after.failed >= HELD_BACK_AFTER
    if not was and is_held:
        metrics.host_start_streak(host, StreakChange.HeldBack)
    elif was and is_held and after.probes > before.probes:
        metrics.host_start_streak(host, StreakChange.ProbeRefused)
    elif was and not is_held:
        metrics.host_start_streak(host, StreakChange.Recovered)
