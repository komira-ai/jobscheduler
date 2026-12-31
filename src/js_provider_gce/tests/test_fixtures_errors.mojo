# =============================================================================
# test_fixtures_errors.mojo: the error answers of the Compute Engine and Cloud
# Billing APIs, one file each in tests/fixtures/api, read by the package's own
# client.
#
# The port of the three tests of crates/js-provider-gce/tests/fixtures_parse/
# errors.rs. The HTTP status of an error file is not part of the file: the test
# passes it with the file's bytes, as the cloud sends it in the status line.
# The scripted transport of the Rust crate is a server on the loopback address
# (port 0). See test_credential.mojo for the API and test_http_wire.mojo for how
# an error answer is told. The third test also reads three answers of the
# catalog's other fixtures (the two pages of machine types and the accelerator
# types), which this file stages with the error files.
#
# Catches: a throttle read as a refusal, a server error read as a denial, a
# quota answer read as a denial, an answer whose first reason is not the one
# read, the evidence of "gone" being any other failure, a Billing error read as
# an answer with no reason, a throttle read as a plain refusal, and a failure of
# the catalog that is an empty catalog.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_lambdalabs.loopback import ServerLeg

from js_elastic import AcquireId, Acquired, Reason, Refusal, RefusalCode, SchedulerId

from js_provider_gce.catalog import CatalogAnswer, GceCatalog, GceCatalogSettings
from js_provider_gce.credential import Credentials, TokenTime
from js_provider_gce.error import ApiError, ErrorReason
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.launch import (
    HostMaintenance,
    ImagePath,
    InsertRequest,
    InstanceId,
    InstanceKey,
    InstanceName,
    InstanceRef,
    Label,
    NetworkInterface,
    Payload,
    ProvisioningModel,
    RequestId,
    Scheduling,
    TerminationAction,
)
from js_provider_gce.log import GceLog
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import AttachedAccelerator, MachineTypeName, Project, Region, Zone
from js_provider_gce.refusal import launch_answer

comptime _DIR: String = "src/js_provider_gce/tests/fixtures/api/"
comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _COMPUTE = "/compute/v1/projects/example-project"
comptime _ZONE_PATH = "/compute/v1/projects/example-project/zones/us-central1-a"
comptime _SKUS = "GET /v1/services/6F81-5844-456A/skus?currencyCode=USD&pageSize=5000"
comptime _INSTANCE_ID = "1234567890123456789"
comptime _ZONE_A = "us-central1-a"
comptime _ZONE_B = "us-central1-b"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _project() raises -> Project:
    return Project.new("example-project")


def _server() raises -> CannedServer:
    var server = CannedServer.plain()
    var token = '{"access_token":"example-access-token","expires_in":3600,"token_type":"Bearer"}'
    server.on(_TOKEN_ROUTE, Reply.json(200, token))
    return server^


def _client(server: CannedServer) raises -> HttpGce:
    return HttpGce.new(
        Credentials.metadata_at(String("127.0.0.1:", Int(server.port()))),
        Endpoints.at("127.0.0.1", server.port()),
        _PATIENT_MS,
        TokenTime.manual(_NOW),
    )


def _api_requests(server: CannedServer) -> List[Seen]:
    var out = List[Seen]()
    for seen in server.seen():
        if seen.target.startswith("/compute/") or seen.target.startswith("/v1/"):
            out.append(seen.copy())
    return out^


def _insert_request() raises -> InsertRequest:
    var labels = List[Label]()
    labels.append(Label(key="js-scheduler", value="example-scheduler"))
    return InsertRequest(
        project=_project(),
        zone=Zone.new(_ZONE_A),
        name=InstanceName.new("js-0123456789ab-fedcba987654").value().copy(),
        machine_type=MachineTypeName("n1-standard-4"),
        scheduling=Scheduling(
            provisioning_model=ProvisioningModel.Standard,
            on_host_maintenance=HostMaintenance.Terminate,
            automatic_restart=False,
            termination_action=Optional[TerminationAction](),
            max_run_duration_s=Optional[UInt64](),
        ),
        image=ImagePath.new("projects/example-project/global/images/js-agent-x86").value().copy(),
        disk_size_gb=Optional[UInt64](),
        accelerators=Optional[AttachedAccelerator](),
        labels=labels^,
        payload=Payload("REDACTED-BOOT-PAYLOAD"),
        network=NetworkInterface(
            network="global/networks/default", subnetwork="regions/us-central1/subnetworks/default"
        ),
        request_id=RequestId.derive(AcquireId.new("acquire-0001"), SchedulerId.new("example-scheduler")),
    )


