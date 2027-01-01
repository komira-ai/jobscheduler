# =============================================================================
# check.mojo: the field checks the `validate` methods share.
#
# The port of crates/js-agent-wire/src/check.rs. Every check names the field
# and the refusal code of the message it runs for (`At`), and raises an error
# built from those two and the rule alone: no check copies a byte of the value
# into its error.
#
# Rust's `token` takes the alphabet as a function; here `token` is the id
# alphabet (`[A-Za-z0-9._-]`), and `token_of` takes whether every byte is in
# the caller's alphabet, which the caller counts itself.
# =============================================================================

from js_types import HostId, Labels, RESERVED_PREFIX, TextMap
from js_types.path import PathFault
from js_types.text import hidden

from .error import Rule, ValidationError
from .limits import (
    MAX_ARG_LEN,
    MAX_ARGS,
    MAX_ARGS_TOTAL_BYTES,
    MAX_DNS_LABEL_LEN,
    MAX_ID_LEN,
    MAX_LABEL_KEY_LEN,
    MAX_LABEL_NAME_LEN,
    MAX_LABELS,
    MAX_SESSION_LEN,
)
from .refusal import RESERVED_LABEL


@fieldwise_init
struct At(ImplicitlyCopyable, Copyable, Movable):
    """The field and refusal code a check reports under."""

    var field: StaticString
    var code: StaticString

    def at(self, field: StaticString) -> Self:
        """The same code under another field."""
        return Self(field, self.code)

    def fail(self, rule: Rule) -> ValidationError:
        """The error of `rule` broken by this field."""
        return ValidationError(self.field, rule, self.code)


def ident_byte(byte: UInt8) -> Bool:
    """`[A-Za-z0-9._-]`."""
    return (
        (byte >= 0x41 and byte <= 0x5A)
        or (byte >= 0x61 and byte <= 0x7A)
        or (byte >= 0x30 and byte <= 0x39)
        or byte == 0x2E
        or byte == 0x5F
        or byte == 0x2D
    )


def lower_alnum(byte: UInt8) -> Bool:
    """`[a-z0-9]`."""
    return (byte >= 0x61 and byte <= 0x7A) or (byte >= 0x30 and byte <= 0x39)


def ascii_alnum(byte: UInt8) -> Bool:
    """`[A-Za-z0-9]`."""
    return (byte >= 0x41 and byte <= 0x5A) or (byte >= 0x61 and byte <= 0x7A) or (byte >= 0x30 and byte <= 0x39)


def all_ident(value: String) -> Bool:
    """Whether every byte of `value` is in `[A-Za-z0-9._-]`."""
    for b in value.as_bytes():
        if not ident_byte(b):
            return False
    return True


def token_of(at: At, value: String, max: Int, inside: Bool) raises ValidationError:
    """A non-empty token of at most `max` bytes whose first byte is an ASCII
    letter or digit; `inside` says whether every byte is in the token's
    alphabet, which the caller judged."""
    var n = value.byte_length()
    if n == 0:
        raise at.fail(Rule.Empty)
    if n > max:
        raise at.fail(Rule.TooLong)
    if not (ascii_alnum(value.as_bytes()[0]) and inside):
        raise at.fail(Rule.BadChars)


def token(at: At, value: String, max: Int) raises ValidationError:
    """`token_of` over the id alphabet `[A-Za-z0-9._-]`."""
    token_of(at, value, max, all_ident(value))


def ident(at: At, value: String) raises ValidationError:
    """An id: `token` over `[A-Za-z0-9._-]`, at most `MAX_ID_LEN`."""
    token(at, value, MAX_ID_LEN)


def session(at: At, value: String) raises ValidationError:
    """A session secret: `token` over `[A-Za-z0-9._-]`, at most
    `MAX_SESSION_LEN`."""
    token(at, value, MAX_SESSION_LEN)


def opt_ident(at: At, value: Optional[String]) raises ValidationError:
    """A present id; an absent one passes."""
    if value:
        ident(at, value.value())


def has_hidden(value: String) -> Bool:
    """Whether `value` holds a character no text a person or a log may read
    is allowed to hold: `js-types`' one predicate (`js_types.text.hidden`),
    which the server checks with too."""
    for c in value.codepoints():
        if hidden(c):
            return True
    return False


def text(at: At, value: String, max: Int) raises ValidationError:
    """Non-empty text of at most `max` bytes with no control or format
    character."""
    var n = value.byte_length()
    if n == 0:
        raise at.fail(Rule.Empty)
    if n > max:
        raise at.fail(Rule.TooLong)
    if has_hidden(value):
        raise at.fail(Rule.BadChars)


def opt_text(at: At, value: Optional[String], max: Int) raises ValidationError:
    """Present text; absent text passes."""
    if value:
        text(at, value.value(), max)


def path_rule(fault: PathFault) -> Rule:
    """The `Rule` of one of `js-types`' path faults: each is the rule of the
    same name, and `Nested` is `Inconsistent`, as a nested input or output
    always was here."""
    if fault == PathFault.Empty:
        return Rule.Empty
    elif fault == PathFault.TooLong:
        return Rule.TooLong
    elif fault == PathFault.BadChars:
        return Rule.BadChars
    elif fault == PathFault.Escapes:
        return Rule.Escapes
    elif fault == PathFault.Duplicate:
        return Rule.Duplicate
    elif fault == PathFault.Nested:
        return Rule.Inconsistent
    return Rule.RuntimePlace


