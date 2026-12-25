# =============================================================================
# host_mark.mojo: how a host is set aside, as the registry marks it and the
# scaler reads it.
#
# The port of `js_types::host_mark` (crates/js-types/src/host_mark.rs). The
# variants are `comptime` constants of `HostMark` named as the Rust variants;
# a mark writes its variant name.
# =============================================================================


@fieldwise_init
struct HostMark(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """How a host is set aside: for whole-node use, or to be scaled away. The
    registry sets only `Draining` and `Releasing`; the other two are the
    vocabulary of the host listing and the scaler's view, which the registry no
    longer produces."""

    var _v: UInt8

    # Set aside for a waiting request.
    comptime Reserved = HostMark(0)
    # A whole-node lease is committed on it: kept like a busy host.
    comptime Held = HostMark(1)
    # Marked by the registry's `drain` or by the scaler: the host holds no run
    # and takes no new job or start of any kind. Only the registry's `undrain`
    # or `release_host` ends the mark.
    comptime Draining = HostMark(2)
    # Marked by the registry's `release_host` or by the scaler: the host is
    # being given back and takes no job. Nothing clears the mark; the
    # registry's `remove` drops the host.
    comptime Releasing = HostMark(3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Reserved")
        elif self._v == 1:
            writer.write("Held")
        elif self._v == 2:
            writer.write("Draining")
        else:
            writer.write("Releasing")
