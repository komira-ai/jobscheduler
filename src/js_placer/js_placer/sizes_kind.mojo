# =============================================================================
# sizes_kind.mojo: the kind's curve, the CPU curve a job falls back to when
# none of its own class, its target class and its target kind class has one
# (`docs/design/placement-profiles-live.md`, "The kind's curve"), as flat sizing
# falls back from a class to its kind: the server's `--placement-kind-curves`.
#
# A job's kind is the class its `size-fallback` label names. While the kind mode
# is not `KindCurves.Off` and profiles are kept, every run is taught to its
# kind's profiles as well as to its class's. A job whose class has a curve is
# judged by its class's curve in every kind mode, and one whose class has none
# by its target class's when that has one, else by its target kind class's (its
# target's actions of its kind, sizes_target.mojo); one whose class, target
# class and target kind class have none, whose kind has one, has that curve as
# its kind curve: under `KindCurves.Shadow` it is judged by its flat figure and
# the placement records the kind curve beside it, under `KindCurves.On` the kind
# curve is the curve it is judged by.
#
# The port of crates/js-sched-placer/src/sizes_kind.rs: the `KindCurves` type.
# The functions that read a `JobSizes` (`kind_curves`, `teaches_kinds`) are in
# sizes_kind_on.mojo, and `with_kind_curves` is a builder of `JobSizes`.
#
# Differences from Rust:
#
#   - The enum is a struct with one byte and its variants as constants
#     (`KindCurves.On`); its `Default` is `KindCurves.default()`, `On`.
# =============================================================================


struct KindCurves(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether a job whose class has no curve falls back to its kind's: `Off`,
    `Shadow` (recorded, not read) or `On` (read as a class's would be)."""

    var _v: UInt8

    # The kind's curve is neither taught nor read.
    comptime Off = KindCurves(0)
    # The kind's curve is taught and recorded beside the placement, not read.
    comptime Shadow = KindCurves(1)
    # The kind's curve is taught and read as a class's is.
    comptime On = KindCurves(2)

    def __init__(out self, v: UInt8):
        """The mode numbered `v` (the constants name the valid ones)."""
        self._v = v

    @staticmethod
    def default() -> Self:
        """`On`, the mode a server has unless it sets another."""
        return Self.On

    def as_str(self) -> String:
        """The mode as the flag writes it: `off`, `shadow` or `on`."""
        if self._v == 0:
            return String("off")
        if self._v == 1:
            return String("shadow")
        return String("on")

    @staticmethod
    def parse(word: String) -> Optional[Self]:
        """The mode `word` names (`off`, `shadow` or `on`), None for any other
        text."""
        if word == "off":
            return Optional[Self](Self.Off)
        if word == "shadow":
            return Optional[Self](Self.Shadow)
        if word == "on":
            return Optional[Self](Self.On)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name as Rust's `Debug` does: `Off`, `Shadow` or
        `On`."""
        if self._v == 0:
            writer.write("Off")
        elif self._v == 1:
            writer.write("Shadow")
        else:
            writer.write("On")
