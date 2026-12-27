# =============================================================================
# policy_error.mojo: why a policy is refused.
#
# The `PolicyError` of crates/js-mac-pool/src/seatbelt/policy.rs, in a module of its own so `allow` and `policy` both
# raise it without importing each other.
#
# What differs from the Rust crate: one struct with a constructor for each case; `TooMany` carries the list's name
# as a `String` (Rust: `&'static str`).
# =============================================================================

from .bounds import MAX_LISTED

comptime _TOO_MANY: UInt8 = 0
comptime _NOT_ALLOW_MODEL: UInt8 = 1
comptime _ALREADY_GRANTED: UInt8 = 2
comptime _TWO_XCODES: UInt8 = 3
comptime _MOUNT_OVER_TREES: UInt8 = 4
comptime _TREES_NEED_OPEN_MODEL: UInt8 = 5
comptime _MOUNT_OVER_READ_DENY: UInt8 = 6
comptime _HOMES_IN_OWN_HOME: UInt8 = 7


struct PolicyError(Copyable, Equatable, Movable, Writable):
    """Why a policy is refused. It writes the message of the Rust crate's `PolicyError`."""

    var _kind: UInt8
    var _what: String

    def __init__(out self, *, _kind: UInt8, _what: String = String()):
        self._kind = _kind
        self._what = _what

    @staticmethod
    def too_many(what: String) -> Self:
        """A list is longer than `MAX_LISTED`; `what` names it."""
        return Self(_kind=_TOO_MANY, _what=what)

    @staticmethod
    def not_allow_model() -> Self:
        """Grants were given to a policy whose read model is `ReadModel.Open`."""
        return Self(_kind=_NOT_ALLOW_MODEL)

    @staticmethod
    def already_granted() -> Self:
        """The policy has its grants already; they are given once."""
        return Self(_kind=_ALREADY_GRANTED)

    @staticmethod
    def two_xcodes() -> Self:
        """More than one Xcode was granted."""
        return Self(_kind=_TWO_XCODES)

    @staticmethod
    def mount_over_trees() -> Self:
        """A mount grant is the trees' mount root, above it or below it."""
        return Self(_kind=_MOUNT_OVER_TREES)

    @staticmethod
    def trees_need_open_model() -> Self:
        """Trees were given to a policy of the allow read model."""
        return Self(_kind=_TREES_NEED_OPEN_MODEL)

    @staticmethod
    def mount_over_read_deny() -> Self:
        """A mount grant is a read-denied path or lies above one."""
        return Self(_kind=_MOUNT_OVER_READ_DENY)

    @staticmethod
    def homes_in_own_home() -> Self:
        """A homes root is the run's own home or lies below it."""
        return Self(_kind=_HOMES_IN_OWN_HOME)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._what == other._what

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _TOO_MANY:
            writer.write("too many entries in ", self._what)
        elif self._kind == _NOT_ALLOW_MODEL:
            writer.write("read grants need the allow read model")
        elif self._kind == _ALREADY_GRANTED:
            writer.write("the policy already has its read grants")
        elif self._kind == _TWO_XCODES:
            writer.write("more than one Xcode granted")
        elif self._kind == _MOUNT_OVER_TREES:
            writer.write("a mount grant overlaps the trees' mount root")
        elif self._kind == _TREES_NEED_OPEN_MODEL:
            writer.write("trees on a mount need the open read model")
        elif self._kind == _MOUNT_OVER_READ_DENY:
            writer.write("a mount grant holds a read-denied path")
        else:
            writer.write("a homes root lies in the run's own home")


def bounded(len: Int, what: String) raises PolicyError:
    """Raises `too_many(what)` when `len` is over `MAX_LISTED`."""
    if len > MAX_LISTED:
        raise PolicyError.too_many(what)
