# =============================================================================
# test_publish.mojo: publishing an artifact read from a layout directory to a
# registry served in memory: what a publish sends and in what order, that the
# same manifest under its tag again sends only the lookup, that a tag naming
# another manifest is never moved, and every answer of a registry a publish
# must not go on from.
#
# The ported tests of crates/js-oci/tests/push.rs:
# `a_layout_is_published_under_its_tag_and_pulls_back_by_digest`,
# `the_same_manifest_under_its_tag_again_sends_only_the_lookup`,
# `a_tag_that_names_another_manifest_is_refused_and_left_as_it_is`,
# `the_push_token_is_asked_for_with_the_entrys_credentials`,
# `an_upload_location_with_a_query_gets_the_digest_added_to_it`,
# `an_upload_location_off_the_registry_is_refused_before_any_bytes_go_there`,
# `a_refused_write_or_lookup_fails_the_publish_with_the_registrys_status`,
# `a_manifest_stored_as_another_digest_is_refused`,
# `a_digest_the_layout_does_not_hold_sends_nothing`,
# `a_publish_to_a_plain_http_loopback_registry_goes_over_http` and
# `an_altered_blob_in_the_layout_stops_the_publish_before_the_manifest`.
#
# NOT ported: `a_pull_token_is_not_sent_with_a_publish`, which pulls a manifest
# from the registry first (the registry-side fetch is step J18's); the token of
# a publish is asked for with the push scope, which the first test and
# test_token_flow.mojo assert, and a token held is reused or renewed
# (test_token_flow.mojo, `the_token_is_reused_and_renewed`). The pull-back half
# of the first test is replaced by the registry's state: the tag, the manifest
# and every blob are what the layout held.
#
# Differences from the Rust tests: the registry is `js_oci.testing.Fixture`, a
# registry in memory over komira's `FakeOciRegistry` (no socket is bound or
# connected, nor any name looked up) that logs each request as
# `<host> <METHOD> <path> [<authorization>]`, as the Rust fixture does; its
# host is `registry.test:5000`, a name only (the Rust fixture binds a port); the
# upload sessions are the fake's (`sess-1`, `sess-2`, ...); and the address
# rule for an IP literal, which the Rust client applies when it connects, is
# applied before the first request (two new tests at the end), since a fake
# never connects.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from oci.oci_fake_registry import LOCATION_ABSOLUTE_SAME_HOST, LOCATION_PLAINTEXT, LOCATION_RELATIVE_WITH_QUERY

from js_oci import (
    Allow,
    Credentials,
    Digest,
    Kind,
    Layout,
    LayoutFault,
    Location,
    OciError,
    OciErrorKind,
    Policy,
    Published,
    Repository,
    Tag,
    media,
)
from js_oci.testing import (
    Artifact,
    Fixture,
    REGISTRY,
    REPO,
    Scratch,
    blob_path,
    write_file,
    write_layout,
)

comptime _USER = "pusher"
comptime _PASSWORD = "run-secret-1"
# `Basic` and the base64 of `pusher:run-secret-1` (RFC 7617).
comptime _BASIC = "Basic cHVzaGVyOnJ1bi1zZWNyZXQtMQ=="
# What a publish's token request asks for: the repository's pull and push scope, whatever the challenge names.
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
    """A bundle of two layers."""
    var layers = List[List[UInt8]]()
    layers.append(_filled(marker, 11))
    layers.append(_filled(7, 5000))
    return Artifact.bundle(layers^)


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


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


def _tag(text: String) raises OciError -> Tag:
    return Tag.parse(text)


def _registry() -> Fixture:
    """A registry in memory whose token realm issues `tok`."""
    var fx = Fixture()
    fx.token = String("tok")
    return fx^


struct _Source(Movable):
    """An artifact written as a layout under a scratch directory, and the layout opened."""

    var scratch: Scratch
    var artifact: Artifact
    var layout: Layout

    def __init__(out self, var artifact: Artifact) raises:
        var scratch = Scratch("publish")
        write_layout(scratch.path, artifact)
        self.layout = Layout.open(scratch.path)
        self.scratch = scratch^
        self.artifact = artifact^


def _policy(entry: String) raises OciError -> Policy:
    var entries = List[Allow]()
    entries.append(Allow.parse(entry))
    return Policy(entries^)


