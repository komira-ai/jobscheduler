# =============================================================================
# test_credential.mojo: where the access token comes from: the metadata
# server, or the key file of a service account that
# `GOOGLE_APPLICATION_CREDENTIALS` names; how a token is kept; and what every
# failure of the token call is.
#
# The port of the eleven tests of crates/js-provider-gce/tests/http/
# credential.rs, except that the scripted transport of the Rust crate is a
# server on the loopback address (port 0) and the environment and the files
# are komira's `MapEnv` and `MapFiles`. The child-process case of
# the_standard_credential_is_the_key_file_the_variable_names is replaced by the
# `MapEnv` cases of the first three tests: `Credentials.standard()` is one line
# over `ProcessEnv` and `ProcessFiles`, left to the README's examples. One new
# case: one token is shared by the six clients.
#
# The API these tests assume (js_provider_gce/credential.mojo, http_gce.mojo,
# loopback.mojo):
#   KEY_FILE_VARIABLE = "GOOGLE_APPLICATION_CREDENTIALS".
#   CredentialError: Copyable, Equatable, Writable; the constructors
#     `Read(text)`, `NotJson()`, `NotServiceAccount()`, `Missing(field)`,
#     `BadPrivateKey()`, written as the Rust texts, every one beginning
#     `GOOGLE_APPLICATION_CREDENTIALS: `.
#   Credentials: Copyable; `from_sources[E: EnvSource, F: FileSource](mut env,
#     mut files) raises CredentialError`: asks `env.get(KEY_FILE_VARIABLE)` and
#     no other name; an empty answer is the metadata server and no file is
#     read; otherwise `files.read(path)` is called once, at that path, and its
#     error text is the text of `Read`. `is_metadata_server()`,
#     `is_service_account()`. Written `MetadataServer` or
#     `ServiceAccount(<client_email>)`. `Credentials.metadata_at(authority:
#     String)` is the metadata server at `host:port` (plain http).
#   TokenTime: Copyable (a copy shares the clock); `TokenTime.manual(unix_s:
#     Int64)`, `advance_ms(self, ms: Int)`.
#   Endpoints.at(host: String, port: UInt16); HttpGce.new(credentials,
#     endpoints, limit_ms: Int, time: TokenTime) raises. The limit binds the
#     token call as it binds an API call.
#   loopback.mojo re-exports CannedServer, Reply, Seen of js_provider_lambdalabs
#     and adds Ask (static constructors machine_types(project, zones),
#     accelerator_types(project, zones), prices(region), region_quotas(project,
#     region), insert(request), get(ref), delete(ref), list(filter),
#     operation(ref)), Asked (error: Optional[ApiError], machine_types,
#     accelerator_types, prices, quotas, operation: Optional[Operation],
#     instance: Optional[Instance], page: Optional[InstancePage]) and
#     `ask(mut server, api: HttpGce, call: Ask) raises -> Asked`: the call runs
#     on a second thread while the first steps the server.
# The metadata server is asked at GET /computeMetadata/v1/instance/
# service-accounts/default/token with no query; a service account's exchange
# is a POST to the key's token_uri with a form body holding `grant_type` and
# `assertion`; the clock of the assertion and of the cache is the TokenTime.
#
# Catches: an empty path read as a file, another part of the environment read,
# a credential that ignores the file or prints the key, an error that echoes
# the key file, a PEM reader that depends on the line ending, a token request
# the server refuses, a token fetched on every call or used up to its last
# second or kept for years, a failed fetch that calls with an empty token or is
# remembered, an assertion with the wrong audience, scopes or lifetime, one
# signed over other bytes, a `kid` of null, and a token request per client.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from encoding import base64_decode, base64_url_decode_nopad, base64_url_encode_nopad
from gcp_core import MapEnv, MapFiles, ProcessFiles
from jose import JwsSigner, JwsVerifier
from json import JsonValue, parse_json_value
from jwks import Jwk
from libc.at_calls import at_cwd, mkdirat
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir
from secret_store import SecretValue

from js_provider_gce.credential import KEY_FILE_VARIABLE, CredentialError, Credentials, TokenTime
from js_provider_gce.error import ApiError
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.launch import InstanceKey, InstanceName, InstanceRef, OperationRef
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import Project, Region, Zone

