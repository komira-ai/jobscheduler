# =============================================================================
# test_http_launch.mojo: launch, terminate, the firewall rulesets and the ssh
# keys over HTTP: what the client sends and what the answers mean.
#
# The port of the client-level tests of crates/js-provider-lambdalabs/tests/
# http/launch.rs (a_launch_posts_the_documented_body_with_one_ssh_key_and_no_
# quantity, a_terminate_posts_one_id_and_reads_the_ids_the_answer_lists,
# a_terminate_of_a_missing_instance_is_the_documented_404, launch_and_terminate_
# answers_that_are_not_the_documented_shape_are_malformed, a_launch_error_keeps_
# its_code_and_request_id_and_drops_the_text) and of tests/http/inputs.rs
# (rulesets and keys). The provider over HTTP is in test_http_provider.mojo.
# The calls the loopback server's `ask` does not know (launch and the four of
# rulesets and keys) are made by a `ServerLeg` of this file, which
# `CannedServer.serve` runs on the client thread while the server steps on
# the other; `ask` makes the terminate. A body is compared as text, in the key
# order the client writes it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_elastic import Secret

from js_provider_lambdalabs import (
    ApiError,
    ApiKey,
    Asked,
    Call,
    CannedServer,
    ErrorCode,
    HttpApi,
    InstanceId,
    Reply,
    Tag,
)
from js_provider_lambdalabs.loopback import ServerLeg
from js_provider_lambdalabs.model import FirewallRuleset, LaunchRequest, SshKey
from js_provider_lambdalabs.wire import launch_body

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _LAUNCH = "POST /api/v1/instance-operations/launch"
comptime _TERMINATE = "POST /api/v1/instance-operations/terminate"
comptime _RULESETS = "GET /api/v1/firewall-rulesets"
comptime _MAKE_RULESET = "POST /api/v1/firewall-rulesets"
comptime _KEYS = "GET /api/v1/ssh-keys"
comptime _MAKE_KEY = "POST /api/v1/ssh-keys"
comptime _ID = "c0ffee00c0ffee00c0ffee00c0ffee01"
comptime _PATIENT_MS: Int = 30000

