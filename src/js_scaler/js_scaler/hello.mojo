# =============================================================================
# hello.mojo: one way a hello can fail its offer.
#
# The `HelloDimension` of crates/js-scaler/src/verify.rs. It is a module of
# its own because the records (`record.rs`) name it in an offer cool-down and
# the verification (`verify.rs`) names the records' `StoredOffer`: Rust lets
# two modules name each other, a Mojo package does not.
#
# Differences from Rust: the serde spelling is `name()` and `parse`, which
# the records file's reader and writer use; `Display` is `String(x)`, the
# same text as `name()`.
# =============================================================================


@fieldwise_init
struct HelloDimension(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """One way a hello can fail its offer. Ordered as the verdict lists the
    dimensions."""

    var _v: UInt8

    # The accelerator model, compared by canonical name after alias resolution.
    comptime AcceleratorModel = HelloDimension(_v=0)
    # The number of accelerators: fewer than the offer's.
    comptime AcceleratorCount = HelloDimension(_v=1)
    # The CPU architecture.
    comptime Architecture = HelloDimension(_v=2)
    # CPU, below the offer's less the tolerance.
    comptime Cpu = HelloDimension(_v=3)
    # Memory, below the offer's less the tolerance.
    comptime Memory = HelloDimension(_v=4)
    # Disk, below the offer's less the tolerance.
    comptime Disk = HelloDimension(_v=5)

    @staticmethod
    def all() -> List[HelloDimension]:
        """Every dimension, in order."""
        var out = List[HelloDimension]()
        for i in range(6):
            out.append(HelloDimension(_v=UInt8(i)))
        return out^

    def name(self) -> String:
        """The name the records file, the status view and the logs use:
        `accelerator_model`, `accelerator_count`, `architecture`, `cpu`,
        `memory` or `disk`."""
        if self == Self.AcceleratorModel:
            return String("accelerator_model")
        if self == Self.AcceleratorCount:
            return String("accelerator_count")
        if self == Self.Architecture:
            return String("architecture")
        if self == Self.Cpu:
            return String("cpu")
        if self == Self.Memory:
            return String("memory")
        return String("disk")

    def debug_name(self) -> String:
        """The variant's name as Rust's `Debug` writes it (`AcceleratorModel`)."""
        var names = List[String]()
        names.append("AcceleratorModel")
        names.append("AcceleratorCount")
        names.append("Architecture")
        names.append("Cpu")
        names.append("Memory")
        names.append("Disk")
        return names[Int(self._v)].copy()

    @staticmethod
    def parse(text: String) -> Optional[HelloDimension]:
        """The dimension named `text`, exactly as `name` writes it."""
        for each in Self.all():
            if each.name() == text:
                return Optional[HelloDimension](each)
        return Optional[HelloDimension]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the dimension's name."""
        writer.write(self.name())