comptime _DIR: String = "src/js_provider_gce/tests/fixtures/"
comptime _TOKEN = "example-access-token"
comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _EXCHANGE_ROUTE = "POST /token"
comptime _EMAIL = "tester@sample-project.iam.gserviceaccount.com"
comptime _ZONE = "region-one-a"
comptime _PROJECT = "sample-project"
comptime _COMPUTE = "/compute/v1/projects/sample-project"
comptime _INSTANCE_ROUTE = "GET /compute/v1/projects/sample-project/zones/region-one-a/instances/js-vm-one"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _SCOPES = (
    "https://www.googleapis.com/auth/compute https://www.googleapis.com/auth/cloud-billing.readonly"
)
comptime _BEGIN = "-----BEGIN PRIVATE KEY-----"
comptime _END = "-----END PRIVATE KEY-----"


def _fixture() raises -> String:
    with open(_DIR + "credential/test-key.json", "r") as f:
        return f.read()


def _token_body(seconds: Int) -> String:
    return String('{"access_token":"', _TOKEN, '","expires_in":', seconds, ',"token_type":"Bearer"}')


def _zone_url() -> String:
    return "https://www.googleapis.com/compute/v1/projects/sample-project/zones/region-one-a"


def _instance_body() -> String:
    return String(
        '{"id":"1234567890123456789","name":"js-vm-one","status":"RUNNING","machineType":"',
        _zone_url(),
        '/machineTypes/q9-standard-2","zone":"',
        _zone_url(),
        '","labels":{"js-scheduler":"sched-one","js-acquire-id":"acquire-1"}}',
    )


def _by_name() raises -> InstanceRef:
    return InstanceRef(
        project=Project.new(_PROJECT),
        zone=Zone.new(_ZONE),
        instance=InstanceKey.Name(InstanceName.new("js-vm-one").value().copy()),
    )


def _authority(server: CannedServer) raises -> String:
    return String("127.0.0.1:", Int(server.port()))


def _client(server: CannedServer, credentials: Credentials, limit_ms: Int, time: TokenTime) raises -> HttpGce:
    return HttpGce.new(credentials.copy(), Endpoints.at("127.0.0.1", server.port()), limit_ms, time.copy())


def _metadata_client(server: CannedServer, limit_ms: Int, time: TokenTime) raises -> HttpGce:
    return _client(server, Credentials.metadata_at(_authority(server)), limit_ms, time)


def _get(mut server: CannedServer, api: HttpGce) raises -> Asked:
    return ask(server, api, Ask.get(_by_name()))


def _requests_to(server: CannedServer, route: String) -> Int:
    var count = 0
    for seen in server.seen():
        if seen.method + " " + seen.target == route:
            count += 1
    return count


def _api_requests(server: CannedServer) -> List[Seen]:
    var out = List[Seen]()
    for seen in server.seen():
        if seen.target.startswith(_COMPUTE):
            out.append(seen.copy())
    return out^


# --- the key file ------------------------------------------------------------


def _members_except(text: String, drop: String, key: String, var value: Optional[JsonValue]) raises -> String:
    """The JSON object `text` without the member `drop`, and with the member
    `key` set to `value` when there is one (in its place when it is there)."""
    var doc = parse_json_value(text)
    var out = JsonValue.empty_object()
    var placed = False
    for i in range(doc.num_members()):
        var name = doc.key_at(i)
        if name == drop:
            continue
        if name == key and value:
            out.set_member(name, value.value().copy())
            placed = True
        else:
            out.set_member(name, doc.value_at(i))
    if value and not placed:
        out.set_member(key, value.value().copy())
    return out.serialize()


def _altered(key: String, text: String) raises -> String:
    return _members_except(_fixture(), "", key, Optional[JsonValue](JsonValue.from_string(text)))


def _removed(key: String) raises -> String:
    return _members_except(_fixture(), key, "", Optional[JsonValue]())


def _from_key_file(content: String) raises CredentialError -> Credentials:
    var env = MapEnv()
    env.set(KEY_FILE_VARIABLE, "key-dir/key.json")
    var files = MapFiles()
    files.put("key-dir/key.json", content)
    return Credentials.from_sources(env, files)


