# =============================================================================
# test_http_provider.mojo: the provider on top of the real client: what it
# asks the account and in which order, what each answer of a launch becomes,
# and what it writes.
#
# The port of the provider tests of crates/js-provider-lambdalabs/tests/http/
# launch.rs (the client-level tests of that file are test_http_launch.mojo):
# the_provider_lists_then_launches_with_the_ownership_tags_and_name,
# statuses_and_codes_of_a_launch_become_the_provider_answers,
# a_launch_that_never_answers_is_unknown_at_the_limit,
# a_list_that_cannot_be_read_stops_the_launch, a_list_with_a_page_token_is_not_
# taken_for_everything, a_release_over_http_reads_terminates_one_id_and_reads_
# back, a_launch_posts_the_user_data_and_the_ruleset_ids_it_was_given (the
# provider form), a_missing_ruleset_is_made_with_no_rules_in_the_region_and_
# attached_with_the_payload, a_ruleset_of_our_name_in_another_region_does_not_
# count_and_one_with_rules_is_refused, an_account_with_no_key_gets_one_made_by_
# the_api_and_the_private_half_is_not_kept and an_account_with_several_keys_and_
# none_named_is_refused_before_any_write.
#
# A provider is a handle, so a `ServerLeg` of this file holds a copy of it and
# makes its call (acquire, release) on the client thread of a
# `CannedServer.serve` duet while the server steps on the other; the requests
# the server saw are read afterwards. The Rust test that sent the acquire from
# a thread and waited for the answer with a timeout asserts here only the answer
# (`Acquired.Unknown`), with the client's own limit of 300 ms, and that the
# client holds that limit (`HttpApi.limit_ms`): nothing measures a duration.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from json import JsonValue, parse_json_value
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    HostName,
    HostRef,
    HostStatus,
    Offer,
    PriceUnit,
    Reason,
    Refusal,
    RefusalCode,
    Released,
    SchedulerId,
)
from js_types import Accelerator, ExecMode, Model, accelerator_of

from js_provider_lambdalabs import ApiKey, CannedServer, ErrorCode, HttpApi, Reply
from js_provider_lambdalabs.config import ElasticConfig
from js_provider_lambdalabs.loopback import ServerLeg
from js_provider_lambdalabs.options import OptionTable
from js_provider_lambdalabs.provider import LambdaProvider

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _LAUNCH = "POST /api/v1/instance-operations/launch"
comptime _TERMINATE = "POST /api/v1/instance-operations/terminate"
comptime _LIST = "GET /api/v1/instances"
comptime _ONE = "GET /api/v1/instances/c0ffee00c0ffee00c0ffee00c0ffee01"
comptime _RULESETS = "GET /api/v1/firewall-rulesets"
comptime _MAKE_RULESET = "POST /api/v1/firewall-rulesets"
comptime _KEYS = "GET /api/v1/ssh-keys"
comptime _MAKE_KEY = "POST /api/v1/ssh-keys"
comptime _LAUNCHED = "c0ffee00c0ffee00c0ffee00c0ffee01"
comptime _PATIENT_MS: Int = 30000
comptime _ACQUIRE = 0
comptime _RELEASE = 1
comptime _NS_PER_S: UInt64 = 1_000_000_000

comptime _Provider = LambdaProvider[HttpApi, ManualClock]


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


struct _Ctx(Movable):
    """A provider on the real client against a server, and the clock it
    reads."""

    var provider: _Provider
    var clock: ManualClock

    def __init__(out self, var provider: _Provider, var clock: ManualClock):
        self.provider = provider^
        self.clock = clock^


def _with(server: CannedServer, scratch: String, limit_ms: Int, var config: ElasticConfig) raises -> _Ctx:
    """A provider on the real client against `server`, holding the allow list of
    the one type of these tests, enabled and live with `config`."""
    var api = HttpApi.connect(server.url("http"), ApiKey.from_file(_key_file(scratch)), Optional[String](), limit_ms)
    var clock = ManualClock()
    var table = OptionTable.parse('[[option]]\ninstance_type = "gpu_1x_h100_sxm5"\n')
    var provider = _Provider.new(api^, clock.copy(), table^, config.enable().live())
    return _Ctx(provider^, clock^)


def _provider(server: CannedServer, scratch: String, max_machines: Int, limit_ms: Int = _PATIENT_MS) raises -> _Ctx:
    """A provider with room for `max_machines` and a key named `fixture-key`."""
    return _with(server, scratch, limit_ms, ElasticConfig.new(SchedulerId.new("sched-one"), "fixture-key", max_machines))


