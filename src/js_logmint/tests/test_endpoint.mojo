# =============================================================================
# test_endpoint.mojo: where the STS is.
#
# The port of `the_sts_endpoint_and_the_minter_print_no_secret`'s endpoint half (crates/js-logmint/tests/logmint/sts.rs)
# and of the rules of `Endpoint::parse` the STS endpoint goes through (crates/js-logstore/src/credential.rs, tested by
# `an_endpoint_is_refused_by_the_rule_it_breaks` of crates/js-logstore/tests/logstore/endpoint.rs), with the STS's
# placeholder bucket in place: every refused URL there is refused here with the same rule, every accepted one is
# accepted. The texts are `EndpointError`'s Display texts. The signed request's host and URL for an endpoint with a
# port are in test_sts_request.mojo.
#
# Cases not ported: the bucket rule of `Endpoint::parse` (an STS endpoint has no bucket: a fixed placeholder passes it),
# the path-style and virtual-host URL forms, `object_path` and `base_url` (the store side's, js-logstore).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_logmint import EndpointError, MAX_ENDPOINT_LEN, StsEndpoint


def _refused(url: String, region: String, why: EndpointError) raises:
    try:
        _ = StsEndpoint.parse(url, region)
    except e:
        assert_true(e == why, "wrong refusal of " + url + ": " + String(e))
        return
    raise Error("accepted: " + url)


def _rep(piece: String, count: Int) -> String:
    var out = String("")
    for _ in range(count):
        out += piece
    return out^


def test_the_sts_endpoint_url_is_the_base_and_a_slash_and_carries_its_region() raises:
    """Asserts that the URL calls are POSTed to is the base URL and `/` (with or without the trailing `/` given), that the
    port stays in it, that the host is the authority, and that the region is the one given. Catches a call sent to a
    path, or signed for another region."""
    var endpoint = StsEndpoint.parse("https://sts.example.com:8443/", "us-east-1")
    assert_equal(endpoint.url(), "https://sts.example.com:8443/")
    assert_equal(endpoint.host(), "sts.example.com:8443")
    assert_equal(endpoint.region(), "us-east-1")
    var bare = StsEndpoint.parse("https://sts.example.com", "eu-west-1")
    assert_equal(bare.url(), "https://sts.example.com/")
    assert_equal(bare.host(), "sts.example.com")
    assert_equal(bare.region(), "eu-west-1")
    assert_true(endpoint == StsEndpoint.parse("https://sts.example.com:8443", "us-east-1"))
    assert_true(endpoint != bare)


def test_an_endpoint_is_refused_by_the_rule_it_breaks() raises:
    """Asserts that a URL with a user, a query, a fragment, a path, another scheme, no scheme, no host, a space, a
    backslash or a tab in the host, or plain http to a host that is not a loopback literal is refused with its rule
    (`Userinfo`, `Query`, `Fragment`, `Path`, `Scheme`, `Host`, `PlainHttpNotLoopback`), and so are a bad region
    (empty, upper-case, `_`, 65 bytes) and a URL of 513 bytes (512 is taken). Catches an endpoint that could carry a
    credential, redirect the call to a path, or send a secret in the clear to a remote host."""
    _refused("https://user@store.example.com", "us-east-1", EndpointError.Userinfo)
    _refused("https://store.example.com/?x=1", "us-east-1", EndpointError.Query)
    _refused("https://store.example.com#top", "us-east-1", EndpointError.Fragment)
    _refused("https://store.example.com/bucket", "us-east-1", EndpointError.Path)
    _refused("https://store.example.com//", "us-east-1", EndpointError.Path)
    _refused("ftp://sts.example.com", "us-east-1", EndpointError.Scheme)
    _refused("store.example.com", "us-east-1", EndpointError.Scheme)
    _refused("https://", "us-east-1", EndpointError.Host)
    _refused("https:///", "us-east-1", EndpointError.Host)
    _refused("https://store example.com", "us-east-1", EndpointError.Host)
    _refused("https://store\\example.com", "us-east-1", EndpointError.Host)
    _refused("https://store\texample.com", "us-east-1", EndpointError.Host)
    _refused("http://store.example.com", "us-east-1", EndpointError.PlainHttpNotLoopback)
    _refused("http://10.0.0.1:9000", "us-east-1", EndpointError.PlainHttpNotLoopback)
    _refused("http://localhost:9000", "us-east-1", EndpointError.PlainHttpNotLoopback)
    _refused("http://127.0.0.1.1", "us-east-1", EndpointError.PlainHttpNotLoopback)
    _refused("http://[::1]", "us-east-1", EndpointError.PlainHttpNotLoopback)
    assert_equal(MAX_ENDPOINT_LEN, 512)
    _refused("https://" + _rep("a", 505), "us-east-1", EndpointError.TooLong)
    assert_equal(StsEndpoint.parse("https://" + _rep("a", 504), "us-east-1").region(), "us-east-1")
    for region in ["", "US-EAST-1", "us_east_1", "US", _rep("r", 65)]:
        _refused("https://sts.example.com", region, EndpointError.Region)
    assert_equal(StsEndpoint.parse("https://sts.example.com", _rep("r", 64)).region(), _rep("r", 64))