def _refusal(content: String) -> Optional[CredentialError]:
    try:
        _ = _from_key_file(content)
    except e:
        return Optional[CredentialError](e^)
    return Optional[CredentialError]()


def _pem_of_fixture() raises -> String:
    return parse_json_value(_fixture()).get("private_key").as_string()


def _der_of_fixture() raises -> List[UInt8]:
    var packed = String("")
    for line in _pem_of_fixture().split("\n"):
        if not String(line).startswith("-----"):
            packed += String(line)
    return base64_decode(packed)


def _metadata_case(value: Optional[String]) raises:
    var env = MapEnv()
    if value:
        env.set(KEY_FILE_VARIABLE, value.value())
    var files = MapFiles()
    var credentials = Credentials.from_sources(env, files)
    assert_true(credentials.is_metadata_server())
    assert_false(credentials.is_service_account())
    assert_equal(String(credentials), "MetadataServer")
    assert_equal(len(env.reads), 1)
    assert_equal(env.reads[0], KEY_FILE_VARIABLE)
    assert_equal(len(files.reads), 0)
    assert_equal(len(files.probes), 0)


def test_without_a_key_file_the_credential_is_the_metadata_server() raises:
    """With the variable absent, or set to nothing, the credential is the
    metadata server; the environment is asked for the key file variable and no
    other name, and no file is read."""
    _metadata_case(Optional[String]())
    _metadata_case(Optional[String](""))


def test_a_named_key_file_gives_the_service_account_credential() raises:
    """A named file is read once, at the path the variable holds, and a good
    key gives the service-account credential whose written form names the
    account's email and holds no part of the private key."""
    var env = MapEnv()
    env.set(KEY_FILE_VARIABLE, "sample-dir/key.json")
    var files = MapFiles()
    files.put("sample-dir/key.json", _fixture())
    var credentials = Credentials.from_sources(env, files)
    assert_equal(len(files.reads), 1)
    assert_equal(files.reads[0], "sample-dir/key.json")
    assert_equal(len(env.reads), 1)
    assert_equal(env.reads[0], KEY_FILE_VARIABLE)
    assert_true(credentials.is_service_account())
    assert_false(credentials.is_metadata_server())
    var text = String(credentials)
    assert_equal(text, "ServiceAccount(" + _EMAIL + ")")
    assert_false("MII" in text)
    assert_false("PRIVATE" in text)


def _expect(content: String, want: CredentialError, text: String) raises:
    var refused = _refusal(content)
    assert_true(Bool(refused), text)
    assert_true(refused.value() == want, text)
    var written = String(refused.value())
    assert_equal(written, text)
    assert_true(written.startswith(KEY_FILE_VARIABLE))
    assert_false("SECRETCONTENT" in written)


def test_a_key_file_that_cannot_be_used_is_named_by_the_variable_and_the_problem() raises:
    """A file that cannot be read is `Read` with the reader's own words, a
    file that is not JSON is `NotJson`, JSON of another kind of credential (or
    with no type) is `NotServiceAccount`, a key lacking `client_email`,
    `token_uri` or `private_key` names the field, and a `private_key` that is
    not an RSA PKCS#8 PEM (no end marker, bad base64, bytes that are no key,
    no markers) is `BadPrivateKey`; every message names the variable, and none
    holds what the file holds."""
    var prefix = String(KEY_FILE_VARIABLE, ": ")
    var secret = "SECRETCONTENT"
    # A file the reader cannot give.
    var env = MapEnv()
    env.set(KEY_FILE_VARIABLE, "key.json")
    var files = MapFiles()
    var unreadable = Optional[CredentialError]()
    try:
        _ = Credentials.from_sources(env, files)
    except e:
        unreadable = Optional[CredentialError](e^)
    assert_true(Bool(unreadable))
    var reader_words = "cannot read the file key.json"
    assert_true(unreadable.value() == CredentialError.Read(reader_words))
    assert_equal(String(unreadable.value()), prefix + "the key file cannot be read (" + reader_words + ")")
    assert_equal(len(files.reads), 1)
    var not_json = prefix + "the key file is not JSON"
    _expect(secret, CredentialError.NotJson(), not_json)
    var not_account = prefix + "the key file is not a service-account key"
    _expect(_altered("type", "authorized_user"), CredentialError.NotServiceAccount(), not_account)
    _expect(_removed("type"), CredentialError.NotServiceAccount(), not_account)
    var fields: List[String] = ["client_email", "token_uri", "private_key"]
    for field in fields:
        _expect(
            _removed(field),
            CredentialError.Missing(field),
            prefix + "the service-account key has no text field " + field,
        )
    var bad_key = prefix + "the private_key is not an RSA PKCS#8 PEM key"
    _expect(_altered("private_key", secret), CredentialError.BadPrivateKey(), bad_key)
    _expect(_altered("private_key", _BEGIN + "\nAAAA\n"), CredentialError.BadPrivateKey(), bad_key)
    _expect(_altered("private_key", _BEGIN + "\n!!!!\n" + _END), CredentialError.BadPrivateKey(), bad_key)
    _expect(_altered("private_key", _BEGIN + "\nAAAA\n" + _END), CredentialError.BadPrivateKey(), bad_key)


