# =============================================================================
# param.mojo: a name and a value, as a profile parameter or an environment variable.
#
# Rust writes both as a `(String, String)` pair; here the pair is a struct.
# =============================================================================


struct Param(Copyable, Equatable, Movable, Writable):
    """A name and its value: a `-D` parameter of a profile, or an environment variable."""

    var name: String
    """The name."""
    var value: String
    """The value."""

    def __init__(out self, name: String, value: String):
        self.name = name
        self.value = value

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, "=", self.value)
