# =============================================================================
# _arith.mojo: the saturating and ceiling integer arithmetic the Rust crate
# gets from `saturating_add`, `saturating_mul`, `div_ceil` and `max`. Mojo's
# fixed-width integers wrap on overflow, so every place the Rust code
# saturates calls one of these. Internal to the package.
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
