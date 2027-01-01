# =============================================================================
# test_secrets.mojo: the boot payload (it can hold the network's secrets), the
# private half of a key the API makes and the API key appear in no text form of
# the client, the request, the answers, the fake's records or the errors.
#
# The port of what is testable of crates/js-provider-lambdalabs/tests/
# user_data_logging.rs and tests/logging.rs. Those two Rust binaries read the
# sink of the Rust `log` and `tracing` crates around the HTTP client; komira's
# `log` writes to stderr and offers no capture without an engine, so the
# lines the provider logs are not read here (they are built from fixed words
# and the offer's own facts, a point of review). What stays is every text form
# the Rust tests put in `shown`: the `Writable` of the request, the answers,
# the fake's launch and call records, the client and the key, the errors of
# failed calls, and what the server saw (the launch body does hold the payload,
# the requests do carry the key: so a clean text is not a missing secret).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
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
    Offer,
    PriceUnit,
    SchedulerId,
    Secret,
)
from js_types import Accelerator, ExecMode, Model, accelerator_of

from js_provider_lambdalabs import (
    ApiError,
    ApiKey,
    Architecture,
    Call,
    CannedServer,
    FakeLambda,
    HttpApi,
    InstanceId,
    InstanceTypeOffer,
    Region,
    Reply,
    Tag,
)
from js_provider_lambdalabs.config import ElasticConfig
from js_provider_lambdalabs.loopback import ServerLeg
from js_provider_lambdalabs.model import LaunchRequest
from js_provider_lambdalabs.options import OptionTable
from js_provider_lambdalabs.provider import LambdaProvider

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _SECRET = "JOIN-TOKEN-CANARY-5d2b"
comptime _PRIVATE = "PRIVATE-CANARY-7c1e"
comptime _KEY = "LLKEY-3f9a7c1e-canary-0b6d"
comptime _PATIENT_MS: Int = 30000
comptime _ID = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
comptime _NS_PER_S: UInt64 = 1_000_000_000