def test_a_key_with_carriage_returns_and_no_key_id_is_good() raises:
    """A key file whose private key lines end in CR LF and that has no
    `private_key_id` is a good key."""
    var without_id = _members_except(_fixture(), "private_key_id", "", Optional[JsonValue]())
    var crlf = String(parse_json_value(without_id).get("private_key").as_string()).replace("\n", "\r\n")
    var content = _members_except(without_id, "", "private_key", Optional[JsonValue](JsonValue.from_string(crlf)))
    var credentials = _from_key_file(content)
    assert_true(credentials.is_service_account())
    assert_equal(String(credentials), "ServiceAccount(" + _EMAIL + ")")


def test_the_key_file_reader_gives_the_bytes_or_the_reason() raises:
    """The files of the process give a key file's bytes, and a file that is not
    there gives its reason in text, never a crash."""
    var dir = test_tmpdir() + "/gce_credential_reader"
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key.json"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(_fixture().as_bytes())
    file.close()
    var env = MapEnv()
    env.set(KEY_FILE_VARIABLE, path)
    var files = ProcessFiles()
    var credentials = Credentials.from_sources(env, files)
    assert_equal(String(credentials), "ServiceAccount(" + _EMAIL + ")")
    var absent = MapEnv()
    absent.set(KEY_FILE_VARIABLE, dir + "/absent.json")
    var refused = Optional[CredentialError]()
    try:
        _ = Credentials.from_sources(absent, files)
    except e:
        refused = Optional[CredentialError](e^)
    assert_true(Bool(refused))
    assert_true(String(refused.value()).startswith(KEY_FILE_VARIABLE + ": the key file cannot be read ("))


# --- the metadata server -----------------------------------------------------


def test_the_metadata_server_is_asked_for_the_token_with_the_flavor_header() raises:
    """The token is asked for with a GET of the documented path carrying the
    `Metadata-Flavor: Google` header and no body, and is then the bearer
    token of the API call."""
    var server = CannedServer.plain()
    server.on(_TOKEN_ROUTE, Reply.json(200, _token_body(3600)))
    server.on(_INSTANCE_ROUTE, Reply.json(200, _instance_body()))
    var api = _metadata_client(server, _PATIENT_MS, TokenTime.manual(_NOW))
    var got = _get(server, api)
    assert_false(Bool(got.error))
    var seen = server.seen()
    assert_equal(len(seen), 2)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].target, "/computeMetadata/v1/instance/service-accounts/default/token")
    assert_equal(seen[0].header("metadata-flavor").value(), "Google")
    assert_equal(len(seen[0].body), 0)
    assert_equal(seen[1].header("authorization").value(), "Bearer " + _TOKEN)