def _repository(var fx: Fixture) raises OciError -> Repository[Fixture]:
    """A repository of `team/bundle` on the fixture, under the entry `registry.test:5000/team`."""
    return Repository[Fixture](_policy(REGISTRY + "/team"), Location.parse(REGISTRY + "/" + REPO), fx^)


def _open(var policy: Policy, var location: Location, var transport: Fixture) raises OciError -> Repository[Fixture]:
    """The repository, made in a function that raises `OciError` as the constructor does (this toolchain's compiler
    crashes on the generic constructor where its typed error propagates into a function that raises untyped `Error`)."""
    return Repository[Fixture](policy^, location^, transport^)


def _publish(mut repo: Repository[Fixture], source: _Source, under: String) raises -> Published:
    return repo.publish(source.layout, source.artifact.digest, Kind.bundle(), _tag(under))


def _publish_refusal(mut repo: Repository[Fixture], source: _Source, under: String) -> OciError:
    try:
        _ = repo.publish(source.layout, source.artifact.digest, Kind.bundle(), _tag(under))
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _upload(n: Int, blob: List[UInt8]) -> List[String]:
    var out = List[String]()
    out.append(REGISTRY + " POST /v2/" + REPO + "/blobs/uploads/ [Bearer tok]")
    out.append(
        REGISTRY + " PUT /v2/" + REPO + "/blobs/uploads/sess-" + String(n) + "?digest=" + Digest.of(blob).as_str()
        + " [Bearer tok]"
    )
    return out^


def test_a_layout_is_published_under_its_tag() raises:
    var source = _Source(_bundle(1))
    var artifact = source.artifact.copy()
    var repo = _repository(_registry())
    assert_true(_publish(repo, source, "1") == Published.PUSHED)

    var want = List[String]()
    want.append(REGISTRY + " GET /v2/" + REPO + "/manifests/1 []")
    want.append(REGISTRY + " GET /token?" + _PUSH_QUERY + " []")
    want.append(REGISTRY + " GET /v2/" + REPO + "/manifests/1 [Bearer tok]")
    want.extend(_upload(1, artifact.config))
    want.extend(_upload(2, artifact.layers[0]))
    want.extend(_upload(3, artifact.layers[1]))
    want.append(REGISTRY + " PUT /v2/" + REPO + "/manifests/1 [Bearer tok]")
    assert_equal(_lines(repo.transport.requests()), _lines(want))

    # The registry holds the manifest under the tag and under its digest, and every blob.
    assert_equal(repo.transport.tag_digest("1"), artifact.digest.as_str())
    assert_true(repo.transport.has_manifest(artifact.digest))
    assert_true(repo.transport.has_blob(Digest.of(artifact.config)))
    assert_true(repo.transport.has_blob(Digest.of(artifact.layers[0])))
    assert_true(repo.transport.has_blob(Digest.of(artifact.layers[1])))
    # The manifest went as its bytes, under its own media type; the lookup asked for the kind's types.
    assert_true(repo.transport.manifest_bytes(artifact.digest).value() == artifact.manifest)
    var types = repo.transport.content_types()
    assert_equal(types[len(types) - 1], media.OCI_MANIFEST)
    assert_equal(types[4], "application/octet-stream")
    assert_equal(
        repo.transport.accepts()[0],
        media.OCI_MANIFEST + ", " + media.OCI_INDEX + ", " + media.DOCKER_LIST,
    )


def test_the_same_manifest_under_its_tag_again_sends_only_the_lookup() raises:
    var source = _Source(_bundle(1))
    var repo = _repository(_registry())
    _ = _publish(repo, source, "1")
    var before = len(repo.transport.requests())
    var again = _publish(repo, source, "1")
    assert_true(again == Published.ALREADY_THERE)
    # The token the first publish got is held, so this one asks for none: the lookup is all that is sent.
    var want = List[String]()
    want.append(REGISTRY + " GET /v2/" + REPO + "/manifests/1 [Bearer tok]")
    assert_equal(_lines(_since(repo.transport.requests(), before)), _lines(want))


