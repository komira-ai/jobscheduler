# =============================================================================
# settings.mojo: the settings file, `KEY=VALUE` lines over a closed set of keys.
#
# The port of crates/js-mdm-core/src/settings.rs. Blank lines and lines starting with `#` are skipped. A key is an
# upper-case letter followed by upper-case letters, digits and `_`; the value is the rest of the line, with one pair of
# surrounding double quotes removed. A key outside the set, or one given twice, is refused. The text comes from the
# caller: this package opens no file.
#
# What differs from the Rust crate: the values are two lists, not a `BTreeMap` (the keys are few and nothing iterates
# them); a refusal is a struct built by static constructors.
# =============================================================================

from ._text import find_byte, is_ascii_digit, is_ascii_upper, lines_of, slice_of

comptime _MALFORMED: UInt8 = 0
comptime _UNKNOWN: UInt8 = 1
comptime _REPEATED: UInt8 = 2
comptime _MISSING: UInt8 = 3


struct SettingsError(Copyable, Equatable, Movable, Writable):
    """Why a settings file was refused. Line numbers count from 1. It writes the message of the Rust crate's
    `SettingsError`."""

    var _kind: UInt8
    var _line: Int
    var _first: Int
    var _key: String

    def __init__(out self, *, _kind: UInt8, _line: Int = 0, _first: Int = 0, _key: String = String()):
        self._kind = _kind
        self._line = _line
        self._first = _first
        self._key = _key

    @staticmethod
    def malformed(line: Int) -> Self:
        """A line that is not `KEY=VALUE`."""
        return Self(_kind=_MALFORMED, _line=line)

    @staticmethod
    def unknown(line: Int, key: String) -> Self:
        """A key outside the closed set."""
        return Self(_kind=_UNKNOWN, _line=line, _key=key)

    @staticmethod
    def repeated(line: Int, key: String, first: Int) -> Self:
        """A key given a second time, on `line`; the first time was on line `first`."""
        return Self(_kind=_REPEATED, _line=line, _first=first, _key=key)

    @staticmethod
    def missing(key: String) -> Self:
        """A key that is not set, or set empty."""
        return Self(_kind=_MISSING, _key=key)

    def is_unknown(self) -> Bool:
        """Whether this is the refusal of a key outside the closed set."""
        return self._kind == _UNKNOWN

    def is_repeated(self) -> Bool:
        """Whether this is the refusal of a key given twice."""
        return self._kind == _REPEATED

    def __eq__(self, other: Self) -> Bool:
        return (
            self._kind == other._kind
            and self._line == other._line
            and self._first == other._first
            and self._key == other._key
        )


    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _MALFORMED:
            writer.write("line ", self._line, ": not KEY=VALUE")
        elif self._kind == _UNKNOWN:
            writer.write("line ", self._line, ": unknown key ", self._key)
        elif self._kind == _REPEATED:
            writer.write("line ", self._line, ": ", self._key, " is already set on line ", self._first)
        else:
            writer.write(self._key, " is not set (settings file)")


def _is_key(key: String) -> Bool:
    """Whether `key` is an upper-case letter then upper-case letters, digits and `_`."""
    var bytes = key.as_bytes()
    if len(bytes) == 0 or not is_ascii_upper(bytes[0]):
        return False
    for i in range(1, len(bytes)):
        var b = bytes[i]
        if not (is_ascii_upper(b) or is_ascii_digit(b) or b == 95):
            return False
    return True


def _contains(list: List[String], key: String) -> Bool:
    for i in range(len(list)):
        if list[i] == key:
            return True
    return False


def _index(list: List[String], key: String) -> Int:
    for i in range(len(list)):
        if list[i] == key:
            return i
    return -1


struct Settings(Copyable, Movable):
    """The settings a file gives, by key."""

    var _keys: List[String]
    var _values: List[String]

    def __init__(out self):
        self._keys = List[String]()
        self._values = List[String]()

    @staticmethod
    def parse(text: String, keys: List[String]) raises SettingsError -> Settings:
        """Parse `text`, accepting only the keys in `keys`."""
        var s = Settings()
        var first_line = List[Int]()
        var all = lines_of(text)
        for i in range(len(all)):
            var line = i + 1
            var raw = all[i].copy()
            if raw.byte_length() == 0 or raw.startswith("#"):
                continue
            var eq = find_byte(raw, 61)
            if eq < 0 or not _is_key(slice_of(raw, 0, eq)):
                raise SettingsError.malformed(line)
            var key = slice_of(raw, 0, eq)
            var value = slice_of(raw, eq + 1, raw.byte_length())
            if not _contains(keys, key):
                raise SettingsError.unknown(line, key)
            var seen = _index(s._keys, key)
            if seen >= 0:
                raise SettingsError.repeated(line, key, first_line[seen])
            first_line.append(line)
            if value.byte_length() >= 2 and value.startswith('"') and value.endswith('"'):
                value = slice_of(value, 1, value.byte_length() - 1)
            s._keys.append(key)
            s._values.append(value)
        return s^

    def get(self, key: String) -> Optional[String]:
        """The value of `key`, if the file set it (possibly empty)."""
        var at = _index(self._keys, key)
        if at < 0:
            return None
        return Optional[String](self._values[at].copy())

    def require(self, key: String) raises SettingsError -> String:
        """The value of `key`, refusing a key the file did not set or set empty."""
        var v = self.get(key)
        if v and v.value().byte_length() > 0:
            return v.value()
        raise SettingsError.missing(key)

    def get_or(self, key: String, default: String) raises SettingsError -> String:
        """The value of `key`, or `default` when the file does not set it. A key set empty is refused, as by
        `require`: an empty value is not a way to ask for the default."""
        if not self.get(key):
            return default
        return self.require(key)
