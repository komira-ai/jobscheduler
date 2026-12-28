# =============================================================================
# caps.mojo: what a Mac agent holds for bundles, as one message: `Caps`.
#
# The port of crates/js-agent-wire/src/caps.rs. A local consumer (the executor
# on the same host) cannot read the agent's hello, and a consumer that places
# work by capability must know which bundles the host holds, where the store
# is, which read model it applies and which Xcode builds it found. The agent
# sends this frame to it, and puts the same facts in its hello as the
# capabilities `bundle` and `bundle-root` (`bundle_capability`).
# =============================================================================

from json import JsonValue

from .check import At, count, distinct_strings, ident_byte, text as check_text, token
from .codec import (
    DecodeError,
    begin_object,
    def_string,
    def_strings,
    end_object,
    expect_object,
    member_index,
    parse_document,
    put_string,
    put_strings,
    read_string,
    text_of,
    unknown_variant,
    write_string,
    member,
)
from .error import Rule, ValidationError
from .limits import (
    MAX_BUNDLE_CAPABILITY_DIGESTS,
    MAX_CAPS_BUNDLES,
    MAX_CAPS_XCODES,
    MAX_REL_LEN,
    MAX_XCODE_BUILD_LEN,
)
from .refusal import INVALID_CAPS, INVALID_JOB

# The capability an agent reports, as `true`, when it reads the one job
# definition: a start whose `image` carries a `run` and names its `os` and
# `arch` (`JobSpec.run`). A server sends those fields only to a host that
# reported it, and its job start (`JobStartSpec`) has no legacy form; the
# `bundle` capability beside it says which bundles a Mac holds
# (`bundle_capability`).
comptime ONE_JOB_CAPABILITY: StaticString = "one-job"

# The capability an agent reports, as `true`, when it uploads its jobs' output
# to an object store (`LogSink`) and sends the live-log fields:
# `log_grant_state` in its heartbeat and `logs` in a job's result. A server
# sends a `log_sink` in a job start, and a `log_grant` in a reply, only to a
# host that reported it.
comptime LOG_UPLOAD_CAPABILITY: StaticString = "log-upload"


