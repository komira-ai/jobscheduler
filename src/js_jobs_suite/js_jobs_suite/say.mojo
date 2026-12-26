# =============================================================================
# say.mojo: the assertions of the checks, values as Rust's `{:?}` writes them
# for the checks' messages, and the barrier two racing threads wait on.
#
# Not a port of one Rust file: the Rust checks use `assert!`, `assert_eq!` and
# `std::sync::Barrier` inline (crates/js-jobs/src/suite/*.rs).
#
# Differences from the Rust code:
# - A failed assertion raises an `Error` whose text is `"<name>: <what>"`, as
#   every Rust assertion message of a check starts with the check's own name
#   (the flawed-fake tests match a substring of it). `expect_eq` and
#   `expect_ne` append what the two sides were, in the form
#   ` (left: <left>, right: <right>)`, where Rust's `assert_eq!` writes them on
#   lines of their own; the message `<name>: <what>` is a prefix of both.
# - `debug_quoted` copies every non-ASCII character as it is, where Rust
#   escapes the ones its tables name unprintable.
# - `SpinBarrier` is `std::sync::Barrier`: `parties` threads each call `wait`,
#   and none returns before all have arrived. It spins; it reads no clock, so no
#   test races a timeout, and a thread that never arrives holds the others
#   (the checks join their threads with `fork_join`, which runs every body).
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI64


def fail(name: String, what: String) raises:
    """Raises the assertion `"<name>: <what>"`."""
    raise Error(name + ": " + what)


def check(ok: Bool, name: String, what: String) raises:
    """Rust's `assert!(ok, "{name}: {what}")`: raises `"<name>: <what>"` when
    `ok` is false. The message is built before the call, whether or not `ok`
    holds, so it names only values that exist in both cases."""
    if not ok:
        raise Error(name + ": " + what)


def expect_eq[
    T: Equatable & Writable
](got: T, want: T, name: String, what: String) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")`: raises
    `"<name>: <what> (left: <got>, right: <want>)"` unless the two are
    equal."""
    if not (got == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + String(got)
            + ", right: "
            + String(want)
            + ")"
        )


def expect_ne[
    T: Equatable & Writable
](got: T, other: T, name: String, what: String) raises:
    """Rust's `assert_ne!(got, other, "{name}: {what}")`: raises
    `"<name>: <what> (left: <got>, right: <other>)"` when the two are
    equal."""
    if got == other:
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + String(got)
            + ", right: "
            + String(other)
            + ")"
        )


def expect_opt_eq[
    T: Equatable & Writable & Copyable & Movable
](got: Optional[T], want: Optional[T], name: String, what: String) raises:
    """`expect_eq` of two optionals, written as Rust's `Some(..)` and `None`."""
    var same = False
    if got is None and want is None:
        same = True
    elif got is not None and want is not None:
        same = got.value() == want.value()
    if not same:
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + debug_opt(got)
            + ", right: "
            + debug_opt(want)
            + ")"
        )


def debug_opt[T: Writable & Copyable & Movable](value: Optional[T]) -> String:
    """`value` as Rust's `{:?}` writes an `Option`: `Some(..)` or `None`."""
    if value is None:
        return String("None")
    return String("Some(") + String(value.value()) + ")"


def _ascii(mut out: List[UInt8], text: String):
    out.extend(Span(text.as_bytes()))


def _hex_digit(d: Int) -> UInt8:
    if d < 10:
        return UInt8(0x30 + d)
    return UInt8(0x57 + d)  # `a` is 0x61


def _hex(mut out: List[UInt8], code: UInt32):
    """`\\u{<hex>}` of `code`: lowercase hex digits, no leading zeros."""
    _ascii(out, "\\u{")
    var shift = 28
    while shift > 0 and (code >> UInt32(shift)) & 0xF == 0:
        shift -= 4
    while shift >= 0:
        out.append(_hex_digit(Int((code >> UInt32(shift)) & 0xF)))
        shift -= 4
    _ascii(out, "}")


def debug_quoted(text: String) -> String:
    """`text` in double quotes, escaped as Rust's `{:?}` of a `str` escapes it:
    `\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0`, and `\\u{<hex>}` for any other
    ASCII control character. Characters beyond ASCII are copied."""
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    var b = text.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c == UInt8(ord('"')) or c == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(c)
        elif c == UInt8(0x0A):
            _ascii(out, "\\n")
        elif c == UInt8(0x0D):
            _ascii(out, "\\r")
        elif c == UInt8(0x09):
            _ascii(out, "\\t")
        elif c == UInt8(0):
            _ascii(out, "\\0")
        elif c < UInt8(0x20) or c == UInt8(0x7F):
            _hex(out, UInt32(c))
        else:
            out.append(c)
    out.append(UInt8(ord('"')))
    # Only ASCII bytes were added, and the other bytes of `text` copied in
    # order, so the UTF-8 stays well formed.
    return String(unsafe_from_utf8=Span(out))


def debug_list(items: List[String]) -> String:
    """`items` as Rust's `{:?}` writes a `Vec<String>`: `["a", "b"]`."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += debug_quoted(items[i])
    out += "]"
    return out^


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


def debug_duration_ns(ns: UInt64) -> String:
    """A span of `ns` nanoseconds as Rust's `{:?}` writes a `Duration`: `5ms`,
    `2.5ms`, `1s`, `700ns`."""
    var out = String()
    var secs = ns // 1_000_000_000
    var nanos = ns % 1_000_000_000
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


struct _BarrierCell(Movable):
    """What the copies of one `SpinBarrier` share."""

    var arrived: AtomicI64
    var parties: Int

    def __init__(out self, parties: Int):
        self.arrived = AtomicI64(Int64(0))
        self.parties = parties


struct SpinBarrier(Copyable, Movable):
    """Rust's `std::sync::Barrier`: `parties` threads each call `wait`, and
    none returns before all have arrived. Copies share the one barrier. It is
    reusable: after `parties` calls the next `parties` calls meet again."""

    var _cell: ArcPointer[_BarrierCell]

    def __init__(out self, parties: Int):
        """A barrier of `parties` threads."""
        self._cell = ArcPointer[_BarrierCell](_BarrierCell(parties))

    def wait(self):
        """Arrives, and returns once every party of this round has."""
        ref cell = self._cell[]
        var n = Int(cell.arrived.fetch_add(Int64(1))) + 1
        var parties = cell.parties
        var target = ((n + parties - 1) // parties) * parties
        while Int(cell.arrived.load()) < target:
            pass


def sort_strings(mut items: List[String]):
    """Sorts `items` in bytewise order, in place (Rust's `Vec::sort` of
    strings); a stable insertion sort, the lists being a few entries long."""
    for i in range(1, len(items)):
        var j = i
        while j > 0 and items[j] < items[j - 1]:
            var held = items[j].copy()
            items[j] = items[j - 1].copy()
            items[j - 1] = held^
            j -= 1
