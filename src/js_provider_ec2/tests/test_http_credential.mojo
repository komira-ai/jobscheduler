# =============================================================================
# test_http_credential.mojo: where the signing key comes from: given keys, the
# provider-standard variables, and the role of the machine from the instance
# metadata service; and that no key, token or signature reaches a text.
#
# The port of the seven tests of crates/js-provider-ec2/tests/http/credential.rs
# and of credentials_never_appear_in_debug_or_logs
# (crates/js-provider-ec2/tests/secrets/secrets.rs). komira's `log` has no capture
# sink, so the part of the Rust test that read the log lines is not ported; the
# texts that can hold a secret in Mojo (the text of every error, of the client,
# of the keys and of the credentials) are asserted, as the Rust test asserted
# them. The Rust names `the_standard_variables_give_a_key_when_the_id_and_secret
# _are_set` also covers an empty variable counting as absent (the two cases the
# plan names `env keys win over the role` and `empty env key counts as absent`).
#
# The API these tests assume is that of test_http_wire.mojo (the support module
# js_provider_ec2.script and HttpEc2) and, of js_provider_ec2/credential.mojo:
#   trait EnvLookup: `def get(mut self, name: String) -> Optional[String]`; the
#     variables are read through one, so a test answers from a table and the
#     process environment is read in one place only (Credentials.standard()).
#   StaticKeys.new(access_key_id: String, secret_access_key: String,
#     session_token: Optional[String]) -> StaticKeys; StaticKeys.from_lookup[L:
#     EnvLookup](mut lookup: L) -> Optional[StaticKeys] (reads exactly
#     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN; a variable
#     that is empty counts as absent; None when the id or the secret is absent);
#     StaticKeys.from_env() -> Optional[StaticKeys]. Copyable, Writable as
#     `StaticKeys(access_key_id: <id>)` and nothing else.
#   Credentials.Keys(keys: StaticKeys) and Credentials.InstanceRole() (static
#     constructors); Credentials.standard() -> Credentials (the keys of the
#     environment, else the role); is_keys(self) -> Bool; is_instance_role(self)
#     -> Bool; Copyable, Writable as `Keys(StaticKeys(access_key_id: <id>))` or
#     `InstanceRole`.
# A role credential is read over the transport of the client: a PUT to
# <IMDS>/latest/api/token with the header x-aws-ec2-metadata-token-ttl-seconds:
# 21600, a GET of <IMDS>/latest/meta-data/iam/security-credentials/ and a GET of
# that path followed by the first line of the answer, both with the header
# x-aws-ec2-metadata-token. It is kept until it has five minutes or less to live.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_ec2.credential import Credentials, EnvLookup, StaticKeys
from js_provider_ec2.error import ApiError
from js_provider_ec2.model import Region
from js_provider_ec2.script import (
    IMDS,
    KEY_ID,
    REGION,
    Answer,
    WallClock,
    client,
    client_over,
    header_of,
    url_of,
    xml,
)

comptime _EC2_PAGE_ROOT: String = "DescribeInstanceTypesResponse"


struct _Vars(EnvLookup, Movable):
    """The variables a lookup answers from, and the names it was asked."""

    var names: List[String]
    var values: List[String]
    var asked: List[String]

    def __init__(out self):
        self.names = List[String]()
        self.values = List[String]()
        self.asked = List[String]()

    def set(mut self, name: String, value: String):
        self.names.append(name)
        self.values.append(value)

    def get(mut self, name: String) -> Optional[String]:
        self.asked.append(name)
        for i in range(len(self.names)):
            if self.names[i] == name:
                return Optional[String](self.values[i])
        return Optional[String]()


struct _Anything(EnvLookup, Movable):
    """A lookup that has every variable, and records the names asked."""

    var asked: List[String]

    def __init__(out self):
        self.asked = List[String]()

    def get(mut self, name: String) -> Optional[String]:
        self.asked.append(name)
        return Optional[String]("value")


def _region() raises -> Region:
    return Region.new(REGION)


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _ec2_page() -> Answer:
    return Answer.ok(xml(_EC2_PAGE_ROOT, ""))