def count(at: At, len: Int, max: Int) raises ValidationError:
    """At most `max` entries."""
    if len > max:
        raise at.fail(Rule.TooMany)


def in_range(at: At, value: UInt64, min: UInt64, max: UInt64) raises ValidationError:
    """A number from `min` to `max`, both included."""
    if value < min or value > max:
        raise at.fail(Rule.OutOfRange)


def args(at: At, values: List[String]) raises ValidationError:
    """The arguments of a job: `MAX_ARGS` entries of `MAX_ARG_LEN` bytes,
    `MAX_ARGS_TOTAL_BYTES` in all, no NUL."""
    count(at, len(values), MAX_ARGS)
    var total = 0
    for arg in values:
        var n = arg.byte_length()
        if n > MAX_ARG_LEN:
            raise at.fail(Rule.TooLong)
        for b in arg.as_bytes():
            if b == 0:
                raise at.fail(Rule.BadChars)
        total += n
    if total > MAX_ARGS_TOTAL_BYTES:
        raise at.fail(Rule.TooLong)


def distinct_strings(at: At, items: List[String]) raises ValidationError:
    """No entry repeats."""
    for i in range(len(items)):
        for j in range(i):
            if items[i] == items[j]:
                raise at.fail(Rule.Duplicate)


def distinct_u64(at: At, items: List[UInt64]) raises ValidationError:
    """No entry repeats."""
    for i in range(len(items)):
        for j in range(i):
            if items[i] == items[j]:
                raise at.fail(Rule.Duplicate)


def _label_name_byte(byte: UInt8) -> Bool:
    """`[a-z0-9._-]`."""
    return lower_alnum(byte) or byte == 0x2E or byte == 0x5F or byte == 0x2D


def _parts(text: String, sep: UInt8) -> List[String]:
    """`text` split on the byte `sep` (ASCII), every part kept, empty ones
    included, as Rust's `str::split` gives them."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == sep:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte=start:]))
    return out^


def split_parts(text: String, sep: UInt8) -> List[String]:
    """`text` split on the ASCII byte `sep`, every part kept (empty ones
    too), as Rust's `str::split` gives them."""
    return _parts(text, sep)


def _is_dns_name(name: String) -> Bool:
    """Dot-separated DNS labels: non-empty, `[a-z0-9-]`, a letter or digit at
    both ends."""
    for part in _parts(name, 0x2E):
        var bytes = part.as_bytes()
        var n = len(bytes)
        if n == 0:
            return False
        if not (lower_alnum(bytes[0]) and lower_alnum(bytes[n - 1])):
            return False
        for b in bytes:
            if not (lower_alnum(b) or b == 0x2D):
                return False
    return True


def _label_key(at: At, key: String) raises ValidationError:
    """A label key: `name` or `prefix/name`, split at the first `/`. The
    prefix is a DNS name and the name starts with a lower-case letter or
    digit, then holds `[a-z0-9._-]`. A key under the reserved prefix (or the
    prefix alone) reports `RESERVED_LABEL`; any other fault reports the code
    of `at`."""
    var reserved_root = String(RESERVED_PREFIX)
    var bare = String(reserved_root[byte = 0 : reserved_root.byte_length() - 1])
    if key.startswith(reserved_root) or key == bare:
        raise ValidationError(at.field, Rule.Reserved, RESERVED_LABEL)
    if key.byte_length() > MAX_LABEL_KEY_LEN:
        raise at.fail(Rule.TooLong)
    var slash = key.find("/").or_else(-1)
    var name = key.copy()
    var prefix = Optional[String](None)
    if slash >= 0:
        prefix = String(key[byte=0:slash])
        name = String(key[byte = slash + 1 :])
    var inside = True
    for b in name.as_bytes():
        if not _label_name_byte(b):
            inside = False
    token_of(at, name, MAX_LABEL_NAME_LEN, inside)
    if prefix:
        for part in _parts(prefix.value(), 0x2E):
            if part.byte_length() > MAX_DNS_LABEL_LEN:
                raise at.fail(Rule.TooLong)
        if not _is_dns_name(prefix.value()):
            raise at.fail(Rule.BadChars)


def labels(at: At, map: TextMap) raises ValidationError:
    """A set of labels: at most `MAX_LABELS`, each key as `_label_key` says,
    then `js-types`' own rules for the values."""
    count(at, len(map), MAX_LABELS)
    for key in map.keys():
        _label_key(at, key)
    try:
        _ = Labels.from_caller(map)
    except:
        raise at.fail(Rule.BadChars)


def host_id(at: At, value: String) raises ValidationError:
    """A host id: the id alphabet and cap of `ident`, and the stricter rules
    of `js-types` host ids (lower case, at most 63 bytes)."""
    ident(at, value)
    try:
        _ = HostId.new(value)
    except:
        raise at.fail(Rule.BadChars)