def test_a_token_is_kept_until_five_minutes_before_it_expires() raises:
    """A token is kept while it has more than five minutes to live (a call
    makes no token request) and fetched again once it has five minutes or less;
    a token whose answer states a lifetime of a year is not kept for more than
    a day."""
    var server = CannedServer.plain()
    server.on(_TOKEN_ROUTE, Reply.json(200, _token_body(3600)))
    server.on(_TOKEN_ROUTE, Reply.json(200, _token_body(31_536_000)))
    server.on(_TOKEN_ROUTE, Reply.json(200, _token_body(3600)))
    server.on(_INSTANCE_ROUTE, Reply.json(200, _instance_body()))
    var time = TokenTime.manual(_NOW)
    var api = _metadata_client(server, _PATIENT_MS, time)
    assert_false(Bool(_get(server, api).error))
    assert_equal(_requests_to(server, _TOKEN_ROUTE), 1)
    time.advance_ms(54 * 60 * 1000)
    assert_false(Bool(_get(server, api).error))
    assert_equal(_requests_to(server, _TOKEN_ROUTE), 1)
    time.advance_ms(60 * 1000)
    assert_false(Bool(_get(server, api).error))
    assert_equal(_requests_to(server, _TOKEN_ROUTE), 2)
    time.advance_ms(23 * 3600 * 1000)
    assert_false(Bool(_get(server, api).error))
    assert_equal(_requests_to(server, _TOKEN_ROUTE), 2)
    time.advance_ms(3600 * 1000)
    assert_false(Bool(_get(server, api).error))
    assert_equal(_requests_to(server, _TOKEN_ROUTE), 3)
    assert_equal(len(_api_requests(server)), 5)


def _failure_replies() -> List[Reply]:
    var out = List[Reply]()
    out.append(Reply.close())
    out.append(Reply.json(404, "{}"))
    out.append(Reply.json(500, _token_body(3600)))
    out.append(Reply.json(200, "not json"))
    out.append(Reply.json(200, '{"expires_in":3600}'))
    out.append(Reply.json(200, '{"access_token":5,"expires_in":3600}'))
    out.append(Reply.json(200, '{"access_token":"t"}'))
    out.append(Reply.json(200, '{"access_token":"t","expires_in":"soon"}'))
    return out^


def test_every_failure_of_the_token_call_is_an_error_and_is_asked_again_next_call() raises:
    """A token call that hangs up, answers another status than 200, answers
    text that is not JSON, or lacks or misstates `access_token` or `expires_in`
    is `NoCredential` and makes no API request; a failure is not kept, so the
    next call asks again and succeeds; a token call that never answers is a
    `Timeout`."""
    var failures = _failure_replies()
    for i in range(len(failures)):
        var server = CannedServer.plain()
        server.on(_TOKEN_ROUTE, failures[i].copy())
        server.on(_TOKEN_ROUTE, Reply.json(200, _token_body(3600)))
        server.on(_INSTANCE_ROUTE, Reply.json(200, _instance_body()))
        var api = _metadata_client(server, _PATIENT_MS, TokenTime.manual(_NOW))
        var first = _get(server, api)
        assert_true(Bool(first.error), String(i))
        assert_true(first.error.value() == ApiError.NoCredential(), String(i))
        assert_equal(len(server.seen()), 1, String(i))
        assert_equal(len(_api_requests(server)), 0, String(i))
        var second = _get(server, api)
        assert_false(Bool(second.error), String(i))
        assert_equal(len(server.seen()), 3, String(i))
    var hung = CannedServer.plain()
    hung.on(_TOKEN_ROUTE, Reply.hang())
    hung.on(_TOKEN_ROUTE, Reply.json(200, _token_body(3600)))
    hung.on(_INSTANCE_ROUTE, Reply.json(200, _instance_body()))
    var api = _metadata_client(hung, 300, TokenTime.manual(_NOW))
    var first = _get(hung, api)
    assert_true(Bool(first.error))
    assert_true(first.error.value() == ApiError.Timeout())
    assert_equal(len(_api_requests(hung)), 0)


# --- a service account -------------------------------------------------------


def _key_for(server: CannedServer, drop_key_id: Bool) raises -> String:
    """The fixture key whose token address is the exchange route of `server`
    (and without its key id when `drop_key_id`)."""
    var text = _altered("token_uri", String("http://", _authority(server), "/token"))
    if drop_key_id:
        text = _members_except(text, "private_key_id", "", Optional[JsonValue]())
    return text


def _form_value(body: String, name: String) -> Optional[String]:
    for pair in body.split("&"):
        var text = String(pair)
        var at = text.find("=").or_else(-1)
        if at >= 0 and String(text[byte=0:at]) == name:
            return Optional[String](String(text[byte = at + 1 : text.byte_length()]))
    return Optional[String]()