def test_a_tag_that_names_another_manifest_is_refused_and_left_as_it_is() raises:
    var first = _Source(_bundle(1))
    var second = _Source(_bundle(2))
    var repo = _repository(_registry())
    _ = _publish(repo, first, "1")
    var before = len(repo.transport.requests())
    var refused = _publish_refusal(repo, second, "1")
    assert_equal(refused.kind, OciErrorKind.TAG_HELD)
    assert_equal(
        String(refused),
        "the tag 1 names " + first.artifact.digest.as_str() + ", not " + second.artifact.digest.as_str()
        + ": a tag is never moved to another manifest; publish under a new tag",
    )
    var seen = _since(repo.transport.requests(), before)
    assert_equal(len(seen), 1, "only the lookup was sent")
    assert_equal(seen[0], REGISTRY + " GET /v2/" + REPO + "/manifests/1 [Bearer tok]")
    assert_equal(repo.transport.tag_digest("1"), first.artifact.digest.as_str())

    assert_true(_publish(repo, second, "2") == Published.PUSHED)
    assert_equal(repo.transport.tag_digest("2"), second.artifact.digest.as_str())


def test_the_push_token_is_asked_for_with_the_entrys_credentials() raises:
    var source = _Source(_bundle(1))
    var fx = _registry()
    fx.token_basic = String(_BASIC)
    var entries = List[Allow]()
    entries.append(Allow.parse(REGISTRY + "/team").with_credentials(Credentials(_USER, _PASSWORD)))
    var repo = _open(Policy(entries^), Location.parse(REGISTRY + "/" + REPO), fx^)
    assert_true(_publish(repo, source, "1") == Published.PUSHED)
    var requests = repo.transport.requests()
    assert_equal(requests[1], REGISTRY + " GET /token?" + _PUSH_QUERY + " [" + _BASIC + "]")
    var writes = 0
    for line in requests:
        if line.find(" POST ").or_else(-1) >= 0 or line.find(" PUT ").or_else(-1) >= 0:
            writes += 1
            assert_true(line.endswith("[Bearer tok]"), line)
    assert_equal(writes, 7)


def test_an_upload_location_with_a_query_gets_the_digest_added_to_it() raises:
    var source = _Source(_bundle(1))
    var fx = _registry()
    fx.fake.location_mode = LOCATION_RELATIVE_WITH_QUERY
    var repo = _repository(fx^)
    _ = _publish(repo, source, "1")
    var config = Digest.of(source.artifact.config)
    assert_equal(
        repo.transport.requests()[4],
        REGISTRY + " PUT /v2/" + REPO + "/blobs/uploads/sess-1?_state=abc&digest=" + config.as_str() + " [Bearer tok]",
    )


def test_a_relative_upload_location_is_resolved_against_the_uploads_start() raises:
    var empty = List[List[UInt8]]()
    var source = _Source(Artifact.bundle(empty^))
    var fx = _registry()
    fx.upload_location = String("sess-1?_state=abc")
    var repo = _repository(fx^)
    _ = _publish(repo, source, "1")
    var config = Digest.of(source.artifact.config)
    assert_equal(
        repo.transport.requests()[4],
        REGISTRY + " PUT /v2/" + REPO + "/blobs/uploads/sess-1?_state=abc&digest=" + config.as_str() + " [Bearer tok]",
    )


def test_an_absolute_upload_location_on_the_registrys_own_host_is_followed() raises:
    var source = _Source(_bundle(1))
    var fx = _registry()
    fx.fake.location_mode = LOCATION_ABSOLUTE_SAME_HOST
    var repo = _repository(fx^)
    assert_true(_publish(repo, source, "1") == Published.PUSHED)
    assert_equal(repo.transport.tag_digest("1"), source.artifact.digest.as_str())


def _start() -> String:
    return "https://" + REGISTRY + "/v2/" + REPO + "/blobs/uploads/"


def _elsewhere(location: String, shown: String) raises:
    var source = _Source(_bundle(1))
    var fx = _registry()
    fx.upload_location = location.copy()
    var repo = _repository(fx^)
    var before = len(repo.transport.requests())
    var refused = _publish_refusal(repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.UPLOAD, location)
    assert_equal(
        String(refused),
        _start() + ": the upload goes on at " + shown + ", not on the registry's own host",
        location,
    )
    for line in _since(repo.transport.requests(), before):
        assert_false(line.find(" PUT ").or_else(-1) >= 0, location + ": " + line)


