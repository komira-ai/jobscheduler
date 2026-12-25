# =============================================================================
# platform.mojo: reading an action's REAPI platform properties as a capability
# `Request`.
#
# The port of `js_caps::platform` (crates/js-caps/src/platform.rs). The Rust
# `Request::from_platform` is the function `request_from_platform` here: a Mojo
# module cannot add a method to a struct of another.
#
# Build tools name the machine an action needs with the property names REAPI
# standardises, besides kbf's own keys. They become:
#
#   - `OSFamily`: `linux` is `os=linux`; `darwin`, `macos`, `macosx`, `osx` are
#     `os=macos` (any case).
#   - `ISA`, `Arch`: `x86-64`, `x86_64`, `amd64` are `arch=x86_64`; `arm-a64`,
#     `arm64`, `aarch64` are `arch=arm64`; an ISA level (`x86-64-v3`,
#     `armv8.2-a`, ...) is its `arch` and `isa_level`.
#
# Every key `Request.parse` reads as a capability passes through unchanged,
# except `gpu`, which the scheduler books rather than matches. Every other
# property is not a capability and is left to whoever reads it (`kbf-lease`,
# `container-image`, ...). A report-only key (`vm.slots`, ..., in any case) is
# refused as `FromPlatformError.Invalid`. Every iOS device key (`ios.device`,
# `ios.device.<attribute>`, in any case) passes through, so an attribute kbf
# does not know is refused rather than ignored, and `OSFamily=linux` beside
# `ios.device=1` is refused as `os=linux` would be.
#
# Property names are read without regard to ASCII case (`property_name`): a
# client that sends `osfamily=darwin` or `OS=macos` asks for a Mac exactly as
# one that sends `OSFamily=darwin`. One name in two spellings is one key given
# twice.
#
# A platform no kbf daemon can ever serve is `FromPlatformError.NeverServed`:
# an `os` other than `linux` or `macos`, or an `ISA`/`Arch` naming an
# architecture kbf does not run on (`x86-32`, `power-isa-le`).
#
# What the port does differently from Rust: `property_name` returns the name as
# an owned `String` (Rust's `Cow`), and `DAEMON_OSES` and `REAPI_KEYS` are the
# functions `daemon_oses()` and `reapi_keys()`.
# =============================================================================

from js_types import Arch, CapEntry, IsaLevel
from js_types._debug import debug_quoted

from ._text import ascii_lower, eq_ignore_ascii_case
from .matching import contains_key, is_own_key
from .request import Request, RequestError

# The property that is booked, not matched.
comptime _GPU_KEY: StaticString = "gpu"


def daemon_oses() -> List[String]:
    """The operating systems a kbf daemon runs on, as its node report names
    them."""
    var out = List[String]()
    out.append(String("linux"))
    out.append(String("macos"))
    return out^


def reapi_keys() -> List[String]:
    """The property names REAPI standardises that kbf reads, in REAPI's
    spelling."""
    var out = List[String]()
    out.append(String("OSFamily"))
    out.append(String("ISA"))
    out.append(String("Arch"))
    return out^


def property_name(name: String) -> Optional[String]:
    """The name kbf reads platform property `name` by, or None for a property
    kbf does not read (`container-image`, `Pool`, ...).

    Names are matched without regard to ASCII case against the names kbf
    reads: `reapi_keys()`, and kbf's own keys (the capability keys
    `Request.parse` reads, `gpu` among them, the iOS device keys, the reserved
    keys, and the keys it refuses, the report-only keys). A name kbf reads
    comes back in its canonical spelling: `osfamily` is `OSFamily`, `OS` is
    `os` and `GPU` is `gpu`. kbf's own spelling of one of its keys is that
    key, so `arch` is kbf's `arch`, and every other spelling of it is REAPI's
    `Arch`. A `label.<k>` is not read, in any case: node labels are removed, so
    it names nothing a node reports."""
    if is_own_key(name):
        return Optional[String](name.copy())
    var reapi = reapi_keys()
    for i in range(len(reapi)):
        if eq_ignore_ascii_case(reapi[i], name):
            return Optional[String](reapi[i].copy())
    var lower = ascii_lower(name)
    if is_own_key(lower):
        return Optional[String](lower^)
    return None


