# =============================================================================
# test_location.mojo: where an artifact lives: the registry that serves its
# repository, and the host and port of a URL.
#
# The ported tests of crates/js-oci/src/location.rs
# (`registries_and_repositories_are_told_apart`,
# `a_name_that_is_not_a_registry_path_is_refused`,
# `host_headers_leave_out_the_https_port_and_bracket_ipv6`,
# `the_authority_of_a_uri_is_normalised`).
#
# Difference from the Rust tests: `Authority.of_url(url, default_port)` reads
# the authority of a URL's text, where Rust reads a `hyper::Uri`. The last test
# is new: it holds `Authority` equality, which the policy and the token flow
# rely on, to the case and default-port rules.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import Authority, HTTPS_PORT, Location, OciError, OciErrorKind, component_ok, path_ok


def _at(registry: String, endpoint: String, repository: String) -> String:
    return registry + " " + endpoint + " " + repository


def _parts(name: String) raises -> String:
    """The registry, the endpoint and the repository `name` spells."""
    var loc = Location.parse(name)
    return _at(String(loc.registry()), String(loc.endpoint()), loc.repository())


def _refusal(name: String) -> OciError:
    try:
        _ = Location.parse(name)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def test_registries_and_repositories_are_told_apart() raises:
    var hub = _at("docker.io:443", "registry-1.docker.io:443", "library/busybox")
    assert_equal(_parts("docker.io/library/busybox"), hub)
    assert_equal(_parts("docker.io/busybox"), hub)
    assert_equal(_parts("busybox"), hub)
    assert_equal(String(Location.parse("index.docker.io/busybox").endpoint()), "registry-1.docker.io:443")
    assert_equal(_parts("someone/tool"), _at("docker.io:443", "registry-1.docker.io:443", "someone/tool"))
    assert_equal(_parts("ghcr.io/komira-ai/bundle"), _at("ghcr.io:443", "ghcr.io:443", "komira-ai/bundle"))
    assert_equal(_parts("localhost/x"), _at("localhost:443", "localhost:443", "x"))
    assert_equal(_parts("127.0.0.1:5000/a/b"), _at("127.0.0.1:5000", "127.0.0.1:5000", "a/b"))
    assert_equal(_parts("[::1]:5000/a"), _at("[::1]:5000", "[::1]:5000", "a"))
    assert_equal(String(Location.parse("Registry.Example/a").registry()), "registry.example:443", "host names are compared in lower case")


def test_a_name_that_is_not_a_registry_path_is_refused() raises:
    var bad = List[String]()
    bad.append("gcr.io/")
    bad.append("docker.io//x")
    bad.append("a//b")
    bad.append("gcr.io/a/../b")
    bad.append("gcr.io/A/b")
    bad.append("gcr.io/a b")
    bad.append("gcr.io/-a")
    bad.append("gcr.io/a-")
    bad.append("gcr.io:notaport/a")
    bad.append("gcr.io:1:2/a")
    bad.append("[::1/a")
    bad.append("[nonsense]:5000/a")
    bad.append("[::1]x/a")
    bad.append("gcr.io:99999/a")
    bad.append(":5000/a")
    bad.append("my_host.io/a")
    bad.append("")
    for name in bad:
        var refused = _refusal(name)
        assert_equal(refused.kind, OciErrorKind.REFERENCE, "'" + name + "' was taken")
        assert_equal(String(refused), '"' + name + '" is not a well formed registry reference')


def test_path_components_follow_the_distribution_spec() raises:
    assert_true(component_ok("a"))
    assert_true(component_ok("a.b_c-d9"))
    assert_false(component_ok(""))
    assert_false(component_ok(".a"))
    assert_false(component_ok("a."))
    assert_false(component_ok("A"))
    assert_false(component_ok(".."))
    assert_true(path_ok("team/bundle"))
    assert_false(path_ok("team//bundle"))
    assert_false(path_ok("team/"))
    assert_false(path_ok(""))


def _header(name: String) raises -> String:
    return Location.parse(name).endpoint().header_or(HTTPS_PORT)


def test_host_headers_leave_out_the_https_port_and_bracket_ipv6() raises:
    assert_equal(_header("ghcr.io/a"), "ghcr.io")
    assert_equal(_header("ghcr.io:8443/a"), "ghcr.io:8443")
    assert_equal(_header("[::1]/a"), "[::1]")
    assert_equal(_header("[::1]:5000/a"), "[::1]:5000")


def test_the_authority_of_a_url_is_normalised() raises:
    var a = Authority.of_url("https://Example.COM/x", HTTPS_PORT).value().copy()
    assert_equal(String(a), "example.com:443")
    assert_equal(a.host(), "example.com")
    assert_equal(a.port(), UInt16(443))
    assert_equal(String(Authority.of_url("https://[fd00::1]:8443/x", HTTPS_PORT).value()), "[fd00::1]:8443")
    assert_equal(String(Authority.of_url("http://127.0.0.1/x", UInt16(80)).value()), "127.0.0.1:80")
    assert_false(Bool(Authority.of_url("/just/a/path", HTTPS_PORT)))


def test_an_authority_is_compared_as_the_connection_sees_it() raises:
    assert_true(Authority.parse("Registry.Example:5000").value() == Authority.parse("registry.example:5000").value())
    assert_false(Authority.parse("registry.example:5000").value() == Authority.parse("registry.example").value())
    assert_true(Authority.parse("registry.example").value() == Authority.parse("registry.example:443").value())
    assert_equal(Authority.parse("[::1]:5000").value().host(), "::1")
    assert_false(Bool(Authority.parse("")))
    assert_false(Bool(Authority.parse("a b")))


def main() raises:
    test_registries_and_repositories_are_told_apart()
    test_a_name_that_is_not_a_registry_path_is_refused()
    test_path_components_follow_the_distribution_spec()
    test_host_headers_leave_out_the_https_port_and_bracket_ipv6()
    test_the_authority_of_a_url_is_normalised()
    test_an_authority_is_compared_as_the_connection_sees_it()
    print("test_location: PASS")
