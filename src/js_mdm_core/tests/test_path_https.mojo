# =============================================================================
# test_path_https.mojo: absolute paths and https URLs, the two small value types the
# settings use.
#
# Ports the tests of crates/js-mdm-core/tests/path_https.rs, in its order:
# an_absolute_path_has_clean_components and
# an_https_url_is_parsed_into_host_port_and_path.
#
# Tests with no Rust counterpart: a_path_may_hold_non_ascii_text and
# a_url_is_taken_as_written_after_its_host.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mdm_core import AbsPath, HttpsUrl, HttpsUrlError, PathError


def _path_refusal(text: String) raises -> PathError:
    try:
        _ = AbsPath.parse(text)
    except e:
        return e^
    raise Error("accepted: " + text)


def _url_refusal(text: String) raises -> HttpsUrlError:
    try:
        _ = HttpsUrl.parse(text)
    except e:
        return e^
    raise Error("accepted: " + text)


def test_an_absolute_path_has_clean_components() raises:
    var ok = AbsPath.parse("/var/lib/js-mdm")
    assert_equal(ok.as_str(), "/var/lib/js-mdm")
    assert_equal(String(ok), "/var/lib/js-mdm")
    assert_true(_path_refusal("var/lib") == PathError.not_absolute("var/lib"))
    assert_true(_path_refusal("") == PathError.not_absolute(""))
    assert_true(_path_refusal("/") == PathError.empty("/"))
    assert_true(_path_refusal("/a//b") == PathError.component("/a//b"))
    assert_true(_path_refusal("/a/") == PathError.component("/a/"))
    assert_true(_path_refusal("/a/./b") == PathError.component("/a/./b"))
    assert_true(_path_refusal("/a/../b") == PathError.component("/a/../b"))
    var with_nul = "/a/b" + chr(0) + "c"
    assert_true(_path_refusal(with_nul) == PathError.component(with_nul))
    assert_equal(String(_path_refusal("a")), '"a" is not absolute')
    assert_true(String(_path_refusal("/")).find("names no file").or_else(-1) >= 0)
    assert_true(String(_path_refusal("/a/../b")).find("component").or_else(-1) >= 0)


def test_an_https_url_is_parsed_into_host_port_and_path() raises:
    var u = HttpsUrl.parse("https://example.com/r/v1.0/a.zip?x=1")
    assert_equal(u.host(), "example.com")
    assert_equal(u.port(), UInt16(443))
    assert_equal(u.path(), "/r/v1.0/a.zip?x=1")
    assert_equal(u.file_name(), "a.zip")
    assert_equal(String(u), "https://example.com/r/v1.0/a.zip?x=1")
    var v = HttpsUrl.parse("https://example.com:8443")
    assert_equal(v.host(), "example.com")
    assert_equal(v.port(), UInt16(8443))
    assert_equal(v.path(), "/")
    assert_equal(v.file_name(), "")
    var texts: List[String] = [
        "http://example.com/",
        "example.com",
        "https://user:key@example.com/",
        "https://[::1]/",
        "https://[::1/",
        "https://::1]/",
        "https://:443/",
        "https:///x",
        "https://example.com:0/",
        "https://example.com:x/",
        "https://example.com:65536/",
    ]
    var kinds: List[String] = ["scheme", "scheme", "host", "host", "host", "host", "host", "host", "port", "port", "port"]
    for i in range(len(texts)):
        var want = HttpsUrlError.port(texts[i])
        if kinds[i] == "scheme":
            want = HttpsUrlError.scheme(texts[i])
        elif kinds[i] == "host":
            want = HttpsUrlError.host(texts[i])
        assert_true(_url_refusal(texts[i]) == want, texts[i])
    assert_true(String(_url_refusal("http://a/")).find("is not an https:// URL").or_else(-1) >= 0)
    assert_true(String(_url_refusal("https://a@b/")).find("names no host").or_else(-1) >= 0)
    assert_true(String(_url_refusal("https://a:0/")).find("port").or_else(-1) >= 0)


def test_a_path_may_hold_non_ascii_text() raises:
    var text = "/var/lib/w\u00f6rk/\u00fcber"
    assert_equal(AbsPath.parse(text).as_str(), text)
    assert_true(_path_refusal("/w\u00f6rk/../x") == PathError.component("/w\u00f6rk/../x"))
    assert_equal(String(_path_refusal("w\u00f6rk")), '"w\u00f6rk" is not absolute')


def test_a_url_is_taken_as_written_after_its_host() raises:
    var q = HttpsUrl.parse("https://example.com/a?x=1/b")
    assert_equal(q.host(), "example.com")
    assert_equal(q.path(), "/a?x=1/b")
    assert_equal(q.file_name(), "a")
    var port = HttpsUrl.parse("https://example.com:+8443/dir/")
    assert_equal(port.port(), UInt16(8443))
    assert_equal(port.file_name(), "")
    assert_equal(HttpsUrl.parse("https://example.com:65535/a").port(), UInt16(65535))
    assert_equal(HttpsUrl.parse("https://example.com:1/a").port(), UInt16(1))


def main() raises:
    test_an_absolute_path_has_clean_components()
    test_an_https_url_is_parsed_into_host_port_and_path()
    test_a_path_may_hold_non_ascii_text()
    test_a_url_is_taken_as_written_after_its_host()
    print("test_path_https: PASS")