def _role_document(key: String, expiration: String, omit: String = "") -> String:
    """The role document of the metadata service, expiring at `expiration`,
    without the field `omit`."""
    var fields = List[String]()
    fields.append('"Code":"Success"')
    fields.append('"Type":"AWS-HMAC"')
    if omit != "AccessKeyId":
        fields.append('"AccessKeyId":"' + key + '"')
    if omit != "SecretAccessKey":
        fields.append('"SecretAccessKey":"role-secret-value"')
    if omit != "Token":
        fields.append('"Token":"role-token-' + key + '"')
    if omit != "Expiration":
        fields.append('"Expiration":"' + expiration + '"')
    var out = String("{")
    for i in range(len(fields)):
        if i > 0:
            out += ","
        out += fields[i]
    return out + "}"


def _role_answers(key: String, expiration: String) -> List[Answer]:
    """The three answers of a successful role fetch."""
    var out = List[Answer]()
    out.append(Answer.ok("imds-session-token"))
    out.append(Answer.ok("role-name\nother-role"))
    out.append(Answer.ok(_role_document(key, expiration)))
    return out^


def _is_imds(url: String) -> Bool:
    return url.startswith(IMDS)


def _has(text: String, part: String) -> Bool:
    return text.find(part).or_else(-1) >= 0


def test_the_standard_variables_give_a_key_when_the_id_and_secret_are_set() raises:
    """The provider-standard variables give a key when the key id and the secret
    are set, with a session token when that is set too; the text of the key names
    the key id and neither the secret nor the token; the key is none when either
    is absent or empty; and an empty token counts as absent. It catches a key
    built from an empty variable."""
    var full = _Vars()
    full.set("AWS_ACCESS_KEY_ID", "AKIAFROMVARIABLES")
    full.set("AWS_SECRET_ACCESS_KEY", "secret-from-variables")
    full.set("AWS_SESSION_TOKEN", "token-from-variables")
    var found = StaticKeys.from_lookup(full)
    assert_true(Bool(found))
    assert_equal(String(found.value()), "StaticKeys(access_key_id: AKIAFROMVARIABLES)")

    var plain = _Vars()
    plain.set("AWS_ACCESS_KEY_ID", "AKIAFROMVARIABLES")
    plain.set("AWS_SECRET_ACCESS_KEY", "secret-from-variables")
    plain.set("AWS_SESSION_TOKEN", "")
    assert_true(Bool(StaticKeys.from_lookup(plain)))

    var none = _Vars()
    assert_false(Bool(StaticKeys.from_lookup(none)))
    var only_id = _Vars()
    only_id.set("AWS_ACCESS_KEY_ID", "AKIAFROMVARIABLES")
    assert_false(Bool(StaticKeys.from_lookup(only_id)))
    var empty_id = _Vars()
    empty_id.set("AWS_ACCESS_KEY_ID", "")
    empty_id.set("AWS_SECRET_ACCESS_KEY", "secret-from-variables")
    assert_false(Bool(StaticKeys.from_lookup(empty_id)))
    var empty_secret = _Vars()
    empty_secret.set("AWS_ACCESS_KEY_ID", "AKIAFROMVARIABLES")
    empty_secret.set("AWS_SECRET_ACCESS_KEY", "")
    assert_false(Bool(StaticKeys.from_lookup(empty_secret)))


def test_only_the_three_standard_names_are_read() raises:
    """The lookup is asked for the three provider-standard names and no other
    (`AWS_REGION` among them is not read). It catches a client that takes its
    region from the environment."""
    var every = _Anything()
    var keys = StaticKeys.from_lookup(every)
    assert_true(Bool(keys))
    var names = every.asked.copy()
    assert_equal(len(names), 3)
    assert_true("AWS_ACCESS_KEY_ID" in names)
    assert_true("AWS_SECRET_ACCESS_KEY" in names)
    assert_true("AWS_SESSION_TOKEN" in names)


def test_the_standard_credential_is_keys_or_the_role() raises:
    """Reading the process environment and choosing the standard credential give
    one of the two sources and never fail, whatever the process has set (the
    result is not compared: a test does not set the process environment)."""
    var keys = StaticKeys.from_env()
    var standard = Credentials.standard()
    if Bool(keys):
        assert_true(standard.is_keys())
        assert_false(standard.is_instance_role())
    else:
        assert_true(standard.is_instance_role())
        assert_false(standard.is_keys())