comptime _LAUNCH_OP = 0
comptime _LIST_RULESETS = 1
comptime _MAKE_RULESET_OP = 2
comptime _LIST_KEYS = 3
comptime _MAKE_KEY_OP = 4


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _key_file(name: String) raises -> String:
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("key-one\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


def _connect(server: CannedServer, name: String) raises -> HttpApi:
    """A real client of `server`, holding a key made for the test."""
    return HttpApi.connect(server.url("http"), ApiKey.from_file(_key_file(name)), Optional[String](), _PATIENT_MS)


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


struct _Leg(ServerLeg):
    """One call of the client, made on the client thread of a duet, with what
    it got."""

    var api: HttpApi
    var op: Int
    var region: String
    var name: String
    var request: LaunchRequest
    var ids: List[InstanceId]
    var rulesets: List[FirewallRuleset]
    var ruleset: Optional[FirewallRuleset]
    var keys: List[SshKey]
    var key: Optional[SshKey]
    var error: Optional[ApiError]

    def __init__(out self, var api: HttpApi, op: Int, region: String, name: String, var request: LaunchRequest):
        self.api = api^
        self.op = op
        self.region = region
        self.name = name
        self.request = request^
        self.ids = List[InstanceId]()
        self.rulesets = List[FirewallRuleset]()
        self.ruleset = None
        self.keys = List[SshKey]()
        self.key = None
        self.error = None

    def run(mut self) raises:
        try:
            if self.op == _LAUNCH_OP:
                self.ids = self.api.launch(self.request)
            elif self.op == _LIST_RULESETS:
                self.rulesets = self.api.list_firewall_rulesets()
            elif self.op == _MAKE_RULESET_OP:
                self.ruleset = Optional[FirewallRuleset](self.api.create_firewall_ruleset(self.region, self.name))
            elif self.op == _LIST_KEYS:
                self.keys = self.api.list_ssh_keys()
            else:
                self.key = Optional[SshKey](self.api.create_ssh_key(self.name))
        except e:
            self.error = Optional[ApiError](e^)


def _do(mut server: CannedServer, api: HttpApi, op: Int, region: String, name: String) raises -> _Leg:
    var leg = _Leg(api.copy(), op, region, name, _request())
    server.serve(leg)
    return leg^


def _launch(mut server: CannedServer, api: HttpApi, var request: LaunchRequest) raises -> _Leg:
    var leg = _Leg(api.copy(), _LAUNCH_OP, "", "", request^)
    server.serve(leg)
    return leg^


def _err(var asked: Asked) raises -> ApiError:
    if not asked.error:
        raise Error("the call succeeded")
    return asked.error.take()


def _failed(leg: _Leg) raises -> ApiError:
    if not leg.error:
        raise Error("the call succeeded")
    return leg.error.value().copy()


def test_a_launch_posts_the_documented_body_with_one_ssh_key_and_no_quantity() raises:
    """A launch is a POST of the documented path with the key as a bearer token
    and a JSON content type, whose body is the one the wire writes: one ssh key
    in a list and no quantity; the answer's id is the one the fixture lists."""
    var server = CannedServer.plain()
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var leg = _launch(server, _connect(server, "hl_launch"), _request())
    assert_false(Bool(leg.error))
    assert_equal(len(leg.ids), 1)
    assert_equal(leg.ids[0].as_str(), _ID)
    var seen = server.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].target, "/api/v1/instance-operations/launch")
    assert_equal(seen[0].header("authorization").value(), "Bearer key-one")
    assert_equal(seen[0].header("content-type").value(), "application/json")
    assert_equal(seen[0].body_text(), launch_body(_request()))
    assert_equal(
        seen[0].body_text(),
        '{"region_name":"region-a","instance_type_name":"gpu_1x_h100_sxm5",'
        '"ssh_key_names":["fixture-key"],"name":"js-0123456789ab-000000000001",'
        '"tags":[{"key":"jobscheduler:pool","value":"fixture"}]}',
    )


def test_a_launch_posts_the_user_data_and_the_ruleset_ids_it_was_given() raises:
    """The user data and the ruleset ids of a request reach the body, in the
    order the wire writes them."""
    var server = CannedServer.plain()
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var asked = _request()
    asked.user_data = Optional[Secret](Secret("#!/bin/sh\necho booted\n"))
    asked.firewall_ruleset_ids = ["rs-1", "rs-2"]
    var leg = _launch(server, _connect(server, "hl_data"), asked^)
    assert_false(Bool(leg.error))
    var body = server.seen()[0].body_text()
    assert_true(body.find('"user_data":"#!/bin/sh\\necho booted\\n"').or_else(-1) > 0, body)
    assert_true(body.endswith('"firewall_rulesets":[{"id":"rs-1"},{"id":"rs-2"}]}'), body)
    assert_true(body.find('"ssh_key_names":["fixture-key"]').or_else(-1) > 0, body)


def test_a_terminate_posts_one_id_and_reads_the_ids_the_answer_lists() raises:
    """A terminate posts the one id and reads the ids the answer lists; a
    success that lists nothing is an empty list, not an error and not a
    confirmation."""
    var server = CannedServer.plain()
    server.on(_TERMINATE, Reply.json(200, _fixture("terminate.json")))
    server.on(_TERMINATE, Reply.json(200, _fixture("terminate_none.json")))
    var api = _connect(server, "hl_terminate")
    var id = Optional[InstanceId](InstanceId.new(_ID))
    var first = server.ask(api, Call.Terminate, id)
    assert_false(Bool(first.error))
    assert_equal(len(first.ids), 1)
    assert_equal(first.ids[0].as_str(), _ID)
    var second = server.ask(api, Call.Terminate, id)
    assert_false(Bool(second.error))
    assert_equal(len(second.ids), 0)
    var seen = server.seen()
    assert_equal(len(seen), 2)
    assert_equal(seen[0].target, "/api/v1/instance-operations/terminate")
    assert_equal(seen[0].body_text(), '{"instance_ids":["' + _ID + '"]}')


