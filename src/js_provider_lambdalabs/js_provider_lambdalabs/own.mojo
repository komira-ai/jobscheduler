# =============================================================================
# own.mojo: telling the instances this scheduler launched from every other
# instance of the account. Two markers carry the claim: tags and a name prefix.
# An instance is ours, and may be terminated, only when both are whole. An
# instance with some of the marks (a renamed one, one whose tags were replaced)
# is a suspect: it still bills, so it counts like ours, and nothing touches it.
#
# The port of `own.rs` of the Rust crate js-provider-lambdalabs, and of
# `held_of` of its `provider.rs`.
# =============================================================================

from js_elastic import AcquireId, Claim, Held, HostName, SchedulerId
from js_types._debug import debug_quoted

from .model import Instance, Tag

comptime SCHEDULER_TAG: StaticString = "jobscheduler:scheduler"
"""The tag that holds the id of the scheduler that launched the instance."""

comptime ACQUIRE_TAG: StaticString = "jobscheduler:acquire"
"""The tag that holds the id of the acquire the instance was launched for."""

comptime POOL_TAG: StaticString = "jobscheduler:pool"
"""The tag that holds the name of the pool."""

comptime _LABEL_PREFIX: StaticString = "jobscheduler:"
# The longest tag key Lambda takes.
comptime _MAX_KEY: Int = 55
# The longest tag value Lambda takes.
comptime _MAX_VALUE: Int = 128

comptime MAX_TAGS: Int = 16
"""The most tags one instance gets. Lambda documents no count; the launch of
an instance with too many would fail, so the crate stops short of finding
out."""


