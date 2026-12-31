# =============================================================================
# test_wire_launch.mojo: the JSON of a launch, of the firewall rulesets and of
# the ssh keys: what is written and what is read, on the fixture files.
#
# The port of the wire-level parts of crates/js-provider-lambdalabs/tests/
# http/launch.rs (a_launch_posts_the_documented_body_with_one_ssh_key_and_no_
# quantity, launch_and_terminate_answers_that_are_not_the_documented_shape_
# are_malformed, a_launch_posts_the_user_data_and_the_ruleset_ids_it_was_
# given), tests/http/inputs.rs (the seven tests), and the launch, terminate,
# ruleset and key tests of tests/fixtures_parse/instances.rs. The Rust tests
# serve the files to a real client and compare the body parsed; here the
# functions of the `wire` module are called on the file text, and a body is
# compared as text, in the key order serde writes it (the client over HTTP is
# in test_http_launch.mojo). Every secret check compares the whole message.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import parse_json_value

from js_elastic import Secret

from js_provider_lambdalabs import ApiError, InstanceId, Tag
from js_provider_lambdalabs.model import FirewallRuleset, LaunchRequest, SshKey
from js_provider_lambdalabs.wire import (
    key_body,
    keys,
    launch_body,
    launched,
    one_key,
    one_ruleset,
    ruleset_body,
    rulesets,
    terminated,
)

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _LAUNCHED = "c0ffee00c0ffee00c0ffee00c0ffee01"


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _request() -> LaunchRequest:
    var tags = List[Tag]()
    tags.append(Tag("jobscheduler:pool", "fixture"))
    return LaunchRequest(
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="fixture-key",
        name="js-0123456789ab-000000000001",
        tags=tags^,
        user_data=Optional[Secret](),
        firewall_ruleset_ids=List[String](),
    )


def _ruleset(id: String, name: String, rules: Int) -> FirewallRuleset:
    return FirewallRuleset(id=id, name=name, region="region-a", rules=rules)


def _launch_error(text: String) -> Optional[ApiError]:
    try:
        _ = launched(text)
    except e:
        return Optional[ApiError](e^)
    return None


def _terminate_error(text: String) -> Optional[ApiError]:
    try:
        _ = terminated(text)
    except e:
        return Optional[ApiError](e^)
    return None


def _rulesets_error(text: String) -> Optional[ApiError]:
    try:
        _ = rulesets(text)
    except e:
        return Optional[ApiError](e^)
    return None


def _one_ruleset_error(text: String) -> Optional[ApiError]:
    try:
        _ = one_ruleset(text)
    except e:
        return Optional[ApiError](e^)
    return None


def _keys_error(text: String) -> Optional[ApiError]:
    try:
        _ = keys(text)
    except e:
        return Optional[ApiError](e^)
    return None


def _one_key_error(text: String) -> Optional[ApiError]:
    try:
        _ = one_key(text)
    except e:
        return Optional[ApiError](e^)
    return None


def test_a_launch_body_is_the_documented_shape_with_one_ssh_key_and_no_quantity() raises:
    """The body names the region, the type, exactly one ssh key (in a list),
    the name and the tags, in that order, with no `user_data` and no
    `firewall_rulesets` when there are none, and no quantity."""
    var body = launch_body(_request())
    assert_equal(
        body,
        '{"region_name":"region-a","instance_type_name":"gpu_1x_h100_sxm5",'
        '"ssh_key_names":["fixture-key"],"name":"js-0123456789ab-000000000001",'
        '"tags":[{"key":"jobscheduler:pool","value":"fixture"}]}',
    )
    assert_equal(body.find("quantity").or_else(-1), -1)
    assert_equal(body.find("user_data").or_else(-1), -1)
    assert_equal(body.find("firewall_rulesets").or_else(-1), -1)
    var none = _request()
    none.tags = List[Tag]()
    assert_true(launch_body(none).find('"tags":[]').or_else(-1) > 0)


