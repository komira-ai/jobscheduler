# =============================================================================
# _time.mojo: saturating arithmetic on spans of nanoseconds, and a span as
# Rust's `{:?}` writes a `Duration`. Internal to the package (its name starts
# with an underscore); the root re-exports nothing of it.
#
# There is no Rust file this ports: Rust's `Duration` methods
# (`saturating_add`, `saturating_sub`, `Duration::from_secs`, its `Debug`)
# are these functions over a `UInt64` of nanoseconds.
#
# Differences from the Rust code:
#
#   - A `Duration` is a `UInt64` of nanoseconds, so a span beyond
#     `UInt64.MAX` nanoseconds (about 584 years) saturates where Rust's holds
#     it.
# =============================================================================


comptime NS_PER_SEC: UInt64 = 1_000_000_000
comptime _U64_MAX: UInt64 = 18446744073709551615


def sat_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or `UInt64.MAX` when the sum does not fit."""
    if a > _U64_MAX - b:
        return _U64_MAX
    return a + b


def sat_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, or 0 when `b` is more than `a`."""
    if b >= a:
        return 0
    return a - b


def sat_mul(a: UInt64, b: UInt64) -> UInt64:
    """`a * b`, or `UInt64.MAX` when the product does not fit."""
    if a == 0 or b == 0:
        return 0
    if b > _U64_MAX // a:
        return _U64_MAX
    return a * b


def secs_ns(s: UInt64) -> UInt64:
    """`s` seconds in nanoseconds, or `UInt64.MAX` when they do not fit."""
    return sat_mul(s, NS_PER_SEC)


def _decimal(mut out: String, integer: UInt64, fraction: UInt64, divisor: UInt64):
    """Rust's `Duration` decimal: the integer part, then the fraction's digits
    without trailing zeros."""
    out += String(integer)
    var frac = fraction
    var div = divisor
    if frac > 0:
        out += "."
        while frac > 0 and div > 0:
            out += String(frac // div)
            frac = frac % div
            div = div // 10


def debug_duration(ns: UInt64) -> String:
    """A span of `ns` nanoseconds as Rust's `{:?}` writes a `Duration`: `0ns`,
    `700ns`, `1.5` then micro sign then `s`, `2.5ms`, `1s`, `90s`, `1.5s`."""
    var out = String()
    var secs = ns // NS_PER_SEC
    var nanos = ns % NS_PER_SEC
    if secs > 0:
        _decimal(out, secs, nanos, 100_000_000)
        out += "s"
    elif nanos >= 1_000_000:
        _decimal(out, nanos // 1_000_000, nanos % 1_000_000, 100_000)
        out += "ms"
    elif nanos >= 1_000:
        _decimal(out, nanos // 1_000, nanos % 1_000, 100)
        out += String(chr(0xB5))
        out += "s"
    else:
        out += String(nanos)
        out += "ns"
    return out^