struct LabelError(Copyable, Movable, Equatable, Writable):
    """Why a label or the pool name cannot become a tag. A label is refused,
    never rewritten into something else: two labels must not end as one tag.
    `kind` is one of `KEY`, `RESERVED`, `TWICE`, `VALUE` and `TOO_MANY`; `text`
    holds the key (or label, or `pool`) it is about and `count` the number of
    tags (`TOO_MANY`). Written as the sentence of the kind."""

    # The kind of refusal.
    var kind: Int
    # The key or label the refusal is about.
    var text: String
    # The number of tags the instance would carry (`TOO_MANY`).
    var count: Int

    # The key is not lower case letters, digits and `-` starting with a letter,
    # or the tag it makes would be too long.
    comptime KEY: Int = 0
    # The key is one the crate sets itself.
    comptime RESERVED: Int = 1
    # Two labels have the same key.
    comptime TWICE: Int = 2
    # The value is empty, longer than 128 characters or not printable ASCII.
    comptime VALUE: Int = 3
    # The instance would carry more than the most tags the crate sets.
    comptime TOO_MANY: Int = 4

    def __init__(out self, kind: Int, var text: String, count: Int):
        self.kind = kind
        self.text = text^
        self.count = count

    @staticmethod
    def Key(var key: String) -> Self:
        """The key `key` is not a label key."""
        return Self(Self.KEY, key^, 0)

    @staticmethod
    def Reserved(var key: String) -> Self:
        """The key `key` is one the crate sets itself."""
        return Self(Self.RESERVED, key^, 0)

    @staticmethod
    def Twice(var key: String) -> Self:
        """The key `key` is given twice."""
        return Self(Self.TWICE, key^, 0)

    @staticmethod
    def Value(var label: String) -> Self:
        """The value of `label` is not 1 to 128 printable ASCII characters."""
        return Self(Self.VALUE, label^, 0)

    @staticmethod
    def TooMany(count: Int) -> Self:
        """The instance would carry `count` tags."""
        return Self(Self.TOO_MANY, String(), count)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.count == other.count

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the kind."""
        if self.kind == Self.KEY:
            writer.write(
                "label key ", debug_quoted(self.text), " must be lower case letters, digits and '-', starting with a letter"
            )
        elif self.kind == Self.RESERVED:
            writer.write("label key ", debug_quoted(self.text), " is reserved")
        elif self.kind == Self.TWICE:
            writer.write("label key ", debug_quoted(self.text), " is given twice")
        elif self.kind == Self.VALUE:
            writer.write("the value of label ", debug_quoted(self.text), " must be 1 to 128 printable ASCII characters")
        else:
            writer.write(self.count, " tags are more than the ", MAX_TAGS, " allowed")


def _value_ok(text: String) -> Bool:
    """Whether `text` is 1 to 128 printable ASCII characters."""
    var n = text.byte_length()
    if n < 1 or n > _MAX_VALUE:
        return False
    for b in text.as_bytes():
        if b < 0x21 or b > 0x7E:
            return False
    return True


def _label_key_ok(key: String) -> Bool:
    """Whether `key` is lower case letters, digits and `-`, starting with a
    letter."""
    var first = True
    for b in key.as_bytes():
        var lower = b >= 0x61 and b <= 0x7A
        if first and not lower:
            return False
        first = False
        if not (lower or (b >= 0x30 and b <= 0x39) or b == 0x2D):
            return False
    return not first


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
        """Whether `name` carries this scheduler's prefix, so that an instance
        launched under it is recognised as ours afterwards."""
        return name.as_str().startswith(self.prefix)

    def tags(
        self, acquire: AcquireId, pool: String, labels: List[Tuple[String, String]]
    ) raises LabelError -> List[Tag]:
        """The tags of the instance launched for `acquire` in `pool`, with one
        more per label. Raises `LabelError` for a pool or label that cannot
        become a tag."""
        if not _value_ok(pool):
            raise LabelError.Value("pool")
        var tags = List[Tag]()
        tags.append(Tag(String(SCHEDULER_TAG), self.scheduler.as_str()))
        tags.append(Tag(String(ACQUIRE_TAG), acquire.as_str()))
        tags.append(Tag(String(POOL_TAG), pool))
        for label in labels:
            var key = label[0]
            var made = String(_LABEL_PREFIX) + key
            if not _label_key_ok(key) or made.byte_length() > _MAX_KEY:
                raise LabelError.Key(key)
            for tag in tags:
                if tag.key == made:
                    if key == "scheduler" or key == "acquire" or key == "pool":
                        raise LabelError.Reserved(key)
                    raise LabelError.Twice(key)
            if not _value_ok(label[1]):
                raise LabelError.Value(key)
            tags.append(Tag(made^, label[1]))
        if len(tags) > MAX_TAGS:
            raise LabelError.TooMany(len(tags))
        return tags^

    def claim(self, instance: Instance) -> Claim:
        """What the markers of `instance` say: `Ours` when it carries this
        scheduler's tag, an acquire tag and the name prefix; `Suspect` when it
        carries some of them (an acquire tag with no scheduler tag counts: someone
        removed half); `Foreign` when none."""
        var scheduler = Optional[String]()
        var acquire = Optional[String]()
        for tag in instance.tags:
            if tag.key == SCHEDULER_TAG and not scheduler:
                scheduler = Optional[String](tag.value)
            if tag.key == ACQUIRE_TAG and not acquire:
                acquire = Optional[String](tag.value)
        var tagged = Bool(scheduler) and scheduler.value() == self.scheduler.as_str()
        var named = Bool(instance.name) and instance.name.value().startswith(self.prefix)
        var orphaned_acquire = Bool(acquire) and not scheduler
        if tagged and Bool(acquire) and named:
            return Claim.Ours
        if tagged or named or orphaned_acquire:
            return Claim.Suspect
        return Claim.Foreign

    @staticmethod
    def acquire_of(instance: Instance) -> Optional[String]:
        """The acquire id in the tags of `instance`, as written: the value of
        the first acquire tag."""
        for tag in instance.tags:
            if tag.key == ACQUIRE_TAG:
                return Optional[String](tag.value)
        return None


def held_of(instance: Instance) -> Held:
    """The scheduler's view of an instance."""
    var acquire = Owner.acquire_of(instance)
    return Held(
        id=instance.id.host_ref(),
        acquire=acquire.value() if acquire else String(),
        name=instance.name.copy(),
        offer=instance.instance_type.copy(),
        zone=Optional[String](instance.region),
        status=instance.status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )
