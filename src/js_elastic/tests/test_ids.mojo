# =============================================================================
# test_ids.mojo: the ids and names a scheduler and a provider agree on
# (`SchedulerId`, `AcquireId`, `HostName`, `HostRef`, `Hello`).
#
# The port of the tests of crates/js-elastic/src/ids.rs, with the text of every
# id kind and its error, the order of every id, and the refusals of
# `HostName.parse`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireId,
    HostName,
    HostRef,
    Hello,
    InvalidId,
    SchedulerId,
    SignedIdentity,
)


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _scheduler_max(text: String) -> Int:
    """The bound `SchedulerId.new` names in its refusal; -1 when it takes the
    text."""
    try:
        _ = SchedulerId.new(text)
    except e:
        return e.max
    return -1


def _acquire_max(text: String) -> Int:
    """The bound `AcquireId.new` names in its refusal; -1 when it takes the
    text."""
    try:
        _ = AcquireId.new(text)
    except e:
        return e.max
    return -1


def _acquire_error_text(text: String) -> String:
    try:
        _ = AcquireId.new(text)
    except e:
        return String(e)
    return "<no refusal>"


def _scheduler_refusal(text: String) -> Optional[InvalidId]:
    try:
        _ = SchedulerId.new(text)
    except e:
        return Optional[InvalidId](e^)
    return Optional[InvalidId]()


def _acquire_refusal(text: String) -> Optional[InvalidId]:
    try:
        _ = AcquireId.new(text)
    except e:
        return Optional[InvalidId](e^)
    return Optional[InvalidId]()


def _is_name(parsed: Optional[HostName]) -> Bool:
    if parsed:
        return True
    return False


def test_ids_are_checked() raises:
    """An id is taken exactly when it is 1 to its limit of letters, digits and
    `.`, `_`, `-`, the refusal names the limit and an id reads back as given;
    catches a wrong alphabet or limit."""
    assert_equal(SchedulerId.new("sched.one_2-x").as_str(), "sched.one_2-x")
    assert_equal(_scheduler_max(_rep("s", 64)), -1)
    var bad: List[String] = [
        "",
        "has space",
        "slash/",
        "a:b",
        "é",
        _rep("s", 65),
    ]
    for text in bad:
        assert_equal(_scheduler_max(text), 64, text)
    assert_equal(_acquire_max(_rep("a", 128)), -1)
    assert_equal(_acquire_max(_rep("a", 129)), 128)
    assert_equal(
        _acquire_error_text(""),
        "an id is 1 to 128 letters, digits, '.', '_' or '-'",
    )
    var acquire = AcquireId.new("first-launch-ab12")
    assert_equal(acquire.as_str(), "first-launch-ab12")
    assert_equal(String(acquire), "first-launch-ab12")


def test_a_host_name_is_derived_from_the_scheduler_and_the_acquire() raises:
    """A host name is the scheduler's prefix and a hash of the acquire id: one
    acquire gets one name, two acquires two, two schedulers never share a
    prefix; catches a name that ignores either id."""
    var one = SchedulerId.new("one")
    var two = SchedulerId.new("two")
    var a = AcquireId.new("a")
    var b = AcquireId.new("b")
    var name = HostName.derive(one, a)
    assert_true(name == HostName.derive(one, a))
    assert_true(name != HostName.derive(one, b))
    assert_true(name != HostName.derive(two, a))
    var prefix = HostName.prefix(one)
    assert_true(name.as_str().startswith(prefix))
    assert_false(HostName.derive(two, a).as_str().startswith(prefix))
    # "js-", 12 hex digits, "-", 12 hex digits.
    assert_equal(prefix.byte_length(), 16)
    assert_equal(name.as_str().byte_length(), 28)
    assert_equal(String(name), name.as_str())


