# =============================================================================
# own.mojo: telling the instances this scheduler launched from every other
# instance of the account. Two markers carry the claim: tags and a name prefix.
# An instance is ours, and may be terminated, only when both are whole. An
# instance with some of the marks (a renamed one, one whose tags were
# replaced) is a suspect: it still bills, so it counts like ours, and nothing
# touches it.
#
# The port of `own.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from js_elastic import AcquireId, Claim, HostName, SchedulerId
from js_types._debug import debug_quoted

from .launch import ACQUIRE_TAG, LABEL_PREFIX, NAME_TAG, SCHEDULER_TAG, Instance, Tag

# The most characters a tag key may have, the prefix included.
comptime MAX_KEY: Int = 128

# The most characters a tag value may have.
comptime MAX_VALUE: Int = 256

# The most tags an instance may carry.
comptime MAX_TAGS: Int = 50


struct LabelError(Copyable, Movable, Equatable, Writable):
    """Why a label cannot be a tag. Each names the key, or the count, and says
    what the rule is, so an operator can fix the label. `kind` is one of
    `KEY`, `TWICE`, `VALUE` and `TOO_MANY`."""

    # Which refusal.
    var kind: Int
    # The label's key (`KEY`, `TWICE`, `VALUE`).
    var text: String
    # The number of tags (`TOO_MANY`).
    var count: Int

    # The key is not a key a tag can have.
    comptime KEY: Int = 0
    # The key is given twice.
    comptime TWICE: Int = 1
    # The value is not a value a tag can have.
    comptime VALUE: Int = 2
    # More tags than an instance may carry.
    comptime TOO_MANY: Int = 3

    def __init__(out self, kind: Int, var text: String, count: Int):
        self.kind = kind
        self.text = text^
        self.count = count

    @staticmethod
    def Key(text: String) -> Self:
        """The label key `text` is not a key a tag can have."""
        return Self(Self.KEY, text, 0)

    @staticmethod
    def Twice(text: String) -> Self:
        """The label key `text` is given twice."""
        return Self(Self.TWICE, text, 0)

    @staticmethod
    def Value(text: String) -> Self:
        """The value of the label `text` is not a value a tag can have."""
        return Self(Self.VALUE, text, 0)

    @staticmethod
    def TooMany(count: Int) -> Self:
        """`count` tags are more than an instance may carry."""
        return Self(Self.TOO_MANY, String(), count)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.TOO_MANY:
            return self.count == other.count
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the rule the label broke."""
        if self.kind == Self.KEY:
            writer.write(
                "label key ",
                debug_quoted(self.text),
                " must be lower case letters, digits and '-', starting with a letter, and at most 128 characters as a tag",
            )
        elif self.kind == Self.TWICE:
            writer.write("label key ", debug_quoted(self.text), " is given twice")
        elif self.kind == Self.VALUE:
            writer.write(
                "the value of label ",
                debug_quoted(self.text),
                " must be at most 256 printable ASCII characters",
            )
        else:
            writer.write(self.count, " tags are more than the ", MAX_TAGS, " allowed")


def _is_key(key: String) -> Bool:
    """Whether `key` is lower case letters, digits and `-`, and starts with a
    letter."""
    var bytes = key.as_bytes()
    if len(bytes) == 0 or bytes[0] < 0x61 or bytes[0] > 0x7A:
        return False
    for b in bytes:
        if not ((b >= 0x61 and b <= 0x7A) or (b >= 0x30 and b <= 0x39) or b == 0x2D):
            return False
    return True


def _is_value(value: String) -> Bool:
    """Whether `value` is at most 256 printable ASCII characters (the space
    included)."""
    var bytes = value.as_bytes()
    if len(bytes) > MAX_VALUE:
        return False
    for b in bytes:
        if b < 0x20 or b > 0x7E:
            return False
    return True


struct Owner(Copyable, Movable):
    """How this scheduler recognises what it launched."""

    # The scheduler.
    var scheduler: SchedulerId
    # The prefix every host name of the scheduler starts with.
    var prefix: String

    def __init__(out self, var scheduler: SchedulerId, var prefix: String):
        self.scheduler = scheduler^
        self.prefix = prefix^

    @staticmethod
    def new(scheduler: SchedulerId) -> Owner:
        """The owner for `scheduler`: its prefix is the one its host names
        carry."""
        return Owner(scheduler.copy(), HostName.prefix(scheduler))

    def owns_name(self, name: HostName) -> Bool:
        """Whether `name` carries this scheduler's prefix."""
        return name.as_str().startswith(self.prefix)

    def tags(self, acquire: AcquireId, name: HostName, labels: List[Tag]) raises LabelError -> List[Tag]:
        """The tags of a launch: the scheduler, the acquire and the name, then
        a `js-label:` tag per label in order. Raises the `LabelError` of the
        first label that cannot be a tag, or of more tags than the cloud
        allows."""
        var tags = List[Tag]()
        tags.append(Tag(String(SCHEDULER_TAG), self.scheduler.as_str()))
        tags.append(Tag(String(ACQUIRE_TAG), acquire.as_str()))
        tags.append(Tag(String(NAME_TAG), name.as_str()))
        for label in labels:
            var made = String(LABEL_PREFIX) + label.key
            if not _is_key(label.key) or made.byte_length() > MAX_KEY:
                raise LabelError.Key(label.key)
            for have in tags:
                if have.key == made:
                    raise LabelError.Twice(label.key)
            if not _is_value(label.value):
                raise LabelError.Value(label.key)
            tags.append(Tag(made, label.value))
        if len(tags) > MAX_TAGS:
            raise LabelError.TooMany(len(tags))
        return tags^

    def claim(self, instance: Instance) -> Claim:
        """What the marks of `instance` say: `Ours` when it carries this
        scheduler's tag, an acquire tag and the name prefix; `Suspect` when it
        carries some of them (an acquire tag with no scheduler tag counts:
        someone removed half); `Foreign` when none."""
        var scheduler = instance.tag(String(SCHEDULER_TAG))
        var acquire = instance.tag(String(ACQUIRE_TAG))
        var name = instance.tag(String(NAME_TAG))
        var tagged = Bool(scheduler) and scheduler.value() == self.scheduler.as_str()
        var named = Bool(name) and name.value().startswith(self.prefix)
        var orphaned = Bool(acquire) and not scheduler
        if tagged and Bool(acquire) and named:
            return Claim.Ours
        if tagged or named or orphaned:
            return Claim.Suspect
        return Claim.Foreign

    @staticmethod
    def acquire_of(instance: Instance) -> Optional[String]:
        """The acquire id in the tags of `instance`, as written."""
        return instance.tag(String(ACQUIRE_TAG))
