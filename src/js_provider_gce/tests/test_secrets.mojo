# =============================================================================
# test_secrets.mojo: no key, token, assertion or payload reaches a written
# form, an error or a log line, and no error holds a byte of the cloud's answer.
#
# The port of credentials_never_appear_in_debug_or_logs of crates/
# js-provider-gce/tests/secrets/secrets.rs, split in six: the key, the tokens
# (and the log), the assertion, the payload, the written form of the client and
# the bodies of error answers; each of the first five asserts that the secrets
# of one kind are in no text, and the written forms and error texts of the
# cases are compared by exact equality. The Rust test also read the log lines
# of a dry-run acquire; the provider and its log are the provider's tests
# (test_acquire*.mojo), and the log read here is the catalog's. The scripted
# transport of the Rust crate is a server on the loopback address (port 0); a
# service account's token address is the exchange route of that server. See
# test_credential.mojo for the API.
#
# The API these tests assume, besides those: `GceLog.capturing()` and
# `lines(self) -> List[String]` (log.mojo; a copy of a `GceLog` is the same
# log); the written forms are the ones the tests of error.mojo and
# credential.mojo give (`denied (<reason>)`, `the call timed out`, `no
# credential is available`, `the answer cannot be read: <text>`,
# `ServiceAccount(<email>)`, `Payload(<n> bytes)`, `HttpGce`).
#
# Catches: a written form, an error or a log line that prints a key, a token,
# an assertion and its signature, the boot payload, or text of the cloud's
# answer (which may echo the request).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from js_provider_lambdalabs.loopback import ServerLeg

from js_elastic import AcquireId, SchedulerId

from js_provider_gce.catalog import CatalogAnswer, GceCatalog, GceCatalogSettings
from js_provider_gce.credential import KEY_FILE_VARIABLE, CredentialError, Credentials, TokenTime
from js_provider_gce.error import ApiError
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.launch import (
    HostMaintenance,
    ImagePath,
    InsertRequest,
    InstanceKey,
    InstanceName,
    InstanceRef,
    Label,
    ListFilter,
    NetworkInterface,
    OperationRef,
    Payload,
    ProvisioningModel,
    RequestId,
    Scheduling,
    TerminationAction,
)
from js_provider_gce.log import GceLog
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import AttachedAccelerator, MachineTypeName, Project, Zone
from gcp_core import MapEnv, MapFiles

comptime _DIR: String = "src/js_provider_gce/tests/fixtures/"
comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _EXCHANGE_ROUTE = "POST /token"
comptime _ZONE_PATH = "/compute/v1/projects/sample-project/zones/region-one-a"
comptime _INSTANCE_ROUTE = "GET /compute/v1/projects/sample-project/zones/region-one-a/instances/js-vm-one"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _EMAIL = "tester@sample-project.iam.gserviceaccount.com"
# The payload of the insert: a made-up join token.
comptime _PAYLOAD = "TOPSECRETPAYLOAD0123456789"
# The access token the service account's exchange answers.
comptime _SERVICE_TOKEN = "TOPSECRETSERVICETOKEN0123456789"
# The access token the metadata server answers in a malformed answer.
comptime _METADATA_TOKEN = "TOPSECRETMETADATATOKEN0123456789"
# The token the metadata server answers in a good one.
comptime _TOKEN = "example-access-token"


def _fixture() raises -> String:
    with open(_DIR + "credential/test-key.json", "r") as f:
        return f.read()


def _key_material() raises -> String:
    """A stretch of the fixture's private key, in the form it has in the key
    file."""
    var pem = parse_json_value(_fixture()).get("private_key").as_string()
    var lines = pem.split("\n")
    return String(lines[3])


def _authority(server: CannedServer) raises -> String:
    return String("127.0.0.1:", Int(server.port()))


def _exchange_body() -> String:
    return String('{"access_token":"', _SERVICE_TOKEN, '","expires_in":3600,"token_type":"Bearer"}')


def _echoing() -> String:
    return String('{"error":{"message":"', _PAYLOAD, " ", _SERVICE_TOKEN, '"}}')


def _members_with(text: String, key: String, value: String) raises -> String:
    var doc = parse_json_value(text)
    var out = JsonValue.empty_object()
    for i in range(doc.num_members()):
        if doc.key_at(i) == key:
            out.set_member(key, JsonValue.from_string(value))
        else:
            out.set_member(doc.key_at(i), doc.value_at(i))
    return out.serialize()


