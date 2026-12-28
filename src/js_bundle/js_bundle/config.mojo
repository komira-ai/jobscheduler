# =============================================================================
# config.mojo: the config document (format section 1.3) and the closed
# vocabularies it uses.
#
# The port of crates/js-bundle/src/config.rs. Field order in each struct is
# the order of the canonical JSON; reordering a field changes every config
# digest, so the golden test pins it. Reading the document (`parse`) and
# writing it (`to_canonical_json`) are in `_config_json.mojo`, the rules of
# `validate` in `validate.mojo`.
#
# What differs from the Rust crate:
#   - Rust gets the wire names of the enums from serde (`kebab-case` and
#     `lowercase`); here `as_str` names them and `parse` reads them, raising
#     `FieldParseError` (the Rust enums have no `parse`: serde refuses an
#     unknown name). Order is declaration order, as the derived `Ord`.
#   - `entrypoints` is a list of `Entrypoint`s sorted by name, where Rust has a
#     `BTreeMap`; `parse` sorts it and `to_canonical_json` writes it sorted.
#   - The serde derive of `BundleConfig` is a reader written by hand over
#     komira's `json` (see `_config_json.mojo`), so the words of a refusal at
#     read are this package's own.
# =============================================================================

from ._config_json import read_config, write_config
from .limits import MAX_CONFIG_BYTES
from .error import ConfigError
from .names import DiffId, FieldParseError, TreeName
from .template import Template
from .validate import validate_config
from .version import DottedVersion