comptime _Provider = LambdaProvider[HttpApi, ManualClock]


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _key_file(dir_name: String, text: String) raises -> String:
    var dir = test_tmpdir() + "/" + dir_name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes((text + "\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


def _ask(acquire: String) raises -> AcquireRequest:
    var id = AcquireId.new(acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool="pool-a",
        name=HostName.derive(SchedulerId.new("sched-one"), id),
        offer=Offer(
            id="gpu_1x_h100_sxm5",
            zone=Optional[String]("region-a"),
            cpu_millis=8000,
            memory_bytes=UInt64(64) << 30,
            disk_bytes=UInt64(512) << 30,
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
        payload=BootPayload("#!/bin/sh\nprintf '%s' '" + String(_SECRET) + "' > /etc/token\n"),
    )


def _table() raises -> OptionTable:
    return OptionTable.parse('[[option]]\ninstance_type = "gpu_1x_h100_sxm5"\n')


def _account_key() raises -> ElasticConfig:
    return ElasticConfig.with_account_key(SchedulerId.new("sched-one"), 3).enable().live()


struct _AcquireLeg(ServerLeg):
    """One acquire of a provider, made on the client thread of a duet."""

    var provider: _Provider
    var request: AcquireRequest
    var answer: Optional[Acquired]

    def __init__(out self, var provider: _Provider, var request: AcquireRequest):
        self.provider = provider^
        self.request = request^
        self.answer = None

    def run(mut self) raises:
        self.answer = Optional[Acquired](self.provider.acquire(self.request))


def _contains(text: String, needle: String) -> Bool:
    return text.find(needle).or_else(-1) >= 0


def test_the_payload_and_a_made_keys_private_half_are_in_no_debug_text() raises:
    """Through the real client and through the in-memory account, the text
    forms of the request (it shows `BootPayload(***)`), of an accepted and of a
    refused answer, of the fake's launch log and call log hold neither the
    payload nor the private half the API sent back with a made key; and the two
    launch bodies the server saw do hold the payload, so the clean text is not
    a payload that never travelled."""
    var server = CannedServer.plain()
    server.on("GET /api/v1/ssh-keys", Reply.json(200, '{"data": []}'))
    server.on("POST /api/v1/ssh-keys", Reply.json(200, _fixture("ssh_key_generated.json")))
    server.on("GET /api/v1/firewall-rulesets", Reply.json(200, '{"data": []}'))
    server.on("POST /api/v1/firewall-rulesets", Reply.json(200, _fixture("firewall_ruleset.json")))
    server.on("GET /api/v1/instances", Reply.json(200, _fixture("instances_empty.json")))
    server.on("POST /api/v1/instance-operations/launch", Reply.json(200, _fixture("launch.json")))
    server.on("POST /api/v1/instance-operations/launch", Reply.json(400, _fixture("error_insufficient_capacity.json")))
    var api = HttpApi.connect(
        server.url("http"), ApiKey.from_file(_key_file("sec_payload", "an-api-key")), Optional[String](), _PATIENT_MS
    )
    var clock = ManualClock()
    var provider = _Provider.new(api^, clock.copy(), _table(), _account_key())
    var shown = String("")
    var request = _ask("acq-1")
    assert_true(_contains(String(request), "BootPayload(***)"))
    shown += String(request)
    var first = _AcquireLeg(provider.copy(), request^)
    server.serve(first)
    var accepted = first.answer.take()
    assert_true(accepted.is_accepted(), String(accepted))
    shown += String(accepted)
    # The second launch is refused by the API; the refusal is quoted nowhere
    # with the request in it.
    clock.advance_ns(12 * _NS_PER_S)
    var second = _AcquireLeg(provider.copy(), _ask("acq-2"))
    server.serve(second)
    var refused = second.answer.take()
    assert_true(refused.is_refused(), String(refused))
    shown += String(refused)

    # The same payload through the in-memory account: its launch log and call
    # log.
    var fake = FakeLambda()
    var regions = List[Region]()
    regions.append(Region("region-a", ""))
    var types = List[InstanceTypeOffer]()
    types.append(
        InstanceTypeOffer(
            name="gpu_1x_h100_sxm5",
            description="",
            gpu_description="",
            price_cents_per_hour=UInt64(75),
            vcpus=8,
            memory_gib=64,
            storage_gib=512,
            gpus=1,
            architecture=Architecture.X86_64(),
            regions=regions^,
        )
    )
    fake.set_offers(types^)
    var local = LambdaProvider[FakeLambda, ManualClock].new(fake.copy(), ManualClock(), _table(), _account_key())
    var answer = local.acquire(_ask("acq-3"))
    assert_true(answer.is_accepted(), String(answer))
    # The fake did receive the text, for a test to check; its text forms do not
    # show it.
    assert_true(_contains(fake.launches()[0].user_data().value(), _SECRET))
    shown += String(fake.launches()[0]) + String(answer)
    for call in fake.calls():
        shown += String(call)
    assert_false(_contains(shown, _SECRET), "the payload is in a text form")
    assert_false(_contains(shown, _PRIVATE), "a private key is in a text form")

    var bodies = List[String]()
    for seen in server.seen():
        if seen.method == "POST" and seen.target.endswith("/launch"):
            bodies.append(seen.body_text())
    assert_equal(len(bodies), 2)
    for body in bodies:
        assert_true(_contains(body, _SECRET), "the launch body lacks the payload")
        assert_false(_contains(body, _PRIVATE))


def test_the_api_key_is_in_no_text_of_the_client_or_its_errors() raises:
    """With a key whose text is a canary, the text forms of the key, of the
    client, of the results of the five calls (the answers and the errors of
    the failed ones: a throttle, a 404, a refused launch and terminate) and of
    a setup error hold neither the canary nor an authorization value, while
    every request the server saw did carry `Bearer <key>`."""
    var server = CannedServer.plain()
    server.on("GET /api/v1/instance-types", Reply.json(200, _fixture("instance_types.json")))
    server.on("GET /api/v1/instances", Reply.json(429, _fixture("error_rate_limited.json")))
    server.on("GET /api/v1/instances/" + String(_ID), Reply.json(404, _fixture("error_object_does_not_exist.json")))
    server.on("POST /api/v1/instance-operations/launch", Reply.json(200, _fixture("launch.json")))
    server.on("POST /api/v1/instance-operations/terminate", Reply.json(400, _fixture("error_insufficient_capacity.json")))
    var key = ApiKey.from_file(_key_file("sec_key", _KEY))
    var shown = String(key)
    var api = HttpApi.connect(server.url("http"), key, Optional[String](), _PATIENT_MS)
    shown += String(api)
    var id = InstanceId.new(_ID)
    var types = server.ask(api, Call.InstanceTypes)
    assert_false(Bool(types.error))
    shown += String(len(types.offers))
    var listed = server.ask(api, Call.ListInstances)
    shown += String(listed.error.value())
    var read = server.ask(api, Call.GetInstance, Optional[InstanceId](id.copy()))
    shown += String(read.error.value())
    var ended = server.ask(api, Call.Terminate, Optional[InstanceId](id.copy()))
    shown += String(ended.error.value())
    var launch = LaunchRequest(
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="fixture-key",
        name="js-0123456789ab-000000000001",
        tags=List[Tag](),
        user_data=Optional[Secret](),
        firewall_ruleset_ids=List[String](),
    )
    shown += String(launch)

    var setup_failed = False
    try:
        _ = HttpApi.connect("not a url", key, Optional[String](), _PATIENT_MS)
    except e:
        setup_failed = True
        shown += String(e)
    assert_true(setup_failed)

    var seen = server.seen()
    assert_equal(len(seen), 4)
    for request in seen:
        assert_equal(request.header("authorization").value(), "Bearer " + String(_KEY))
    assert_false(_contains(shown, _KEY), "the key is in a text form")
    assert_false(_contains(shown, "Bearer "), "an authorization value is in a text form")


def test_the_launch_request_text_hides_the_user_data() raises:
    """The text form of a launch request is the whole of its fields with the
    user data as `Some(***)`, by exact text, and the text of one with none says
    `None`."""
    var tags = List[Tag]()
    tags.append(Tag("k", "v"))
    var ids: List[String] = ["rs-1"]
    var request = LaunchRequest(
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="fixture-key",
        name="box",
        tags=tags^,
        user_data=Optional[Secret](Secret(String(_SECRET))),
        firewall_ruleset_ids=ids^,
    )
    assert_equal(
        String(request),
        'LaunchRequest { region: "region-a", instance_type: "gpu_1x_h100_sxm5", ssh_key: "fixture-key", name: "box",'
        ' tags: [Tag { key: "k", value: "v" }], user_data: Some(***), firewall_ruleset_ids: ["rs-1"] }',
    )
    var plain = LaunchRequest(
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="fixture-key",
        name="box",
        tags=List[Tag](),
        user_data=Optional[Secret](),
        firewall_ruleset_ids=List[String](),
    )
    assert_equal(
        String(plain),
        'LaunchRequest { region: "region-a", instance_type: "gpu_1x_h100_sxm5", ssh_key: "fixture-key", name: "box",'
        " tags: [], user_data: None, firewall_ruleset_ids: [] }",
    )


def main() raises:
    test_the_payload_and_a_made_keys_private_half_are_in_no_debug_text()
    test_the_api_key_is_in_no_text_of_the_client_or_its_errors()
    test_the_launch_request_text_hides_the_user_data()
    print("test_secrets: PASS")
