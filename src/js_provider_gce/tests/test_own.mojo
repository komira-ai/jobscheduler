# =============================================================================
# test_own.mojo: telling the instances this scheduler launched from every
# other instance of the project.
#
# The port of the six unit tests of crates/js-provider-gce/src/own.rs. An
# instance is ours, and may be deleted, only when its scheduler label, its
# acquire label and its name prefix are all whole; with some of the marks it
# is a suspect, which still bills and so still counts. The acquire's own
# labels are given as `Label` values (the Rust code takes key and value
# pairs).
#
# Catches: a name owned by a scheduler that did not derive it, a label that is
# rewritten instead of refused, a refusal that does not name the key, a claim
# that calls a half-marked instance foreign (which the machine cap would then
# not count), and a hashed acquire label read back as an id.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, Claim, HostName, SchedulerId

from js_provider_gce.launch import (
    ACQUIRE_LABEL,
    LABEL_PREFIX,
    MAX_NAME,
    SCHEDULER_LABEL,
    Instance,
    InstanceId,
    InstanceStatus,
    Label,
    label_value,
)
from js_provider_gce.model import MachineTypeName, Zone
from js_provider_gce.own import LabelError, Owner


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _owner() raises -> Owner:
    return Owner.new(SchedulerId.new("one"))


def _acquire() raises -> AcquireId:
    return AcquireId.new("a")


def _name_of(scheduler: String) raises -> String:
    return HostName.derive(SchedulerId.new(scheduler), _acquire()).as_str()


def _instance(name: String, var labels: List[Label]) raises -> Instance:
    return Instance(
        id=InstanceId.new("1234").value().copy(),
        name=name,
        status=InstanceStatus.Running(),
        labels=labels^,
        machine_type=MachineTypeName("n2-standard-2"),
        zone=Zone.new("zone-one-a"),
    )


def _marks(scheduler: Optional[String], acquire: Optional[String]) -> List[Label]:
    var out = List[Label]()
    if scheduler:
        out.append(Label(key=SCHEDULER_LABEL, value=scheduler.value()))
    if acquire:
        out.append(Label(key=ACQUIRE_LABEL, value=acquire.value()))
    return out^


def _refusal(owner: Owner, acquire: AcquireId, var labels: List[Label]) -> Optional[LabelError]:
    try:
        _ = owner.labels(acquire, labels)
    except e:
        return Optional[LabelError](e^)
    return Optional[LabelError]()


def _one(key: String, value: String) -> List[Label]:
    var out = List[Label]()
    out.append(Label(key=key, value=value))
    return out^


def test_a_name_is_owned_by_the_scheduler_that_derived_it() raises:
    """A name is owned when it carries this scheduler's prefix and not when
    another scheduler derived it or when it is no host name at all."""
    var one = _owner()
    assert_true(one.owns_name(_name_of("one")))
    assert_false(one.owns_name(_name_of("two")))
    assert_false(one.owns_name("other"))
    assert_false(one.owns_name(""))
    assert_true(one.owns_name(HostName.prefix(SchedulerId.new("one")) + "anything"))


def test_labels_carry_the_scheduler_the_acquire_and_the_acquires_labels() raises:
    """The labels of an instance are the scheduler and the acquire, then a
    `js-label-` label per label of the acquire in order, with a key at its
    longest, a value at its longest and an empty value all accepted."""
    var one = _owner()
    var given = List[Label]()
    given.append(Label(key="pool", value="gpu"))
    given.append(Label(key="b2_c", value=""))
    var made = one.labels(_acquire(), given)
    assert_equal(len(made), 4)
    assert_equal(made[0].key, "js-scheduler")
    assert_equal(made[0].value, "one")
    assert_equal(made[1].key, "js-acquire-id")
    assert_equal(made[1].value, "a")
    assert_equal(made[2].key, "js-label-pool")
    assert_equal(made[2].value, "gpu")
    assert_equal(made[3].key, "js-label-b2_c")
    assert_equal(made[3].value, "")
    assert_true(made[0] == one.scheduler_label())
    assert_true(made[1] == Owner.acquire_label(_acquire()))
    var longest_key = _rep("k", MAX_NAME - LABEL_PREFIX.byte_length())
    var longest_value = _rep("v_-9", 15) + "v-9"
    assert_equal(longest_value.byte_length(), MAX_NAME)
    assert_false(Bool(_refusal(one, _acquire(), _one(longest_key, longest_value))))
    assert_equal(len(one.labels(_acquire(), List[Label]())), 2)


