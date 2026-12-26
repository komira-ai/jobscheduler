# =============================================================================
# units.mojo: the two byte units of the package.
#
# The port of the constants of `crates/js-sizing/src/lib.rs`.
# =============================================================================

# One mebibyte.
comptime MIB: UInt64 = 1 << 20
# One gibibyte.
comptime GIB: UInt64 = 1 << 30