def test_a_launch_body_carries_the_user_data_and_the_ruleset_ids_it_was_given() raises:
    """The user data follows the tags and the ruleset ids follow it; a payload
    with a quote, a newline and a non-ASCII letter is escaped and reads back as
    it was."""
    var asked = _request()
    asked.user_data = Optional[Secret](Secret("#!/bin/sh\necho booted\n"))
    asked.firewall_ruleset_ids = ["rs-1", "rs-2"]
    var body = launch_body(asked)
    assert_true(
        body.endswith('"user_data":"#!/bin/sh\\necho booted\\n","firewall_rulesets":[{"id":"rs-1"},{"id":"rs-2"}]}'),
        body,
    )
    var doc = parse_json_value(body)
    assert_equal(doc.get("user_data").as_string(), "#!/bin/sh\necho booted\n")
    assert_equal(doc.get("ssh_key_names").array_len(), 1)
    assert_equal(doc.get("ssh_key_names").element_at(0).as_string(), "fixture-key")
    var payload = 'say "hi"\n\tcafé \\ end'
    var odd = _request()
    odd.user_data = Optional[Secret](Secret(payload))
    assert_equal(parse_json_value(launch_body(odd)).get("user_data").as_string(), payload)
    assert_equal(launch_body(odd).find("firewall_rulesets").or_else(-1), -1)


def test_a_launch_answer_gives_the_ids_it_lists() raises:
    """`launch.json` lists the one id of the launched instance."""
    var ids = launched(_fixture("launch.json"))
    assert_equal(len(ids), 1)
    assert_equal(ids[0].as_str(), _LAUNCHED)
    assert_equal(len(launched('{"data": {"instance_ids": []}}')), 0)


def test_launch_and_terminate_answers_that_are_not_the_documented_shape_are_malformed() raises:
    """A launch answer with an id of the wrong form, a string for the list, no
    list, an array for the data or text that is not JSON is `Malformed`; so is
    a terminate answer with a row whose id is of the wrong form or missing, a
    number for the data and text that is not JSON."""
    var launches: List[String] = [
        '{"data": {"instance_ids": ["has space"]}}',
        '{"data": {"instance_ids": "x"}}',
        '{"data": {}}',
        '{"data": []}',
        '{"data": {"instance_ids": [5]}}',
        "not json",
    ]
    for text in launches:
        var err = _launch_error(text)
        assert_true(Bool(err), text)
        assert_equal(err.value().kind, ApiError.MALFORMED, text)
    var terminates: List[String] = [
        '{"data": {"terminated_instances": [{"id": "has space"}]}}',
        '{"data": {"terminated_instances": [{}]}}',
        '{"data": 5}',
        "not json",
    ]
    for text in terminates:
        var err = _terminate_error(text)
        assert_true(Bool(err), text)
        assert_equal(err.value().kind, ApiError.MALFORMED, text)


def test_a_terminate_answer_gives_the_ids_of_the_instances_it_lists() raises:
    """The terminated row, which carries every field of an instance and one of
    a newer API, gives its id alone; an answer that lists nothing gives an
    empty list."""
    var ids = terminated(_fixture("terminate.json"))
    assert_equal(len(ids), 1)
    assert_equal(ids[0].as_str(), _LAUNCHED)
    assert_equal(len(terminated(_fixture("terminate_none.json"))), 0)


def test_rulesets_are_read_with_their_region_and_how_many_rules_they_hold() raises:
    """`firewall_rulesets.json` gives two rulesets in `region-a`: one with no
    rule and one with one."""
    var found = rulesets(_fixture("firewall_rulesets.json"))
    assert_equal(len(found), 2)
    assert_true(found[0] == _ruleset("rs-noinbound-a", "js-sched-one-noinbound", 0))
    assert_true(found[1] == _ruleset("rs-web", "web", 1))


def test_a_ruleset_that_does_not_say_what_it_holds_is_malformed_not_empty() raises:
    """A ruleset with no `rules`, with a number for `rules`, with no id, and a
    list answer whose data is an object are each `Malformed`, never an empty
    ruleset."""
    var cases: List[String] = [
        '{"data": [{"id": "r", "name": "n", "region": {"name": "x"}}]}',
        '{"data": [{"id": "r", "name": "n", "region": {"name": "x"}, "rules": 3}]}',
        '{"data": [{"name": "n", "region": {"name": "x"}, "rules": []}]}',
        '{"data": {}}',
    ]
    for text in cases:
        var err = _rulesets_error(text)
        assert_true(Bool(err), text)
        assert_equal(err.value().kind, ApiError.MALFORMED, text)


def test_a_ruleset_body_is_a_name_a_region_and_no_rules() raises:
    """A create-ruleset body is the name, the region and an empty rule list,
    in that order."""
    assert_equal(
        ruleset_body("region-a", "js-sched-one-noinbound"),
        '{"name":"js-sched-one-noinbound","region":"region-a","rules":[]}',
    )