def _json_part(part: String) raises -> JsonValue:
    return parse_json_value(String(from_utf8_lossy=Span(base64_url_decode_nopad(part))))


def _assertion_sent(seen: Seen) raises -> String:
    """The assertion of an exchange request, with the request's other facts
    checked."""
    assert_equal(seen.method, "POST")
    assert_equal(seen.target, "/token")
    assert_equal(seen.header("content-type").value(), "application/x-www-form-urlencoded")
    var body = seen.body_text()
    assert_equal(
        _form_value(body, "grant_type").value(),
        "urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer",
    )
    return _form_value(body, "assertion").value()


def test_a_service_account_exchanges_a_signed_assertion_for_the_token() raises:
    """A service-account credential exchanges a signed assertion at the key's
    token address: a form POST of the JWT-bearer grant type and the assertion,
    whose header names RS256, JWT and the key id, whose claims are the account,
    both scopes, the token address, the clock's time and an hour later, and
    whose signature verifies under the key's public key and under no other
    bytes; the same key and clock give the same assertion; the token the
    exchange answers is the bearer token of the API calls and is kept."""
    var exchange = '{"access_token":"service-account-token","expires_in":3599,"token_type":"Bearer"}'
    var server = CannedServer.plain()
    server.on(_EXCHANGE_ROUTE, Reply.json(200, exchange))
    server.on(_INSTANCE_ROUTE, Reply.json(200, _instance_body()))
    var key = _key_for(server, False)
    var api = _client(server, _from_key_file(key), _PATIENT_MS, TokenTime.manual(_NOW))
    assert_false(Bool(_get(server, api).error))
    assert_false(Bool(_get(server, api).error))
    var seen = server.seen()
    assert_equal(len(seen), 3, "the token is kept")
    for i in range(1, 3):
        assert_equal(seen[i].header("authorization").value(), "Bearer service-account-token")
    var assertion = _assertion_sent(seen[0])
    # A second client over the same key and time signs the same assertion.
    var again = _client(server, _from_key_file(key), _PATIENT_MS, TokenTime.manual(_NOW))
    assert_false(Bool(_get(server, again).error))
    assert_equal(_assertion_sent(server.seen()[3]), assertion)
    var parts = assertion.split(".")
    assert_equal(len(parts), 3)
    var header = String(parts[0])
    var claims = String(parts[1])
    var signature = String(parts[2])
    var head = _json_part(header)
    assert_equal(head.num_members(), 3)
    assert_equal(head.get("alg").as_string(), "RS256")
    assert_equal(head.get("typ").as_string(), "JWT")
    assert_equal(head.get("kid").as_string(), "test-key-id")
    var body = _json_part(claims)
    assert_equal(body.num_members(), 5)
    assert_equal(body.get("iss").as_string(), _EMAIL)
    assert_equal(body.get("scope").as_string(), _SCOPES)
    assert_equal(body.get("aud").as_string(), String("http://", _authority(server), "/token"))
    assert_equal(body.get("iat").as_int64(), _NOW)
    assert_equal(body.get("exp").as_int64(), _NOW + 3600)
    # The signature verifies under the key's public half, named by the key id,
    # and does not verify over other claims.
    var signer = JwsSigner.rs256(SecretValue(Span(_der_of_fixture())))
    var public = signer.public_jwk()
    var jwk = Jwk.rsa(public.n(), public.e(), kid=Optional[String]("test-key-id"))
    var verifier = JwsVerifier.single_key("RS256", jwk)
    assert_equal(verifier.verify(assertion).alg(), "RS256")
    var refused = Optional[String]()
    try:
        _ = verifier.verify(header + "." + _tampered(claims) + "." + signature)
    except e:
        refused = Optional[String](String(e))
    assert_true(Bool(refused), "an assertion over other bytes does not verify")


def _tampered(claims: String) raises -> String:
    """`claims` with one bit of its text changed."""
    var decoded = base64_url_decode_nopad(claims)
    decoded[2] = decoded[2] ^ UInt8(1)
    return base64_url_encode_nopad(Span(decoded))


