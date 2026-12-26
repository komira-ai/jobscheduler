# =============================================================================
# duration.mojo: the duration readers of the server's flags and keys.
#
# The port of `parse_duration` (crates/js-lease-server/src/config.rs) and of
# the readers built on it: `parse_job_retention` (config/retention.rs),
# `parse_job_feed_retention` (config/feed_retention.rs) and `parse_max_job_wall`
# (config/job_wall.rs).
#
# What differs from Rust: a duration is a `UInt64` of milliseconds, where Rust
# holds a `Duration`. A text of days (`7d`) that is more than `UInt64.MAX`
# milliseconds is refused here, where Rust takes it up to `u64::MAX` seconds;
# no operator writes a window of 584 million years.
# =============================================================================

from js_config.refusal import BadValue
from js_config.text import all_digits, quoted, rust_u64

comptime JOB_RETENTION_MUST: StaticString = "must be a duration of at least one minute, such as 7d, 36h or 90m"
"""What `--job-retention`, `--job-allocation-retention` and their keys must be;
the whole reason of a refusal."""

comptime JOB_FEED_RETENTION_MUST: StaticString = "must be a whole number of feed changes to keep, at least 1, such as 100000"
"""What `--job-feed-retention` and its key must be; the whole reason of a
refusal."""

comptime MAX_JOB_WALL_MUST: StaticString = "must be a duration of at least one second, such as 30d, 12h or 90m"
"""What `--max-job-wall` and its key must be; the whole reason of a refusal."""

comptime DEFAULT_JOB_RETENTION_MS: UInt64 = 604_800_000
"""How long an ended job is kept unless set: seven days, in milliseconds."""

comptime DEFAULT_JOB_ALLOCATION_RETENTION_MS: UInt64 = 1_209_600_000
"""How long a freed allocation's row is kept unless set: fourteen days, in
milliseconds."""

comptime DEFAULT_JOB_FEED_RETENTION: UInt64 = 100_000
"""How many of the newest feed changes the job store keeps unless set."""

comptime DEFAULT_MAX_JOB_WALL_MS: UInt64 = 2_592_000_000
"""The most a submitted job's wall limit may be unless set: thirty days, in
milliseconds."""

comptime _MS_PER_DAY: UInt64 = 86_400_000
comptime _MIN_RETENTION_MS: UInt64 = 60_000
comptime _MIN_WALL_MS: UInt64 = 1_000


def _is_digit(c: UInt8) -> Bool:
    return c >= UInt8(ord("0")) and c <= UInt8(ord("9"))


def _count_millis(text: String) -> Optional[UInt64]:
    """The milliseconds of `text` read as a count and an optional unit, zero
    included; none when the text is not one or overflows."""
    var b = text.as_bytes()
    var n = len(b)
    var i = 0
    var count = UInt64(0)
    while i < n and _is_digit(b[i]):
        var digit = UInt64(b[i] - UInt8(ord("0")))
        if count > (UInt64.MAX - digit) // 10:
            return None
        count = count * 10 + digit
        i += 1
    if i == 0:
        return None
    var rest = n - i
    var factor = UInt64(0)
    if rest == 0:
        factor = 1000
    elif rest == 1:
        if b[i] == UInt8(ord("s")):
            factor = 1000
        elif b[i] == UInt8(ord("m")):
            factor = 60_000
        elif b[i] == UInt8(ord("h")):
            factor = 3_600_000
        else:
            return None
    elif rest == 2 and b[i] == UInt8(ord("m")) and b[i + 1] == UInt8(ord("s")):
        factor = 1
    else:
        return None
    if count > UInt64.MAX // factor:
        return None
    return count * factor


def _positive_millis(text: String) -> Optional[UInt64]:
    """`parse_duration` as an option: none for a refused text."""
    var millis = _count_millis(text)
    if millis and millis.value() > 0:
        return millis
    return None


def _days_or_duration(text: String) -> Optional[UInt64]:
    """A whole number of days with the suffix `d`, else a `parse_duration`
    duration, in milliseconds; none for anything else."""
    var b = text.as_bytes()
    var n = len(b)
    if n > 0 and b[n - 1] == UInt8(ord("d")):
        # Digits only: `u64`'s parser would also take a leading `+`.
        if n == 1:
            return None
        var days = UInt64(0)
        for i in range(n - 1):
            if not _is_digit(b[i]):
                return None
            var digit = UInt64(b[i] - UInt8(ord("0")))
            if days > (UInt64.MAX - digit) // 10:
                return None
            days = days * 10 + digit
        if days > UInt64.MAX // _MS_PER_DAY:
            return None
        return days * _MS_PER_DAY
    return _positive_millis(text)


def parse_duration(text: String) raises BadValue -> UInt64:
    """A duration in milliseconds: a whole count with an optional unit, `90`,
    `90s`, `250ms`, `15m` or `2h`. A bare count is seconds. Zero, a sign, a
    fraction, a space, an unknown unit and a count that overflows are refused
    with `<text quoted> is not a positive duration such as 600, 600s, 250ms,
    10m or 1h`."""
    var millis = _positive_millis(text)
    if millis:
        return millis.value()
    raise BadValue(
        quoted(text)
        + " is not a positive duration such as 600, 600s, 250ms, 10m or 1h"
    )


def parse_job_retention(text: String) raises BadValue -> UInt64:
    """How long an ended job (or a freed allocation's row) is kept, in
    milliseconds: whole days with `d` (`7d`) or a `parse_duration` duration, of
    at least one minute. The reason of a refusal is `JOB_RETENTION_MUST`."""
    var millis = _days_or_duration(text)
    if millis and millis.value() >= _MIN_RETENTION_MS:
        return millis.value()
    raise BadValue(String(JOB_RETENTION_MUST))


def parse_job_feed_retention(text: String) raises BadValue -> UInt64:
    """How many feed changes the job store keeps: digits only (no sign, no
    unit), at least 1, no more than `UInt64.MAX`. The reason of a refusal is
    `JOB_FEED_RETENTION_MUST`."""
    if all_digits(text):
        var keep = rust_u64(text)
        if keep and keep.value() >= 1:
            return keep.value()
    raise BadValue(String(JOB_FEED_RETENTION_MUST))


def parse_max_job_wall(text: String) raises BadValue -> UInt64:
    """The most a submitted job's wall limit may be, in milliseconds: whole
    days with `d` or a `parse_duration` duration, of at least one second. The
    reason of a refusal is `MAX_JOB_WALL_MUST`."""
    var millis = _days_or_duration(text)
    if millis and millis.value() >= _MIN_WALL_MS:
        return millis.value()
    raise BadValue(String(MAX_JOB_WALL_MUST))
