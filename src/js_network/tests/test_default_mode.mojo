# =============================================================================
# test_default_mode.mojo: the default mode adds nothing to a launch and checks
# that the advertised URL is one a host can dial.
#
# The port of crates/js-lease-server/tests/network/default_mode.rs (the three
# tests). Files are made in the run's scratch directory. `DefaultMode` takes
# the advertised URL and the list of certificate paths; `LaunchCtx` the pool,
# the host and the lifetime of a secret in nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_elastic import AcquireId, HostName, SchedulerId

from js_network import DefaultMode, LaunchCtx, NetworkError, NetworkMode, has_http_host

comptime URL = "https://sched.example.org:7301"
comptime TEN_MINUTES: UInt64 = 600_000_000_000


def _host() raises -> HostName:
    return HostName.derive(SchedulerId.new("sched"), AcquireId.new("a1"))


def _write(dir: String, name: String, text: String) raises -> String:
    """A file `name` in the new scratch directory `dir`, mode 0600."""
    var base = test_tmpdir() + "/" + dir
    _ = mkdirat(at_cwd(), base, 0o700)
    var path = base + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String(text).as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


def _refusal(url: String, files: List[String]) raises -> NetworkError:
    """The error `check` of a mode of `url` and `files` gives."""
    var refused = Optional[NetworkError]()
    try:
        DefaultMode(url, files.copy()).check()
    except e:
        refused = e^
    if not refused:
        raise Error("the check of " + url + " passed")
    return refused.take()


def test_the_default_mode_contributes_nothing() raises:
    """Prepare gives no step and no secret, describe no step, and forget
    returns without a call."""
    var mode = DefaultMode(String(URL), List[String]())
    var host = _host()
    var launch = LaunchCtx(String("pool"), host.copy(), TEN_MINUTES)
    var contribution = mode.prepare(launch)
    assert_equal(len(contribution.steps), 0)
    assert_equal(len(contribution.secrets), 0)
    assert_equal(len(mode.describe(launch)), 0)
    mode.forget(host)


def test_the_advertised_url_must_be_http_or_https_with_a_host() raises:
    """An `http` or `https` URL with a host passes; no scheme, another scheme,
    no host, text that is no URL and the empty text are refused, and the
    message is the whole documented sentence with the URL quoted."""
    var good: List[String] = [String(URL), "http://127.0.0.1:7301", "https://sched.example.org"]
    for ok in good:
        DefaultMode(ok.copy(), List[String]()).check()
    var bad: List[String] = ["sched.example.org:7301", "ftp://sched.example.org", "https://", "not a url", ""]
    for url in bad:
        var err = _refusal(url.copy(), List[String]())
        assert_equal(err.kind, NetworkError.MISCONFIGURED, url)
        assert_equal(err.text, 'advertise_url "' + url + '" must be an http or https URL with a host')


def test_a_url_has_an_http_host_only_with_a_scheme_and_a_host() raises:
    """`has_http_host` is the rule `check` applies to the URL."""
    assert_true(has_http_host(String(URL)))
    assert_true(has_http_host("http://127.0.0.1:7301"))
    assert_true(has_http_host("https://sched.example.org"))
    assert_false(has_http_host("sched.example.org:7301"))
    assert_false(has_http_host("ftp://sched.example.org"))
    assert_false(has_http_host("https://"))
    assert_false(has_http_host("http://"))
    assert_false(has_http_host("not a url"))
    assert_false(has_http_host(""))


def test_an_https_service_needs_its_certificate_files() raises:
    """For `https` the certificate files must open, and the first that does
    not is named; for `http` they are not looked at."""
    var cert = _write("dm_cert", "cert.pem", "pem")
    var key = _write("dm_cert", "key.pem", "pem")
    var absent = test_tmpdir() + "/dm_cert/absent.pem"
    DefaultMode(String(URL), [cert.copy(), key.copy()]).check()

    var err = _refusal(String(URL), [cert.copy(), absent.copy()])
    assert_equal(err.kind, NetworkError.MISCONFIGURED)
    assert_true(err.text.startswith(absent + ": "), err.text)

    DefaultMode(String("http://127.0.0.1:7301"), [absent.copy()]).check()


def test_the_first_certificate_file_that_does_not_open_is_the_one_named() raises:
    """With two files that do not open, the message names the first."""
    var first = test_tmpdir() + "/dm_first/one.pem"
    var second = test_tmpdir() + "/dm_first/two.pem"
    var err = _refusal(String(URL), [first.copy(), second.copy()])
    assert_true(err.text.startswith(first + ": "), err.text)
    assert_true(err.text.find("two.pem") < 0, err.text)


def main() raises:
    test_the_default_mode_contributes_nothing()
    test_the_advertised_url_must_be_http_or_https_with_a_host()
    test_a_url_has_an_http_host_only_with_a_scheme_and_a_host()
    test_an_https_service_needs_its_certificate_files()
    test_the_first_certificate_file_that_does_not_open_is_the_one_named()
    print("test_default_mode: PASS")