def test_a_host_name_is_the_hash_of_the_ids() raises:
    """The prefix is `js-` and the first 12 lower-case hex digits of the
    SHA-256 of the scheduler id, and the name ends with those of the acquire
    id; catches a different hash, a different cut or an upper-case digit."""
    var one = SchedulerId.new("one")
    assert_equal(HostName.prefix(one), "js-7692c3ad3540-")
    assert_equal(
        HostName.prefix(SchedulerId.new("two")), "js-3fc4ccfe7458-"
    )
    assert_equal(
        HostName.derive(one, AcquireId.new("a")).as_str(),
        "js-7692c3ad3540-ca978112ca1b",
    )
    assert_equal(
        HostName.derive(one, AcquireId.new("b")).as_str(),
        "js-7692c3ad3540-3e23e8160039",
    )


def test_only_a_derived_name_reads_back() raises:
    """A name this scheduler derives reads back as itself, and another
    scheduler's name, a short, long or upper-case or non-hex tail and no name
    at all do not; catches a parser that takes any text with the prefix."""
    var one = SchedulerId.new("one")
    var two = SchedulerId.new("two")
    var name = HostName.derive(one, AcquireId.new("a"))
    var parsed = HostName.parse(one, name.as_str())
    assert_true(_is_name(parsed))
    assert_true(parsed.value() == name)
    assert_false(_is_name(HostName.parse(two, name.as_str())))
    var prefix = HostName.prefix(one)
    var tails: List[String] = [
        "",
        "abc",
        "0123456789abc",
        "0123456789AB",
        "0123456789xy",
        "0123456789ab",
    ]
    var wanted: List[Bool] = [False, False, False, False, False, True]
    for i in range(len(tails)):
        assert_equal(
            _is_name(HostName.parse(one, prefix + tails[i])), wanted[i], tails[i]
        )
    assert_false(_is_name(HostName.parse(one, "")))
    # The right tail and the wrong prefix.
    assert_false(_is_name(HostName.parse(one, "xs-7692c3ad3540-0123456789ab")))
    # Upper-case in the 12 digits of the right length.
    assert_false(_is_name(HostName.parse(one, prefix + "0123456789AB")))


def test_a_hello_carries_its_identity_and_compares_by_it() raises:
    """A hello carries the signed identity it was given and compares by it;
    catches a hello that drops the identity."""
    var identity = SignedIdentity(document="{}", signature="c2ln")
    var hello = Hello(
        name="n",
        instance_id=Optional[String](),
        identity=Optional[SignedIdentity](identity.copy()),
    )
    assert_true(hello.identity.value() == identity)
    assert_true(hello.copy() == hello)
    var bare = Hello(
        name="n",
        instance_id=Optional[String](),
        identity=Optional[SignedIdentity](),
    )
    assert_true(bare != hello)
    assert_false(bare == hello)


def test_a_host_ref_keeps_the_providers_text() raises:
    """A host reference keeps the provider's text and writes it; catches a
    reference that rewrites its text."""
    var reference = HostRef("i-0abc")
    assert_equal(reference.as_str(), "i-0abc")
    assert_equal(String(reference), "i-0abc")


def test_an_invalid_id_says_its_bound() raises:
    """The refusal of an id writes the bound it was given, for both kinds of
    id; catches a message with a fixed bound."""
    var scheduler = _scheduler_refusal("").value().copy()
    var acquire = _acquire_refusal("").value().copy()
    assert_equal(
        String(scheduler),
        "an id is 1 to 64 letters, digits, '.', '_' or '-'",
    )
    assert_equal(
        String(acquire),
        "an id is 1 to 128 letters, digits, '.', '_' or '-'",
    )
    assert_true(scheduler == _scheduler_refusal("a b").value())
    assert_true(scheduler != acquire)


