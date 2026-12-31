# =============================================================================
# test_own.mojo: the ownership marks: which instances of an account are this
# scheduler's, and the tags a launch carries.
#
# The port of the five unit tests of crates/js-provider-ec2/src/own.rs and of
# a_label_refusal_says_what_the_rule_is (crates/js-provider-ec2/tests/offline/
# own.rs). The claim of an instance is read through the Owner here; the Rust
# tests of the provider read it through a release.
#
# The API these tests assume (js_provider_ec2/own.mojo):
#   MAX_KEY = 128, MAX_VALUE = 256, MAX_TAGS = 50: comptime Int constants.
#   LabelError static constructors Key(text), Twice(text), Value(text),
#     TooMany(count: Int); Equatable and Writable (the Rust thiserror text).
#   Owner.new(scheduler: SchedulerId); owns_name(self, name: HostName) -> Bool;
#     tags(self, acquire: AcquireId, name: HostName, labels: List[Tag]) raises
#     LabelError -> List[Tag] (a label is a Tag of key and value);
#     claim(self, instance: Instance) -> js_elastic.Claim;
#     Owner.acquire_of(instance) -> Optional[String] (a static method).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, Claim, HostName, SchedulerId

from js_provider_ec2.launch import (
    ACQUIRE_TAG,
    LABEL_PREFIX,
    NAME_TAG,
    SCHEDULER_TAG,
    ImageId,
    Instance,
    InstanceId,
    InstanceState,
    Tag,
)
from js_provider_ec2.model import InstanceType, Zone
from js_provider_ec2.own import MAX_KEY, MAX_TAGS, MAX_VALUE, LabelError, Owner


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _owner() raises -> Owner:
    return Owner.new(SchedulerId.new("one"))


def _acquire() raises -> AcquireId:
    return AcquireId.new("a")


def _name_of(scheduler: String) raises -> HostName:
    return HostName.derive(SchedulerId.new(scheduler), _acquire())


def _label(key: String, value: String) -> List[Tag]:
    var out = List[Tag]()
    out.append(Tag(key, value))
    return out^


def _instance(tags: List[Tag]) raises -> Instance:
    return Instance(
        id=InstanceId.new("i-0123456789abcdef0").value(),
        state=InstanceState.Running,
        tags=tags.copy(),
        instance_type=InstanceType("m7.large"),
        zone=Zone("zone-a1"),
        image=ImageId.new("ami-0123456789abcdef0").value(),
    )


def _try_tags(owner: Owner, acquire: AcquireId, name: HostName, labels: List[Tag]) -> Optional[LabelError]:
    try:
        _ = owner.tags(acquire, name, labels)
    except e:
        return Optional[LabelError](e^)
    return Optional[LabelError]()


def _refused(labels: List[Tag]) raises -> Optional[LabelError]:
    return _try_tags(_owner(), _acquire(), _name_of("one"), labels)


def test_a_name_is_owned_by_the_scheduler_that_derived_it() raises:
    """A host name is owned when it carries this scheduler's prefix and not
    when another scheduler derived it."""
    var one = _owner()
    assert_true(one.owns_name(_name_of("one")))
    assert_false(one.owns_name(_name_of("two")))
    assert_false(one.owns_name(HostName.derive(SchedulerId.new("two"), AcquireId.new("b"))))


def test_tags_carry_the_scheduler_the_acquire_the_name_and_the_labels() raises:
    """The tags of an instance are the scheduler, the acquire and the name,
    then a `js-label:` tag per label in order, with a label key at its longest,
    a value at its longest, and an empty value accepted."""
    var one = _owner()
    var name = _name_of("one")
    var labels = List[Tag]()
    labels.append(Tag("pool", "gpu"))
    labels.append(Tag("b2-c", ""))
    var tags = one.tags(_acquire(), name, labels)
    assert_equal(len(tags), 5)
    assert_equal(tags[0].key, "js-scheduler")
    assert_equal(tags[0].value, "one")
    assert_equal(tags[1].key, "js-acquire-id")
    assert_equal(tags[1].value, "a")
    assert_equal(tags[2].key, "Name")
    assert_equal(tags[2].value, name.as_str())
    assert_equal(tags[3].key, "js-label:pool")
    assert_equal(tags[3].value, "gpu")
    assert_equal(tags[4].key, "js-label:b2-c")
    assert_equal(tags[4].value, "")
    var longest_key = _rep("k", MAX_KEY - LABEL_PREFIX.byte_length())
    var longest_value = _rep("v ~", 85) + "v"
    assert_equal(longest_value.byte_length(), MAX_VALUE)
    var at_the_edge = one.tags(_acquire(), name, _label(longest_key, longest_value))
    assert_equal(len(at_the_edge), 4)
    assert_equal(at_the_edge[3].key.byte_length(), MAX_KEY)
    assert_equal(len(one.tags(_acquire(), name, List[Tag]())), 3)


def test_a_label_that_cannot_be_a_tag_is_refused_by_name() raises:
    """A label is refused, naming its key, when the key is empty, starts with
    a digit, has a capital, a dot or an underscore, or makes a tag past 128
    characters; when the value is past 256 characters or holds a control or
    non-ASCII character; and when a key is given twice."""
    var too_long = _rep("k", MAX_KEY - LABEL_PREFIX.byte_length() + 1)
    var keys: List[String] = ["", "1a", "A", "a.b", "a_b", too_long]
    for key in keys:
        var refused = _refused(_label(key, "v"))
        assert_true(Bool(refused), key)
        assert_true(refused.value() == LabelError.Key(key), key)
    var long_value = _rep("v", MAX_VALUE + 1)
    var values: List[String] = [long_value, "tab\there", "café"]
    for value in values:
        var refused = _refused(_label("k", value))
        assert_true(Bool(refused), value)
        assert_true(refused.value() == LabelError.Value("k"), value)
    var twice = List[Tag]()
    twice.append(Tag("k", "1"))
    twice.append(Tag("k", "2"))
    var refused = _refused(twice)
    assert_true(refused.value() == LabelError.Twice("k"))


