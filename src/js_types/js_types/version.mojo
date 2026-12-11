# =============================================================================
# version.mojo: what a build's `--version --json` prints, and the one parser
# of it.
#
# The port of `js_types::sched::version` (crates/js-types/src/sched/version.rs).
# The object is the build's own report (the binary's version command writes
# it). Two readers hold the same bytes: the installer, which runs the staged
# binary and reads what it prints, and the release store, which keeps the same
# bytes per platform as the release's version facts and offers them to nodes.
# Both read them with `Version.parse`, so a document one accepts the other
# accepts.
#
# `Version.parse` reads what the Rust reader (serde_json over the derived
# `Deserialize`) reads, and refuses what it refuses:
#
#   - more than `VERSION_CAP` bytes, whatever they hold (`version-oversize`);
#   - text that is not one JSON value with only JSON white space around it, a
#     value that is not an object, a required member missing, any member of
#     the struct of another type, or named twice (`version-unreadable`). A
#     member it does not name is ignored, even twice, whatever its value, so a
#     newer build may add one;
#   - a number member is a JSON integer from 0 to UInt64.MAX: a fraction, an
#     exponent, a sign, a larger number and a string are refused;
#   - an optional member that is absent or `null` reads as an empty
#     `Optional`, as serde reads an `Option` field with `#[serde(default)]`;
#   - arrays and objects nested more than `VERSION_MAX_DEPTH` (127) deep,
#     the object itself included, as serde_json's recursion limit refuses
#     them.
#
# Two forms serde also reads are refused here, neither of which a build
# prints: the members as a positional JSON array, and a string inside a
# member this reader does not name that is not well-formed (a lone UTF-16
# surrogate escape, bytes that are not UTF-8), which serde skips unchecked.
# The text of a `version-unreadable` refusal after its fixed start is this
# reader's own words, not serde's; the code and the fixed start are the Rust
# reader's. The profile in a `version-profile` message is quoted as Rust's
# `{:?}` quotes it for ASCII; a non-ASCII character is copied as it is, which
# differs from Rust only for the characters Rust's `{:?}` escapes (such as
# U+2028).
#
# The refusals are `VersionFault` (a code word an operator or a record reads,
# and the Rust message) and, for `understood`, `TooNew`. The public API takes
# and returns owned values only; no pointers.
# =============================================================================

from json import JsonValue, parse_json_bytes

# The most a binary's `--version --json` may print, in bytes.
comptime VERSION_CAP: Int = 4096

# The deepest nesting of arrays and objects the report may hold, the object
# itself included: serde_json's recursion limit (128) refuses the 128th.
comptime VERSION_MAX_DEPTH: Int = 127

# The code words of the refusals, as `VersionFault::code` spells them.
# The binary did not exit 0.
comptime VERSION_FAILED: StaticString = "version-failed"
# What it printed is not a JSON object of the fields a build reports.
comptime VERSION_UNREADABLE: StaticString = "version-unreadable"
# It names another commit than the release's.
comptime VERSION_COMMIT: StaticString = "version-commit"
# It is not a `release` build.
comptime VERSION_PROFILE: StaticString = "version-profile"
# It printed more than `VERSION_CAP` bytes.
comptime VERSION_OVERSIZE: StaticString = "version-oversize"


struct VersionFault(Copyable, Movable, Writable):
    """Why a `--version --json` report is refused: the short `code` word the
    refusal is recorded under (`version-failed`, `version-unreadable`,
    `version-commit`, `version-profile` or `version-oversize`) and the
    `message` an operator reads, as the Rust `VersionFault` displays it. It
    writes the message."""

    var code: String
    var message: String

    def __init__(out self, code: StaticString, var message: String):
        self.code = String(code)
        self.message = message^

    @staticmethod
    def failed(status: Optional[Int32]) -> Self:
        """The binary did not exit 0; `status` is its exit code, if it had
        one."""
        var said = String("None")
        if status:
            said = String("Some(") + String(status.value()) + ")"
        return Self(VERSION_FAILED, String("it did not exit 0 (status ") + said + ")")

    @staticmethod
    def unreadable(detail: String) -> Self:
        """What it printed is not a JSON object of the fields a build
        reports; `detail` says why."""
        return Self(
            VERSION_UNREADABLE,
            String("it printed no JSON object of the fields a build reports: ") + detail,
        )

    @staticmethod
    def wrong_commit(want: String, got: String) -> Self:
        """It names the commit `got`, and the release is `want` (its first 12
        hex digits)."""
        return Self(
            VERSION_COMMIT,
            String("it says commit ") + got + ", and the release is " + want,
        )

    @staticmethod
    def wrong_profile(got: String) -> Self:
        """It is not a `release` build; `got` is the profile it names, quoted
        in the message."""
        return Self(
            VERSION_PROFILE,
            String("it says profile ") + _debug_quoted(got) + ', not "release"',
        )

    @staticmethod
    def oversize(cap: Int) -> Self:
        """It printed more than `cap` bytes."""
        return Self(VERSION_OVERSIZE, String("it printed more than ") + String(cap) + " bytes")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


