# =============================================================================
# error.mojo: why a row's bytes are not a record.
#
# The port of `DecodeError` (crates/js-jobs/src/codec.rs).
#
# Differences from the Rust code: the Rust enum is a tagged struct (a `UInt8`
# kind and, for the variants that name a field, that field's tag), built by the
# static method named after the variant in snake_case and asked with
# `is_<name>`. `write_to` writes the Rust `Display` text; `debug()` writes the
# Rust `Debug` text (`Truncated`, `DuplicateTag { tag: 7 }`). Two errors are
# equal when their variants and, for a variant that names a field, their tags
# are equal.
# =============================================================================


struct DecodeError(Copyable, Movable, Equatable, Writable):
    """Why a row's bytes are not a record. It is raised as a typed error and
    writes the Rust message of its variant."""

    # The row has no bytes, so no format byte.
    comptime EMPTY: UInt8 = 0
    # The format byte is 0, which no build writes.
    comptime BAD_FORMAT: UInt8 = 1
    # A later build wrote the row: its format byte, or an enum value in it, is
    # one this build does not know.
    comptime NEWER: UInt8 = 2
    # The row ends inside a field's tag, length or value.
    comptime TRUNCATED: UInt8 = 3
    # A tag appears twice.
    comptime DUPLICATE_TAG: UInt8 = 4
    # A field every row holds is missing.
    comptime MISSING: UInt8 = 5
    # A fixed-width value has another width.
    comptime BAD_LENGTH: UInt8 = 6
    # A text value is not UTF-8.
    comptime NOT_UTF8: UInt8 = 7
    # A row is stored under the key of another job than the one it names.
    comptime WRONG_KEY: UInt8 = 8
    # A value parses but is not valid for its field.
    comptime BAD_VALUE: UInt8 = 9

    # Which variant this is.
    var _tag: UInt8
    # The field's tag, for the variants that name one (zero for the others).
    var _field: UInt16

    def __init__(out self, kind: UInt8, field: UInt16):
        self._tag = kind
        self._field = field

    @staticmethod
    def empty() -> DecodeError:
        """The row has no bytes: `the row is empty`."""
        return DecodeError(DecodeError.EMPTY, 0)

    @staticmethod
    def bad_format() -> DecodeError:
        """The format byte is 0: `the row's format byte is 0`."""
        return DecodeError(DecodeError.BAD_FORMAT, 0)

    @staticmethod
    def newer() -> DecodeError:
        """A later build wrote the row: `the row was written by a later
        build`."""
        return DecodeError(DecodeError.NEWER, 0)

    @staticmethod
    def truncated() -> DecodeError:
        """The row ends inside a field: `the row ends inside a field`."""
        return DecodeError(DecodeError.TRUNCATED, 0)

    @staticmethod
    def duplicate_tag(tag: UInt16) -> DecodeError:
        """The tag `tag` appears twice: `field <tag> appears twice`."""
        return DecodeError(DecodeError.DUPLICATE_TAG, tag)

    @staticmethod
    def missing(tag: UInt16) -> DecodeError:
        """The field `tag` every row holds is missing: `field <tag> is
        missing`."""
        return DecodeError(DecodeError.MISSING, tag)

    @staticmethod
    def bad_length(tag: UInt16) -> DecodeError:
        """The field `tag` has another width than its type: `field <tag> has
        the wrong length`."""
        return DecodeError(DecodeError.BAD_LENGTH, tag)

    @staticmethod
    def not_utf8(tag: UInt16) -> DecodeError:
        """The text of field `tag` is not UTF-8: `field <tag> is not UTF-8`."""
        return DecodeError(DecodeError.NOT_UTF8, tag)

    @staticmethod
    def wrong_key() -> DecodeError:
        """The row names another job than its key: `the row names another job
        than its key`."""
        return DecodeError(DecodeError.WRONG_KEY, 0)

    @staticmethod
    def bad_value(tag: UInt16) -> DecodeError:
        """The value of field `tag` is not valid for it: `field <tag> holds a
        value that is not valid`."""
        return DecodeError(DecodeError.BAD_VALUE, tag)

    def kind(self) -> UInt8:
        """Which variant this is: one of the `DecodeError` kind constants."""
        return self._tag

    def tag(self) -> UInt16:
        """The tag of the field the error names; zero for a variant that names
        none."""
        return self._field

    def has_tag(self) -> Bool:
        """Whether the variant names a field (`DuplicateTag`, `Missing`,
        `BadLength`, `NotUtf8` and `BadValue`)."""
        return (
            self._tag == DecodeError.DUPLICATE_TAG
            or self._tag == DecodeError.MISSING
            or self._tag == DecodeError.BAD_LENGTH
            or self._tag == DecodeError.NOT_UTF8
            or self._tag == DecodeError.BAD_VALUE
        )

    def is_empty(self) -> Bool:
        """Whether this is `Empty`."""
        return self._tag == DecodeError.EMPTY

    def is_bad_format(self) -> Bool:
        """Whether this is `BadFormat`."""
        return self._tag == DecodeError.BAD_FORMAT

    def is_newer(self) -> Bool:
        """Whether this is `Newer`."""
        return self._tag == DecodeError.NEWER

    def is_truncated(self) -> Bool:
        """Whether this is `Truncated`."""
        return self._tag == DecodeError.TRUNCATED

    def is_duplicate_tag(self) -> Bool:
        """Whether this is `DuplicateTag`."""
        return self._tag == DecodeError.DUPLICATE_TAG

    def is_missing(self) -> Bool:
        """Whether this is `Missing`."""
        return self._tag == DecodeError.MISSING

    def is_bad_length(self) -> Bool:
        """Whether this is `BadLength`."""
        return self._tag == DecodeError.BAD_LENGTH

    def is_not_utf8(self) -> Bool:
        """Whether this is `NotUtf8`."""
        return self._tag == DecodeError.NOT_UTF8

    def is_wrong_key(self) -> Bool:
        """Whether this is `WrongKey`."""
        return self._tag == DecodeError.WRONG_KEY

    def is_bad_value(self) -> Bool:
        """Whether this is `BadValue`."""
        return self._tag == DecodeError.BAD_VALUE

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._field == other._field

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self._tag == DecodeError.EMPTY:
            writer.write("the row is empty")
        elif self._tag == DecodeError.BAD_FORMAT:
            writer.write("the row's format byte is 0")
        elif self._tag == DecodeError.NEWER:
            writer.write("the row was written by a later build")
        elif self._tag == DecodeError.TRUNCATED:
            writer.write("the row ends inside a field")
        elif self._tag == DecodeError.DUPLICATE_TAG:
            writer.write("field ", self._field, " appears twice")
        elif self._tag == DecodeError.MISSING:
            writer.write("field ", self._field, " is missing")
        elif self._tag == DecodeError.BAD_LENGTH:
            writer.write("field ", self._field, " has the wrong length")
        elif self._tag == DecodeError.NOT_UTF8:
            writer.write("field ", self._field, " is not UTF-8")
        elif self._tag == DecodeError.WRONG_KEY:
            writer.write("the row names another job than its key")
        else:
            writer.write(
                "field ", self._field, " holds a value that is not valid"
            )

    def debug(self) -> String:
        """The Rust `Debug` text of the variant: `Truncated`, `Missing { tag:
        7 }`."""
        var name: String
        if self._tag == DecodeError.EMPTY:
            name = "Empty"
        elif self._tag == DecodeError.BAD_FORMAT:
            name = "BadFormat"
        elif self._tag == DecodeError.NEWER:
            name = "Newer"
        elif self._tag == DecodeError.TRUNCATED:
            name = "Truncated"
        elif self._tag == DecodeError.DUPLICATE_TAG:
            name = "DuplicateTag"
        elif self._tag == DecodeError.MISSING:
            name = "Missing"
        elif self._tag == DecodeError.BAD_LENGTH:
            name = "BadLength"
        elif self._tag == DecodeError.NOT_UTF8:
            name = "NotUtf8"
        elif self._tag == DecodeError.WRONG_KEY:
            name = "WrongKey"
        else:
            name = "BadValue"
        if self.has_tag():
            return String(name, " { tag: ", self._field, " }")
        return name