def _service_credentials(server: CannedServer) raises -> Credentials:
    """The fixture key whose token address is the exchange route of `server`."""
    var env = MapEnv()
    env.set(KEY_FILE_VARIABLE, "key-dir/key.json")
    var files = MapFiles()
    files.put("key-dir/key.json", _members_with(_fixture(), "token_uri", String("http://", _authority(server), "/token")))
    return Credentials.from_sources(env, files)


def _service_client(server: CannedServer, limit_ms: Int) raises -> HttpGce:
    return HttpGce.new(
        _service_credentials(server), Endpoints.at("127.0.0.1", server.port()), limit_ms, TokenTime.manual(_NOW)
    )


def _metadata_client(server: CannedServer, limit_ms: Int) raises -> HttpGce:
    return HttpGce.new(
        Credentials.metadata_at(_authority(server)),
        Endpoints.at("127.0.0.1", server.port()),
        limit_ms,
        TokenTime.manual(_NOW),
    )


def _by_name() raises -> InstanceRef:
    return InstanceRef(
        project=Project.new("sample-project"),
        zone=Zone.new("region-one-a"),
        instance=InstanceKey.Name(InstanceName.new("js-vm-one").value().copy()),
    )


def _request_id() raises -> RequestId:
    return RequestId.derive(AcquireId.new("acquire-1"), SchedulerId.new("scheduler-1"))


def _insert_request() raises -> InsertRequest:
    return InsertRequest(
        project=Project.new("sample-project"),
        zone=Zone.new("region-one-a"),
        name=InstanceName.new("js-vm-one").value().copy(),
        machine_type=MachineTypeName("q9-standard-2"),
        scheduling=Scheduling(
            provisioning_model=ProvisioningModel.Standard,
            on_host_maintenance=HostMaintenance.Terminate,
            automatic_restart=False,
            termination_action=Optional[TerminationAction](),
            max_run_duration_s=Optional[UInt64](60),
        ),
        image=ImagePath.new("projects/image-project/global/images/js-agent-x86").value().copy(),
        disk_size_gb=Optional[UInt64](),
        accelerators=Optional[AttachedAccelerator](),
        labels=List[Label](),
        payload=Payload(_PAYLOAD),
        network=NetworkInterface(
            network="global/networks/default", subnetwork="regions/region-one/subnetworks/default"
        ),
        request_id=_request_id(),
    )


def _insert_route() raises -> String:
    return "POST " + _ZONE_PATH + "/instances?requestId=" + _request_id().as_str()


def _form_value(body: String, name: String) -> String:
    for pair in body.split("&"):
        var text = String(pair)
        var at = text.find("=").or_else(-1)
        if at >= 0 and String(text[byte=0:at]) == name:
            return String(text[byte = at + 1 : text.byte_length()])
    return String("")


def _secrets() raises -> List[String]:
    var out = List[String]()
    out.append(_key_material())
    out.append(_PAYLOAD)
    out.append(_SERVICE_TOKEN)
    out.append(_METADATA_TOKEN)
    out.append(_TOKEN)
    return out^


def _assert_clean(text: String, secrets: List[String]) raises:
    for secret in secrets:
        assert_false(secret in text, secret + " appears in " + text)


def _error_of(got: Asked) raises -> String:
    assert_true(Bool(got.error))
    return String(got.error.value())


def test_the_key_never_appears_in_the_written_form_of_a_credential_or_an_error() raises:
    """The private key is in the written form of no credential and no error of
    the key file: a credential is written with its account's email, and each
    error of a key file is written as its sentence, by exact equality."""
    var secrets = _secrets()
    var server = CannedServer.plain()
    var credentials = _service_credentials(server)
    assert_equal(String(credentials), "ServiceAccount(" + _EMAIL + ")")
    assert_equal(String(Credentials.metadata_at("127.0.0.1:1")), "MetadataServer")
    var prefix = String(KEY_FILE_VARIABLE, ": ")
    assert_equal(
        String(CredentialError.Read("no such file")),
        prefix + "the key file cannot be read (no such file)",
    )
    assert_equal(String(CredentialError.NotJson()), prefix + "the key file is not JSON")
    assert_equal(String(CredentialError.NotServiceAccount()), prefix + "the key file is not a service-account key")
    assert_equal(
        String(CredentialError.Missing("client_email")),
        prefix + "the service-account key has no text field client_email",
    )
    assert_equal(String(CredentialError.BadPrivateKey()), prefix + "the private_key is not an RSA PKCS#8 PEM key")
    _assert_clean(String(credentials), secrets)
    var errors = List[ApiError]()
    errors.append(ApiError.answered("rateLimitExceeded"))
    errors.append(ApiError.answered("forbidden"))
    errors.append(ApiError.answered("notFound"))
    errors.append(ApiError.Transport("the connection failed"))
    errors.append(ApiError.Unreadable("a field is missing"))
    errors.append(ApiError.Incomplete())
    errors.append(ApiError.Timeout())
    errors.append(ApiError.NoCredential())
    for error in errors:
        _assert_clean(String(error), secrets)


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