def test_given_keys_sign_the_request_with_or_without_a_token() raises:
    """Given keys are what a request is signed with: the key id is in the
    credential scope of the authorization, a key with a session token sends it
    in `x-amz-security-token`, and a key without one sends no such header. It
    catches a key that drops its token."""
    for with_token in [True, False]:
        var token = Optional[String]()
        if with_token:
            token = Optional[String]("session-token-one")
        var keys = StaticKeys.new("AKIAGIVEN", "given-secret", token)
        var c = client_over(Credentials.Keys(keys^), _answers(_ec2_page()), WallClock.fixed())
        _ = c.api.instance_types(_region())
        var request = c.script.sent()[0].copy()
        var authorization = header_of(request, "authorization")
        assert_true(Bool(authorization))
        assert_true(_has(authorization.value(), "Credential=AKIAGIVEN/"))
        var sent_token = header_of(request, "x-amz-security-token")
        if with_token:
            assert_true(Bool(sent_token))
            assert_equal(sent_token.value(), "session-token-one")
        else:
            assert_false(Bool(sent_token))


def test_the_role_of_the_machine_is_fetched_over_imdsv2_and_signs_the_request() raises:
    """With the role of the machine the client asks the metadata service for a
    session token (a PUT naming its lifetime), then for the role's name with
    that token, then for the role's credential, and signs the request with the
    credential it gets: the role's key id in the authorization and its token in
    `x-amz-security-token`. It catches a fetch that skips the session token,
    which the service refuses, and a request signed with some other key."""
    var answers = _role_answers("AKIAROLEONE", "2026-11-05T03:00:00Z")
    answers.append(_ec2_page())
    var c = client_over(Credentials.InstanceRole(), answers^, WallClock.fixed())
    _ = c.api.instance_types(_region())
    var sent = c.script.sent()
    assert_equal(len(sent), 4)
    assert_equal(sent[0].method, "PUT")
    assert_equal(url_of(sent[0]), IMDS + "/latest/api/token")
    assert_equal(header_of(sent[0], "x-aws-ec2-metadata-token-ttl-seconds").value(), "21600")
    assert_equal(sent[1].method, "GET")
    assert_equal(url_of(sent[1]), IMDS + "/latest/meta-data/iam/security-credentials/")
    assert_equal(header_of(sent[1], "x-aws-ec2-metadata-token").value(), "imds-session-token")
    assert_equal(url_of(sent[2]), IMDS + "/latest/meta-data/iam/security-credentials/role-name")
    assert_equal(header_of(sent[2], "x-aws-ec2-metadata-token").value(), "imds-session-token")
    assert_false(_is_imds(url_of(sent[3])))
    assert_true(_has(header_of(sent[3], "authorization").value(), "Credential=AKIAROLEONE/"))
    assert_equal(header_of(sent[3], "x-amz-security-token").value(), "role-token-AKIAROLEONE")


def test_a_role_credential_is_kept_until_five_minutes_before_it_expires() raises:
    """A role credential is kept while it has more than five minutes to live (a
    second call makes no metadata request), and fetched again once it has five
    minutes or less, and the new credential then signs. It catches a fetch on
    every call and a credential used up to its last second."""
    var wall = WallClock.fixed()
    var answers = _role_answers("AKIAROLEONE", "2026-11-05T02:01:01Z")
    answers.append(_ec2_page())
    answers.append(_ec2_page())
    answers.extend(_role_answers("AKIAROLETWO", "2026-11-05T05:00:00Z"))
    answers.append(_ec2_page())
    var c = client_over(Credentials.InstanceRole(), answers^, wall.copy())
    _ = c.api.instance_types(_region())
    wall.advance(54 * 60)
    _ = c.api.instance_types(_region())
    assert_equal(len(c.script.sent()), 5)
    wall.advance(60)
    _ = c.api.instance_types(_region())
    var sent = c.script.sent()
    assert_equal(len(sent), 9)
    assert_true(_has(header_of(sent[8], "authorization").value(), "Credential=AKIAROLETWO/"))