@fieldwise_init
struct Version(Copyable, Movable):
    """What `--version --json` prints. A field this type does not name is
    ignored: a newer build adds fields, and an installer that refused them
    would be unable to stage any build after it. A field named twice, a
    required one missing and a wrong type are refused. `admin_protocol`,
    `commit_full`, `meta_log`, `relay`, `seq` and `platform` may be absent
    (builds before them lack them) and are then empty; an empty `meta_log`
    means not reversible."""

    # The version of the admin calls between a proxy and the frontend
    # processes it starts; empty for a build that predates the field.
    var admin_protocol: Optional[UInt64]
    # The first 12 hex digits of the commit built.
    var commit: String
    # The 40 hex digits of the commit built, when the build knows them.
    var commit_full: Optional[String]
    # The highest metadata-log machine version the build runs; empty is
    # unknown, and unknown is not reversible.
    var meta_log: Optional[UInt64]
    # The oldest protocol version the build still speaks.
    var min_protocol: UInt64
    # The newest protocol version the build speaks.
    var protocol: UInt64
    # The build profile: `release` for a release build.
    var profile: String
    # How far this build carries what the installer reports to the frontend;
    # empty for a build that predates the field.
    var relay: Optional[UInt64]
    # The number of commits behind the build's commit; 0 when the build could
    # not count them. Empty for a build that predates the field.
    var seq: Optional[UInt64]
    # The version of the state schema the build reads and writes.
    var state_schema: UInt64
    # The release's version text.
    var version: String
    # `linux-x86_64`, `linux-arm64` or `darwin-arm64`, when the build says.
    var platform: Optional[String]

    @staticmethod
    def parse(stdout: List[UInt8]) raises VersionFault -> Self:
        """The object a binary printed: at most `VERSION_CAP` bytes, one JSON
        object holding the fields above (others are ignored) and nothing
        after it. Raises `version-oversize` or `version-unreadable`."""
        if len(stdout) > VERSION_CAP:
            raise VersionFault.oversize(VERSION_CAP)
        try:
            return _read(stdout)
        except e:
            raise VersionFault.unreadable(String(e))

    def check(self, commit: String) raises VersionFault:
        """Whether this build is `commit`'s release build: it names the
        commit's first 12 hex digits (the whole of a shorter commit) and is a
        `release` profile, not a debug build. Raises `version-commit` or
        `version-profile`."""
        var want = _first_12(commit)
        if self.commit != want:
            raise VersionFault.wrong_commit(want, self.commit)
        if self.profile != "release":
            raise VersionFault.wrong_profile(self.profile)

    def __eq__(self, other: Self) -> Bool:
        return (
            _same_u64(self.admin_protocol, other.admin_protocol)
            and self.commit == other.commit
            and _same_text(self.commit_full, other.commit_full)
            and _same_u64(self.meta_log, other.meta_log)
            and self.min_protocol == other.min_protocol
            and self.protocol == other.protocol
            and self.profile == other.profile
            and _same_u64(self.relay, other.relay)
            and _same_u64(self.seq, other.seq)
            and self.state_schema == other.state_schema
            and self.version == other.version
            and _same_text(self.platform, other.platform)
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Supported(Copyable, Movable):
    """The newest of each version number an installer understands: a release
    that declares more is refused (`understood`)."""

    # The newest protocol version.
    var protocol: UInt64
    # The newest oldest-protocol version.
    var min_protocol: UInt64
    # The newest state schema version.
    var state_schema: UInt64


@fieldwise_init
struct TooNew(Copyable, Movable, Writable):
    """A number a release declares that is past what an installer
    understands. It writes `<field> <got>; this installer understands up to
    <most>`."""

    # The number: `protocol`, `min_protocol` or `state_schema`.
    var field: String
    # What the release declares.
    var got: UInt64
    # The most the installer understands.
    var most: UInt64

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.field, " ", self.got, "; this installer understands up to ", self.most)


def understood(supported: Supported, declared: Supported) raises TooNew:
    """Whether an installer that understands `supported` may take a component
    that declared `declared`. Raises `TooNew` when any of its numbers is past
    what the installer understands, naming the first in the order `protocol`,
    `min_protocol`, `state_schema` (the rule behind upgrading the installer
    before a build that raises one)."""
    if declared.protocol > supported.protocol:
        raise TooNew(String("protocol"), declared.protocol, supported.protocol)
    if declared.min_protocol > supported.min_protocol:
        raise TooNew(String("min_protocol"), declared.min_protocol, supported.min_protocol)
    if declared.state_schema > supported.state_schema:
        raise TooNew(String("state_schema"), declared.state_schema, supported.state_schema)


# =============================================================================
# Internals. Each raises a plain `Error` whose text is the detail of the
# `version-unreadable` refusal `Version.parse` makes of it.
# =============================================================================