def test_a_terminate_of_a_missing_instance_is_the_documented_404() raises:
    """The documented 404 on a terminate reads as absent."""
    var server = CannedServer.plain()
    server.on(_TERMINATE, Reply.json(404, _fixture("error_object_does_not_exist.json")))
    var err = _err(server.ask(_connect(server, "hl_missing"), Call.Terminate, Optional[InstanceId](InstanceId.new(_ID))))
    assert_true(err.is_absent())


def test_launch_and_terminate_answers_that_are_not_the_documented_shape_are_malformed() raises:
    """A 200 launch answer with an id of the wrong form, a string for the
    list, no list, an array for the data or text that is not JSON is
    `Malformed`, and so is a terminate answer with a row whose id is of the
    wrong form or missing, a number for the data and text that is not JSON."""
    var launches: List[String] = [
        '{"data": {"instance_ids": ["has space"]}}',
        '{"data": {"instance_ids": "x"}}',
        '{"data": {}}',
        '{"data": []}',
        "not json",
    ]
    var n = 0
    for text in launches:
        var server = CannedServer.plain()
        server.on(_LAUNCH, Reply.json(200, text))
        var leg = _launch(server, _connect(server, "hl_bad_launch" + String(n)), _request())
        assert_equal(_failed(leg).kind, ApiError.MALFORMED, text)
        n += 1
    var terminates: List[String] = [
        '{"data": {"terminated_instances": [{"id": "has space"}]}}',
        '{"data": {"terminated_instances": [{}]}}',
        '{"data": 5}',
        "not json",
    ]
    for text in terminates:
        var server = CannedServer.plain()
        server.on(_TERMINATE, Reply.json(200, text))
        var asked = server.ask(
            _connect(server, "hl_bad_terminate" + String(n)), Call.Terminate, Optional[InstanceId](InstanceId.new(_ID))
        )
        assert_equal(_err(asked^).kind, ApiError.MALFORMED, text)
        n += 1


def test_a_launch_error_keeps_its_code_and_request_id_and_drops_the_text() raises:
    """A 400 insufficient-capacity answer is an API error with that status,
    code and request id, whose whole text is the sentence of the status and
    code: nothing of the answer's message or suggestion is in it."""
    var server = CannedServer.plain()
    server.on(_LAUNCH, Reply.json(400, _fixture("error_insufficient_capacity.json")))
    var err = _failed(_launch(server, _connect(server, "hl_error"), _request()))
    assert_true(
        err == ApiError.Api(400, ErrorCode.InsufficientCapacity(), Optional[String]("req-capacity"))
    )
    assert_equal(String(err), "the API answered 400 instance-operations/launch/insufficient-capacity")
    assert_equal(err.request_id.value(), "req-capacity")


def test_rulesets_are_listed_and_one_is_created_with_a_name_a_region_and_no_rules() raises:
    """The list is a GET of the rulesets route, read with each ruleset's
    region and number of rules; the create is a POST of the same route with a
    JSON content type whose body is the name, the region and no rules, and its
    answer is the made ruleset."""
    var server = CannedServer.plain()
    server.on(_RULESETS, Reply.json(200, _fixture("firewall_rulesets.json")))
    server.on(_MAKE_RULESET, Reply.json(200, _fixture("firewall_ruleset.json")))
    var api = _connect(server, "hl_rulesets")
    var listed = _do(server, api, _LIST_RULESETS, "", "")
    assert_false(Bool(listed.error))
    assert_equal(len(listed.rulesets), 2)
    assert_true(listed.rulesets[0] == FirewallRuleset("rs-noinbound-a", "js-sched-one-noinbound", "region-a", 0))
    assert_true(listed.rulesets[1] == FirewallRuleset("rs-web", "web", "region-a", 1))
    var made = _do(server, api, _MAKE_RULESET_OP, "region-a", "js-sched-one-noinbound")
    assert_false(Bool(made.error))
    assert_equal(made.ruleset.value().id, "rs-new")
    assert_equal(made.ruleset.value().rules, 0)
    var seen = server.seen()
    assert_equal(len(seen), 2)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].header("authorization").value(), "Bearer key-one")
    assert_equal(seen[1].method, "POST")
    assert_equal(seen[1].target, "/api/v1/firewall-rulesets")
    assert_equal(seen[1].header("content-type").value(), "application/json")
    assert_equal(seen[1].body_text(), '{"name":"js-sched-one-noinbound","region":"region-a","rules":[]}')


