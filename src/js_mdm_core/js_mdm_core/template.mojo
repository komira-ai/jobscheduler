# =============================================================================
# template.mojo: strict `@KEY@` substitution for the files the kit renders, and the text of the templates.
#
# The port of crates/js-mdm-core/src/template.rs. A placeholder is `@`, an upper-case letter, upper-case letters, digits
# or `_`, then `@`. Rendering refuses, rather than writes: a placeholder with no value (a template that gained a key the
# kit does not set would otherwise ship `@KEY@` to the host), and an `@` that does not start a placeholder (a typo such
# as `@ETC/ca.pem` would otherwise pass through as text). Values are inserted once and never scanned again, so a value
# may hold an `@`.
#
# What differs from the Rust crate: `Values` is two lists (Rust: a `BTreeMap`), and the templates are the literals of
# `_templates.mojo` (Rust: `include_str!`), reached by `template_text`.
# =============================================================================

from ._templates import (
    CADDYFILE_TEXT,
    CERT_SERVICE_TEXT,
    CERT_TIMER_TEXT,
    DEPSERVER_TEXT,
    DEPSYNCER_TEXT,
    NANOHUB_TEXT,
    PROXY_RELOAD_PATH_TEXT,
    PROXY_RELOAD_SERVICE_TEXT,
    PROXY_TEXT,
    SCEP_TEXT,
    SLICE_TEXT,
)
from ._text import find_byte, is_ascii_digit, is_ascii_upper, lines_of, slice_of

comptime _UNKNOWN: UInt8 = 0
comptime _STRAY: UInt8 = 1


struct Values(Copyable, Movable):
    """The values a template is rendered with, by key."""

    var _keys: List[String]
    var _values: List[String]

    def __init__(out self):
        self._keys = List[String]()
        self._values = List[String]()

    def set(mut self, key: String, value: String):
        """Set `key` to `value`, replacing an earlier value of `key`."""
        for i in range(len(self._keys)):
            if self._keys[i] == key:
                self._values[i] = value
                return
        self._keys.append(key)
        self._values.append(value)

    def get(self, key: String) -> Optional[String]:
        """The value of `key`, if set."""
        for i in range(len(self._keys)):
            if self._keys[i] == key:
                return Optional[String](self._values[i].copy())
        return None


struct TemplateError(Copyable, Equatable, Movable, Writable):
    """Why a template could not be rendered. Line numbers count from 1. It writes the message of the Rust crate's
    `TemplateError`."""

    var _kind: UInt8
    var _template: String
    var _line: Int
    var _key: String

    def __init__(out self, *, _kind: UInt8, _template: String, _line: Int, _key: String = String()):
        self._kind = _kind
        self._template = _template
        self._line = _line
        self._key = _key

    @staticmethod
    def unknown(template: String, line: Int, key: String) -> Self:
        """A placeholder with no value."""
        return Self(_kind=_UNKNOWN, _template=template, _line=line, _key=key)

    @staticmethod
    def stray(template: String, line: Int) -> Self:
        """An `@` that starts no placeholder."""
        return Self(_kind=_STRAY, _template=template, _line=line)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._kind == other._kind
            and self._template == other._template
            and self._line == other._line
            and self._key == other._key
        )


    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _UNKNOWN:
            writer.write(self._template, ":", self._line, ": placeholder @", self._key, "@ has no value")
        else:
            writer.write(self._template, ":", self._line, ": an @ that starts no @KEY@ placeholder")


def _is_key(key: String) -> Bool:
    var bytes = key.as_bytes()
    if len(bytes) == 0 or not is_ascii_upper(bytes[0]):
        return False
    for i in range(1, len(bytes)):
        if not (is_ascii_upper(bytes[i]) or is_ascii_digit(bytes[i]) or bytes[i] == 95):
            return False
    return True


def render_template(name: String, text: String, values: Values) raises TemplateError -> String:
    """`text`, the template called `name` (for errors), with every placeholder replaced from `values`. Every line of the
    output ends in a newline."""
    var out = String()
    var all = lines_of(text)
    for i in range(len(all)):
        var rest = all[i].copy()
        var open = find_byte(rest, 64)
        while open >= 0:
            out += slice_of(rest, 0, open)
            var after = slice_of(rest, open + 1, rest.byte_length())
            var close = find_byte(after, 64)
            if close < 0 or not _is_key(slice_of(after, 0, close)):
                raise TemplateError.stray(name, i + 1)
            var key = slice_of(after, 0, close)
            var value = values.get(key)
            if not value:
                raise TemplateError.unknown(name, i + 1, key)
            out += value.value()
            rest = slice_of(after, close + 1, after.byte_length())
            open = find_byte(rest, 64)
        out += rest
        out += "\n"
    return out^


def template_names() -> List[String]:
    """The names of the templates the package carries, in the order of the install."""
    return [
        "slice",
        "scep.service",
        "nanohub.service",
        "depserver.service",
        "depsyncer.service",
        "proxy.service",
        "cert.service",
        "cert.timer",
        "proxy-reload.path",
        "proxy-reload.service",
        "Caddyfile",
    ]


def template_text(name: String) raises -> String:
    """The text of the template `name`: the file of crates/js-mdm-core/templates, byte for byte. A name that is not a
    template raises an `Error` naming it."""
    if name == "slice":
        return SLICE_TEXT
    if name == "scep.service":
        return SCEP_TEXT
    if name == "nanohub.service":
        return NANOHUB_TEXT
    if name == "depserver.service":
        return DEPSERVER_TEXT
    if name == "depsyncer.service":
        return DEPSYNCER_TEXT
    if name == "proxy.service":
        return PROXY_TEXT
    if name == "cert.service":
        return CERT_SERVICE_TEXT
    if name == "cert.timer":
        return CERT_TIMER_TEXT
    if name == "proxy-reload.path":
        return PROXY_RELOAD_PATH_TEXT
    if name == "proxy-reload.service":
        return PROXY_RELOAD_SERVICE_TEXT
    if name == "Caddyfile":
        return CADDYFILE_TEXT
    raise Error("no template named " + name)