def test_an_upload_location_off_the_registry_is_refused_before_any_bytes_go_there() raises:
    var base = "/v2/" + REPO + "/blobs/uploads/9"
    _elsewhere("https://other.test:5000" + base, "https://other.test:5000" + base)
    _elsewhere("http://registry.test:5000" + base, "http://registry.test:5000" + base)
    _elsewhere("https://registry.test:5001/u", "https://registry.test:5001/u")
    _elsewhere("/a b", "https://registry.test:5000/a b")
    var source = _Source(_bundle(1))
    var fx = _registry()
    fx.upload_location = String("")
    var repo = _repository(fx^)
    var none = _publish_refusal(repo, source, "1")
    assert_equal(none.kind, OciErrorKind.UPLOAD)
    assert_equal(String(none), _start() + ": the upload's answer has no Location")
    assert_equal(repo.transport.tag_digest("1"), "")


def test_a_refused_write_or_lookup_fails_the_publish_with_the_registrys_status() raises:
    var source = _Source(_bundle(1))
    var writes = _registry()
    writes.write_status = 403
    var writes_repo = _repository(writes^)
    var refused = _publish_refusal(writes_repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.STATUS)
    assert_equal(refused.status, 403)
    assert_equal(String(refused), "https://" + REGISTRY + "/v2/" + REPO + "/blobs/uploads/: the registry answered 403")

    var lookups = _registry()
    lookups.status = 500
    var lookups_repo = _repository(lookups^)
    var failed = _publish_refusal(lookups_repo, source, "1")
    assert_equal(failed.kind, OciErrorKind.STATUS)
    assert_equal(String(failed), "https://" + REGISTRY + "/v2/" + REPO + "/manifests/1: the registry answered 500")
    for line in lookups_repo.transport.requests():
        assert_false(line.find(" POST ").or_else(-1) >= 0, "nothing is uploaded after a failed lookup: " + line)


def test_a_manifest_stored_as_another_digest_is_refused() raises:
    var source = _Source(_bundle(1))
    var other = "sha256:" + _repeat("0", 64)
    var rewriting = _registry()
    rewriting.stored_digest = other.copy()
    var rewriting_repo = _repository(rewriting^)
    var refused = _publish_refusal(rewriting_repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.UPLOAD)
    assert_equal(
        String(refused),
        "https://" + REGISTRY + "/v2/" + REPO + '/manifests/1: the registry stored the manifest as "' + other
        + '", not ' + source.artifact.digest.as_str(),
    )
    var silent = _registry()
    silent.stored_digest = String("")
    var silent_repo = _repository(silent^)
    assert_true(_publish(silent_repo, source, "1") == Published.PUSHED)


def test_a_digest_the_layout_does_not_hold_sends_nothing() raises:
    var source = _Source(_bundle(1))
    var repo = _repository(_registry())
    var absent = _bundle(9).digest.copy()
    var kind = OciErrorKind.NONE
    var fault = -1
    try:
        _ = repo.publish(source.layout, absent, Kind.bundle(), _tag("1"))
    except e:
        kind = e.kind
        fault = e.fault
    assert_equal(kind, OciErrorKind.LAYOUT)
    assert_equal(fault, LayoutFault.NOT_LISTED)
    assert_equal(len(repo.transport.requests()), 0)


def test_a_publish_to_a_plain_http_loopback_registry_goes_over_http() raises:
    var source = _Source(_bundle(1))
    var host = String("127.0.0.1:5000")
    var entries = List[Allow]()
    entries.append(Allow.parse(host + "/team").loopback().plain_http_loopback())
    var fx = Fixture(host, True)
    fx.token = String("tok")
    fx.fake.location_mode = LOCATION_PLAINTEXT
    var repo = _open(Policy(entries^), Location.parse(host + "/" + REPO), fx^)
    assert_true(repo.plain)
    assert_true(_publish(repo, source, "1") == Published.PUSHED)
    assert_equal(repo.transport.tag_digest("1"), source.artifact.digest.as_str())
    # The token's realm is the registry's own authority over http.
    assert_equal(
        repo.transport.requests()[1],
        host + " GET /token?" + _PUSH_QUERY + " []",
    )

    # An https Location is not the registry's own, which is plain http.
    var secure = Fixture(host, True)
    secure.token = String("tok")
    secure.fake.location_mode = LOCATION_ABSOLUTE_SAME_HOST
    var entries_again = List[Allow]()
    entries_again.append(Allow.parse(host + "/team").loopback().plain_http_loopback())
    var secure_repo = _open(Policy(entries_again^), Location.parse(host + "/" + REPO), secure^)
    var refused = OciError(OciErrorKind.NONE, String(""))
    try:
        _ = secure_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), _tag("1"))
    except e:
        refused = e^
    assert_equal(refused.kind, OciErrorKind.UPLOAD, String(refused))
    assert_equal(
        String(refused),
        "http://" + host + "/v2/" + REPO + "/blobs/uploads/: the upload goes on at https://" + host + "/v2/" + REPO
        + "/blobs/uploads/sess-1, not on the registry's own host",
    )