def test_https_and_plain_http_to_a_loopback_literal_are_accepted() raises:
    """Asserts that `https` to a name, with or without a port, and `http` to a loopback address literal (`127.0.0.1`
    with and without a port, `[::1]` with a port) are accepted, and that the URL and the host come back as given plus
    the `/`. Catches a rule that refuses the local store the tests and a developer's machine use."""
    var cases: List[List[String]] = [
        ["https://store.example.com", "https://store.example.com/", "store.example.com"],
        ["https://store.example.com:8443/", "https://store.example.com:8443/", "store.example.com:8443"],
        ["http://127.0.0.1", "http://127.0.0.1/", "127.0.0.1"],
        ["http://127.0.0.1:9000", "http://127.0.0.1:9000/", "127.0.0.1:9000"],
        ["http://[::1]:9000", "http://[::1]:9000/", "[::1]:9000"],
    ]
    for row in cases:
        var endpoint = StsEndpoint.parse(row[0], "us-east-1")
        assert_equal(endpoint.url(), row[1])
        assert_equal(endpoint.host(), row[2])


def test_an_endpoint_refusal_reads_as_its_words() raises:
    """Asserts the text of each refusal, as Rust's `EndpointError` writes it. Catches a refusal an operator reads
    differently from the documentation."""
    assert_equal(String(EndpointError.TooLong), "the endpoint URL is longer than 512 bytes")
    assert_equal(String(EndpointError.Scheme), "the endpoint URL must begin with https:// or http://")
    assert_equal(String(EndpointError.Userinfo), "the endpoint URL must not name a user")
    assert_equal(String(EndpointError.Query), "the endpoint URL must not have a query")
    assert_equal(String(EndpointError.Fragment), "the endpoint URL must not have a fragment")
    assert_equal(String(EndpointError.Path), "the endpoint URL must not have a path")
    assert_equal(
        String(EndpointError.Host), "the endpoint URL's host is empty or holds a character a host cannot"
    )
    assert_equal(String(EndpointError.PlainHttpNotLoopback), "plain http is accepted for a loopback address only")
    assert_equal(String(EndpointError.Region), "the region must be 1 to 64 bytes of [a-z0-9-]")


def main() raises:
    test_the_sts_endpoint_url_is_the_base_and_a_slash_and_carries_its_region()
    test_an_endpoint_is_refused_by_the_rule_it_breaks()
    test_https_and_plain_http_to_a_loopback_literal_are_accepted()
    test_an_endpoint_refusal_reads_as_its_words()
    print("test_endpoin: PASS")
