# =============================================================================
# platform_id.mojo: `PlatformId`, the name of a container platform.
#
# The port of `PlatformId` of `crates/js-platform/src/lib.rs`. A `String` in a
# newtype; it orders and compares by its text. The Rust `AsRef<str>` and
# `Display` are `as_str` and `Writable`.
# =============================================================================


struct PlatformId(Copyable, Comparable, Equatable, Movable, Writable):
    """The name of a container platform: a `[[platform]]` table's `name`, or a
    name the configuration loader made for a pool that names its provider
    directly."""

    var _name: String

    def __init__(out self, name: String):
        """The platform called `name`. The loader checks the grammar of a name
        the operator wrote; this takes any text."""
        self._name = name.copy()

    @staticmethod
    def new(name: String) -> Self:
        """The platform called `name` (the same as `PlatformId(name)`)."""
        return Self(name)

    def as_str(self) -> String:
        """The name."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def __lt__(self, other: Self) -> Bool:
        return self._name < other._name

    def __le__(self, other: Self) -> Bool:
        return self._name <= other._name

    def __gt__(self, other: Self) -> Bool:
        return self._name > other._name

    def __ge__(self, other: Self) -> Bool:
        return self._name >= other._name

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self._name)
