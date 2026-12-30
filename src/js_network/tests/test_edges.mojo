# =============================================================================
# test_edges.mojo: the shapes of text the other tests leave out: the forms of
# an advertised URL and of an API base URL, the line a refused client file
# names, and the answers of a device list that are not what the API sends.
# Not a port of a Rust test: these are the cases of this port's own checks of
# a URL, of a TOML file and of a JSON answer (js_network.default,
# js_network.tailscale_api, js_network.oauth).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_elastic import BootStep, Secret, SlotName

from js_network import (
    ApiFailure,
    Contribution,
    DefaultMode,
    NetworkError,
    OAuthClient,
    SlotSecret,
    TailscaleApi,
)
from js_network._kit import OP_CHECK, OP_DELETE, OP_FORGET, OP_MINT, ApiLeg, ModeLeg, api_at, clock, host, mode_at
from js_network._testing import (
    AUTH_KEY,
    DELETE_D1,
    DEVICES_ROUTE,
    TOKEN_ROUTE,
    Fake,
    Reply,
    Scratch,
    _chmod,
    closed_port_url,
)

comptime _TIMEOUT_NS: UInt64 = 5_000_000_000


def _check_says(url: String) raises -> String:
    """The text of the refusal of the advertised URL, or empty when it is
    accepted."""
    try:
        DefaultMode(url, List[String]()).check()
    except e:
        return String(e)
    return String("")


def _base_accepted(base: String) raises -> Bool:
    """Whether `TailscaleApi` accepts `base` as its base URL."""
    try:
        _ = _api(base)
    except e:
        assert_true(e.is_misconfigured(), String(e))
        return False
    return True


def _client_file_says(path: String) raises -> String:
    """The text of the refusal of the client file at `path`, or empty when it is
    accepted."""
    try:
        _ = OAuthClient.from_file(path)
    except e:
        return String(e)
    return String("")


def _api(base: String) raises NetworkError -> TailscaleApi[ManualClock]:
    return TailscaleApi[ManualClock](base, "-", OAuthClient("id", Secret("secret")), clock(), 1_000_000_000)


def test_an_advertised_url_keeps_its_path_and_refuses_a_missing_host_or_a_space() raises:
    """Asserts that an advertised URL may carry a user, a path and a query, and
    that one with no host after the scheme (`https://:7301`, `https://@h`,
    `http:///x`, `http://?x`), with a space, or with a `#` is refused. Catches
    a check that reads the path as the host and one that lets a space through."""
    var good = List[String]()
    good.append("https://sched.example.org/path?x=1")
    good.append("http://user@sched.example.org:7301/")
    for url in good:
        assert_equal(_check_says(url), "", url)
    var bad = List[String]()
    bad.append("https://:7301")
    bad.append("https://@sched.example.org")
    bad.append("http:///x")
    bad.append("http://?x")
    bad.append("https://sched example.org")
    bad.append("https://sched.example.org/#top")
    for url in bad:
        assert_true(_check_says(url).startswith("network: advertise_url "), url)


def test_a_base_url_is_a_host_and_a_port_and_nothing_else() raises:
    """Asserts which authorities an API base URL may have: a name or a bracketed
    address, then a port of one to five digits when it names one; and that an
    unclosed or empty bracket, an empty host or port, a port with a letter or
    of six digits, a space in the host, a stray byte after the bracket and an
    `http` host that is a bracketed non-loopback address are refused. Catches a
    port read as part of the host."""
    var good = List[String]()
    good.append("https://[::1]")
    good.append("https://[::1]:9")
    good.append("https://tailscale.example.org:65535")
    good.append("http://[::1]")
    good.append("http://localhost")
    for url in good:
        assert_true(_base_accepted(url), url)
    var bad = List[String]()
    bad.append("https://")
    bad.append("http://")
    bad.append("https://[::1")
    bad.append("https://[]:9")
    bad.append("https://[::1]x")
    bad.append("https://:9")
    bad.append("https://host:")
    bad.append("https://host:9x")
    bad.append("https://host:655350")
    bad.append("https://host name")
    bad.append("http://[2001:db8::1]:9")
    for url in bad:
        assert_false(_base_accepted(url), url)