def test_an_assertion_without_a_key_id_has_no_kid_and_a_refused_exchange_is_no_credential() raises:
    """A key with no `private_key_id` signs an assertion whose header has no
    `kid`, and an exchange the cloud refuses is `NoCredential` with no API
    request."""
    var server = CannedServer.plain()
    server.on(_EXCHANGE_ROUTE, Reply.json(400, '{"error":"invalid_grant"}'))
    var key = _key_for(server, True)
    var api = _client(server, _from_key_file(key), _PATIENT_MS, TokenTime.manual(_NOW))
    var got = _get(server, api)
    assert_true(Bool(got.error))
    assert_true(got.error.value() == ApiError.NoCredential())
    var seen = server.seen()
    assert_equal(len(seen), 1)
    var assertion = _assertion_sent(seen[0])
    var header = _json_part(String(String(assertion).split(".")[0]))
    assert_equal(header.num_members(), 2)
    assert_equal(header.get("alg").as_string(), "RS256")
    assert_equal(header.get("typ").as_string(), "JWT")
    assert_false(header.has("kid"))


def test_one_token_is_shared_by_every_client() raises:
    """A call of each of the six clients of the cloud (machine types,
    accelerator types, prices, region quotas, an instance, an operation) makes
    one token request between them, and every call carries that token."""
    var server = CannedServer.plain()
    server.on(_TOKEN_ROUTE, Reply.json(200, _token_body(3600)))
    var compute = "GET /compute/v1/projects/sample-project"
    server.on(compute + "/aggregated/machineTypes?maxResults=500", Reply.json(200, '{"items":{}}'))
    server.on(compute + "/aggregated/acceleratorTypes?maxResults=500", Reply.json(200, '{"items":{}}'))
    server.on("GET /v1/services/6F81-5844-456A/skus?currencyCode=USD&pageSize=5000", Reply.json(200, '{"skus":[]}'))
    server.on(compute + "/regions/region-one", Reply.json(200, '{"quotas":[]}'))
    server.on(_INSTANCE_ROUTE, Reply.json(200, _instance_body()))
    var operation = String(
        '{"name":"operation-one","zone":"', _zone_url(), '","status":"DONE"}'
    )
    server.on(compute + "/zones/region-one-a/operations/operation-one", Reply.json(200, operation))
    var api = _metadata_client(server, _PATIENT_MS, TokenTime.manual(_NOW))
    var project = Project.new(_PROJECT)
    var zones = List[Zone]()
    zones.append(Zone.new(_ZONE))
    var region = Zone.new(_ZONE).region()
    _ = ask(server, api, Ask.machine_types(project, zones))
    _ = ask(server, api, Ask.accelerator_types(project, zones))
    _ = ask(server, api, Ask.prices(region))
    _ = ask(server, api, Ask.region_quotas(project, region))
    _ = _get(server, api)
    var reference = OperationRef(project=project.copy(), zone=Zone.new(_ZONE), name="operation-one")
    _ = ask(server, api, Ask.operation(reference))
    assert_equal(_requests_to(server, _TOKEN_ROUTE), 1)
    var seen = server.seen()
    assert_equal(len(seen), 7)
    for i in range(1, 7):
        assert_equal(seen[i].header("authorization").value(), "Bearer " + _TOKEN, String(i))


def main() raises:
    test_without_a_key_file_the_credential_is_the_metadata_server()
    test_a_named_key_file_gives_the_service_account_credential()
    test_a_key_file_that_cannot_be_used_is_named_by_the_variable_and_the_problem()
    test_a_key_with_carriage_returns_and_no_key_id_is_good()
    test_the_key_file_reader_gives_the_bytes_or_the_reason()
    test_the_metadata_server_is_asked_for_the_token_with_the_flavor_header()
    test_a_token_is_kept_until_five_minutes_before_it_expires()
    test_every_failure_of_the_token_call_is_an_error_and_is_asked_again_next_call()
    test_a_service_account_exchanges_a_signed_assertion_for_the_token()
    test_an_assertion_without_a_key_id_has_no_kid_and_a_refused_exchange_is_no_credential()
    test_one_token_is_shared_by_every_client()
    print("test_credential: PASS")
