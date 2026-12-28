# =============================================================================
# pairs.mojo: the two small records the maps of the Rust crate become.
#
# Rust passes a tree's directory as a `BTreeMap<TreeName, PathBuf>` and the
# environment as a `Vec<(String, String)>`; here a map is a list of named
# paths (kept in name order where order is observable) and the environment is
# a list of `EnvPair`s. Internal to the package; `__init__.mojo` exports both.
# =============================================================================


struct NamedPath(Copyable, Equatable, Movable, Writable):
    """A tree (or an entrypoint) and the path it resolves to."""

    var name: String
    """The tree's or entrypoint's name."""
    var path: String
    """Its absolute path."""

    def __init__(out self, name: String, path: String):
        self.name = name
        self.path = path

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, "=", self.path)


struct EnvPair(Copyable, Equatable, Movable, Writable):
    """One environment variable: a name and its value."""

    var name: String
    """The variable's name."""
    var value: String
    """Its value."""

    def __init__(out self, name: String, value: String):
        self.name = name
        self.value = value

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, "=", self.value)
