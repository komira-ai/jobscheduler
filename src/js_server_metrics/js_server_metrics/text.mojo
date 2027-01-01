# =============================================================================
# text.mojo: the pieces every family of the text is written from: the HELP and
# TYPE lines, a label value's escape, a duration in seconds, a ratio in
# thousandths and a counter with no label.
#
# The port of `label`, `seconds`, `family` and `counter` of
# crates/js-lease-server/src/metrics/render.rs and of `decimal` of placement.rs.
#
# Differences from the Rust code:
# - A duration is nanoseconds (`seconds_ns`) or microseconds (`seconds_us`, a
#   histogram's sum). Both compute what `Duration::as_secs_f64` does, the whole
#   seconds plus the rest over 1e9 as two Float64 terms, and write it with
#   komira's `format_sample_value` (the shortest decimal that reads back, no
#   exponent, no `.0`), which is what Rust's `Display` of the Float64 writes.
# - `label` is komira's `escape_label_value`, which escapes the same three
#   bytes (a backslash, a double quote, a line feed).
# =============================================================================

from metrics.text_format import escape_label_value, format_sample_value


def label(value: String) -> String:
    """`value` as a label value: a backslash, a double quote and a line feed
    escaped."""
    return escape_label_value(value)


def seconds_parts(secs: UInt64, nanos: UInt64) -> String:
    """A duration of `secs` whole seconds and `nanos` nanoseconds (under a
    billion) in seconds, as the text writes a number: the two Float64 terms
    `Duration::as_secs_f64` sums."""
    return format_sample_value(Float64(secs) + Float64(nanos) / 1e9)


def seconds_ns(ns: UInt64) -> String:
    """`ns` nanoseconds in seconds, as the text writes a number."""
    return seconds_parts(ns // 1_000_000_000, ns % 1_000_000_000)


def seconds_us(us: UInt64) -> String:
    """`us` microseconds in seconds, as the text writes a number
    (`Duration::from_micros(us)`)."""
    return seconds_parts(us // 1_000_000, (us % 1_000_000) * 1000)


def decimal(permille: UInt64) -> String:
    """`permille` thousandths as a decimal with no trailing zero and no
    trailing point: 2500 is `2.5`, 1000 is `1`, 1 is `0.001`. Integer
    arithmetic, so exact."""
    var whole = permille // 1000
    var part = permille % 1000
    var out = String(whole)
    if part == 0:
        return out^
    var digits = String()
    if part < 100:
        digits += "0"
    if part < 10:
        digits += "0"
    digits += String(part)
    var end = 3
    var bytes = digits.as_bytes()
    while end > 0 and bytes[end - 1] == 48:
        end -= 1
    out += "."
    out += String(StringSlice(unsafe_from_utf8=bytes[0:end]))
    return out^


def family(mut out: String, name: String, kind: String, help: String):
    """Appends the HELP and TYPE lines of the family `name` of the kind
    `kind`. The help is written as it is."""
    out += "# HELP "
    out += name
    out += " "
    out += help
    out += "\n# TYPE "
    out += name
    out += " "
    out += kind
    out += "\n"


def counter(mut out: String, name: String, help: String, value: UInt64):
    """Appends the family `name`, a counter with no label, and its one sample
    `value`."""
    family(out, name, "counter", help)
    out += name
    out += " "
    out += String(value)
    out += "\n"


def sample(mut out: String, name: String, labels: String, value: String):
    """Appends the sample line `name{labels} value`; `labels` is written as it
    is, each value already escaped."""
    out += name
    out += "{"
    out += labels
    out += "} "
    out += value
    out += "\n"


def pair(name: String, value: String) -> String:
    """The label `name="value"`, the value escaped."""
    return name + '="' + label(value) + '"'
