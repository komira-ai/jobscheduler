# =============================================================================
# params.mojo: the `--params <file>` table.
#
# Ports crates/js-lease-server/src/update_hook/params.rs. The updater writes the
# declaration's `[hook.params]` table to a file, a flat TOML table of scalars,
# and adds its reserved keys. This hook reads `updater.staged_release` (an
# absolute path, required), `updater.previous_release` (an absolute path, absent
# on a first install), `updater.target_version` (required),
# `updater.previous_version` (absent on a first install) and
# `defer_retry_secs` (whole seconds, zero allowed, required). Any other key is
# ignored: the updater adds keys. The release link and the unit are not keys:
# they come as flags before the step, put in by `Params.with_flags`.
#
# Differences from the Rust code:
# - `ParamsError` is one struct with a `kind` and the key it names;
# - the TOML is read by komira's `toml` package, whose syntax errors name the
#   line and column (the words are its own, after the same fixed prefix);
# - the file is read with the standard library, and the words of a failure to
#   read it are that call's.
# =============================================================================

from std.pathlib import Path
from toml import TomlError, TomlKind, TomlValue, parse_toml

from .args import DEFAULT_UNIT, Flags
from .paths import is_absolute

comptime STAGED_RELEASE_KEY = "updater.staged_release"
"""The reserved key: the verified staged release directory."""
comptime PREVIOUS_RELEASE_KEY = "updater.previous_release"
"""The reserved key: the release directory that runs now."""
comptime TARGET_VERSION_KEY = "updater.target_version"
"""The reserved key: the version being installed."""
comptime PREVIOUS_VERSION_KEY = "updater.previous_version"
"""The reserved key: the version that runs now."""
comptime DEFER_RETRY_KEY = "defer_retry_secs"
"""The key of the time a deferred `prepare` asks the coordinator to wait."""


struct ParamsError(Copyable, Equatable, Movable, Writable):
    """Why a params file was refused. `kind` is one of the constants of this
    struct; `key` is the params key the kind names, and `detail` the words of
    a kind that carries them (`READ`, `SYNTAX`)."""

    comptime READ: UInt8 = 0
    """The file could not be read."""
    comptime SYNTAX: UInt8 = 1
    """The file is not a TOML table."""
    comptime MISSING: UInt8 = 2
    """A key this hook needs is absent."""
    comptime NOT_TEXT: UInt8 = 3
    """A key this hook reads as text is not a string."""
    comptime RELATIVE: UInt8 = 4
    """A key that names a directory is not an absolute path."""
    comptime NOT_SECONDS: UInt8 = 5
    """A key this hook reads is not a whole, non-negative number of seconds."""

    var kind: UInt8
    """Which refusal."""
    var key: String
    """The params key the refusal names; empty for `READ` and `SYNTAX`."""
    var detail: String
    """The words of `READ` and `SYNTAX`; empty for the other kinds."""

    def __init__(out self, kind: UInt8, var key: String, var detail: String):
        self.kind = kind
        self.key = key^
        self.detail = detail^

    @staticmethod
    def read(var detail: String) -> ParamsError:
        """The file could not be read, for the reason `detail`."""
        return ParamsError(Self.READ, String(), detail^)

    @staticmethod
    def syntax(var detail: String) -> ParamsError:
        """The file is not a TOML table, for the reason `detail`."""
        return ParamsError(Self.SYNTAX, String(), detail^)

    @staticmethod
    def missing(var key: String) -> ParamsError:
        """The key `key` is required."""
        return ParamsError(Self.MISSING, key^, String())

    @staticmethod
    def not_text(var key: String) -> ParamsError:
        """The key `key` must be a string."""
        return ParamsError(Self.NOT_TEXT, key^, String())

    @staticmethod
    def relative(var key: String) -> ParamsError:
        """The key `key` must be an absolute path."""
        return ParamsError(Self.RELATIVE, key^, String())

    @staticmethod
    def not_seconds(var key: String) -> ParamsError:
        """The key `key` must be a whole number of seconds."""
        return ParamsError(Self.NOT_SECONDS, key^, String())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.key == other.key
            and self.detail == other.detail
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust error's `Display`."""
        var k = self.kind
        if k == Self.READ:
            writer.write("cannot read the params file: ", self.detail)
        elif k == Self.SYNTAX:
            writer.write("the params file is not a TOML table: ", self.detail)
        elif k == Self.MISSING:
            writer.write('params key "', self.key, '" is required')
        elif k == Self.NOT_TEXT:
            writer.write('params key "', self.key, '" must be a string')
        elif k == Self.RELATIVE:
            writer.write(
                'params key "', self.key, '" must be an absolute path'
            )
        else:
            writer.write(
                'params key "',
                self.key,
                '" must be a whole number of seconds, not negative',
            )


