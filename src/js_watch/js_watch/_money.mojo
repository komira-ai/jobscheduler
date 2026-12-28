# =============================================================================
# _money.mojo: US cents as the watcher words them.
# =============================================================================


def dollars(cents: UInt64) -> String:
    """`cents` as dollars and cents, as Rust's `{}.{:02}` of `cents / 100` and
    `cents % 100`: 1205 reads `12.05`."""
    var rest = cents % 100
    var pad = String("0") if rest < 10 else String()
    return String(cents // 100, ".", pad, rest)