def test_a_token_never_appears_in_an_error_or_a_log_line() raises:
    """An access token, from the service account's exchange or the metadata
    server, is in no error and no log line, whether the call fails with an
    answer that echoes it, a refused credential, a malformed token answer, or
    the catalog that logs while it fails."""
    var secrets = _secrets()
    # A service account whose API answer echoes the payload and the token.
    var echoing = CannedServer.plain()
    echoing.on(_EXCHANGE_ROUTE, Reply.json(200, _exchange_body()))
    echoing.on(_INSTANCE_ROUTE, Reply.json(500, _echoing()))
    var first = _error_of(ask(echoing, _service_client(echoing, _PATIENT_MS), Ask.get(_by_name())))
    assert_equal(first, "the answer cannot be read: an error answer with no reason (HTTP 500)")
    _assert_clean(first, secrets)
    # The metadata server's API answer is a refused credential that echoes them.
    var denied = CannedServer.plain()
    denied.on(_TOKEN_ROUTE, Reply.json(200, '{"access_token":"' + _TOKEN + '","expires_in":3600}'))
    denied.on(_INSTANCE_ROUTE, Reply.json(401, _echoing()))
    var second = _error_of(ask(denied, _metadata_client(denied, _PATIENT_MS), Ask.get(_by_name())))
    assert_equal(second, "denied (UNAUTHENTICATED)")
    _assert_clean(second, secrets)
    # A malformed token answer: the token it holds is never repeated.
    var malformed = CannedServer.plain()
    malformed.on(_TOKEN_ROUTE, Reply.json(200, '{"access_token":"' + _METADATA_TOKEN + '"}'))
    var third = _error_of(ask(malformed, _metadata_client(malformed, _PATIENT_MS), Ask.get(_by_name())))
    assert_equal(third, "no credential is available")
    _assert_clean(third, secrets)
    # The catalog, which logs: its failure and its log hold none of them.
    var server = CannedServer.plain()
    server.on(_TOKEN_ROUTE, Reply.json(200, '{"access_token":"' + _TOKEN + '","expires_in":3600}'))
    server.on(
        "GET /compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500",
        Reply.json(500, _echoing()),
    )
    var zones: List[String] = ["region-one-a"]
    var purchase: List[String] = ["on-demand"]
    var settings = GceCatalogSettings.new("sample-project", zones, purchase, Optional[List[String]]())
    var log = GceLog.capturing()
    var leg = _CatalogLeg(GceCatalog[HttpGce](_metadata_client(server, _PATIENT_MS), settings^, log.copy()))
    server.serve(leg)
    assert_true(Bool(leg.failure))
    assert_equal(
        leg.failure.value(),
        "machineTypes.aggregatedList failed: the answer cannot be read: an error answer with no reason (HTTP 500)",
    )
    _assert_clean(leg.failure.value(), secrets)
    for line in log.lines():
        _assert_clean(line, secrets)


def test_an_assertion_never_appears_in_an_error() raises:
    """The signed assertion of a service account, and its signature, are in no
    error: an exchange the cloud refuses with a body that echoes them is
    `NoCredential` and nothing else."""
    var server = CannedServer.plain()
    server.on(_EXCHANGE_ROUTE, Reply.json(400, _echoing()))
    var error = _error_of(ask(server, _service_client(server, _PATIENT_MS), Ask.get(_by_name())))
    assert_equal(error, "no credential is available")
    var seen = server.seen()
    assert_equal(len(seen), 1)
    var assertion = _form_value(seen[0].body_text(), "assertion")
    var parts = assertion.split(".")
    assert_equal(len(parts), 3)
    var signature = String(parts[2])
    assert_true(signature.byte_length() > 100, "the assertion was signed")
    var secrets = _secrets()
    secrets.append(assertion)
    secrets.append(signature)
    _assert_clean(error, secrets)