def _account_key(server: CannedServer, scratch: String) raises -> _Ctx:
    """A provider that names no ssh key, with room for two."""
    return _with(server, scratch, _PATIENT_MS, ElasticConfig.with_account_key(SchedulerId.new("sched-one"), 2))


def _ask() raises -> AcquireRequest:
    var acquire = AcquireId.new("acq-1")
    var scheduler = SchedulerId.new("sched-one")
    return AcquireRequest(
        acquire=acquire.copy(),
        pool="pool-a",
        name=HostName.derive(scheduler, acquire),
        offer=Offer(
            id="gpu_1x_h100_sxm5",
            zone=Optional[String]("region-a"),
            cpu_millis=8000,
            memory_bytes=UInt64(64) << 30,
            disk_bytes=UInt64(100) << 30,
            accelerator=Optional[Accelerator](accelerator_of(Model.parse("nvidia-h100-80gb-hbm3"), 1, Optional[UInt64]())),
            os="linux",
            arch="x86_64",
            isa_level=None,
            exec=ExecMode.Container,
            price_cents_per_hour=Optional[UInt64](75),
            price_unit=PriceUnit.UsCents,
            available=True,
            purchase=None,
            quota=None,
            block=None,
        ),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload(""),
    )


struct _Leg(ServerLeg):
    """One call of the provider, made on the client thread of a duet, with what
    it answered."""

    var provider: _Provider
    var op: Int
    var request: AcquireRequest
    var target: HostRef
    var acquired: Optional[Acquired]
    var released: Optional[Released]

    def __init__(out self, var provider: _Provider, op: Int, var request: AcquireRequest, var target: HostRef):
        self.provider = provider^
        self.op = op
        self.request = request^
        self.target = target^
        self.acquired = None
        self.released = None

    def run(mut self) raises:
        if self.op == _ACQUIRE:
            self.acquired = Optional[Acquired](self.provider.acquire(self.request))
        else:
            self.released = Optional[Released](self.provider.release(self.target.copy()))


def _acquire(mut server: CannedServer, ctx: _Ctx, var request: AcquireRequest) raises -> Acquired:
    var leg = _Leg(ctx.provider.copy(), _ACQUIRE, request^, HostRef(""))
    server.serve(leg)
    return leg.acquired.take()


def _release(mut server: CannedServer, ctx: _Ctx, target: HostRef) raises -> Released:
    var leg = _Leg(ctx.provider.copy(), _RELEASE, _ask(), target.copy())
    server.serve(leg)
    return leg.released.take()


def _methods(server: CannedServer) -> List[String]:
    var out = List[String]()
    for seen in server.seen():
        out.append(seen.method + " " + seen.target)
    return out^


def _routes(server: CannedServer, want: List[String]) raises:
    """The requests the server saw are exactly `want`, in order."""
    var seen = _methods(server)
    assert_equal(len(seen), len(want))
    for i in range(len(want)):
        assert_equal(seen[i], want[i])


def _body(server: CannedServer, index: Int) raises -> JsonValue:
    return parse_json_value(server.seen()[index].body_text())


def _ruleset_ready(mut server: CannedServer) raises:
    """The account already holds this scheduler's no-inbound ruleset in
    `region-a`."""
    server.on(_RULESETS, Reply.json(200, _fixture("firewall_rulesets.json")))


def _empty_list(mut server: CannedServer) raises:
    server.on(_LIST, Reply.json(200, _fixture("instances_empty.json")))


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _posts(server: CannedServer) -> Int:
    var n = 0
    for seen in server.seen():
        if seen.method == "POST":
            n += 1
    return n


def test_the_provider_lists_then_launches_with_the_ownership_tags_and_name() raises:
    """An acquire reads the rulesets, lists the instances, then posts one launch
    whose body names the type, attaches the ruleset found by its name, sends no
    user data for an empty payload and carries the request's name and the
    scheduler, acquire and pool tags in that order."""
    var server = CannedServer.plain()
    _ruleset_ready(server)
    _empty_list(server)
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var ctx = _provider(server, "hp_lists", 2)
    var answer = _acquire(server, ctx, _ask())
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(answer.held.value().id.as_str(), _LAUNCHED)
    var want: List[String] = [_RULESETS, _LIST, _LAUNCH]
    _routes(server, want)
    var sent = _body(server, 2)
    assert_equal(sent.get("instance_type_name").as_string(), "gpu_1x_h100_sxm5")
    var rulesets = sent.get("firewall_rulesets")
    assert_equal(rulesets.array_len(), 1)
    assert_equal(rulesets.element_at(0).get("id").as_string(), "rs-noinbound-a")
    assert_false(sent.has("user_data"))
    assert_equal(sent.get("name").as_string(), _ask().name.as_str())
    assert_true(sent.get("name").as_string().startswith("js-"))
    var tags = sent.get("tags")
    assert_equal(tags.array_len(), 3)
    var keys: List[String] = ["jobscheduler:scheduler", "jobscheduler:acquire", "jobscheduler:pool"]
    var values: List[String] = ["sched-one", "acq-1", "pool-a"]
    for i in range(3):
        assert_equal(tags.element_at(i).get("key").as_string(), keys[i])
        assert_equal(tags.element_at(i).get("value").as_string(), values[i])


