# =============================================================================
# profile_error.mojo: why a profile, or a part of one, was refused.
#
# The `ProfileError` of crates/js-mdm-core/src/profile.rs, in a module of its own so the enrollment profile and the ADE
# profile both raise it without importing each other.
# =============================================================================

from ._text import debug_quote

comptime _CHALLENGE: UInt8 = 0
comptime _WRITE: UInt8 = 1
comptime _TOPIC: UInt8 = 2
comptime _JSON: UInt8 = 3
comptime _URL: UInt8 = 4
comptime _NOT_SUPERVISED: UInt8 = 5
comptime _NOT_MANDATORY: UInt8 = 6
comptime _REMOVABLE: UInt8 = 7


struct ProfileError(Copyable, Equatable, Movable, Writable):
    """Why a profile, or a part of one, was refused. It writes the message of the Rust crate's `ProfileError`."""

    var _kind: UInt8
    var _a: String
    var _b: String

    def __init__(out self, *, _kind: UInt8, _a: String = String(), _b: String = String()):
        self._kind = _kind
        self._a = _a
        self._b = _b

    @staticmethod
    def challenge() -> Self:
        """Not a SCEP challenge."""
        return Self(_kind=_CHALLENGE)

    @staticmethod
    def write(why: String) -> Self:
        """The property list could not be written."""
        return Self(_kind=_WRITE, _a=why)

    @staticmethod
    def topic(text: String) -> Self:
        """Not a push topic."""
        return Self(_kind=_TOPIC, _a=text)

    @staticmethod
    def json(why: String) -> Self:
        """Not the JSON the kit reads."""
        return Self(_kind=_JSON, _a=why)

    @staticmethod
    def url(got: String, want: String) -> Self:
        """Sends devices to another server: `got` is the URL in the profile, `want` the one it must hold."""
        return Self(_kind=_URL, _a=got, _b=want)

    @staticmethod
    def not_supervised() -> Self:
        """Not supervised."""
        return Self(_kind=_NOT_SUPERVISED)

    @staticmethod
    def not_mandatory() -> Self:
        """Skippable."""
        return Self(_kind=_NOT_MANDATORY)

    @staticmethod
    def removable() -> Self:
        """The MDM can be removed from the Mac."""
        return Self(_kind=_REMOVABLE)

    def is_json(self) -> Bool:
        """Whether this is the refusal of JSON the kit does not read."""
        return self._kind == _JSON

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._a == other._a and self._b == other._b


    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _CHALLENGE:
            writer.write("the SCEP challenge is empty or holds a character other than letters, digits, _ and -")
        elif self._kind == _WRITE:
            writer.write("cannot write the enrollment profile: ", self._a)
        elif self._kind == _TOPIC:
            writer.write("topic ", debug_quote(self._a), " is not com.apple.mgmt.External.<uuid>")
        elif self._kind == _JSON:
            writer.write("the ADE profile is not the JSON this kit reads: ", self._a)
        elif self._kind == _URL:
            writer.write(
                "the ADE profile sends devices to ", debug_quote(self._a), ", not ", debug_quote(self._b)
            )
        elif self._kind == _NOT_SUPERVISED:
            writer.write(
                "the ADE profile is not supervised (is_supervised): an unsupervised Mac takes no erase or lock"
            )
        elif self._kind == _NOT_MANDATORY:
            writer.write(
                "the ADE profile is not mandatory (is_mandatory): Setup Assistant would let a person skip it"
            )
        else:
            writer.write(
                "the ADE profile is removable (is_mdm_removable): a person could remove the MDM from the Mac"
            )
