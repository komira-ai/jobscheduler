# =============================================================================
# test_default_mode.mojo: the default mode adds nothing to a launch and checks
# that the advertised URL is one a host can dial (js_network.default).
#
# The port of crates/js-lease-server/tests/network/default_mode.rs, all three
# tests: `the_default_mode_contributes_nothing`,
# `the_advertised_url_must_be_http_or_https_with_a_host` (each URL, each
# refusal by its whole text) and `an_https_service_needs_its_certificate_files`.
# The Rust test names the certificate that does not open by `contains`; the
# message here is held whole up to the system's own words for the failure
# (the path, then `: `).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_network import DefaultMode, NetworkError, NetworkMode
from js_network._kit import TEN_MINUTES_NS, ctx, host
from js_network._testing import Scratch

comptime _URL = "https://sched.example.org:7301"


def _refusal(mode: DefaultMode) raises -> String:
    """The text of the refusal of `mode.check()`; fails when it accepts."""
    try:
        mode.check()
    except e:
        return String(e)
    raise Error("accepted")


def test_the_default_mode_contributes_nothing() raises:
    """Asserts that the default mode contributes no step and no secret, describes
    no step, and forgets a host without a call. Catches a default mode that adds
    a boot step."""
    var mode = DefaultMode(_URL, List[String]())
    var name = host()
    var launch = ctx(name, TEN_MINUTES_NS)
    var contribution = mode.prepare(launch)
    assert_equal(len(contribution.steps), 0)
    assert_equal(len(contribution.secrets), 0)
    assert_equal(len(mode.describe(launch)), 0)
    mode.forget(name)


def test_the_advertised_url_must_be_http_or_https_with_a_host() raises:
    """Asserts that an `http` or `https` URL with a host passes, and that anything
    else (no scheme, another scheme, no host, text that is no URL, nothing) is
    refused with the URL quoted in the whole text. Catches a scheme check that
    accepts ftp and a refusal that does not say which URL."""
    var good = List[String]()
    good.append(String(_URL))
    good.append("http://127.0.0.1:7301")
    good.append("https://sched.example.org")
    for ok in good:
        DefaultMode(ok, List[String]()).check()
    var bad = List[String]()
    bad.append("sched.example.org:7301")
    bad.append("ftp://sched.example.org")
    bad.append("https://")
    bad.append("not a url")
    bad.append("")
    for url in bad:
        assert_equal(
            _refusal(DefaultMode(url, List[String]())),
            'network: advertise_url "' + url + '" must be an http or https URL with a host',
        )


def test_an_https_service_needs_its_certificate_files() raises:
    """Asserts that for `https` the certificate files must open, and the first
    that does not is named after the path and a colon; and that for `http` they
    are not looked at. Catches a check that never opens the files, and one that
    opens them for a plain-http service."""
    var scratch = Scratch()
    var cert = scratch.write("cert.pem", "pem", 0o600)
    var key = scratch.write("key.pem", "pem", 0o600)
    var both = List[String]()
    both.append(cert)
    both.append(key)
    DefaultMode(_URL, both^).check()

    var absent = scratch.dir + "/absent.pem"
    var files = List[String]()
    files.append(cert)
    files.append(absent)
    var said = _refusal(DefaultMode(_URL, files^))
    assert_true(said.startswith("network: " + absent + ": "), said)
    assert_true("absent.pem" in said)

    var only_absent = List[String]()
    only_absent.append(absent)
    DefaultMode("http://127.0.0.1:7301", only_absent^).check()


def main() raises:
    test_the_default_mode_contributes_nothing()
    test_the_advertised_url_must_be_http_or_https_with_a_host()
    test_an_https_service_needs_its_certificate_files()
    print("test_default_mode: PASS")