def _status_case(status: Int, file: String, want: Acquired, scratch: String) raises:
    var server = CannedServer.plain()
    _ruleset_ready(server)
    _empty_list(server)
    server.on(_LAUNCH, Reply.json(status, _fixture(file)))
    var ctx = _provider(server, scratch, 2)
    assert_equal(_acquire(server, ctx, _ask()), want, String(status) + " " + file)
    # One launch request, never a second try inside the call.
    assert_equal(_posts(server), 1, String(status) + " " + file)


def test_statuses_and_codes_of_a_launch_become_the_provider_answers() raises:
    """Seven answers of the API: a 400 with insufficient capacity is `Capacity`,
    a 400 with a quota is `Quota`, a 401 and a 403 with an inactive account are
    `Denied`, each with the code's own spelling; a 429, a 500 and a 503 are
    `Unknown`; every one sends exactly one launch request."""
    _status_case(
        400,
        "error_insufficient_capacity.json",
        _refused(RefusalCode.Capacity, Reason.Api(ErrorCode.InsufficientCapacity().as_str())),
        "hp_s1",
    )
    _status_case(
        400, "error_quota_exceeded.json", _refused(RefusalCode.Quota, Reason.Api(ErrorCode.QuotaExceeded().as_str())), "hp_s2"
    )
    _status_case(
        401, "error_invalid_api_key.json", _refused(RefusalCode.Denied, Reason.Api(ErrorCode.InvalidApiKey().as_str())), "hp_s3"
    )
    _status_case(
        403,
        "error_account_inactive.json",
        _refused(RefusalCode.Denied, Reason.Api(ErrorCode.AccountInactive().as_str())),
        "hp_s4",
    )
    _status_case(429, "error_rate_limited.json", Acquired.Unknown(), "hp_s5")
    _status_case(500, "error_internal.json", Acquired.Unknown(), "hp_s6")
    _status_case(503, "error_provider_unavailable.json", Acquired.Unknown(), "hp_s7")


def test_a_launch_that_never_answers_is_unknown_at_the_limit() raises:
    """A launch the server never answers is `Unknown` once the client's limit
    (300 ms, the limit the client was made with) has run out; no duration is
    measured."""
    var server = CannedServer.plain()
    _ruleset_ready(server)
    _empty_list(server)
    server.on(_LAUNCH, Reply.hang())
    var ctx = _provider(server, "hp_hang", 2, 300)
    assert_equal(_acquire(server, ctx, _ask()), Acquired.Unknown())
    assert_equal(_posts(server), 1)


def test_a_list_that_cannot_be_read_stops_the_launch() raises:
    """A list answered with a 500 means no launch: the answer is `Unknown` and
    the server saw reads only."""
    var server = CannedServer.plain()
    _ruleset_ready(server)
    server.on(_LIST, Reply.json(500, _fixture("error_internal.json")))
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var ctx = _provider(server, "hp_list500", 2)
    assert_equal(_acquire(server, ctx, _ask()), Acquired.Unknown())
    assert_equal(_posts(server), 0)


def test_a_list_with_a_page_token_is_not_taken_for_everything() raises:
    """A list that carries a page token is incomplete: no launch is sent, the
    answer is `Unknown`."""
    var server = CannedServer.plain()
    _ruleset_ready(server)
    server.on(_LIST, Reply.json(200, '{"data": [], "page_token": "more"}'))
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var ctx = _provider(server, "hp_page", 2)
    assert_equal(_acquire(server, ctx, _ask()), Acquired.Unknown())
    assert_equal(_posts(server), 0)