def _no_credential(answers: List[Answer], mut used: Int) raises -> Bool:
    """Whether a call over `answers` fails as `NoCredential`; `used` is the
    number of requests sent, all of them to the metadata service; the next call
    then succeeds over a good fetch."""
    var c = client_over(Credentials.InstanceRole(), answers.copy(), WallClock.fixed())
    var failed = False
    var region = _region()
    try:
        _ = c.api.instance_types(region)
    except e:
        failed = e == ApiError.NoCredential()
    var sent = c.script.sent()
    used = len(sent)
    for request in sent:
        if not _is_imds(url_of(request)):
            return False
    var more = _role_answers("AKIAROLEONE", "2026-11-05T03:00:00Z")
    more.append(_ec2_page())
    c.script.push(more^)
    var again = c.api.instance_types(_region())
    return failed and len(again) == 0


def test_every_failure_of_the_metadata_service_is_no_credential_and_is_retried_next_call() raises:
    """Every way the metadata service can fail to hand out a credential is
    `NoCredential` with no EC2 request sent: the session token refused or
    unreachable, the role list failing or empty, the credential failing, answers
    that are not UTF-8, a document that is not JSON, one missing each field, and
    one with an expiry that is not a time; and a failure is not kept, so the next
    call tries again and succeeds. It catches a failed fetch that signs with an
    empty key."""
    var not_utf8 = List[UInt8]()
    not_utf8.append(0xFF)
    var scripts = List[List[Answer]]()
    scripts.append(_answers(Answer.fails("HttpError[TIMEOUT]: request timed out")))
    scripts.append(_answers(Answer.status(404, "")))
    scripts.append(_answers(Answer.bytes(200, not_utf8^)))
    scripts.append(_answers(Answer.ok("imds-session-token"), Answer.status(500, "")))
    scripts.append(_answers(Answer.ok("imds-session-token"), Answer.ok("")))
    scripts.append(_answers(Answer.ok("imds-session-token"), Answer.ok("role-name"), Answer.timeout()))
    scripts.append(_answers(Answer.ok("imds-session-token"), Answer.ok("role-name"), Answer.status(404, "")))
    scripts.append(_answers(Answer.ok("imds-session-token"), Answer.ok("role-name"), Answer.ok("not json")))
    var fields: List[String] = ["AccessKeyId", "SecretAccessKey", "Token", "Expiration"]
    for field in fields:
        scripts.append(
            _answers(
                Answer.ok("imds-session-token"),
                Answer.ok("role-name"),
                Answer.ok(_role_document("AKIAROLEONE", "2026-11-05T03:00:00Z", field)),
            )
        )
    scripts.append(
        _answers(
            Answer.ok("imds-session-token"),
            Answer.ok("role-name"),
            Answer.ok(_role_document("AKIAROLEONE", "tomorrow")),
        )
    )
    for i in range(len(scripts)):
        var used = 0
        assert_true(_no_credential(scripts[i], used), String(i))
        assert_equal(used, len(scripts[i]), String(i))


def test_the_text_of_keys_names_only_the_key_id() raises:
    """The key id of given keys is in their text and the secret is not, and the
    role source is its own name."""
    var keys = StaticKeys.new(KEY_ID, "very-secret-value", Optional[String]("very-secret-token"))
    assert_equal(String(keys), "StaticKeys(access_key_id: AKIAEXAMPLE)")
    assert_equal(String(Credentials.Keys(keys.copy())), "Keys(StaticKeys(access_key_id: AKIAEXAMPLE))")
    assert_equal(String(Credentials.InstanceRole()), "InstanceRole")