def test_keys_are_listed_and_a_key_is_made_by_name_alone() raises:
    """The key list is a GET of the keys route read by id and name; the create
    is a POST that sends the name alone, so the API makes the pair, and the
    answer, which carries the private half, gives the made key without it: the
    text of the key holds none of that half."""
    var server = CannedServer.plain()
    server.on(_KEYS, Reply.json(200, _fixture("ssh_keys.json")))
    server.on(_MAKE_KEY, Reply.json(200, _fixture("ssh_key_generated.json")))
    var api = _connect(server, "hl_keys")
    var listed = _do(server, api, _LIST_KEYS, "", "")
    assert_false(Bool(listed.error))
    assert_equal(len(listed.keys), 2)
    assert_true(listed.keys[0] == SshKey("k1", "alpha"))
    assert_true(listed.keys[1] == SshKey("k2", "beta"))
    var made = _do(server, api, _MAKE_KEY_OP, "", "js-sched-one")
    assert_false(Bool(made.error))
    assert_true(made.key.value() == SshKey("k3", "js-sched-one"))
    assert_equal(String(made.key.value()).find("PRIVATE").or_else(-1), -1)
    var seen = server.seen()
    assert_equal(seen[1].method, "POST")
    assert_equal(seen[1].target, "/api/v1/ssh-keys")
    assert_equal(seen[1].body_text(), '{"name":"js-sched-one"}')


def test_a_refused_call_is_the_error_of_the_api_for_each_of_the_four() raises:
    """A server with no route answers every request 500; each of the four
    calls of rulesets and keys is then an API error of status 500."""
    var server = CannedServer.plain()
    var api = _connect(server, "hl_refused")
    var ops: List[Int] = [_LIST_RULESETS, _MAKE_RULESET_OP, _LIST_KEYS, _MAKE_KEY_OP]
    for op in ops:
        var leg = _do(server, api, op, "region-a", "n")
        var err = _failed(leg)
        assert_equal(err.kind, ApiError.API, String(op))
        assert_equal(err.status, 500, String(op))


def test_a_made_ruleset_or_key_that_is_not_the_documented_shape_is_malformed() raises:
    """A made ruleset with only an id, and a made key whose answer is not
    JSON, are `Malformed`."""
    var server = CannedServer.plain()
    server.on(_MAKE_RULESET, Reply.json(200, '{"data": {"id": "r"}}'))
    server.on(_MAKE_KEY, Reply.json(200, "not json"))
    var api = _connect(server, "hl_made_bad")
    assert_equal(_failed(_do(server, api, _MAKE_RULESET_OP, "region-a", "n")).kind, ApiError.MALFORMED)
    assert_equal(_failed(_do(server, api, _MAKE_KEY_OP, "", "n")).kind, ApiError.MALFORMED)


def main() raises:
    test_a_launch_posts_the_documented_body_with_one_ssh_key_and_no_quantity()
    test_a_launch_posts_the_user_data_and_the_ruleset_ids_it_was_given()
    test_a_terminate_posts_one_id_and_reads_the_ids_the_answer_lists()
    test_a_terminate_of_a_missing_instance_is_the_documented_404()
    test_launch_and_terminate_answers_that_are_not_the_documented_shape_are_malformed()
    test_a_launch_error_keeps_its_code_and_request_id_and_drops_the_text()
    test_rulesets_are_listed_and_one_is_created_with_a_name_a_region_and_no_rules()
    test_keys_are_listed_and_a_key_is_made_by_name_alone()
    test_a_refused_call_is_the_error_of_the_api_for_each_of_the_four()
    test_a_made_ruleset_or_key_that_is_not_the_documented_shape_is_malformed()
    print("test_http_launch: PASS")
