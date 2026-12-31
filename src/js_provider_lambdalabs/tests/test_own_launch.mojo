# =============================================================================
# test_own_launch.mojo: the marks a launch carries: the tags made from the
# scheduler, the acquire, the pool and the labels, and the name prefix.
#
# The port of the owner-level parts of crates/js-provider-lambdalabs/tests/
# offline/own.rs: a_launch_is_tagged_with_scheduler_acquire_and_pool_and_one_
# tag_per_label, labels_that_could_collide_or_overflow_are_refused_not_
# rewritten and the_number_of_tags_is_capped, which the Rust tests run through
# a provider's acquire, here through `Owner.tags` (the provider's own use of
# them is in test_acquire_gates.mojo), and the name check
# (`Owner.owns_name`). The ownership claim tests of the same Rust file are the
# ported test_own.mojo, which stays as it is. A `LabelError` has the kinds
# `KEY`, `RESERVED`, `TWICE`, `VALUE` and `TOO_MANY`; `text` holds the key or
# label it is about and `count` the number of tags (`TOO_MANY`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostName, SchedulerId

from js_provider_lambdalabs import ACQUIRE_TAG, POOL_TAG, SCHEDULER_TAG, Owner, Tag
from js_provider_lambdalabs.own import MAX_TAGS, LabelError

comptime _SCHEDULER = "sched-one"


def _owner() raises -> Owner:
    return Owner.new(SchedulerId.new(_SCHEDULER))


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _two(k1: String, v1: String, k2: String, v2: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append((k1, v1))
    out.append((k2, v2))
    return out^


def _one(key: String, value: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append((key, value))
    return out^


def _refused(pool: String, labels: List[Tuple[String, String]]) raises -> LabelError:
    """The error `Owner.tags` raises; fails when the tags are made."""
    var owner = _owner()
    var acquire = AcquireId.new("acq-1")
    try:
        _ = owner.tags(acquire, pool, labels)
    except e:
        return e^
    raise Error("the tags were made")


def _made(pool: String, labels: List[Tuple[String, String]]) raises -> List[Tag]:
    return _owner().tags(AcquireId.new("acq-1"), pool, labels)


def test_a_launch_is_tagged_with_scheduler_acquire_and_pool_and_one_tag_per_label() raises:
    """The tags are the scheduler, the acquire and the pool, in that order,
    then one `jobscheduler:<key>` tag per label, in the order given."""
    var tags = _made("pool-a", _two("team", "blue", "tier-2", "x"))
    var expected = List[Tag]()
    expected.append(Tag(String(SCHEDULER_TAG), _SCHEDULER))
    expected.append(Tag(String(ACQUIRE_TAG), "acq-1"))
    expected.append(Tag(String(POOL_TAG), "pool-a"))
    expected.append(Tag("jobscheduler:team", "blue"))
    expected.append(Tag("jobscheduler:tier-2", "x"))
    assert_equal(len(tags), 5)
    for i in range(5):
        assert_true(tags[i] == expected[i], String(i))
    assert_equal(len(_made("p", List[Tuple[String, String]]())), 3)


def test_labels_that_could_collide_or_overflow_are_refused_not_rewritten() raises:
    """A key with a dot, upper case, no text, a leading digit, an underscore
    or more than 42 bytes (the tag key would pass 55) is `Key`; a reserved key
    is `Reserved`; a key twice is `Twice`; an empty value, one with a space
    and one of 129 bytes is `Value` of its label; an empty pool is `Value` of
    `pool`. The edges (a key of 42 bytes, a value of 128 bytes) are made. The
    sentences are the ones of the Rust crate, by exact text."""
    var bad_keys: List[String] = ["a.b", "A", "", "1a", "a_b", _repeat("a", 43)]
    for key in bad_keys:
        var err = _refused("p", _one(key, "x"))
        assert_equal(err.kind, LabelError.KEY, key)
        assert_true(err == LabelError.Key(key), key)
    assert_equal(len(_made("p", _one(_repeat("a", 42), "x"))), 4)
    var reserved: List[String] = ["scheduler", "acquire", "pool"]
    for key in reserved:
        var err = _refused("p", _one(key, "x"))
        assert_true(err == LabelError.Reserved(key), key)
    assert_true(_refused("p", _two("a", "x", "a", "y")) == LabelError.Twice("a"))
    assert_true(_refused("p", _one("a", "")) == LabelError.Value("a"))
    assert_true(_refused("p", _one("a", "has space")) == LabelError.Value("a"))
    assert_true(_refused("p", _one("a", _repeat("v", 129))) == LabelError.Value("a"))
    assert_equal(len(_made("p", _one("a", _repeat("v", 128)))), 4)
    assert_true(_refused("", List[Tuple[String, String]]()) == LabelError.Value("pool"))
    assert_true(_refused(_repeat("p", 129), List[Tuple[String, String]]()) == LabelError.Value("pool"))
    assert_equal(
        String(LabelError.Key("a.b")),
        "label key \"a.b\" must be lower case letters, digits and '-', starting with a letter",
    )
    assert_equal(String(LabelError.Reserved("pool")), 'label key "pool" is reserved')
    assert_equal(String(LabelError.Twice("a")), 'label key "a" is given twice')
    assert_equal(String(LabelError.Value("a")), 'the value of label "a" must be 1 to 128 printable ASCII characters')


def test_the_number_of_tags_is_capped() raises:
    """The three tags of the crate and thirteen labels are sixteen and pass;
    a fourteenth label makes seventeen and is `TooMany(17)`, whose sentence
    says 17 and the cap."""
    assert_equal(MAX_TAGS, 16)
    var labels = List[Tuple[String, String]]()
    for n in range(MAX_TAGS - 3):
        labels.append(("k" + String(n), "v"))
    assert_equal(len(_made("p", labels)), MAX_TAGS)
    labels.append(("k" + String(MAX_TAGS - 3), "v"))
    var err = _refused("p", labels)
    assert_equal(err.kind, LabelError.TOO_MANY)
    assert_equal(err.count, MAX_TAGS + 1)
    assert_true(err == LabelError.TooMany(MAX_TAGS + 1))
    assert_equal(String(LabelError.TooMany(17)), "17 tags are more than the 16 allowed")


def test_a_name_with_the_schedulers_prefix_is_owned_and_another_is_not() raises:
    """A host name derived for this scheduler carries its prefix, whatever the
    acquire; one derived for another scheduler does not."""
    var owner = _owner()
    var other = SchedulerId.new("sched-two")
    assert_true(owner.owns_name(HostName.derive(SchedulerId.new(_SCHEDULER), AcquireId.new("acq-1"))))
    assert_true(owner.owns_name(HostName.derive(SchedulerId.new(_SCHEDULER), AcquireId.new("acq-2"))))
    assert_false(owner.owns_name(HostName.derive(other, AcquireId.new("acq-1"))))


def main() raises:
    test_a_launch_is_tagged_with_scheduler_acquire_and_pool_and_one_tag_per_label()
    test_labels_that_could_collide_or_overflow_are_refused_not_rewritten()
    test_the_number_of_tags_is_capped()
    test_a_name_with_the_schedulers_prefix_is_owned_and_another_is_not()
    print("test_own_launch: PASS")