struct FromPlatformError(Copyable, Movable, Equatable, Writable):
    """Why a platform is not a request kbf can serve. Built by
    `FromPlatformError.Invalid(error)` (the platform is malformed: an
    unparsable value, or one key given twice, also through two names, such as
    `OSFamily` and `os`) and `FromPlatformError.NeverServed(message)` (the
    platform is well formed, but no kbf daemon can ever run it). Written as the
    inner message."""

    var _tag: UInt8
    var invalid: Optional[RequestError]
    var message: String

    def __init__(out self, tag: UInt8, var invalid: Optional[RequestError], var message: String):
        self._tag = tag
        self.invalid = invalid^
        self.message = message^

    @staticmethod
    def Invalid(var error: RequestError) -> Self:
        """The platform is malformed."""
        return Self(0, Optional[RequestError](error^), String(""))

    @staticmethod
    def NeverServed(var message: String) -> Self:
        """The platform is well formed, but no kbf daemon can ever run it."""
        return Self(1, None, message^)

    def is_invalid(self) -> Bool:
        """Whether this is `Invalid`."""
        return self._tag == 0

    def is_never_served(self) -> Bool:
        """Whether this is `NeverServed`."""
        return self._tag == 1

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 1:
            return self.message == other.message
        return self.invalid.value() == other.invalid.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the inner error."""
        if self._tag == 0:
            writer.write(self.invalid.value())
        else:
            writer.write(self.message)


def request_from_platform(properties: List[CapEntry]) raises FromPlatformError -> Request:
    """The request an action's platform `properties` make; see the module
    header. Raises `FromPlatformError.Invalid` for a malformed platform and
    `FromPlatformError.NeverServed` for one no kbf daemon can run."""
    var translated = List[CapEntry]()
    for i in range(len(properties)):
        var sent = properties[i].key.copy()
        var value = properties[i].value.copy()
        var named = property_name(sent)
        if not named:
            continue
        var key = named.take()
        if key == String("OSFamily"):
            translated.append(CapEntry(String("os"), _os_family(value)))
        elif key == String("ISA") or key == String("Arch"):
            var found = _isa(value)
            if not found:
                raise FromPlatformError.NeverServed(
                    String("platform property ")
                    + sent
                    + "="
                    + debug_quoted(value)
                    + " names an architecture no kbf daemon runs on (x86_64 and arm64)"
                )
            translated.append(CapEntry(String("arch"), found.value().arch.name()))
            if found.value().level:
                translated.append(
                    CapEntry(String("isa_level"), found.value().level.value().name())
                )
        elif key == String(_GPU_KEY):
            pass
        else:
            translated.append(CapEntry(key^, value^))
    var request = Request()
    try:
        request = Request.parse(translated)
    except e:
        raise FromPlatformError.Invalid(e^)
    var os = request.exact(String("os"))
    if os and not contains_key(daemon_oses(), os.value()):
        raise FromPlatformError.NeverServed(
            String("the platform asks for os ")
            + debug_quoted(os.value())
            + '; kbf daemons run on ["linux", "macos"] only'
        )
    return request^


def _os_family(value: String) -> String:
    """The node report's `os` for an `OSFamily` value. An unknown family is
    passed on in lower case, and refused as never served."""
    var lower = ascii_lower(value)
    if lower == "darwin" or lower == "macos" or lower == "macosx" or lower == "osx":
        return String("macos")
    return lower^


@fieldwise_init
struct _Isa(Copyable, Movable):
    """The architecture of an `ISA` value, and the ISA level if it names one."""

    var arch: Arch
    var level: Optional[IsaLevel]


def _isa(value: String) -> Optional[_Isa]:
    """The architecture, and the ISA level if the value names one, of an `ISA`
    value."""
    var lower = ascii_lower(value)
    if lower == "x86-64" or lower == "x86_64" or lower == "amd64":
        return Optional[_Isa](_Isa(Arch.X86_64, None))
    if lower == "arm-a64" or lower == "arm64" or lower == "aarch64":
        return Optional[_Isa](_Isa(Arch.Arm64, None))
    try:
        var level = IsaLevel.parse(lower)
        var arch = Arch.X86_64
        if level.is_arm64():
            arch = Arch.Arm64
        return Optional[_Isa](_Isa(arch, Optional[IsaLevel](level^)))
    except:
        return None
