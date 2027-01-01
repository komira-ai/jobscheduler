# =============================================================================
# test_token_flow.mojo: how a publish answers a registry's 401: the bearer
# challenge it reads, the realms it will ask, the token request it makes (with
# the push scope, and with the entry's credentials only at the registry's own
# realm over https), the token it keeps and renews, and what no error or
# printed value holds.
#
# The publish-relevant tests of crates/js-oci/tests/credentials.rs, run through
# a publish where Rust runs them through a pull (a pull is step J18's):
# `credentials_not_sent_to_a_realm_on_another_host`,
# `credentials_not_sent_to_manifest_or_blob_requests`,
# `credentials_follow_only_the_registrys_own_realm` (the realm checks; the
# address and certificate halves are the transport's, test_transport.mojo),
# `the_token_of_the_credentials_is_reused_and_renewed`,
# `credentials_not_sent_over_plain_http`, `anonymous_registry_is_unaffected`,
# `credentials_do_not_appear_in_debug_or_errors`; and the unit tests of
# crates/js-oci/src/client.rs (`a_bearer_challenge_is_read`,
# `query_values_are_escaped`). `credentials_follow_the_most_specific_entry` and
# `sibling_repositories_send_only_their_own_credentials` are in test_policy.mojo.
# NOT ported (pull side, step J18): `private_pull_succeeds_with_credentials`,
# `credentials_not_sent_after_a_redirect` (a publish follows no redirect:
# README, "What differs from the Rust crate"), and the pull tests of
# crates/js-oci/tests/pull.rs, plain_http.rs and index.rs.
#
# Differences from the Rust tests: the registry is `js_oci.testing.Fixture`, in
# memory; the challenge is read as the Rust one is, from the registry's answers
# to a publish, since the Mojo reader is a private function; and the Debug text
# of an `Allow` or `Policy` is not pinned, only that it shows `<redacted>` and
# nothing of the secret.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import (
    Allow,
    Credentials,
    Digest,
    Kind,
    Layout,
    Location,
    OciError,
    OciErrorKind,
    Policy,
    Published,
    Repository,
    Tag,
    query_escape,
)
from js_oci.testing import (
    Artifact,
    Fixture,
    OTHER,
    REGISTRY,
    REPO,
    Scratch,
    write_layout,
)

comptime _USER = "puller"
comptime _PASSWORD = "s3cret-pass-1"
# The header they make, worked out by hand: base64 of `puller:s3cret-pass-1`.
comptime _BASIC = "Basic cHVsbGVyOnMzY3JldC1wYXNzLTE="
comptime _PUSH_QUERY = "service=fake-registry&scope=repository:team/bundle:pull%2Cpush"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _filled(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


def _bundle(marker: UInt8) -> Artifact:
    var layers = List[List[UInt8]]()
    layers.append(_filled(marker, 11))
    layers.append(_filled(7, 5000))
    return Artifact.bundle(layers^)


def _lines(lines: List[String]) -> String:
    var out = String()
    for line in lines:
        out += line + "\n"
    return out^


def _since(lines: List[String], before: Int) -> List[String]:
    var out = List[String]()
    for i in range(before, len(lines)):
        out.append(lines[i])
    return out^


struct _Source(Movable):
    var scratch: Scratch
    var artifact: Artifact
    var layout: Layout

    def __init__(out self, var artifact: Artifact) raises:
        var scratch = Scratch("token-flow")
        write_layout(scratch.path, artifact)
        self.layout = Layout.open(scratch.path)
        self.scratch = scratch^
        self.artifact = artifact^


def _credentials() raises -> Credentials:
    return Credentials(_USER, _PASSWORD)


def _entry(prefix: String) raises -> Allow:
    return Allow.parse(REGISTRY + "/" + prefix)


def _listed_other() raises -> Allow:
    return Allow.parse(OTHER + "/elsewhere")


def _repository(var fx: Fixture, var allow: List[Allow]) raises OciError -> Repository[Fixture]:
    return Repository[Fixture](Policy(allow^), Location.parse(REGISTRY + "/" + REPO), fx^)


def _entries(var first: Allow) -> List[Allow]:
    var out = List[Allow]()
    out.append(first^)
    return out^


def _entries2(var first: Allow, var second: Allow) -> List[Allow]:
    var out = List[Allow]()
    out.append(first^)
    out.append(second^)
    return out^


def _open(var policy: Policy, var location: Location, var transport: Fixture) raises OciError -> Repository[Fixture]:
    """The repository, made in a function that raises `OciError` as the constructor does (this toolchain's compiler
    crashes on the generic constructor where its typed error propagates into a function that raises untyped `Error`)."""
    return Repository[Fixture](policy^, location^, transport^)


def _publish_refusal(mut repo: Repository[Fixture], source: _Source, under: String) -> OciError:
    try:
        _ = repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse(under))
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _private_registry() -> Fixture:
    """A registry whose realm issues the token `tok`, and only to a request that carries `_BASIC`."""
    var fx = Fixture()
    fx.token = String("tok")
    fx.token_basic = String(_BASIC)
    return fx^


