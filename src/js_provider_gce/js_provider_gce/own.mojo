# =============================================================================
# own.mojo: telling the instances this scheduler launched from every other
# instance of the project. Two markers carry the claim: labels and a name
# prefix. An instance is ours, and may be deleted, only when both are whole.
# An instance with some of the marks (a renamed one, one whose labels were
# replaced) is a suspect: it still bills, so it counts like ours, and nothing
# touches it.
#
# The port of `own.rs` of the Rust crate js-provider-gce. The acquire's own
# labels are given as `Label` values (the Rust code takes key and value
# pairs).
# =============================================================================

from js_elastic import AcquireId, Claim, HostName, SchedulerId
from js_types._debug import debug_quoted

from .launch import (
    ACQUIRE_LABEL,
    LABEL_PREFIX,
    SCHEDULER_LABEL,
    Instance,
    Label,
    id_of_label,
    is_label_key,
    is_label_value,
    label_value,
)

# The most labels the cloud takes on one resource.
comptime MAX_LABELS: Int = 64


struct LabelError(Copyable, Movable, Equatable, Writable):
    """Why one of an acquire's labels cannot become a label of the instance. A
    label is refused, never rewritten into something else: two labels must not
    end as one. `kind` is one of the constants below; `text` is the key the
    refusal is about."""

    # The kind of refusal.
    var kind: Int
    # The key the refusal names.
    var text: String
    # The number of labels (`TOO_MANY`).
    var count: Int

    # The key is not lower-case letters, digits, `_` and `-` starting with a
    # letter, or the label it makes would be longer than 63 characters.
    comptime KEY: Int = 0
    # Two labels have the same key.
    comptime TWICE: Int = 1
    # The value is longer than 63 characters or holds a character other than
    # lower-case letters, digits, `_` and `-`.
    comptime VALUE: Int = 2
    # The instance would carry more labels than the cloud allows.
    comptime TOO_MANY: Int = 3

    def __init__(out self, kind: Int, var text: String, count: Int):
        self.kind = kind
        self.text = text^
        self.count = count

    @staticmethod
    def Key(var key: String) -> Self:
        """The key `key` is not a label key."""
        return Self(Self.KEY, key^, 0)

    @staticmethod
    def Twice(var key: String) -> Self:
        """The key `key` is given twice."""
        return Self(Self.TWICE, key^, 0)

    @staticmethod
    def Value(var key: String) -> Self:
        """The value of the label `key` is not a label value."""
        return Self(Self.VALUE, key^, 0)

    @staticmethod
    def TooMany(count: Int) -> Self:
        """The instance would carry `count` labels."""
        return Self(Self.TOO_MANY, String(), count)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.count == other.count

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal in its words, naming the key."""
        if self.kind == Self.KEY:
            writer.write(
                "label key ",
                debug_quoted(self.text),
                " must be lower case letters, digits, '_' and '-', starting with a letter, "
                "and at most 63 characters as a label",
            )
        elif self.kind == Self.TWICE:
            writer.write("label key ", debug_quoted(self.text), " is given twice")
        elif self.kind == Self.VALUE:
            writer.write(
                "the value of label ",
                debug_quoted(self.text),
                " must be at most 63 lower case letters, digits, '_' and '-'",
            )
        else:
            writer.write(self.count, " labels are more than the ", MAX_LABELS, " allowed")


struct Owner(Copyable, Movable):
    """How this scheduler marks what it launches and recognises it again."""

    var _scheduler: String
    var _prefix: String

    def __init__(out self, var scheduler: String, var prefix: String):
        self._scheduler = scheduler^
        self._prefix = prefix^

    @staticmethod
    def new(scheduler: SchedulerId) -> Self:
        """The marks of `scheduler`."""
        return Self(label_value(scheduler.as_str()), HostName.prefix(scheduler))

    def scheduler_label(self) -> Label:
        """The label of the scheduler on everything this scheduler launches."""
        return Label(key=SCHEDULER_LABEL, value=self._scheduler)

    @staticmethod
    def acquire_label(acquire: AcquireId) -> Label:
        """The label that marks what was launched for `acquire`."""
        return Label(key=ACQUIRE_LABEL, value=label_value(acquire.as_str()))

    def owns_name(self, name: String) -> Bool:
        """Whether `name` carries this scheduler's prefix, so that an instance
        launched under it is recognised as ours afterwards."""
        return name.startswith(self._prefix)

    def labels(self, acquire: AcquireId, labels: List[Label]) raises LabelError -> List[Label]:
        """The labels of the instance launched for `acquire`: the scheduler
        and the acquire, then one per label of the acquire (`js-label-` and
        its key). Raises `LabelError` for a label that cannot be one."""
        var made = List[Label]()
        made.append(self.scheduler_label())
        made.append(Self.acquire_label(acquire))
        for i in range(len(labels)):
            var full = String(LABEL_PREFIX, labels[i].key)
            if labels[i].key.byte_length() == 0 or not is_label_key(full):
                raise LabelError.Key(labels[i].key)
            for j in range(len(made)):
                if made[j].key == full:
                    raise LabelError.Twice(labels[i].key)
            if not is_label_value(labels[i].value):
                raise LabelError.Value(labels[i].key)
            made.append(Label(key=full, value=labels[i].value))
        if len(made) > MAX_LABELS:
            raise LabelError.TooMany(len(made))
        return made^

    def claim(self, instance: Instance) -> Claim:
        """What the markers of `instance` say."""
        var scheduler = instance.label(SCHEDULER_LABEL)
        var acquire = instance.label(ACQUIRE_LABEL)
        var labelled = Bool(scheduler) and scheduler.value() == self._scheduler
        var named = self.owns_name(instance.name)
        # An acquire label with no scheduler label looks like ours: someone
        # removed half.
        var orphaned = Bool(acquire) and not scheduler
        if labelled and Bool(acquire) and named:
            return Claim.Ours
        if labelled or named or orphaned:
            return Claim.Suspect
        return Claim.Foreign

    @staticmethod
    def acquire_of(instance: Instance) -> Optional[String]:
        """The acquire id in the labels of `instance`, when its acquire label
        holds it as it is (a long or upper-case id is held as a hash, which
        does not give it back)."""
        var label = instance.label(ACQUIRE_LABEL)
        if not label:
            return Optional[String]()
        return id_of_label(label.value())