def test_a_label_that_cannot_be_a_label_is_refused_by_name() raises:
    """A label is refused, naming its key, when the key is empty, has a
    capital or a dot or a space, or makes a label past 63 characters; when the
    value is past 63 characters or holds a capital, a dot or a non-ASCII
    character; and when a key is given twice; each refusal is written in its
    words."""
    var one = _owner()
    var too_long = _rep("k", MAX_NAME - LABEL_PREFIX.byte_length() + 1)
    var keys: List[String] = ["", "A", "a.b", "a b", too_long]
    for key in keys:
        var refused = _refusal(one, _acquire(), _one(key, "v"))
        assert_true(Bool(refused), key)
        assert_true(refused.value() == LabelError.Key(key), key)
    var long_value = _rep("v", MAX_NAME + 1)
    var values: List[String] = [long_value, "Gpu", "a.b", "café"]
    for value in values:
        var refused = _refusal(one, _acquire(), _one("k", value))
        assert_true(Bool(refused), value)
        assert_true(refused.value() == LabelError.Value("k"), value)
    var twice = List[Label]()
    twice.append(Label(key="k", value="1"))
    twice.append(Label(key="k", value="2"))
    var repeated = _refusal(one, _acquire(), twice^)
    assert_true(Bool(repeated))
    assert_true(repeated.value() == LabelError.Twice("k"))
    assert_equal(
        String(LabelError.Key("A")),
        (
            "label key \"A\" must be lower case letters, digits, '_' and '-', starting with a letter, "
            "and at most 63 characters as a label"
        ),
    )
    assert_equal(String(LabelError.Twice("k")), "label key \"k\" is given twice")
    assert_equal(
        String(LabelError.Value("k")),
        "the value of label \"k\" must be at most 63 lower case letters, digits, '_' and '-'",
    )


def test_more_than_sixty_four_labels_are_refused() raises:
    """64 labels are accepted (the two of ours and 62 of the acquire's) and 65
    are refused with the count, in the words of the limit."""
    var one = _owner()
    var sixty_two = List[Label]()
    for n in range(62):
        sixty_two.append(Label(key="k" + String(n), value="v"))
    assert_equal(len(one.labels(_acquire(), sixty_two)), 64)
    var sixty_three = List[Label]()
    for n in range(63):
        sixty_three.append(Label(key="k" + String(n), value="v"))
    var refused = _refusal(one, _acquire(), sixty_three^)
    assert_true(Bool(refused))
    assert_true(refused.value() == LabelError.TooMany(65))
    assert_equal(String(refused.value()), "65 labels are more than the 64 allowed")


def _claim_is(name: String, var labels: List[Label], want: Claim) raises:
    var shown = String(want)
    assert_equal(_owner().claim(_instance(name, labels^)), want, name + " " + shown)


def test_the_claim_depends_on_which_marks_are_whole() raises:
    """Both labels and the name whole is ours; the scheduler label alone, the
    name alone, the scheduler label with the name and no acquire label, and an
    acquire label with no scheduler label are suspects; another scheduler's
    marks, an acquire label under another scheduler's label, and no marks are
    foreign."""
    var mine = _name_of("one")
    var theirs = _name_of("two")
    var one = Optional[String]("one")
    var two = Optional[String]("two")
    var a = Optional[String]("a")
    var none = Optional[String]()
    _claim_is(mine, _marks(one, a), Claim.Ours)
    _claim_is("other", _marks(one, a), Claim.Suspect)
    _claim_is(mine, _marks(one, none), Claim.Suspect)
    _claim_is("other", _marks(one, none), Claim.Suspect)
    _claim_is(mine, _marks(none, none), Claim.Suspect)
    _claim_is("other", _marks(none, a), Claim.Suspect)
    _claim_is(theirs, _marks(two, a), Claim.Foreign)
    _claim_is("other", _marks(two, a), Claim.Foreign)
    _claim_is(theirs, _marks(none, none), Claim.Foreign)
    _claim_is("other", _marks(none, none), Claim.Foreign)


def test_the_acquire_is_read_from_its_label_when_it_holds_it() raises:
    """The acquire id is read from the acquire label when the label holds it
    as it is; a hashed label and no label give none; the label of an upper
    case id is its hash."""
    var plain = _instance("n", _one(ACQUIRE_LABEL, "first-1"))
    assert_equal(Owner.acquire_of(plain).value(), "first-1")
    var hashed = label_value("Upper.Case")
    var hashed_instance = _instance("n", _one(ACQUIRE_LABEL, hashed))
    assert_false(Bool(Owner.acquire_of(hashed_instance)))
    assert_false(Bool(Owner.acquire_of(_instance("n", List[Label]()))))
    var label = Owner.acquire_label(AcquireId.new("Upper.Case"))
    assert_equal(label.key, ACQUIRE_LABEL)
    assert_equal(label.value, label_value("Upper.Case"))


def main() raises:
    test_a_name_is_owned_by_the_scheduler_that_derived_it()
    test_labels_carry_the_scheduler_the_acquire_and_the_acquires_labels()
    test_a_label_that_cannot_be_a_label_is_refused_by_name()
    test_more_than_sixty_four_labels_are_refused()
    test_the_claim_depends_on_which_marks_are_whole()
    test_the_acquire_is_read_from_its_label_when_it_holds_it()
    print("test_own: PASS")