def _lookup() -> String:
    return REGISTRY + " GET /v2/" + REPO + "/manifests/1 []"


def test_a_bearer_challenge_is_read() raises:
    # The usual spelling: quoted values, the three parameters.
    var source = _Source(_bundle(1))
    var quoted = Fixture()
    quoted.token = String("tok")
    quoted.challenge = String(
        'Bearer realm="https://' + REGISTRY + '/token",service="registry.example",scope="repository:library/x:pull,push"'
    )
    var repo = _repository(quoted^, _entries(_entry("team")))
    _ = repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
    # A push asks for its own scope whatever the challenge names, and for the service it names.
    assert_equal(
        repo.transport.requests()[1],
        REGISTRY + " GET /token?service=registry.example&scope=repository:team/bundle:pull%2Cpush []",
    )
    # Loosely written: the scheme and the names in any case, unquoted values, spaces after the commas.
    var loose = Fixture()
    loose.token = String("tok")
    loose.challenge = String("bearer Realm=https://" + REGISTRY + "/token, service=s")
    var loose_repo = _repository(loose^, _entries(_entry("team")))
    _ = loose_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
    assert_equal(
        loose_repo.transport.requests()[1],
        REGISTRY + " GET /token?service=s&scope=repository:team/bundle:pull%2Cpush []",
    )
    # A parameter this client does not know is ignored.
    var extra = Fixture()
    extra.token = String("tok")
    extra.challenge = String('Bearer realm="https://' + REGISTRY + '/token",error="invalid_token"')
    var extra_repo = _repository(extra^, _entries(_entry("team")))
    _ = extra_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
    assert_equal(extra_repo.transport.requests()[1], REGISTRY + " GET /token?scope=repository:team/bundle:pull%2Cpush []")


def test_a_challenge_that_cannot_be_answered_is_refused_with_its_reason() raises:
    var source = _Source(_bundle(1))
    var basic = Fixture()
    basic.token = String("tok")
    basic.challenge = String('Basic realm="x"')
    var basic_repo = _repository(basic^, _entries(_entry("team")))
    var refused = _publish_refusal(basic_repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.AUTH)
    assert_equal(
        String(refused),
        'registry authentication: the registry asks for "Basic" authentication; only Bearer tokens are supported',
    )
    assert_equal(_lines(basic_repo.transport.requests()), _lookup() + "\n")

    var bare = List[String]()
    bare.append('Bearer service="x"')
    bare.append("Bearer")
    for header in bare:
        var fx = Fixture()
        fx.token = String("tok")
        fx.challenge = header.copy()
        var repo = _repository(fx^, _entries(_entry("team")))
        var no_realm = _publish_refusal(repo, source, "1")
        assert_equal(no_realm.kind, OciErrorKind.AUTH, header)
        assert_equal(String(no_realm), "registry authentication: the challenge has no realm", header)

    var silent = Fixture()
    silent.token = String("tok")
    silent.no_challenge = True
    var silent_repo = _repository(silent^, _entries(_entry("team")))
    var none = _publish_refusal(silent_repo, source, "1")
    assert_equal(none.kind, OciErrorKind.AUTH)
    assert_equal(
        String(none),
        "registry authentication: https://" + REGISTRY + "/v2/" + REPO + "/manifests/1: 401 with no WWW-Authenticate",
    )