def _instance(held: String, status: String, name: String) raises -> String:
    """`instance.json` of the instance `held`, in `status`, with the name and
    the three tags the provider gives its launch of `acq-1`."""
    var tags = (
        '[{"key": "jobscheduler:scheduler", "value": "sched-one"},'
        ' {"key": "jobscheduler:acquire", "value": "acq-1"},'
        ' {"key": "jobscheduler:pool", "value": "pool-a"}]'
    )
    var text = _fixture("instance.json")
    text = text.replace('"id": "a1b2c3d4e5f60718293a4b5c6d7e8f90"', '"id": "' + held + '"')
    text = text.replace('"status": "active"', '"status": "' + status + '"')
    text = text.replace('"name": "js-0123abcd-000000000001"', '"name": "' + name + '"')
    text = text.replace('"tags": [{ "key": "jobscheduler:pool", "value": "fixture" }]', '"tags": ' + tags)
    return text^


def test_a_release_over_http_reads_terminates_one_id_and_reads_back() raises:
    """Releasing an instance of ours reads it by id, posts one terminate naming
    its id and reads it again, and answers what the read back showed; the
    documented 404 on the next read, after a list has worked, is `Gone`."""
    var server = CannedServer.plain()
    var ctx = _provider(server, "hp_release", 2)
    _ruleset_ready(server)
    _empty_list(server)
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var answer = _acquire(server, ctx, _ask())
    assert_true(answer.is_accepted(), String(answer))
    var held = answer.held.value().id.copy()
    var name = _ask().name.as_str()
    server.on(_ONE, Reply.json(200, _instance(held.as_str(), "active", name)))
    server.on(_ONE, Reply.json(200, _instance(held.as_str(), "terminating", name)))
    server.on(_TERMINATE, Reply.json(200, _fixture("terminate.json")))
    assert_equal(_release(server, ctx, held), Released.Terminating(HostStatus.Terminating()))
    var seen = _methods(server)
    assert_equal(len(seen), 6)
    assert_equal(seen[3], _ONE)
    assert_equal(seen[4], _TERMINATE)
    assert_equal(seen[5], _ONE)
    var terminate = _body(server, 4)
    assert_equal(terminate.get("instance_ids").array_len(), 1)
    assert_equal(terminate.get("instance_ids").element_at(0).as_string(), _LAUNCHED)
    server.on(_ONE, Reply.json(404, _fixture("error_object_does_not_exist.json")))
    ctx.clock.advance_ns(_NS_PER_S)
    assert_equal(_release(server, ctx, held), Released.Gone())


def test_a_launch_posts_the_user_data_and_the_ruleset_ids_it_was_given() raises:
    """Through the provider, the payload of a request is the `user_data` of the
    body and the ruleset found by name is the only one attached, with the key
    named in the configuration."""
    var server = CannedServer.plain()
    _ruleset_ready(server)
    _empty_list(server)
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var ctx = _provider(server, "hp_data", 2)
    var asked = _ask()
    asked.payload = BootPayload("#!/bin/sh\necho booted\n")
    assert_true(_acquire(server, ctx, asked^).is_accepted())
    var sent = _body(server, 2)
    assert_equal(sent.get("user_data").as_string(), "#!/bin/sh\necho booted\n")
    var ids = sent.get("firewall_rulesets")
    assert_equal(ids.array_len(), 1)
    assert_equal(ids.element_at(0).get("id").as_string(), "rs-noinbound-a")
    assert_equal(sent.get("ssh_key_names").array_len(), 1)
    assert_equal(sent.get("ssh_key_names").element_at(0).as_string(), "fixture-key")


def test_a_missing_ruleset_is_made_with_no_rules_in_the_region_and_attached_with_the_payload() raises:
    """With no ruleset in the account the provider makes ours (a name, the
    region, no rules), lists the instances and launches with the made ruleset
    attached and the payload as user data, in that order of requests."""
    var server = CannedServer.plain()
    server.on(_RULESETS, Reply.json(200, '{"data": []}'))
    server.on(_MAKE_RULESET, Reply.json(200, _fixture("firewall_ruleset.json")))
    _empty_list(server)
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var ctx = _provider(server, "hp_make_rs", 2)
    var asked = _ask()
    asked.payload = BootPayload("#!/bin/sh\necho PAYLOAD-BODY\n")
    assert_true(_acquire(server, ctx, asked^).is_accepted())
    var want: List[String] = [_RULESETS, _MAKE_RULESET, _LIST, _LAUNCH]
    _routes(server, want)
    assert_equal(
        server.seen()[1].body_text(),
        '{"name":"js-sched-one-noinbound","region":"region-a","rules":[]}',
    )
    var sent = _body(server, 3)
    assert_equal(sent.get("firewall_rulesets").element_at(0).get("id").as_string(), "rs-new")
    assert_equal(sent.get("user_data").as_string(), "#!/bin/sh\necho PAYLOAD-BODY\n")