def test_ids_compare_and_order_by_their_text() raises:
    """Every id kind is equal to the same text and ordered by text, with every
    comparison operator; catches an order that ignores the text."""
    var s1 = SchedulerId.new("a")
    var s2 = SchedulerId.new("b")
    assert_true(s1 == SchedulerId.new("a"))
    assert_true(s1 != s2)
    assert_true(s1 < s2)
    assert_true(s1 <= s2)
    assert_true(s2 > s1)
    assert_true(s2 >= s1)
    assert_false(s2 < s1)
    assert_false(s1 >= s2)
    assert_equal(String(s1), "a")
    var a1 = AcquireId.new("a")
    var a2 = AcquireId.new("b")
    assert_true(a1 == AcquireId.new("a"))
    assert_true(a1 != a2)
    assert_true(a1 < a2)
    assert_true(a1 <= a2)
    assert_true(a2 > a1)
    assert_true(a2 >= a1)
    assert_false(a2 < a1)
    assert_false(a1 >= a2)
    var one = SchedulerId.new("one")
    var n1 = HostName.derive(one, AcquireId.new("a"))
    var n2 = HostName.derive(one, AcquireId.new("b"))
    # "ca97..." sorts after "3e23...".
    assert_true(n2 < n1)
    assert_true(n2 <= n1)
    assert_true(n1 > n2)
    assert_true(n1 >= n2)
    assert_false(n1 < n2)
    assert_false(n2 >= n1)
    assert_true(n1 != n2)
    var r1 = HostRef("i-1")
    var r2 = HostRef("i-2")
    assert_true(r1 == HostRef("i-1"))
    assert_true(r1 != r2)
    assert_true(r1 < r2)
    assert_true(r1 <= r2)
    assert_true(r2 > r1)
    assert_true(r2 >= r1)
    assert_false(r2 < r1)
    assert_false(r1 >= r2)


def test_a_hello_is_written_as_rust_debugs_it() raises:
    """A hello writes its fields as Rust's `Debug` does, strings quoted and
    options as `Some(..)` or `None`; catches a lost field."""
    var bare = Hello(
        name="x", instance_id=Optional[String](), identity=Optional[SignedIdentity]()
    )
    assert_equal(
        String(bare),
        'Hello { name: "x", instance_id: None, identity: None }',
    )
    var full = Hello(
        name="x",
        instance_id=Optional[String]("i-1"),
        identity=Optional[SignedIdentity](
            SignedIdentity(document="{}", signature="c2ln")
        ),
    )
    assert_equal(
        String(full),
        'Hello { name: "x", instance_id: Some("i-1"), identity: Some('
        'SignedIdentity { document: "{}", signature: "c2ln" }) }',
    )


def test_hellos_differ_in_each_field() raises:
    """Two hellos are equal only when name, instance id and identity are all
    equal; catches an equality that skips a field."""
    var base = Hello(
        name="n",
        instance_id=Optional[String]("i"),
        identity=Optional[SignedIdentity](),
    )
    var other_name = Hello(
        name="m",
        instance_id=Optional[String]("i"),
        identity=Optional[SignedIdentity](),
    )
    var other_instance = Hello(
        name="n",
        instance_id=Optional[String]("j"),
        identity=Optional[SignedIdentity](),
    )
    var no_instance = Hello(
        name="n",
        instance_id=Optional[String](),
        identity=Optional[SignedIdentity](),
    )
    assert_true(base == base.copy())
    assert_true(base != other_name)
    assert_true(base != other_instance)
    assert_true(base != no_instance)
    var one_identity = SignedIdentity(document="d", signature="s")
    assert_true(one_identity == SignedIdentity(document="d", signature="s"))
    assert_true(one_identity != SignedIdentity(document="e", signature="s"))
    assert_true(one_identity != SignedIdentity(document="d", signature="t"))
    assert_equal(
        String(one_identity),
        'SignedIdentity { document: "d", signature: "s" }',
    )


def main() raises:
    test_ids_are_checked()
    test_a_host_name_is_derived_from_the_scheduler_and_the_acquire()
    test_a_host_name_is_the_hash_of_the_ids()
    test_only_a_derived_name_reads_back()
    test_a_hello_carries_its_identity_and_compares_by_it()
    test_a_host_ref_keeps_the_providers_text()
    test_an_invalid_id_says_its_bound()
    test_ids_compare_and_order_by_their_text()
    test_a_hello_is_written_as_rust_debugs_it()
    test_hellos_differ_in_each_field()
    print("test_ids: PASS")