def test_a_firewall_ruleset_answer_gives_id_name_region_and_the_number_of_rules() raises:
    """`firewall_ruleset.json` gives the made ruleset: its id, its name, its
    region and no rule."""
    var made = one_ruleset(_fixture("firewall_ruleset.json"))
    assert_true(made == _ruleset("rs-new", "js-sched-one-noinbound", 0))
    assert_equal(made.rules, 0)


def test_keys_are_read_by_id_and_name() raises:
    """`ssh_keys.json` gives two keys by id and name, and the public halves it
    carries are not kept; a key with no name is `Malformed`."""
    var found = keys(_fixture("ssh_keys.json"))
    assert_equal(len(found), 2)
    assert_true(found[0] == SshKey(id="k1", name="alpha"))
    assert_true(found[1] == SshKey(id="k2", name="beta"))
    var err = _keys_error('{"data": [{"id": "k"}]}')
    assert_true(Bool(err))
    assert_equal(err.value().kind, ApiError.MALFORMED)


def test_a_key_body_is_a_name_alone_and_the_private_half_the_answer_carries_is_not_read() raises:
    """A create-key body is the name alone (with no public key the API makes
    the pair); the answer of a made pair gives the id and the name, and the
    text form of the key holds nothing of the private half."""
    assert_equal(key_body("js-sched-one"), '{"name":"js-sched-one"}')
    var made = one_key(_fixture("ssh_key_generated.json"))
    assert_true(made == SshKey(id="k3", name="js-sched-one"))
    assert_equal(String(made).find("PRIVATE").or_else(-1), -1)
    assert_equal(String(made).find("CANARY").or_else(-1), -1)


def test_a_key_answer_of_the_wrong_shape_does_not_quote_the_secret_it_holds() raises:
    """`data` is a string where an object belongs, and the string holds a
    private key: the error says only where in the answer the shape is wrong,
    by exact text, and holds none of the key."""
    var body = '{"data": "-----BEGIN PRIVATE KEY-----\\nHIDDEN-SECRET-5d2f\\n-----END PRIVATE KEY-----\\n"}'
    var err = _one_key_error(body)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ApiError.MALFORMED)
    var expected = "the answer cannot be read: unexpected answer shape (line 1, column " + String(body.byte_length()) + ")"
    assert_equal(String(err.value()), expected)
    assert_equal(err.value().text, "unexpected answer shape (line 1, column " + String(body.byte_length()) + ")")


def test_a_made_ruleset_or_key_that_is_not_the_documented_shape_is_malformed() raises:
    """A made ruleset with only an id, a made key that is not JSON, and one
    whose `data` is an array are each `Malformed`."""
    var ruleset = _one_ruleset_error('{"data": {"id": "r"}}')
    assert_true(Bool(ruleset))
    assert_equal(ruleset.value().kind, ApiError.MALFORMED)
    var key = _one_key_error("not json")
    assert_true(Bool(key))
    assert_equal(key.value().kind, ApiError.MALFORMED)
    var array = _one_key_error('{"data": []}')
    assert_true(Bool(array))
    assert_equal(array.value().kind, ApiError.MALFORMED)


def main() raises:
    test_a_launch_body_is_the_documented_shape_with_one_ssh_key_and_no_quantity()
    test_a_launch_body_carries_the_user_data_and_the_ruleset_ids_it_was_given()
    test_a_launch_answer_gives_the_ids_it_lists()
    test_launch_and_terminate_answers_that_are_not_the_documented_shape_are_malformed()
    test_a_terminate_answer_gives_the_ids_of_the_instances_it_lists()
    test_rulesets_are_read_with_their_region_and_how_many_rules_they_hold()
    test_a_ruleset_that_does_not_say_what_it_holds_is_malformed_not_empty()
    test_a_ruleset_body_is_a_name_a_region_and_no_rules()
    test_a_firewall_ruleset_answer_gives_id_name_region_and_the_number_of_rules()
    test_keys_are_read_by_id_and_name()
    test_a_key_body_is_a_name_alone_and_the_private_half_the_answer_carries_is_not_read()
    test_a_key_answer_of_the_wrong_shape_does_not_quote_the_secret_it_holds()
    test_a_made_ruleset_or_key_that_is_not_the_documented_shape_is_malformed()
    print("test_wire_launch: PASS")