@fieldwise_init
struct ReadModel(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The read model the agent applies to a run's profile. An absent value is
    `ReadModel.Open`. On the wire: `open` or `allow`."""

    var _v: UInt8

    # Reads are open and writes denied: the model every run without a bundle
    # keeps.
    comptime Open = ReadModel(_v=0)
    # Reads are limited to an allow list: only a run that carries a bundle, on
    # a host that enabled it.
    comptime Allow = ReadModel(_v=1)

    @staticmethod
    def default() -> Self:
        """The default read model, `Open`."""
        return Self.Open

    def name(self) -> StaticString:
        """The wire text: `open` or `allow`."""
        if self._v == 0:
            return "open"
        return "allow"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `"open"` or `"allow"`; any other text is a `DecodeError`."""
        var text = read_string(v, "ReadModel")
        if text == "open":
            return Self.Open
        if text == "allow":
            return Self.Allow
        raise unknown_variant("ReadModel", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


struct Caps(Copyable, Movable, Equatable):
    """The facts a host reports about its bundles."""

    # The manifest digests the host holds and can run, each `sha256:` and 64
    # lower case hex digits, in ascending order, none twice; at most
    # `MAX_CAPS_BUNDLES`.
    var bundles: List[String]
    # The absolute path of the bundle store, or empty when the host has none.
    # A path shows in the outputs of a tool that embeds it, so a fleet uses
    # one.
    var bundle_root: String
    # The read model the host applies to a run that carries a bundle.
    var read_model: ReadModel
    # The Xcode builds the host found, each a build id (`[A-Za-z0-9._-]`, at
    # most `MAX_XCODE_BUILD_LEN` bytes); at most `MAX_CAPS_XCODES`, none twice.
    var xcode: List[String]

    def __init__(out self):
        """An empty frame: no bundles, no root, the open read model, no
        Xcode."""
        self.bundles = List[String]()
        self.bundle_root = String()
        self.read_model = ReadModel.Open
        self.xcode = List[String]()

    def __init__(
        out self,
        var bundles: List[String],
        var bundle_root: String,
        read_model: ReadModel,
        var xcode: List[String],
    ):
        """A frame of these four facts."""
        self.bundles = bundles^
        self.bundle_root = bundle_root^
        self.read_model = read_model
        self.xcode = xcode^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a frame; every member may be left out and reads as its
        default."""
        expect_object(v, "Caps")
        var out = Self()
        out.bundles = def_strings(v, "bundles")
        out.bundle_root = def_string(v, "bundle_root")
        var at = member_index(v, "read_model")
        if at >= 0:
            out.read_model = ReadModel.from_json(v.children[at])
        out.xcode = def_strings(v, "xcode")
        return out^

    def write_json(self, mut buf: List[UInt8]):
        """Writes the four members in declaration order."""
        var sep = begin_object(buf)
        put_strings(buf, sep, "bundles", self.bundles)
        put_string(buf, sep, "bundle_root", self.bundle_root)
        member(buf, sep, "read_model")
        self.read_model.write_json(buf)
        put_strings(buf, sep, "xcode", self.xcode)
        end_object(buf)

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """Reads a frame from JSON text."""
        return Self.from_json(parse_document(text))

    def encode(self) -> String:
        """The frame as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the frame: the digests, the root and the Xcode builds."""
        var at = At("caps", INVALID_CAPS)
        var bundles = at.at("caps.bundles")
        count(bundles, len(self.bundles), MAX_CAPS_BUNDLES)
        for digest in self.bundles:
            if not _is_digest(digest):
                raise bundles.fail(Rule.BadChars)
        # Ascending and distinct in one pass: a repeat or a descent is the
        # same fault.
        for i in range(1, len(self.bundles)):
            if self.bundles[i - 1] >= self.bundles[i]:
                raise bundles.fail(Rule.Inconsistent)
        var root = at.at("caps.bundle_root")
        if self.bundle_root.byte_length() > 0:
            check_text(root, self.bundle_root, MAX_REL_LEN)
            if not self.bundle_root.startswith("/"):
                raise root.fail(Rule.Escapes)
        var xcode = at.at("caps.xcode")
        count(xcode, len(self.xcode), MAX_CAPS_XCODES)
        for build in self.xcode:
            token(xcode, build, MAX_XCODE_BUILD_LEN)
        distinct_strings(xcode, self.xcode)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.bundles == other.bundles
            and self.bundle_root == other.bundle_root
            and self.read_model == other.read_model
            and self.xcode == other.xcode
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def is_xcode_build(value: String) -> Bool:
    """Whether `value` is an Xcode build id, as `ProductBuildVersion` names
    one (`16C5032a`): 1 to `MAX_XCODE_BUILD_LEN` bytes of `[A-Za-z0-9._-]`, the
    first a letter or a digit. It never holds the `,` the capability
    `XCODE_CAPABILITY` joins builds with."""
    try:
        token(At("xcode", INVALID_JOB), value, MAX_XCODE_BUILD_LEN)
    except:
        return False
    return True


def _is_digest(value: String) -> Bool:
    """`sha256:` and 64 lower case hex digits."""
    if not value.startswith("sha256:"):
        return False
    var bytes = value.as_bytes()
    if len(bytes) != 7 + 64:
        return False
    for i in range(7, len(bytes)):
        var b = bytes[i]
        if not ((b >= 0x30 and b <= 0x39) or (b >= 0x61 and b <= 0x66)):
            return False
    return True


def bundle_capability(digests: List[String]) -> String:
    """The value of the capability `bundle` for these digests: they joined
    with `,`, which the digests never hold. The wire takes
    `MAX_BUNDLE_CAPABILITY_DIGESTS` of them in it; a caller with more reports
    the first of them."""
    var shown = len(digests)
    if shown > MAX_BUNDLE_CAPABILITY_DIGESTS:
        shown = MAX_BUNDLE_CAPABILITY_DIGESTS
    var out = String()
    for i in range(shown):
        if i > 0:
            out += ","
        out += digests[i]
    return out^