def test_the_token_request_is_shaped_by_the_challenge() raises:
    var source = _Source(_bundle(1))
    # (what the fixture changes, the token request it must get)
    var query = Fixture()
    query.token = String("tok")
    query.realm_query = True
    var query_repo = _repository(query^, _entries(_entry("team")))
    _ = query_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
    assert_equal(
        query_repo.transport.requests()[1],
        REGISTRY + " GET /token?client=js&" + _PUSH_QUERY + " []",
        "a query the realm has is kept",
    )
    var no_service = Fixture()
    no_service.token = String("tok")
    no_service.challenge_no_service = True
    var no_service_repo = _repository(no_service^, _entries(_entry("team")))
    _ = no_service_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
    assert_equal(
        no_service_repo.transport.requests()[1],
        REGISTRY + " GET /token?scope=repository:team/bundle:pull%2Cpush []",
        "no service, none asked for",
    )
    var fragment = Fixture()
    fragment.token = String("tok")
    fragment.realm = String("https://" + REGISTRY + "/token#SECRET")
    var fragment_repo = _repository(fragment^, _entries(_entry("team")))
    _ = fragment_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
    assert_equal(
        fragment_repo.transport.requests()[1],
        REGISTRY + " GET /token?" + _PUSH_QUERY + " []",
        "a fragment is dropped",
    )


def test_a_token_answer_that_is_not_one_is_refused() raises:
    var source = _Source(_bundle(1))
    var access = Fixture()
    access.token = String("tok")
    access.token_answer = String('{"access_token":"tok"}')
    var access_repo = _repository(access^, _entries(_entry("team")))
    assert_true(
        access_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
        == Published.PUSHED
    )
    var token_url = "https://" + REGISTRY + "/token"
    var cases = List[Tuple[String, String]]()
    cases.append(("not json", token_url + ": the token answer is not JSON: "))
    cases.append(('{"token":""}', token_url + ": the answer holds no token"))
    cases.append(("{}", token_url + ": the answer holds no token"))
    for item in cases:
        var fx = Fixture()
        fx.token = String("tok")
        fx.token_answer = item[0].copy()
        var repo = _repository(fx^, _entries(_entry("team")))
        var refused = _publish_refusal(repo, source, "1")
        assert_equal(refused.kind, OciErrorKind.AUTH, item[0])
        assert_true(String(refused).startswith("registry authentication: " + item[1]), String(refused))
    var failing = Fixture()
    failing.token = String("tok")
    failing.token_status = 503
    var failing_repo = _repository(failing^, _entries(_entry("team")))
    var status = _publish_refusal(failing_repo, source, "1")
    assert_equal(status.kind, OciErrorKind.STATUS)
    assert_equal(status.status, 503)
    assert_equal(String(status), token_url + ": the registry answered 503")


def test_credentials_are_not_sent_to_a_realm_on_another_host() raises:
    var source = _Source(_bundle(1))
    var fx = _private_registry()
    var elsewhere = "https://" + OTHER + "/token"
    fx.realm = elsewhere.copy()
    var repo = _repository(fx^, _entries2(_entry("team").with_credentials(_credentials()), _listed_other()))
    var refused = _publish_refusal(repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.STATUS, String(refused))
    assert_equal(String(refused), elsewhere + ": the registry answered 401")
    var want = List[String]()
    want.append(_lookup())
    want.append(OTHER + " GET /token?" + _PUSH_QUERY + " []")
    assert_equal(_lines(repo.transport.requests()), _lines(want))


def test_credentials_are_not_sent_to_manifest_or_blob_requests() raises:
    var source = _Source(_bundle(1))
    var repo = _repository(_private_registry(), _entries(_entry("team").with_credentials(_credentials())))
    assert_true(
        repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1")) == Published.PUSHED
    )
    var requests = repo.transport.requests()
    assert_equal(requests[0], _lookup())
    assert_equal(requests[1], REGISTRY + " GET /token?" + _PUSH_QUERY + " [" + _BASIC + "]")
    for i in range(2, len(requests)):
        assert_true(requests[i].endswith("[Bearer tok]"), requests[i])
        assert_false(requests[i].find("Basic").or_else(-1) >= 0, requests[i])


