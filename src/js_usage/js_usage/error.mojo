# =============================================================================
# error.mojo: what a stored hour row or a store call can fail with.
#
# The port of crates/js-usage/src/error.rs (`CodecError`, `UsageError`,
# `MinuteTooLarge`, and their Display texts).
#
# Differences from the Rust code:
# - A Rust enum is a tagged struct: a kind byte and the payload fields of every
#   variant, each a placeholder when the kind does not use it. Build one with
#   the static method named after the variant in snake_case
#   (`UsageError.conflict(key)`) and ask with `is_<name>`. Two errors are equal
#   when their kinds and every payload field are equal.
# - Rust's `From<StoreError>` is `UsageError.store`, called where Rust's `?`
#   converts. `Store` is transparent: it writes the text of the error it holds.
# - There is no `Debug` text of an error.
# =============================================================================

from js_state import StoreError


struct CodecError(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """Why the bytes of a stored hour row do not read."""

    # Fewer bytes than the version and the count.
    comptime SHORT: UInt8 = 0
    # A version byte this build does not read.
    comptime VERSION: UInt8 = 1
    # A count outside 1 to 60, or a length that does not match the count.
    comptime LENGTH: UInt8 = 2
    # A minute of 60 or more within the hour.
    comptime MINUTE: UInt8 = 3
    # Minutes that do not strictly ascend.
    comptime ORDER: UInt8 = 4

    # Which variant this is.
    var kind: UInt8
    # The version byte found (`VERSION`); 0 for the others.
    var found: UInt8

    def __init__(out self, *, kind: UInt8, found: UInt8):
        """The error of `kind` that found the version byte `found`."""
        self.kind = kind
        self.found = found

    @staticmethod
    def short() -> Self:
        """Fewer bytes than the version and the count."""
        return Self(kind=Self.SHORT, found=0)

    @staticmethod
    def version(found: UInt8) -> Self:
        """The version byte `found` is not one this build reads."""
        return Self(kind=Self.VERSION, found=found)

    @staticmethod
    def length() -> Self:
        """The count or the length of the row is wrong."""
        return Self(kind=Self.LENGTH, found=0)

    @staticmethod
    def minute() -> Self:
        """An entry names a minute that is not within an hour."""
        return Self(kind=Self.MINUTE, found=0)

    @staticmethod
    def order() -> Self:
        """The minutes of the row do not strictly ascend."""
        return Self(kind=Self.ORDER, found=0)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.found == other.found

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self.kind == Self.SHORT:
            writer.write("the row is too short to hold a version and a count")
        elif self.kind == Self.VERSION:
            writer.write(
                "the row has version ",
                Int(self.found),
                ", which this build does not read",
            )
        elif self.kind == Self.LENGTH:
            writer.write("the row's length does not match its count")
        elif self.kind == Self.MINUTE:
            writer.write("the row names a minute that is not within an hour")
        else:
            writer.write("the row's minutes do not strictly ascend")


struct UsageError(Copyable, Movable, Equatable, Writable):
    """The ways a series call fails. A conflict or a store failure leaves the
    store as it was."""

    # The state store failed.
    comptime STORE: UInt8 = 0
    # A stored row does not read; it is left in place for an operator.
    comptime CORRUPT: UInt8 = 1
    # A wall minute past the last one a row key can name.
    comptime MINUTE_OUT_OF_RANGE: UInt8 = 2
    # A row changed between its read and its write: another writer is active.
    comptime CONFLICT: UInt8 = 3

    # Which variant this is.
    var kind: UInt8
    # The store's failure (`STORE`).
    var store_error: StoreError
    # The row's key (`CORRUPT`, `CONFLICT`).
    var key: String
    # What is wrong with the row's bytes (`CORRUPT`).
    var reason: CodecError
    # The wall minute (`MINUTE_OUT_OF_RANGE`).
    var minute: UInt64

    def __init__(out self, *, kind: UInt8):
        """The error of `kind` with every payload field a placeholder."""
        self.kind = kind
        self.store_error = StoreError.failed("")
        self.key = String()
        self.reason = CodecError.short()
        self.minute = 0

    @staticmethod
    def store(error: StoreError) -> Self:
        """The state store failed with `error` (Rust's `From<StoreError>`)."""
        var out = Self(kind=Self.STORE)
        out.store_error = error.copy()
        return out^

    @staticmethod
    def corrupt(key: String, reason: CodecError) -> Self:
        """The row under `key` does not read, for `reason`."""
        var out = Self(kind=Self.CORRUPT)
        out.key = key.copy()
        out.reason = reason
        return out^

    @staticmethod
    def minute_out_of_range(minute: UInt64) -> Self:
        """The wall minute `minute` is past the last a series can key."""
        var out = Self(kind=Self.MINUTE_OUT_OF_RANGE)
        out.minute = minute
        return out^

    @staticmethod
    def conflict(key: String) -> Self:
        """The row under `key` changed between its read and its write."""
        var out = Self(kind=Self.CONFLICT)
        out.key = key.copy()
        return out^

    def is_store(self) -> Bool:
        """Whether the state store failed."""
        return self.kind == Self.STORE

    def is_corrupt(self) -> Bool:
        """Whether a stored row does not read."""
        return self.kind == Self.CORRUPT

    def is_minute_out_of_range(self) -> Bool:
        """Whether a wall minute is past the last a series can key."""
        return self.kind == Self.MINUTE_OUT_OF_RANGE

    def is_conflict(self) -> Bool:
        """Whether a row changed between its read and its write."""
        return self.kind == Self.CONFLICT

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.store_error == other.store_error
            and self.key == other.key
            and self.reason == other.reason
            and self.minute == other.minute
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant; a store failure
        writes the text of the store's error."""
        if self.kind == Self.STORE:
            writer.write(self.store_error)
        elif self.kind == Self.CORRUPT:
            writer.write("row ", self.key, " is corrupt: ", self.reason)
        elif self.kind == Self.MINUTE_OUT_OF_RANGE:
            writer.write(
                "wall minute ",
                self.minute,
                " is past the last one a series can key",
            )
        else:
            writer.write(
                "row ",
                self.key,
                " changed under the writer; another writer is active",
            )


@fieldwise_init
struct MinuteTooLarge(Copyable, Movable, Equatable, Writable):
    """A scheduler lease minute whose index does not fit the `UInt16` of a
    `MinuteIn`."""

    # The minute index given.
    var minute: UInt32

    def __eq__(self, other: Self) -> Bool:
        return self.minute == other.minute

    def __ne__(self, other: Self) -> Bool:
        return self.minute != other.minute

    def write_to(self, mut writer: Some[Writer]):
        """Writes `lease minute <minute> does not fit a reading's minute index
        (at most 65535)`."""
        writer.write(
            "lease minute ",
            self.minute,
            " does not fit a reading's minute index (at most ",
            Int(UInt16.MAX),
            ")",
        )