struct ReadGrantKind(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """A read a bundle may ask the agent for: the closed vocabulary. The agent
    maps each to a fixed set of paths or a sysctl class; a bundle names no
    path, no pattern and no profile text."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Certificate stores.
    comptime SystemCerts = ReadGrantKind(_v=0)
    # The time zone database.
    comptime Timezone = ReadGrantKind(_v=1)
    # The resolver configuration.
    comptime ResolverConfig = ReadGrantKind(_v=2)
    # The sysctl information class (no file).
    comptime SysctlInfo = ReadGrantKind(_v=3)
    # Locale data.
    comptime Locale = ReadGrantKind(_v=4)

    @staticmethod
    def all() -> List[ReadGrantKind]:
        """Every kind, in the order of the format."""
        return [Self.SystemCerts, Self.Timezone, Self.ResolverConfig, Self.SysctlInfo, Self.Locale]

    def as_str(self) -> StaticString:
        """The name in the config."""
        if self == Self.SystemCerts:
            return "system-certs"
        elif self == Self.Timezone:
            return "timezone"
        elif self == Self.ResolverConfig:
            return "resolver-config"
        elif self == Self.SysctlInfo:
            return "sysctl-info"
        return "locale"

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The kind named `text`, or the `FieldParseError` of any other
        text."""
        for kind in Self.all():
            if kind.as_str() == text:
                return kind
        raise FieldParseError("read grant", text)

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
        writer.write(self.as_str())


struct XcodeComponent(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """A component of Xcode a bundle's tools call."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # The C compiler.
    comptime Clang = XcodeComponent(_v=0)
    # The Swift compiler.
    comptime Swift = XcodeComponent(_v=1)
    # The Metal compiler.
    comptime Metal = XcodeComponent(_v=2)
    # The simulator control tool.
    comptime Simctl = XcodeComponent(_v=3)

    @staticmethod
    def all() -> List[XcodeComponent]:
        """Every component, in declaration order (the order the canonical
        JSON writes a set of them)."""
        return [Self.Clang, Self.Swift, Self.Metal, Self.Simctl]

    def as_str(self) -> StaticString:
        """The name in the config."""
        if self == Self.Clang:
            return "clang"
        elif self == Self.Swift:
            return "swift"
        elif self == Self.Metal:
            return "metal"
        return "simctl"

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The component named `text`, or the `FieldParseError` of any other
        text."""
        for component in Self.all():
            if component.as_str() == text:
                return component
        raise FieldParseError("xcode component", text)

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
        writer.write(self.as_str())


struct NetworkLevel(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """How much network a run may use, lowest first."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # No network.
    comptime Off = NetworkLevel(_v=0)
    # Loopback only.
    comptime Loopback = NetworkLevel(_v=1)
    # Unrestricted.
    comptime On = NetworkLevel(_v=2)

    @staticmethod
    def all() -> List[NetworkLevel]:
        """Every level, lowest first."""
        return [Self.Off, Self.Loopback, Self.On]

    def as_str(self) -> StaticString:
        """The name in the config."""
        if self == Self.Off:
            return "off"
        elif self == Self.Loopback:
            return "loopback"
        return "on"

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The level named `text`, or the `FieldParseError` of any other
        text."""
        for level in Self.all():
            if level.as_str() == text:
                return level
        raise FieldParseError("network level", text)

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
        writer.write(self.as_str())


struct EnvOp(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """How an `EnvRule` combines with a variable that may already be set."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Replaces the variable; one value.
    comptime Set = EnvOp(_v=0)
    # Puts the values, joined by `:`, before the existing value.
    comptime Prepend = EnvOp(_v=1)
    # Puts the values, joined by `:`, after the existing value.
    comptime Append = EnvOp(_v=2)
    # Sets the variable only when it is absent; one value.
    comptime Default = EnvOp(_v=3)

    @staticmethod
    def all() -> List[EnvOp]:
        """Every operation, in declaration order."""
        return [Self.Set, Self.Prepend, Self.Append, Self.Default]

    def as_str(self) -> StaticString:
        """The name in the config."""
        if self == Self.Set:
            return "set"
        elif self == Self.Prepend:
            return "prepend"
        elif self == Self.Append:
            return "append"
        return "default"

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The operation named `text`, or the `FieldParseError` of any other
        text."""
        for op in Self.all():
            if op.as_str() == text:
                return op
        raise FieldParseError("env op", text)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct XcodeNeed(Copyable, Equatable, Movable):
    """A constraint on the host Xcode, not content: the bundle ships none."""

    var min: DottedVersion
    """The lowest Xcode version that works."""
    var components: List[XcodeComponent]
    """The components the tools call, without repeats. A set: the canonical
    JSON writes it sorted (`clang`, `swift`, `metal`, `simctl`)."""

    def satisfied_by(self, version: DottedVersion, have: List[XcodeComponent]) -> Bool:
        """Whether an Xcode of `version` that has the components `have` meets
        the need."""
        if version < self.min:
            return False
        for need in self.components:
            var found = False
            for got in have:
                if got == need:
                    found = True
                    break
            if not found:
                return False
        return True

    def __eq__(self, other: Self) -> Bool:
        return self.min == other.min and self.components == other.components

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Layer(Copyable, Equatable, Movable):
    """One tree of a bundle."""

    var tree: TreeName
    """The tree's name."""
    var diff_id: DiffId
    """The digest of the uncompressed tar, which names the tree in the store."""
    var uncompressed_bytes: UInt64
    """The ceiling on the tree's bytes: a decompression-bomb guard."""
    var entries: UInt64
    """The ceiling on the tree's entries."""
    var license: String
    """An SPDX licence expression."""
    var source_url: String
    """Where the tree's source is."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.tree == other.tree
            and self.diff_id == other.diff_id
            and self.uncompressed_bytes == other.uncompressed_bytes
            and self.entries == other.entries
            and self.license == other.license
            and self.source_url == other.source_url
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct EnvRule(Copyable, Equatable, Movable):
    """One environment rule."""

    var name: String
    """The variable, as `check_env_name` allows."""
    var op: EnvOp
    """How the rule combines."""
    var values: List[Template]
    """The values: exactly one for `set` and `default`, at least one for
    `prepend` and `append`."""
    var locked: Bool
    """Whether a job's environment is refused when it sets the variable."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.op == other.op
            and self.values == other.values
            and self.locked == other.locked
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Entrypoint(Copyable, Equatable, Movable):
    """A program of the bundle, named as a job names it: `@bundle/<name>`."""

    var name: String
    """The entrypoint's name."""
    var path: Template
    """`${tree:NAME}/relative/path` to a regular file of the tree."""

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Seatbelt(Copyable, Equatable, Movable):
    """The `seatbelt` section."""

    var reads: List[ReadGrantKind]
    """The reads the tools need, without repeats. The order is significant:
    the profile builder reads the grants in it, so two orders are two configs
    and the canonical JSON keeps it."""
    var network_max: NetworkLevel
    """The highest network level the tools need."""

    def __eq__(self, other: Self) -> Bool:
        return self.reads == other.reads and self.network_max == other.network_max

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Built(Copyable, Equatable, Movable):
    """The `built` section."""

    var deployment_target: DottedVersion
    """The deployment target the binaries were built for."""
    var tool: String
    """The tool that wrote the bundle, with its version."""

    def __eq__(self, other: Self) -> Bool:
        return self.deployment_target == other.deployment_target and self.tool == other.tool

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct BundleConfig(Copyable, Equatable, Movable):
    """The config of a bundle, `application/vnd.komira.js.bundle.config.v1+json`.

    Unknown fields are refused, so a writer of a newer schema is refused
    loudly rather than half read. `BundleConfig.parse` is the one entry point
    for bytes: it applies the size limit, bounds what an error echoes and
    validates. A config built in memory is checked with `validate` before it
    is used."""

    var schema: UInt32
    """The schema major version, `1`."""
    var os: String
    """The operating system, `darwin`."""
    var architecture: String
    """The CPU architecture, `arm64`."""
    var os_version: DottedVersion
    """The minimum macOS version the bundle runs on (`os.version` in JSON)."""
    var name: String
    """The bundle's name."""
    var version: String
    """The bundle's version."""
    var layers: List[Layer]
    """One entry per manifest layer, by index."""
    var env: List[EnvRule]
    """The environment rules, applied in order."""
    var system_path: Bool
    """Whether the system directories follow the bundle's `PATH` entries."""
    var entrypoints: List[Entrypoint]
    """Programs a job names as `@bundle/<name>`, sorted by name. A name that
    appears twice is refused."""
    var writable_trees: List[TreeName]
    """Trees that need a writable clone because their tools write beside
    themselves. A set: the canonical JSON writes it sorted."""
    var seatbelt: Seatbelt
    """What the tools need from the host's file system and network."""
    var xcode: Optional[XcodeNeed]
    """What the tools need from a host Xcode; absent means none."""
    var built: Built
    """How the bundle was built."""

    @staticmethod
    def parse(bytes: Span[UInt8, _]) raises ConfigError -> Self:
        """Reads a config: refuses a document over `MAX_CONFIG_BYTES` unread,
        parses it (refusing unknown fields and repeated keys, of the structs
        and of the entrypoints map), and validates it. What a parse error
        echoes of the document is escaped and cut to `MAX_JSON_ERROR_BYTES`."""
        if len(bytes) > MAX_CONFIG_BYTES:
            raise ConfigError.too_large(len(bytes), MAX_CONFIG_BYTES)
        var config = read_config(bytes)
        validate_config(config)
        return config^

    def validate(self) raises ConfigError:
        """Checks every rule of format section 1.3 that the types do not: a
        pure function of the config."""
        validate_config(self)

    def to_canonical_json(self) -> List[UInt8]:
        """The canonical JSON: fields in declaration order, entrypoints sorted
        by name, the sets `writable_trees` and `xcode.components` sorted,
        `seatbelt.reads` in its given order (it is significant), no
        whitespace, no trailing newline. Two equal configs give equal bytes,
        so this is what a pack tool hashes. A config that parsed from other
        spellings (a version `14.0.0`, other whitespace or order) writes the
        normalised form."""
        return write_config(self)

    def __eq__(self, other: Self) -> Bool:
        if not (
            self.schema == other.schema
            and self.os == other.os
            and self.architecture == other.architecture
            and self.os_version == other.os_version
            and self.name == other.name
            and self.version == other.version
            and self.layers == other.layers
            and self.env == other.env
            and self.system_path == other.system_path
            and self.entrypoints == other.entrypoints
            and self.writable_trees == other.writable_trees
            and self.seatbelt == other.seatbelt
            and self.built == other.built
        ):
            return False
        if Bool(self.xcode) != Bool(other.xcode):
            return False
        return not Bool(self.xcode) or self.xcode.value() == other.xcode.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