def test_an_altered_blob_in_the_layout_stops_the_publish_before_the_manifest() raises:
    var source = _Source(_bundle(1))
    var artifact = source.artifact.copy()
    write_file(blob_path(source.scratch.path, Digest.of(artifact.layers[1])), _filled(8, 5000))
    var repo = _repository(_registry())
    var refused = _publish_refusal(repo, source, "1")
    assert_equal(refused.kind, OciErrorKind.BLOB_DIGEST, String(refused))
    assert_equal(repo.transport.tag_digest("1"), "")
    assert_true(repo.transport.has_blob(Digest.of(artifact.config)), "what was sent before the bad blob stays")
    assert_false(repo.transport.has_blob(Digest.of(artifact.layers[1])))


def test_an_ip_literal_registry_is_refused_unless_its_entry_exempts_the_class() raises:
    var source = _Source(_bundle(1))
    var host = String("127.0.0.1:5000")
    var entries = List[Allow]()
    entries.append(Allow.parse(host + "/team"))
    var refused_repo = _open(Policy(entries^), Location.parse(host + "/" + REPO), Fixture(host, False))
    var refused = OciError(OciErrorKind.NONE, String(""))
    try:
        _ = refused_repo.publish(source.layout, source.artifact.digest, Kind.bundle(), _tag("1"))
    except e:
        refused = e^
    assert_equal(refused.kind, OciErrorKind.ADDRESS, String(refused))
    assert_equal(String(refused), "127.0.0.1 resolves to 127.0.0.1, a loopback address")
    assert_equal(len(refused_repo.transport.requests()), 0, "no request is sent to a refused address")

    var allowed = List[Allow]()
    allowed.append(Allow.parse(host + "/team").loopback())
    var fx = Fixture(host, False)
    var repo = _open(Policy(allowed^), Location.parse(host + "/" + REPO), fx^)
    assert_true(repo.publish(source.layout, source.artifact.digest, Kind.bundle(), _tag("1")) == Published.PUSHED)


def test_a_repository_the_policy_does_not_list_is_refused_before_any_request() raises:
    var fx = _registry()
    var refused = OciError(OciErrorKind.NONE, String(""))
    try:
        _ = _open(_policy("ghcr.io/komira-ai"), Location.parse(REGISTRY + "/" + REPO), fx^)
    except e:
        refused = e^
    assert_equal(refused.kind, OciErrorKind.NOT_ALLOWED, String(refused))
    assert_equal(String(refused), REGISTRY + "/" + REPO + " is not on the registry allow-list")


def main() raises:
    test_a_layout_is_published_under_its_tag()
    test_the_same_manifest_under_its_tag_again_sends_only_the_lookup()
    test_a_tag_that_names_another_manifest_is_refused_and_left_as_it_is()
    test_the_push_token_is_asked_for_with_the_entrys_credentials()
    test_an_upload_location_with_a_query_gets_the_digest_added_to_it()
    test_a_relative_upload_location_is_resolved_against_the_uploads_start()
    test_an_absolute_upload_location_on_the_registrys_own_host_is_followed()
    test_an_upload_location_off_the_registry_is_refused_before_any_bytes_go_there()
    test_a_refused_write_or_lookup_fails_the_publish_with_the_registrys_status()
    test_a_manifest_stored_as_another_digest_is_refused()
    test_a_digest_the_layout_does_not_hold_sends_nothing()
    test_a_publish_to_a_plain_http_loopback_registry_goes_over_http()
    test_an_altered_blob_in_the_layout_stops_the_publish_before_the_manifest()
    test_an_ip_literal_registry_is_refused_unless_its_entry_exempts_the_class()
    test_a_repository_the_policy_does_not_list_is_refused_before_any_request()
    print("test_publish: PASS")