def test_credentials_never_appear_in_the_text_of_an_error_the_client_or_the_keys() raises:
    """The client, the keys, the credentials source, every kind of `ApiError`,
    the errors the client returns for a success, a refusal, a throttle, a
    timeout and an unreadable answer, and a role credential fetched from the
    metadata service hold none of the secret access key, the session token, the
    role's secret and token, or the signature of a request, and the texts of the
    client, the keys and the credentials are exactly the ones that name no secret.
    It catches a text or an error that prints a key."""
    var secret = String("TOPSECRETACCESSKEY0123456789")
    var token = String("TOPSECRETSESSIONTOKEN0123456789")
    var keys = StaticKeys.new("AKIASECRETTEST", secret, Optional[String](token))
    var throttle = String(
        "<Response><Errors><Error><Code>RequestLimitExceeded</Code><Message>TOPSECRETACCESSKEY0123456789</Message></Error></Errors></Response>"
    )
    var answers = _answers(
        Answer.ok(xml(_EC2_PAGE_ROOT, "")),
        Answer.status(503, throttle),
        Answer.status(400, "<Response><Errors><Error><Code>AuthFailure</Code></Error></Errors></Response>"),
        Answer.timeout(),
        Answer.ok("<unclosed>"),
    )
    var c = client_over(Credentials.Keys(keys.copy()), answers^, WallClock.fixed())
    var role_answers = _role_answers("AKIAROLETEST", "2026-11-05T03:00:00Z")
    role_answers[0] = Answer.ok("ROLESESSIONTOKEN")
    role_answers[2] = Answer.ok(
        '{"AccessKeyId":"AKIAROLETEST","SecretAccessKey":"ROLESECRETVALUE","Token":"ROLETOKENVALUE","Expiration":"2026-11-05T03:00:00Z"}'
    )
    role_answers.append(Answer.ok(xml(_EC2_PAGE_ROOT, "")))
    var role = client_over(Credentials.InstanceRole(), role_answers^, WallClock.fixed())

    var shown = List[String]()
    for _ in range(5):
        var region = _region()
        try:
            _ = c.api.instance_types(region)
        except e:
            shown.append(String(e))
    var region = _region()
    try:
        _ = role.api.instance_types(region)
    except e:
        shown.append(String(e))
    assert_equal(String(c.api), "HttpEc2(region: region-a)")
    assert_equal(String(role.api), "HttpEc2(region: region-a)")
    assert_equal(String(keys), "StaticKeys(access_key_id: AKIASECRETTEST)")
    assert_equal(String(Credentials.Keys(keys.copy())), "Keys(StaticKeys(access_key_id: AKIASECRETTEST))")
    assert_equal(String(Credentials.InstanceRole()), "InstanceRole")
    shown.append(String(c.api) + " " + String(role.api))
    shown.append(String(keys) + " " + String(Credentials.Keys(keys.copy())))
    var every_error = List[ApiError]()
    every_error.append(ApiError.answered("RequestLimitExceeded"))
    every_error.append(ApiError.answered("AuthFailure"))
    every_error.append(ApiError.answered("InvalidParameterValue"))
    every_error.append(ApiError.Transport("the connection failed"))
    every_error.append(ApiError.Unreadable("a field is missing"))
    every_error.append(ApiError.Incomplete())
    every_error.append(ApiError.Timeout())
    every_error.append(ApiError.NoCredential())
    for error in every_error:
        shown.append(String(error))

    var signatures = List[String]()
    for request in c.script.sent():
        var authorization = header_of(request, "authorization").value()
        var at = authorization.find("Signature=").or_else(-1)
        assert_true(at >= 0)
        signatures.append(String(authorization[byte = at + 10 :]))
    assert_equal(len(signatures), 5)
    var secrets: List[String] = [
        secret,
        token,
        "ROLESESSIONTOKEN",
        "ROLESECRETVALUE",
        "ROLETOKENVALUE",
    ]
    assert_true(len(shown) >= 10)
    for text in shown:
        for hidden in secrets:
            assert_false(_has(text, hidden), hidden + " appears in " + text)
        for signature in signatures:
            assert_false(_has(text, signature), "a signature appears in " + text)


def main() raises:
    test_the_standard_variables_give_a_key_when_the_id_and_secret_are_set()
    test_only_the_three_standard_names_are_read()
    test_the_standard_credential_is_keys_or_the_role()
    test_given_keys_sign_the_request_with_or_without_a_token()
    test_the_role_of_the_machine_is_fetched_over_imdsv2_and_signs_the_request()
    test_a_role_credential_is_kept_until_five_minutes_before_it_expires()
    test_every_failure_of_the_metadata_service_is_no_credential_and_is_retried_next_call()
    test_the_text_of_keys_names_only_the_key_id()
    test_credentials_never_appear_in_the_text_of_an_error_the_client_or_the_keys()
    print("test_http_credential: PASS")