def test_a_ruleset_of_our_name_in_another_region_does_not_count_and_one_with_rules_is_refused() raises:
    """Our ruleset name held in `region-b` only does not serve `region-a`: one
    is made there (the second request is a POST); a ruleset of our name that
    holds a rule is refused with the sentence naming it and the one rule, and
    nothing but reads is sent."""
    var elsewhere = _fixture("firewall_rulesets.json").replace('"region-a"', '"region-b"')
    var server = CannedServer.plain()
    server.on(_RULESETS, Reply.json(200, elsewhere))
    server.on(_MAKE_RULESET, Reply.json(200, _fixture("firewall_ruleset.json")))
    _empty_list(server)
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var first = _provider(server, "hp_other_region", 2)
    assert_true(_acquire(server, first, _ask()).is_accepted())
    assert_equal(server.seen()[1].method, "POST")

    var with_rule = (
        '{"data": [{"id": "rs-open", "name": "js-sched-one-noinbound",'
        ' "region": {"name": "region-a", "description": ""},'
        ' "rules": [{"protocol": "all", "source_network": "0.0.0.0/0", "description": ""}]}]}'
    )
    var second_server = CannedServer.plain()
    second_server.on(_RULESETS, Reply.json(200, with_rule))
    var second = _provider(second_server, "hp_rules", 2)
    assert_equal(
        _acquire(second_server, second, _ask()),
        _refused(
            RefusalCode.Denied,
            Reason.Firewall("firewall: the ruleset js-sched-one-noinbound holds 1 rules; it must hold none"),
        ),
    )
    assert_equal(_posts(second_server), 0)


def test_an_account_with_no_key_gets_one_made_by_the_api_and_the_private_half_is_not_kept() raises:
    """With no key in the account the provider makes one named for the
    scheduler (a body of the name alone), uses it in the launch, and neither
    the answer nor the provider's text holds the private half the API sent
    back."""
    var server = CannedServer.plain()
    _ruleset_ready(server)
    server.on(_KEYS, Reply.json(200, '{"data": []}'))
    server.on(_MAKE_KEY, Reply.json(200, _fixture("ssh_key_generated.json")))
    _empty_list(server)
    server.on(_LAUNCH, Reply.json(200, _fixture("launch.json")))
    var ctx = _account_key(server, "hp_no_key")
    var answer = _acquire(server, ctx, _ask())
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(String(answer).find("PRIVATE-CANARY").or_else(-1), -1)
    var want: List[String] = [_KEYS, _MAKE_KEY, _RULESETS, _LIST, _LAUNCH]
    _routes(server, want)
    assert_equal(server.seen()[1].body_text(), '{"name":"js-sched-one"}')
    assert_equal(_body(server, 4).get("ssh_key_names").element_at(0).as_string(), "js-sched-one")


def test_an_account_with_several_keys_and_none_named_is_refused_before_any_write() raises:
    """Two keys and none named for the scheduler is `Denied`/`SshKey` with the
    sentence naming the count; the server saw reads only."""
    var server = CannedServer.plain()
    server.on(_KEYS, Reply.json(200, _fixture("ssh_keys.json")))
    var ctx = _account_key(server, "hp_two_keys")
    assert_equal(
        _acquire(server, ctx, _ask()),
        _refused(RefusalCode.Denied, Reason.SshKey("provider.ssh_key: account has 2 keys; name one")),
    )
    assert_equal(_posts(server), 0)


def main() raises:
    test_the_provider_lists_then_launches_with_the_ownership_tags_and_name()
    test_statuses_and_codes_of_a_launch_become_the_provider_answers()
    test_a_launch_that_never_answers_is_unknown_at_the_limit()
    test_a_list_that_cannot_be_read_stops_the_launch()
    test_a_list_with_a_page_token_is_not_taken_for_everything()
    test_a_release_over_http_reads_terminates_one_id_and_reads_back()
    test_a_launch_posts_the_user_data_and_the_ruleset_ids_it_was_given()
    test_a_missing_ruleset_is_made_with_no_rules_in_the_region_and_attached_with_the_payload()
    test_a_ruleset_of_our_name_in_another_region_does_not_count_and_one_with_rules_is_refused()
    test_an_account_with_no_key_gets_one_made_by_the_api_and_the_private_half_is_not_kept()
    test_an_account_with_several_keys_and_none_named_is_refused_before_any_write()
    print("test_http_provider: PASS")