def _read(stdout: List[UInt8]) raises -> Version:
    var doc = parse_json_bytes(stdout, VERSION_MAX_DEPTH)
    if not doc.is_object():
        raise Error("not a JSON object")
    return Version(
        _optional_u64(doc, "admin_protocol"),
        _string(doc, "commit"),
        _optional_string(doc, "commit_full"),
        _optional_u64(doc, "meta_log"),
        _u64(doc, "min_protocol"),
        _u64(doc, "protocol"),
        _string(doc, "profile"),
        _optional_u64(doc, "relay"),
        _optional_u64(doc, "seq"),
        _u64(doc, "state_schema"),
        _string(doc, "version"),
        _optional_string(doc, "platform"),
    )


def _present(doc: JsonValue, name: String) raises -> Bool:
    """Whether the object `doc` names the member `name`, refusing it named
    twice (serde refuses a repeated field of the struct)."""
    var seen = 0
    for i in range(doc.num_members()):
        if doc.key_at(i) == name:
            seen += 1
    if seen > 1:
        raise Error(String("duplicate field `") + name + "`")
    return seen == 1


def _missing(name: String) -> Error:
    return Error(String("missing field `") + name + "`")


def _as_string(value: JsonValue, name: String) raises -> String:
    if not value.is_string():
        raise Error(String("field `") + name + "` is not a string")
    return value.as_string()


def _as_u64(value: JsonValue, name: String) raises -> UInt64:
    var refusal = String("field `") + name + "` is not an unsigned 64-bit integer"
    # `as_uint64` would also read a string, and `is_integral_number` is false
    # for a fraction or an exponent, which serde does not read as a u64.
    if not value.is_integral_number():
        raise Error(refusal)
    try:
        return value.as_uint64()
    except:
        # A negative number, or one past UInt64.MAX.
        raise Error(refusal)


def _string(doc: JsonValue, name: String) raises -> String:
    if not _present(doc, name):
        raise _missing(name)
    return _as_string(doc.get(name), name)


def _u64(doc: JsonValue, name: String) raises -> UInt64:
    if not _present(doc, name):
        raise _missing(name)
    return _as_u64(doc.get(name), name)


def _optional_string(doc: JsonValue, name: String) raises -> Optional[String]:
    if not _present(doc, name):
        return Optional[String]()
    var value = doc.get(name)
    if value.is_null():
        return Optional[String]()
    return Optional[String](_as_string(value, name))


def _optional_u64(doc: JsonValue, name: String) raises -> Optional[UInt64]:
    if not _present(doc, name):
        return Optional[UInt64]()
    var value = doc.get(name)
    if value.is_null():
        return Optional[UInt64]()
    return Optional[UInt64](_as_u64(value, name))


def _same_u64(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if a and b:
        return a.value() == b.value()
    return Bool(a) == Bool(b)


def _same_text(a: Optional[String], b: Optional[String]) -> Bool:
    if a and b:
        return a.value() == b.value()
    return Bool(a) == Bool(b)


def _first_12(commit: String) -> String:
    """The first 12 bytes of `commit`, or the whole of it when it is no
    longer than that or byte 12 is inside a character (Rust's
    `commit.get(..12).unwrap_or(commit)`)."""
    var b = commit.as_bytes()
    if len(b) <= 12:
        return commit
    # A UTF-8 continuation byte (10xxxxxx) does not start a character.
    if (b[12] & UInt8(0xC0)) == UInt8(0x80):
        return commit
    var out = List[UInt8]()
    for i in range(12):
        out.append(b[i])
    # Byte 12 starts a character of the well-formed `commit`, so its first 12
    # bytes are whole characters: well-formed UTF-8.
    return String(unsafe_from_utf8=Span(out))


def _ascii(mut out: List[UInt8], text: String):
    out.extend(Span(text.as_bytes()))


def _hex_digit(d: Int) -> UInt8:
    if d < 10:
        return UInt8(0x30 + d)
    return UInt8(0x57 + d)  # `a` is 0x61


def _debug_quoted(text: String) -> String:
    """`text` in double quotes, escaped as Rust's `{:?}` of a `str` escapes
    ASCII: `\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0`, and `\\u{<hex>}` for
    any other control byte and DEL. Every other byte is copied."""
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    var b = text.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c == UInt8(ord('"')) or c == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(c)
        elif c == UInt8(0x0A):
            _ascii(out, "\\n")
        elif c == UInt8(0x0D):
            _ascii(out, "\\r")
        elif c == UInt8(0x09):
            _ascii(out, "\\t")
        elif c == UInt8(0):
            _ascii(out, "\\0")
        elif c < UInt8(0x20) or c == UInt8(0x7F):
            _ascii(out, "\\u{")
            var n = Int(c)
            if n >= 16:
                out.append(_hex_digit(n // 16))
            out.append(_hex_digit(n % 16))
            _ascii(out, "}")
        else:
            out.append(c)
    out.append(UInt8(ord('"')))
    # Only ASCII bytes were added, and the bytes of `text` copied whole, so
    # the UTF-8 stays well formed.
    return String(unsafe_from_utf8=Span(out))