def test_a_refused_client_file_names_the_line_of_the_key_it_can_find() raises:
    """Asserts that a client secret of the wrong type is refused naming the line
    it is on when the key starts the line (blanks around it allowed), and the
    first line when the key is written in quotes, so no place is invented.
    Catches a line number counted from the wrong end and a quoted key mapped to
    a line that is not its own."""
    var scratch = Scratch()
    var path = scratch.write("indented", 'client_id = "cid"\n\n \t client_secret \t= 5\n', 0o600)
    assert_equal(_client_file_says(path), "network: oauth client file: " + path + ": is not a valid client file (line 3)")
    path = scratch.write("quoted", 'client_id = "cid"\n"client_secret" = 5\n', 0o600)
    assert_equal(_client_file_says(path), "network: oauth client file: " + path + ": is not a valid client file (line 1)")


def _list_failure(body: String) raises -> NetworkError:
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(String(DEVICES_ROUTE), Reply.json(200, body))
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)
    leg.op = OP_FORGET
    fake.during(leg)
    assert_true(leg.failed(), "the list was accepted: " + body)
    return leg.error.value().copy()


def test_a_device_list_of_the_wrong_shape_is_malformed() raises:
    """Asserts that a device list whose `devices` is not an array, a device whose
    `tags` is not an array, a device whose `tags` holds a non-string and a
    device whose `hostname` is not a string are refused as `DeviceDelete` with a
    malformed answer. Catches a list read as empty and so reported as a clean
    delete."""
    var bodies = List[String]()
    bodies.append('{"devices":5}')
    bodies.append('{"devices":[{"id":"d1","tags":"tag:js-agent"}]}')
    bodies.append('{"devices":[{"id":"d1","tags":[1]}]}')
    bodies.append('{"devices":[{"id":"d1","hostname":3}]}')
    for body in bodies:
        assert_true(_list_failure(body) == NetworkError.DeviceDelete(ApiFailure.Malformed()), body)