def test_credentials_follow_only_the_registrys_own_realm() raises:
    var source = _Source(_bundle(1))
    # The registry's own realm, in capitals: the same authority, so it is sent the credentials.
    var capitals = _private_registry()
    capitals.realm = String("https://REGISTRY.TEST:5000/token")
    var capitals_repo = _repository(capitals^, _entries(_entry("team").with_credentials(_credentials())))
    assert_true(
        capitals_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1"))
        == Published.PUSHED
    )
    assert_equal(
        capitals_repo.transport.requests()[1],
        REGISTRY + " GET /token?" + _PUSH_QUERY + " [" + _BASIC + "]",
    )

    # A realm the policy refuses fails before any request reaches it, and the lookup is all that was sent.
    var refused = List[String]()
    refused.append("http://" + REGISTRY + "/token")
    refused.append("https://unlisted.test:5000/token")
    for realm in refused:
        var fx = _private_registry()
        fx.realm = realm.copy()
        var repo = _repository(fx^, _entries2(_entry("team").with_credentials(_credentials()), _listed_other()))
        var err = _publish_refusal(repo, source, "1")
        assert_equal(err.kind, OciErrorKind.REALM, realm)
        assert_equal(
            String(err),
            "the token realm " + realm + " is not the registry's host or an allowed host",
        )
        assert_equal(_lines(repo.transport.requests()), _lookup() + "\n", realm)

    # A host added with `allow_realm` is asked too, anonymously: it wants basic auth here, so it refuses.
    var added = _private_registry()
    added.realm = String("https://hub-auth.test:5000/token")
    var policy = Policy(_entries(_entry("team").with_credentials(_credentials()))).allow_realm("hub-auth.test:5000")
    var added_repo = _open(policy^, Location.parse(REGISTRY + "/" + REPO), added^)
    var denied = _publish_refusal(added_repo, source, "1")
    assert_equal(denied.kind, OciErrorKind.STATUS, String(denied))
    assert_equal(
        added_repo.transport.requests()[1],
        "hub-auth.test:5000 GET /token?" + _PUSH_QUERY + " []",
    )


def test_the_token_is_reused_and_renewed() raises:
    var first = _Source(_bundle(1))
    var second = _Source(_bundle(2))
    var repo = _repository(_private_registry(), _entries(_entry("team").with_credentials(_credentials())))
    assert_true(
        repo.publish(first.layout, first.artifact.digest, Kind.bundle(), Tag.parse("1")) == Published.PUSHED
    )
    var tokens = 0
    for line in repo.transport.requests():
        if line.find(" GET /token?").or_else(-1) >= 0:
            tokens += 1
    assert_equal(tokens, 1, "the first token served the lookup and every upload")

    repo.transport.token = String("tok2")
    var before = len(repo.transport.requests())
    assert_true(
        repo.publish(second.layout, second.artifact.digest, Kind.bundle(), Tag.parse("2")) == Published.PUSHED
    )
    var lookup = REGISTRY + " GET /v2/" + REPO + "/manifests/2"
    var seen = _since(repo.transport.requests(), before)
    assert_equal(seen[0], lookup + " [Bearer tok]")
    assert_equal(seen[1], REGISTRY + " GET /token?" + _PUSH_QUERY + " [" + _BASIC + "]")
    assert_equal(seen[2], lookup + " [Bearer tok2]")
    for i in range(3, len(seen)):
        assert_true(seen[i].endswith("[Bearer tok2]"), seen[i])

    # A registry that refuses the token it has just issued ends the publish with that said.
    var fresh = _private_registry()
    fresh.refuse_token = True
    var fresh_repo = _repository(fresh^, _entries(_entry("team").with_credentials(_credentials())))
    var refused = _publish_refusal(fresh_repo, first, "1")
    assert_equal(refused.kind, OciErrorKind.AUTH)
    assert_equal(
        String(refused),
        "registry authentication: https://" + REGISTRY + "/v2/" + REPO + "/manifests/1: the registry refused the token it issued",
    )
    var want = List[String]()
    want.append(_lookup())
    want.append(REGISTRY + " GET /token?" + _PUSH_QUERY + " [" + _BASIC + "]")
    want.append(REGISTRY + " GET /v2/" + REPO + "/manifests/1 [Bearer tok]")
    assert_equal(_lines(fresh_repo.transport.requests()), _lines(want))


def test_credentials_are_not_sent_over_plain_http() raises:
    var source = _Source(_bundle(1))
    var host = String("127.0.0.1:5000")
    var fx = Fixture(host, True)
    fx.token = String("tok")
    fx.token_basic = String(_BASIC)
    var plain = Allow.parse(host + "/team").loopback().plain_http_loopback().with_credentials(_credentials())
    var repo = _open(Policy(_entries(plain^)), Location.parse(host + "/" + REPO), fx^)
    var refused = _publish_refusal(repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.STATUS, String(refused))
    assert_equal(String(refused), "http://" + host + "/token: the registry answered 401")
    var want = List[String]()
    want.append(host + " GET /v2/" + REPO + "/manifests/1 []")
    want.append(host + " GET /token?" + _PUSH_QUERY + " []")
    assert_equal(_lines(repo.transport.requests()), _lines(want))


