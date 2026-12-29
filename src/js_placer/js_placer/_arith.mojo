# =============================================================================
# _arith.mojo: the saturating and ceiling integer arithmetic the Rust crate
# gets from `saturating_add`, `saturating_mul`, `div_ceil`, `max` and the
# `u128` helpers of `curve_room.rs`. Mojo's fixed-width integers wrap on
# overflow, so every place the Rust code saturates calls one of these.
# Internal to the package.
#
# The port of the `scale` helper of crates/js-sched-placer/src/curve_room.rs
# (lines 215-217) and of the saturating sums of `Errors::add` in curves.rs; the
# 64-bit helpers are those of `js_sizing._arith`, which is internal to that
# package.
#
# Differences from Rust:
#
#   - `js_sizing`'s helpers are copied, since a package's underscore modules
#     are not imported from another package.
#   - `scale` has a zero divisor as a precondition (Rust would panic); its
#     only caller passes a length of at least one.
# =============================================================================

comptime U64_MAX: UInt64 = 18446744073709551615
comptime U32_MAX: UInt32 = 4294967295


def sat_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or `U64_MAX` when the sum does not fit."""
    var sum = a + b
    if sum < a:
        return U64_MAX
    return sum


def sat_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, or 0 when `b` is more than `a`."""
    if a > b:
        return a - b
    return 0


def sat_sub32(a: UInt32, b: UInt32) -> UInt32:
    """`a - b`, or 0 when `b` is more than `a`."""
    if a > b:
        return a - b
    return 0


def sat_mul(a: UInt64, b: UInt64) -> UInt64:
    """`a * b`, or `U64_MAX` when the product does not fit."""
    var product = UInt128(a) * UInt128(b)
    if product > UInt128(U64_MAX):
        return U64_MAX
    return UInt64(product)


def sat_mul32(a: UInt32, b: UInt32) -> UInt32:
    """`a * b`, or `U32_MAX` when the product does not fit."""
    var product = UInt64(a) * UInt64(b)
    if product > UInt64(U32_MAX):
        return U32_MAX
    return UInt32(product)


def sat_add_u128(a: UInt128, b: UInt128) -> UInt128:
    """`a + b`, or the largest `UInt128` when the sum does not fit."""
    var sum = a + b
    if sum < a:
        return UInt128.MAX
    return sum


def sat_add_i128(a: Int128, b: Int128) -> Int128:
    """`a + b`, or the nearest bound of `Int128` when the sum does not fit."""
    if b > 0 and a > Int128.MAX - b:
        return Int128.MAX
    if b < 0 and a < Int128.MIN - b:
        return Int128.MIN
    return a + b


def div_ceil(a: UInt64, b: UInt64) -> UInt64:
    """`a / b` rounded up (`b` is never 0 where this is called)."""
    var quotient = a // b
    if a % b != 0:
        return quotient + 1
    return quotient


def round_up(value: UInt64, step: UInt64) -> UInt64:
    """`value` rounded up to a multiple of `step`, saturating."""
    return sat_mul(div_ceil(value, step), step)


def max64(a: UInt64, b: UInt64) -> UInt64:
    """The larger of two numbers."""
    if a > b:
        return a
    return b


def min64(a: UInt64, b: UInt64) -> UInt64:
    """The smaller of two numbers."""
    if a < b:
        return a
    return b


def scale(value: UInt64, num: UInt64, den: UInt64) -> UInt64:
    """`value * num / den` worked in 128 bits and held at `U64_MAX` when the
    quotient does not fit. `den` is at least 1: a zero divisor is not
    answered."""
    var product = UInt128(value) * UInt128(num)
    var quotient = product // UInt128(den)
    if quotient > UInt128(U64_MAX):
        return U64_MAX
    return UInt64(quotient)