def _text_of(
    table: TomlValue, key: String
) raises ParamsError -> Optional[String]:
    """`key` as a string; none when it is absent."""
    if not table.has(key):
        return None
    try:
        var value = table.get(key).copy()
        if value.kind() == TomlKind.STRING:
            return Optional[String](value.as_string())
    except:
        pass
    raise ParamsError.not_text(key.copy())


def _path_of(table: TomlValue, key: String) raises ParamsError -> Optional[String]:
    """`key` as an absolute path; none when it is absent."""
    var text = _text_of(table, key)
    if text and not is_absolute(text.value()):
        raise ParamsError.relative(key.copy())
    return text^


def _seconds(table: TomlValue) raises ParamsError -> UInt64:
    """`defer_retry_secs` as whole seconds."""
    if not table.has(DEFER_RETRY_KEY):
        raise ParamsError.missing(String(DEFER_RETRY_KEY))
    try:
        var value = table.get(DEFER_RETRY_KEY).copy()
        if value.kind() == TomlKind.INTEGER:
            var n = value.as_int()
            if n >= 0:
                return UInt64(n)
    except:
        pass
    raise ParamsError.not_seconds(String(DEFER_RETRY_KEY))


struct Params(Copyable, Movable):
    """What the hook reads of its params file, with the flags before the step
    put in."""

    var staged_release: String
    """The verified staged release directory (`updater.staged_release`)."""
    var previous_release: Optional[String]
    """The release directory that runs now (`updater.previous_release`); none
    on a first install."""
    var target_version: String
    """The version being installed (`updater.target_version`)."""
    var previous_version: Optional[String]
    """The version that runs now (`updater.previous_version`); none on a first
    install."""
    var defer_retry_secs: UInt64
    """What a deferred `prepare` asks the coordinator to wait."""
    var release_link: Optional[String]
    """The release link (`--release-link`), when the flags name it."""
    var unit: String
    """The unit (`--unit`, or its default)."""

    def __init__(
        out self,
        var staged_release: String,
        var previous_release: Optional[String],
        var target_version: String,
        var previous_version: Optional[String],
        defer_retry_secs: UInt64,
        var release_link: Optional[String],
        var unit: String,
    ):
        self.staged_release = staged_release^
        self.previous_release = previous_release^
        self.target_version = target_version^
        self.previous_version = previous_version^
        self.defer_retry_secs = defer_retry_secs
        self.release_link = release_link^
        self.unit = unit^

    @staticmethod
    def read(path: String) raises ParamsError -> Params:
        """Reads a params file.

        Raises `ParamsError`: the file cannot be read or parsed, or a value is
        wrong."""
        var text = String()
        try:
            text = Path(path).read_text()
        except e:
            raise ParamsError.read(path + ": " + String(e))
        return Params.parse(text)

    @staticmethod
    def parse(text: String) raises ParamsError -> Params:
        """Reads the text of a params file. The flags' values are not in it
        yet: `with_flags` puts them in.

        Raises `ParamsError`: the text is not a table with the required
        keys."""
        var table: TomlValue
        try:
            table = parse_toml(text.as_bytes())
        except e:
            raise ParamsError.syntax(String(e))
        var seconds = _seconds(table)
        var staged = _path_of(table, String(STAGED_RELEASE_KEY))
        if not staged:
            raise ParamsError.missing(String(STAGED_RELEASE_KEY))
        var previous_release = _path_of(table, String(PREVIOUS_RELEASE_KEY))
        var target = _text_of(table, String(TARGET_VERSION_KEY))
        if not target:
            raise ParamsError.missing(String(TARGET_VERSION_KEY))
        var previous_version = _text_of(table, String(PREVIOUS_VERSION_KEY))
        return Params(
            staged.take(),
            previous_release^,
            target.take(),
            previous_version^,
            seconds,
            None,
            String(DEFAULT_UNIT),
        )

    def with_flags(mut self, flags: Flags):
        """Puts in the flags before the step: the release link, and the unit
        (its default when the flag is absent)."""
        self.release_link = flags.release_link.copy()
        self.unit = flags.unit_or_default()