def test_an_anonymous_registry_is_unaffected() raises:
    var source = _Source(_bundle(1))
    var fx = Fixture()
    fx.token = String("tok")
    var other = Allow.parse(OTHER + "/elsewhere").with_credentials(_credentials())
    var repo = _repository(fx^, _entries2(_entry("team"), other^))
    assert_true(
        repo.publish(source.layout, source.artifact.digest, Kind.bundle(), Tag.parse("1")) == Published.PUSHED
    )
    var token_line = REGISTRY + " GET /token?" + _PUSH_QUERY + " []"
    assert_equal(repo.transport.requests()[1], token_line)

    # A realm that wants basic auth refuses a request that carries none.
    var wanting = Fixture()
    wanting.token = String("tok")
    wanting.token_basic = String(_BASIC)
    var wanting_repo = _repository(wanting^, _entries(_entry("team")))
    var refused = _publish_refusal(wanting_repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.STATUS, String(refused))
    assert_equal(refused.status, 401)
    assert_equal(wanting_repo.transport.requests()[1], token_line)


def test_nothing_printed_or_raised_holds_the_user_the_password_or_the_header() raises:
    assert_equal(String(_credentials()), "Credentials(<redacted>)")
    var allow = _entry("team").with_credentials(_credentials())
    var shown = String(allow)
    assert_true(shown.find("<redacted>").or_else(-1) >= 0, shown)
    var secrets = List[String]()
    secrets.append(_USER)
    secrets.append(_PASSWORD)
    secrets.append(_BASIC)
    secrets.append("cHVsbGVyOnMzY3JldC1wYXNzLTE=")
    for secret in secrets:
        assert_false(shown.find(secret).or_else(-1) >= 0, secret)
    var policy_shown = String(Policy(_entries(allow^)))
    assert_true(policy_shown.find("<redacted>").or_else(-1) >= 0, policy_shown)
    for secret in secrets:
        assert_false(policy_shown.find(secret).or_else(-1) >= 0, secret)

    # The realm refuses a wrong password; the error is the realm's status and holds none of it.
    var source = _Source(_bundle(1))
    var wrong = Credentials(_USER, "wrong-pass")
    var repo = _repository(_private_registry(), _entries(_entry("team").with_credentials(wrong^)))
    var refused = _publish_refusal(repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.STATUS, String(refused))
    var url = "https://" + REGISTRY + "/token"
    assert_equal(String(refused), url + ": the registry answered 401")
    # The wrong password did reach the realm, so the test looks for the right thing.
    assert_equal(repo.transport.requests()[1], REGISTRY + " GET /token?" + _PUSH_QUERY + " [Basic cHVsbGVyOndyb25nLXBhc3M=]")
    assert_false(String(refused).find("wrong-pass").or_else(-1) >= 0)
    assert_false(String(refused).find("cHVsbGVy").or_else(-1) >= 0)


def test_query_values_are_escaped() raises:
    assert_equal(
        query_escape("repository:library/busybox:pull"),
        "repository:library/busybox:pull",
    )
    assert_equal(query_escape("a b&c=d," + chr(0xE9)), "a%20b%26c%3Dd%2C%C3%A9")
    assert_equal(query_escape("repository:team/bundle:pull,push"), "repository:team/bundle:pull%2Cpush")
    assert_equal(query_escape("sha256:" + String("ab")), "sha256:ab")


def main() raises:
    test_a_bearer_challenge_is_read()
    test_a_challenge_that_cannot_be_answered_is_refused_with_its_reason()
    test_the_token_request_is_shaped_by_the_challenge()
    test_a_token_answer_that_is_not_one_is_refused()
    test_credentials_are_not_sent_to_a_realm_on_another_host()
    test_credentials_are_not_sent_to_manifest_or_blob_requests()
    test_credentials_follow_only_the_registrys_own_realm()
    test_the_token_is_reused_and_renewed()
    test_credentials_are_not_sent_over_plain_http()
    test_an_anonymous_registry_is_unaffected()
    test_nothing_printed_or_raised_holds_the_user_the_password_or_the_header()
    test_query_values_are_escaped()
    print("test_token_flow: PASS")