def test_the_api_calls_run_on_their_own_without_a_mode() raises:
    """Asserts that the API client mints a key and deletes the host's device
    without a mode over it: the key is the one the server hands out and the
    delete reaches the device of the host. Catches a client that works only
    through the mode's steps."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    var mint = ApiLeg(api_at(fake.url(), clock(), _TIMEOUT_NS))
    mint.op = OP_MINT
    fake.during(mint)
    assert_false(mint.failed(), mint.said())
    assert_equal(mint.key, String(AUTH_KEY))

    var delete = ApiLeg(api_at(fake.url(), clock(), _TIMEOUT_NS))
    delete.op = OP_DELETE
    delete.hostname = name.as_str()
    fake.during(delete)
    assert_false(delete.failed(), delete.said())
    assert_equal(fake.count(String(DELETE_D1)), 1)


def test_a_token_lifetime_that_is_not_a_whole_number_is_malformed() raises:
    """Asserts that a token answer whose `expires_in` is a fraction or a string is
    refused as a malformed answer under `Credentials`. Catches a lifetime read
    from text and a fraction cut to a whole number."""
    var bodies = List[String]()
    bodies.append('{"access_token":"x","expires_in":60.5}')
    bodies.append('{"access_token":"x","expires_in":"60"}')
    for body in bodies:
        var fake = Fake.empty()
        fake.on(String(TOKEN_ROUTE), Reply.json(200, body))
        var leg = ApiLeg(api_at(fake.url(), clock(), _TIMEOUT_NS))
        leg.op = OP_CHECK
        fake.during(leg)
        assert_true(leg.error.value() == NetworkError.Credentials(ApiFailure.Malformed()), body)


def test_an_https_base_url_that_nothing_answers_is_a_transport_failure() raises:
    """Asserts that a call over `https` to a loopback port nothing listens on
    fails as a transport failure under `Credentials`. Catches an https call
    that is not tried, or one reported as a refusal."""
    var url = closed_port_url().replace("http://", "https://")
    var leg = ApiLeg(api_at(url, clock(), _TIMEOUT_NS))
    leg.run()
    var failure = leg.error.value().failure()
    assert_true(Bool(failure) and failure.value().is_transport(), leg.said())


def test_a_contribution_prints_its_slots_and_hides_its_secrets() raises:
    """Asserts the whole text of a contribution of two secrets: each slot by name
    and each secret as `***`. Catches a secret in the text and a separator
    lost between slots."""
    var secrets = List[SlotSecret]()
    secrets.append(SlotSecret(SlotName(String("a")), Secret("one")))
    secrets.append(SlotSecret(SlotName(String("b")), Secret("two")))
    var shown = String(Contribution(List[BootStep](), secrets^))
    assert_equal(shown, 'Contribution { steps: [], secrets: [(SlotName("a"), ***), (SlotName("b"), ***)] }')


def test_only_an_error_that_wraps_a_failure_has_one() raises:
    """Asserts that `failure()` is empty for the errors that wrap no failure and
    holds it for the ones that do. Catches a misconfiguration that claims a
    failure."""
    assert_false(Bool(NetworkError.Misconfigured("x").failure()))
    assert_false(Bool(NetworkError.KeyLifetime(0, 1).failure()))
    assert_true(NetworkError.KeyMint(ApiFailure.Rejected(7)).failure().value() == ApiFailure.Rejected(7))


def test_errors_that_differ_in_kind_or_text_are_unequal() raises:
    """Asserts that two errors, and two failures, that differ in kind or in
    their parts compare unequal and that equal ones do not. Catches an
    inequality that ignores the kind."""
    assert_true(NetworkError.Misconfigured("x") != NetworkError.ClientFile("x"))
    assert_true(NetworkError.Misconfigured("x") != NetworkError.Misconfigured("y"))
    assert_false(NetworkError.Misconfigured("x") != NetworkError.Misconfigured("x"))
    assert_true(ApiFailure.Rejected(400) != ApiFailure.Unavailable(400))
    assert_false(ApiFailure.Rejected(400) != ApiFailure.Rejected(400))


def test_the_fake_serves_on_a_port_the_system_chose() raises:
    """Asserts that the stand-in server reports the port it is bound to, which
    its URL names. Catches a fake that reports no port."""
    var fake = Fake.empty()
    assert_true(fake.port() != 0)
    assert_true(fake.url().endswith(":" + String(fake.port())), fake.url())


def test_a_chmod_that_fails_is_an_error() raises:
    """Asserts that the test kit's chmod raises for a path that is not there.
    Catches a kit that goes on with a file of the wrong mode."""
    var scratch = Scratch()
    var said = String("")
    try:
        _chmod(scratch.dir + "/absent", 0o600)
    except e:
        said = String(e)
    assert_true("chmod failed" in said, said)


def main() raises:
    test_an_advertised_url_keeps_its_path_and_refuses_a_missing_host_or_a_space()
    test_a_base_url_is_a_host_and_a_port_and_nothing_else()
    test_a_refused_client_file_names_the_line_of_the_key_it_can_find()
    test_a_device_list_of_the_wrong_shape_is_malformed()
    test_the_api_calls_run_on_their_own_without_a_mode()
    test_a_token_lifetime_that_is_not_a_whole_number_is_malformed()
    test_an_https_base_url_that_nothing_answers_is_a_transport_failure()
    test_a_contribution_prints_its_slots_and_hides_its_secrets()
    test_only_an_error_that_wraps_a_failure_has_one()
    test_errors_that_differ_in_kind_or_text_are_unequal()
    test_the_fake_serves_on_a_port_the_system_chose()
    test_a_chmod_that_fails_is_an_error()
    print("test_edges: PASS")