def _by_id() raises -> InstanceRef:
    return InstanceRef(
        project=_project(),
        zone=Zone.new(_ZONE_A),
        instance=InstanceKey.Id(InstanceId.new(_INSTANCE_ID).value().copy()),
    )


def _insert_route() raises -> String:
    return "POST " + _ZONE_PATH + "/instances?requestId=" + _insert_request().request_id.as_str()


def _refused(code: RefusalCode, reason: String) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=Reason.Api(reason)))


def _throttled(reason: String) -> ApiError:
    return ApiError.Throttled(ErrorReason.new(reason))


def _denied(reason: String) -> ApiError:
    return ApiError.Denied(ErrorReason.new(reason))


def _refusal(reason: String) -> ApiError:
    return ApiError.Refused(ErrorReason.new(reason))


def _insert_failure(code: Int, fixture: String) raises -> ApiError:
    """The error an `instances.insert` that gets the file `fixture` at HTTP
    status `code` fails with, after one request."""
    var server = _server()
    server.on(_insert_route(), Reply.json(code, _fixture(fixture)))
    var got = ask(server, _client(server), Ask.insert(_insert_request()))
    assert_true(Bool(got.error), fixture)
    assert_equal(len(_api_requests(server)), 1, fixture)
    return got.error.value().copy()


def _case(code: Int, fixture: String, error: ApiError, launch: Acquired) raises:
    var got = _insert_failure(code, fixture)
    assert_true(got == error, fixture + ": " + String(got))
    assert_equal(launch_answer(got), launch, fixture)


def test_every_compute_error_answer_is_the_api_error_and_launch_answer_its_reason_makes() raises:
    """For each error answer of the Compute Engine API, an `instances.insert`
    that gets it fails with exactly the `ApiError` the answer's HTTP status and
    first `errors[].reason` make, and the launch answer for that error is the
    one the acquire acts on: 404 `notFound` and 400 `invalid` are refused as a
    shape error; 403 `quotaExceeded` is refused as a quota, so the engine
    passes over the machine type; 403 `forbidden` and 401 `authError` are
    refused as denied; 403 and 429 `rateLimitExceeded` are throttles, and 409
    `alreadyExists`, 400 `badRequest`, 503 `backendError` and 500
    `internalError` are plain refusals; all five leave the launch unknown,
    since the insert may have landed."""
    _case(404, "error_not_found_404.json", _refusal("notFound"), _refused(RefusalCode.Shape, "notFound"))
    _case(409, "error_already_exists_409.json", _refusal("alreadyExists"), Acquired.Unknown())
    _case(403, "error_rate_limit_exceeded_403.json", _throttled("rateLimitExceeded"), Acquired.Unknown())
    _case(429, "error_rate_limit_exceeded_429.json", _throttled("rateLimitExceeded"), Acquired.Unknown())
    _case(403, "error_quota_exceeded_403.json", _refusal("quotaExceeded"), _refused(RefusalCode.Quota, "quotaExceeded"))
    _case(403, "error_forbidden_403.json", _denied("forbidden"), _refused(RefusalCode.Denied, "forbidden"))
    _case(401, "error_auth_error_401.json", _denied("authError"), _refused(RefusalCode.Denied, "authError"))
    _case(400, "error_invalid_400.json", _refusal("invalid"), _refused(RefusalCode.Shape, "invalid"))
    _case(400, "error_bad_request_400.json", _refusal("badRequest"), Acquired.Unknown())
    _case(503, "error_backend_error_503.json", _refusal("backendError"), Acquired.Unknown())
    _case(500, "error_internal_error_500.json", _refusal("internalError"), Acquired.Unknown())


def _failure_of(method: String, route: String, code: Int, fixture: String, call: Ask) raises -> ApiError:
    var server = _server()
    server.on(method + " " + route, Reply.json(code, _fixture(fixture)))
    var got = ask(server, _client(server), call)
    assert_true(Bool(got.error), fixture)
    return got.error.value().copy()


def test_only_the_documented_reasons_say_not_found_and_already_exists() raises:
    """A 404 `notFound` answer to `instances.get` and to `instances.delete` is
    the error that says the instance does not exist, and the 409
    `alreadyExists` answer to an insert is the error that says the name is
    taken; no other fixture answer is either."""
    var route = _ZONE_PATH + "/instances/" + _INSTANCE_ID
    var missing = _failure_of("GET", route, 404, "error_not_found_404.json", Ask.get(_by_id()))
    assert_true(missing.is_not_found())
    assert_false(missing.is_already_exists())
    var gone = _failure_of("DELETE", route, 404, "error_not_found_404.json", Ask.delete(_by_id()))
    assert_true(gone.is_not_found())
    var taken = _insert_failure(409, "error_already_exists_409.json")
    assert_true(taken.is_already_exists())
    assert_false(taken.is_not_found())
    var busy = _failure_of("GET", route, 503, "error_backend_error_503.json", Ask.get(_by_id()))
    assert_false(busy.is_not_found())
    assert_false(busy.is_already_exists())


