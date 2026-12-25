# =============================================================================
# callback.mojo: the words a job's completion callback is told in, shared by
# the store that keeps its delivery and the crate that sends it: the key a call
# is signed with (`SigningKey`) and what one try's answer meant
# (`CallbackAnswer`, `FailureClass`).
#
# The port of `js_types::callback` (crates/js-types/src/callback.rs).
#
# The key is secret, so nothing here shows it: its text form (`write_to`, the
# port of Rust's `Debug`) prints neither the key nor its length, and its
# refusal names only the length the key had.
# =============================================================================

# The fewest bytes a `SigningKey` holds.
comptime MIN_SIGNING_KEY_LEN: Int = 32

# The most bytes a `SigningKey` holds.
comptime MAX_SIGNING_KEY_LEN: Int = 64


@fieldwise_init
struct SigningKeyError(Copyable, Movable, Equatable, Writable):
    """Bytes that are not a `SigningKey`: too few or too many. It names their
    length, never the bytes."""

    # The length of the bytes refused.
    var len: Int

    def __eq__(self, other: Self) -> Bool:
        return self.len == other.len

    def __ne__(self, other: Self) -> Bool:
        return self.len != other.len

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        writer.write(
            "a callback signing key is ",
            MIN_SIGNING_KEY_LEN,
            " to ",
            MAX_SIGNING_KEY_LEN,
            " bytes, not ",
            self.len,
        )


struct SigningKey(Copyable, Movable, Equatable, Writable):
    """The key a job's callbacks are signed with: 32 to 64 bytes the submitter
    chose. Its text form is `SigningKey(..)`, whatever the key: nothing of it,
    not even its length, is shown."""

    var _v: List[UInt8]

    def __init__(out self, *, _unchecked: List[UInt8]):
        self._v = _unchecked.copy()

    @staticmethod
    def new(var bytes: List[UInt8]) raises SigningKeyError -> Self:
        """The key `bytes`. Raises `SigningKeyError` when `bytes` holds fewer
        than `MIN_SIGNING_KEY_LEN` or more than `MAX_SIGNING_KEY_LEN`
        bytes."""
        var size = len(bytes)
        if size >= MIN_SIGNING_KEY_LEN and size <= MAX_SIGNING_KEY_LEN:
            return Self(_unchecked=bytes)
        raise SigningKeyError(len=size)

    def as_bytes(self) -> List[UInt8]:
        """The key's bytes."""
        return self._v.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `SigningKey(..)`, whatever the key."""
        writer.write("SigningKey(..)")


@fieldwise_init
struct FailureClass(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The class of a failed try, the only part of it its submitter sees.
    Writes its variant name."""

    var _v: UInt8

    # The server's address rule refused the URL's address, so nothing was
    # sent.
    comptime RefusedAddress = FailureClass(_v=0)
    # Anything else: another status, a timeout, a refused connection or a
    # redirect.
    comptime Failed = FailureClass(_v=1)

    def as_str(self) -> StaticString:
        """The word the class is shown as: `refused-address` or `failed`."""
        if self == Self.RefusedAddress:
            return "refused-address"
        return "failed"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self == Self.RefusedAddress:
            writer.write("RefusedAddress")
        else:
            writer.write("Failed")


comptime _DELIVERED: UInt8 = 0
comptime _ABANDONED: UInt8 = 1
comptime _FAILED: UInt8 = 2


struct CallbackAnswer(Copyable, Movable, Equatable, Writable):
    """What one try of a callback came to: `Delivered`, `Abandoned` or
    `Failed(class)`. Writes as Rust's `Debug` does, such as
    `Failed(RefusedAddress)`."""

    var _tag: UInt8
    # The class of `Failed`; `FailureClass.Failed` (and meaningless) in the
    # other variants.
    var value: FailureClass

    def __init__(out self, tag: UInt8, value: FailureClass):
        self._tag = tag
        self.value = value

    @staticmethod
    def Delivered() -> Self:
        """The receiver answered 2xx: the callback is delivered."""
        return Self(_DELIVERED, FailureClass.Failed)

    @staticmethod
    def Abandoned() -> Self:
        """The receiver answered 410: it does not want the callback, and
        nothing more is sent."""
        return Self(_ABANDONED, FailureClass.Failed)

    @staticmethod
    def Failed(class_: FailureClass) -> Self:
        """Any other answer, or none: the call is tried again after a wait."""
        return Self(_FAILED, class_)

    def is_delivered(self) -> Bool:
        """Whether this is `Delivered`."""
        return self._tag == _DELIVERED

    def is_abandoned(self) -> Bool:
        """Whether this is `Abandoned`."""
        return self._tag == _ABANDONED

    def is_failed(self) -> Bool:
        """Whether this is `Failed`."""
        return self._tag == _FAILED

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _FAILED:
            return self.value == other.value
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant as Rust's `Debug` does."""
        if self._tag == _DELIVERED:
            writer.write("Delivered")
        elif self._tag == _ABANDONED:
            writer.write("Abandoned")
        else:
            writer.write("Failed(", self.value, ")")