def test_more_than_fifty_tags_are_refused() raises:
    """50 tags are accepted (the three of ours and 47 labels) and 51 are
    refused with the count."""
    assert_equal(MAX_TAGS, 50)
    var one = _owner()
    var name = _name_of("one")
    var forty_seven = List[Tag]()
    for n in range(47):
        forty_seven.append(Tag("k" + String(n), "v"))
    assert_equal(len(one.tags(_acquire(), name, forty_seven)), 50)
    var forty_eight = forty_seven.copy()
    forty_eight.append(Tag("k47", "v"))
    var refused = _refused(forty_eight)
    assert_true(Bool(refused))
    assert_true(refused.value() == LabelError.TooMany(51))
    assert_equal(String(refused.value()), "51 tags are more than the 50 allowed")


def _tags(a: String, b: String, c: String) -> List[Tag]:
    """The marks of an instance: `a` of the scheduler tag, `b` of the acquire
    tag, `c` of the name; an empty text leaves that mark out."""
    var out = List[Tag]()
    if a != "":
        out.append(Tag(SCHEDULER_TAG, a))
    if b != "":
        out.append(Tag(ACQUIRE_TAG, b))
    if c != "":
        out.append(Tag(NAME_TAG, c))
    return out^


def test_the_claim_depends_on_which_marks_are_whole() raises:
    """The claim of every combination of the marks: all three whole is ours;
    the scheduler tag alone, the name alone, the scheduler tag with the name
    and no acquire, and an acquire tag with no scheduler tag are suspects;
    another scheduler's marks, an acquire tag under another scheduler's tag,
    another scheduler's name alone, and no marks are foreign. It catches a
    claim that calls a half-marked instance foreign, which a cap would then
    not count."""
    var one = _owner()
    var mine = _name_of("one").as_str()
    var theirs = _name_of("two").as_str()
    assert_true(one.claim(_instance(_tags("one", "a", mine))) == Claim.Ours, "all three")
    assert_true(one.claim(_instance(_tags("one", "a", ""))) == Claim.Suspect, "no name")
    assert_true(one.claim(_instance(_tags("one", "", mine))) == Claim.Suspect, "no acquire")
    assert_true(one.claim(_instance(_tags("one", "", ""))) == Claim.Suspect, "scheduler tag only")
    assert_true(one.claim(_instance(_tags("", "", mine))) == Claim.Suspect, "name only")
    assert_true(one.claim(_instance(_tags("", "a", ""))) == Claim.Suspect, "acquire tag only")
    assert_true(one.claim(_instance(_tags("two", "a", theirs))) == Claim.Foreign, "all three of another")
    assert_true(one.claim(_instance(_tags("two", "a", ""))) == Claim.Foreign, "another's tags")
    assert_true(one.claim(_instance(_tags("", "", theirs))) == Claim.Foreign, "another's name")
    assert_true(one.claim(_instance(List[Tag]())) == Claim.Foreign, "no marks")


def test_a_tag_of_another_scheduler_with_our_name_is_a_suspect_only_by_name() raises:
    """Another scheduler's scheduler tag with this scheduler's name and
    acquire tag is a suspect (the name is ours), and the same tag with another
    scheduler's name is foreign."""
    var one = _owner()
    var mine = _name_of("one").as_str()
    var theirs = _name_of("two").as_str()
    assert_true(one.claim(_instance(_tags("two", "a", mine))) == Claim.Suspect)
    assert_true(one.claim(_instance(_tags("two", "a", theirs))) == Claim.Foreign)


def test_the_acquire_is_read_from_its_tag() raises:
    """The acquire id is read from the acquire tag as written, and an instance
    with no such tag has none."""
    assert_equal(Owner.acquire_of(_instance(_label(ACQUIRE_TAG, "first-1"))).value(), "first-1")
    assert_false(Bool(Owner.acquire_of(_instance(List[Tag]()))))
    assert_false(Bool(Owner.acquire_of(_instance(_label(SCHEDULER_TAG, "one")))))


def test_a_label_refusal_says_what_the_rule_is() raises:
    """Each refusal of a label names the key, or the count, and says what the
    rule is, so an operator can fix the label."""
    assert_equal(
        String(LabelError.Key("A")),
        "label key \"A\" must be lower case letters, digits and '-', starting with a letter, and at most 128 characters as a tag",
    )
    assert_equal(String(LabelError.Twice("a")), 'label key "a" is given twice')
    assert_equal(
        String(LabelError.Value("a")),
        'the value of label "a" must be at most 256 printable ASCII characters',
    )
    assert_equal(String(LabelError.TooMany(51)), "51 tags are more than the 50 allowed")
    assert_true(LabelError.Key("a") != LabelError.Twice("a"))
    assert_true(LabelError.TooMany(51) != LabelError.TooMany(52))


def main() raises:
    test_a_name_is_owned_by_the_scheduler_that_derived_it()
    test_tags_carry_the_scheduler_the_acquire_the_name_and_the_labels()
    test_a_label_that_cannot_be_a_tag_is_refused_by_name()
    test_more_than_fifty_tags_are_refused()
    test_the_claim_depends_on_which_marks_are_whole()
    test_a_tag_of_another_scheduler_with_our_name_is_a_suspect_only_by_name()
    test_the_acquire_is_read_from_its_tag()
    test_a_label_refusal_says_what_the_rule_is()
    print("test_own: PASS")