def test_a_payload_never_appears_in_a_log_line_or_an_error() raises:
    """The boot payload of an insert is in no error whatever the call fails
    with (a refusal, an answer that echoes it, a timeout, an answer that is not
    JSON), its written form counts its bytes and nothing more, and a successful
    insert is a success."""
    var secrets = _secrets()
    assert_equal(String(Payload(_PAYLOAD)), "Payload(26 bytes)")
    var request = _insert_request()
    var route = _insert_route()
    var operation = String(
        '{"name":"operation-one","zone":"zones/region-one-a","status":"PENDING"}'
    )
    var ok = CannedServer.plain()
    ok.on(_EXCHANGE_ROUTE, Reply.json(200, _exchange_body()))
    ok.on(route, Reply.json(200, operation))
    var done = ask(ok, _service_client(ok, _PATIENT_MS), Ask.insert(request))
    assert_false(Bool(done.error))
    var refused = CannedServer.plain()
    refused.on(_EXCHANGE_ROUTE, Reply.json(200, _exchange_body()))
    refused.on(route, Reply.json(403, '{"error":{"errors":[{"reason":"forbidden","message":"' + _PAYLOAD + '"}]}}'))
    assert_equal(_error_of(ask(refused, _service_client(refused, _PATIENT_MS), Ask.insert(request))), "denied (forbidden)")
    var echoing = CannedServer.plain()
    echoing.on(_EXCHANGE_ROUTE, Reply.json(200, _exchange_body()))
    echoing.on(route, Reply.json(500, _echoing()))
    var echoed = _error_of(ask(echoing, _service_client(echoing, _PATIENT_MS), Ask.insert(request)))
    assert_equal(echoed, "the answer cannot be read: an error answer with no reason (HTTP 500)")
    _assert_clean(echoed, secrets)
    var hanging = CannedServer.plain()
    hanging.on(_EXCHANGE_ROUTE, Reply.json(200, _exchange_body()))
    hanging.on(route, Reply.hang())
    var timed_out = _error_of(ask(hanging, _service_client(hanging, 300), Ask.insert(request)))
    assert_equal(timed_out, "the call timed out")
    var plain = CannedServer.plain()
    plain.on(_EXCHANGE_ROUTE, Reply.json(200, _exchange_body()))
    plain.on(route, Reply.json(200, _PAYLOAD + " " + _SERVICE_TOKEN + " is not json"))
    var unreadable = _error_of(ask(plain, _service_client(plain, _PATIENT_MS), Ask.insert(request)))
    assert_true(unreadable.startswith("the answer cannot be read: "))
    _assert_clean(unreadable, secrets)


def test_the_written_form_of_the_client_names_nothing() raises:
    """The written form of a client, over a service account or the metadata
    server, is its type and nothing else: no email, no key, no address."""
    var server = CannedServer.plain()
    assert_equal(String(_service_client(server, _PATIENT_MS)), "HttpGce")
    assert_equal(String(_metadata_client(server, _PATIENT_MS)), "HttpGce")


def test_error_texts_hold_no_body_bytes_of_the_cloud() raises:
    """An error is written from the status and the reason, never from the
    message of the answer: five answers whose message is a text of the test are
    each written in full by exact equality, and the message is in none."""
    var message = "private message of the cloud"
    var cases = List[Int]()
    var reasons: List[String] = ["forbidden", "notFound", "rateLimitExceeded", "quotaExceeded", "backendError"]
    var codes: List[Int] = [403, 404, 429, 403, 503]
    var written: List[String] = [
        "denied (forbidden)",
        "refused (notFound)",
        "throttled (rateLimitExceeded)",
        "refused (quotaExceeded)",
        "refused (backendError)",
    ]
    for i in range(5):
        var body = String(
            '{"error":{"code":',
            codes[i],
            ',"message":"',
            message,
            '","errors":[{"reason":"',
            reasons[i],
            '","message":"',
            message,
            '"}]}}',
        )
        var server = CannedServer.plain()
        server.on(_TOKEN_ROUTE, Reply.json(200, '{"access_token":"' + _TOKEN + '","expires_in":3600}'))
        server.on(_INSTANCE_ROUTE, Reply.json(codes[i], body))
        var text = _error_of(ask(server, _metadata_client(server, _PATIENT_MS), Ask.get(_by_name())))
        assert_equal(text, written[i])
        assert_false(message in text)


def main() raises:
    test_the_key_never_appears_in_the_written_form_of_a_credential_or_an_error()
    test_a_token_never_appears_in_an_error_or_a_log_line()
    test_an_assertion_never_appears_in_an_error()
    test_a_payload_never_appears_in_a_log_line_or_an_error()
    test_the_written_form_of_the_client_names_nothing()
    test_error_texts_hold_no_body_bytes_of_the_cloud()
    print("test_secrets: PASS")