struct _CatalogLeg(ServerLeg):
    """The catalog's call, made on the client thread of a duet."""

    var catalog: GceCatalog[HttpGce]
    var answer: Optional[CatalogAnswer]
    var failure: Optional[String]

    def __init__(out self, var catalog: GceCatalog[HttpGce]):
        self.catalog = catalog^
        self.answer = None
        self.failure = None

    def run(mut self) raises:
        try:
            self.answer = Optional[CatalogAnswer](self.catalog.catalog())
        except e:
            self.failure = Optional[String](String(e))


def _catalog_failure(code: Int, fixture: String) raises -> String:
    """The message of the failure of the catalog over a server whose machine
    types and accelerator types are the fixtures and whose SKU list answers the
    file `fixture` at HTTP status `code`."""
    var server = _server()
    var types = "GET " + _COMPUTE + "/aggregated/machineTypes?maxResults=500"
    server.on(types, Reply.json(200, _fixture("machine_types_aggregated_page1.json")))
    server.on(
        types + "&pageToken=EXAMPLE-PAGE-TOKEN-1",
        Reply.json(200, _fixture("machine_types_aggregated_page2.json")),
    )
    server.on(
        "GET " + _COMPUTE + "/aggregated/acceleratorTypes?maxResults=500",
        Reply.json(200, _fixture("accelerator_types_aggregated.json")),
    )
    server.on(_SKUS, Reply.json(code, _fixture(fixture)))
    var zones: List[String] = [_ZONE_A, _ZONE_B]
    var purchase: List[String] = ["on-demand"]
    var allowed: List[String] = ["n1-standard-4"]
    var settings = GceCatalogSettings.new("example-project", zones, purchase, Optional[List[String]](allowed^))
    var leg = _CatalogLeg(GceCatalog[HttpGce](_client(server), settings^, GceLog.silent()))
    server.serve(leg)
    assert_false(Bool(leg.answer), fixture + ": a failed catalog is never an answer")
    assert_true(Bool(leg.failure), fixture)
    return leg.failure.value()


def _billing(code: Int, fixture: String) raises -> ApiError:
    var server = _server()
    server.on(_SKUS, Reply.json(code, _fixture(fixture)))
    var region = Zone.new(_ZONE_A).region()
    var got = ask(server, _client(server), Ask.prices(region))
    assert_true(Bool(got.error), fixture)
    return got.error.value().copy()


def test_cloud_billing_errors_are_read_from_their_status() raises:
    """The Cloud Billing errors, which carry a `google.rpc` status and no
    `errors` list, are read from the status: 403 `PERMISSION_DENIED` is a
    denial and 429 `RESOURCE_EXHAUSTED` is a throttle under the reason
    `RATE_LIMIT_EXCEEDED` (the HTTP status makes it one). Through the catalog
    the failure names the call and the reason, and is never an empty catalog;
    the launch answers are a denial refusal and unknown."""
    var denial = _billing(403, "error_billing_permission_denied_403.json")
    assert_true(denial == _denied("PERMISSION_DENIED"))
    assert_equal(launch_answer(denial), _refused(RefusalCode.Denied, "PERMISSION_DENIED"))
    var slow = _billing(429, "error_billing_resource_exhausted_429.json")
    assert_true(slow == _throttled("RATE_LIMIT_EXCEEDED"))
    assert_equal(launch_answer(slow), Acquired.Unknown())
    assert_equal(
        _catalog_failure(403, "error_billing_permission_denied_403.json"),
        "services.skus.list failed: denied (PERMISSION_DENIED)",
    )
    assert_equal(
        _catalog_failure(429, "error_billing_resource_exhausted_429.json"),
        "services.skus.list failed: throttled (RATE_LIMIT_EXCEEDED)",
    )


def main() raises:
    test_every_compute_error_answer_is_the_api_error_and_launch_answer_its_reason_makes()
    test_only_the_documented_reasons_say_not_found_and_already_exists()
    test_cloud_billing_errors_are_read_from_their_status()
    print("test_fixtures_errors: PASS")
