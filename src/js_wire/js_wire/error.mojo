# =============================================================================
# error.mojo: the one error every `validate` raises, `ValidationError`, and
# the rule a field broke, `Rule`.
#
# The port of crates/js-agent-wire/src/error.rs. A refusal never repeats the
# peer's data: the message is the field's name and the rule's fixed text, and
# `code` is the stable word a peer matches on (one of `refusal`).
# =============================================================================


@fieldwise_init
struct Rule(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Which rule a field broke. The text is fixed: it never holds a byte of
    the message."""

    var _v: UInt8

    # The field is empty.
    comptime Empty = Rule(_v=0)
    # The field is longer than its cap.
    comptime TooLong = Rule(_v=1)
    # A list or map holds more entries than its cap.
    comptime TooMany = Rule(_v=2)
    # The field holds a character its alphabet does not allow.
    comptime BadChars = Rule(_v=3)
    # A number is outside its range.
    comptime OutOfRange = Rule(_v=4)
    # An entry repeats another entry of the same list.
    comptime Duplicate = Rule(_v=5)
    # The field contradicts another field of the same message.
    comptime Inconsistent = Rule(_v=6)
    # A label key uses the prefix only the scheduler may write.
    comptime Reserved = Rule(_v=7)
    # A path leaves the root it is relative to.
    comptime Escapes = Rule(_v=8)
    # An image reference is not pinned by a `sha256:` digest of 64 lower case
    # hex digits.
    comptime NotPinned = Rule(_v=9)
    # The field is only meaningful in a native job, and this job has no
    # native body.
    comptime NeedsNative = Rule(_v=10)
    # A mount target names a place of the job's file system the runtime keeps
    # for itself (`js_types.path.RUNTIME_PLACES`), or one below it.
    comptime RuntimePlace = Rule(_v=11)
    # The peer speaks no protocol version this side speaks.
    comptime UnsupportedProtocol = Rule(_v=12)

    def text(self) -> StaticString:
        """The rule's fixed text, as the Rust `Rule` displays it."""
        if self._v == 0:
            return "must not be empty"
        elif self._v == 1:
            return "is longer than the cap"
        elif self._v == 2:
            return "holds more entries than the cap"
        elif self._v == 3:
            return "holds a character that is not allowed"
        elif self._v == 4:
            return "is outside its range"
        elif self._v == 5:
            return "repeats an entry"
        elif self._v == 6:
            return "contradicts another field"
        elif self._v == 7:
            return "uses the reserved label prefix"
        elif self._v == 8:
            return "leaves its root"
        elif self._v == 9:
            return "must be pinned by a sha256 digest"
        elif self._v == 10:
            return "needs a native job"
        elif self._v == 11:
            return "names a place the runtime keeps for itself"
        return "names no protocol version this side speaks"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the rule's fixed text."""
        writer.write(self.text())


@fieldwise_init
struct ValidationError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a message is refused: the field, the rule it broke and the refusal
    code for the wire.

    It writes `<field> <rule>`, a fixed text built from the field's name and
    the rule, never from the peer's data, so a log line or a reply built from
    it stays small however large the offending value was. `code` is the
    stable output a peer matches on."""

    # The name of the field that was refused, such as `labels` or
    # `mounts.rel`.
    var field: StaticString
    # The rule the field broke.
    var rule: Rule
    # The refusal code that goes on the wire for this error; one of `refusal`.
    var code: StaticString

    def __eq__(self, other: Self) -> Bool:
        return self.field == other.field and self.rule == other.rule and self.code == other.code

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<field> <rule>`."""
        writer.write(self.field, " ", self.rule)
