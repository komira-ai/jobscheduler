# =============================================================================
# test_no_live_host.mojo: no source or test of this package names the
# production API host except the default address of the `lambdalabs` kind
# (`kind.mojo`), which a table's `api_url` overrides, and the one test that
# asserts the constant's value (`test_http_setup.mojo`). Everywhere else the
# address is the caller's to give, and a test that could reach it would be a
# test that spends.
#
# The port of crates/js-provider-lambdalabs/tests/no_live_host.rs, both tests
# by name. The sources and tests are staged for this test by `test_data` (a
# glob of `js_provider_lambdalabs/**/*.mojo` and `tests/*.mojo`) at their
# repository paths, and the test runs from the directory that holds `src/`.
# =============================================================================

from std.os import listdir
from std.os.path import isdir
from std.testing import assert_false, assert_true

comptime _ROOT = "src/js_provider_lambdalabs"


def _files(dir: String, mut found: List[String]) raises:
    for name in listdir(dir):
        var path = dir + "/" + name
        if isdir(path):
            _files(path, found)
        else:
            found.append(path)


def _names(text: String, needle: String) -> Bool:
    """Whether `text` holds `needle` in any letter case."""
    return needle.lower() in text.lower()


def test_the_scan_is_blind_to_letter_case_in_neither_direction() raises:
    """The scan finds a needle whatever the case of the text or the needle, and
    does not find a different one."""
    assert_true(_names("see Example.COM here", "example.com"))
    assert_true(_names("see example.com here", "EXAMPLE.com"))
    assert_false(_names("see example.org here", "example.com"))


def test_nothing_names_the_production_host() raises:
    """No staged source or test but the two named above holds either spelling
    of the production host."""
    # Built from parts so that this file does not hold them either.
    var needles: List[String] = [String("lambda") + ".ai", String("lambdalabs") + ".com"]
    var found = List[String]()
    _files(_ROOT + "/js_provider_lambdalabs", found)
    _files(_ROOT + "/tests", found)
    assert_true(len(found) > 10, "the scan found " + String(len(found)) + " files")
    var exempt: List[String] = [
        _ROOT + "/js_provider_lambdalabs/kind.mojo",
        _ROOT + "/tests/test_http_setup.mojo",
    ]
    for path in found:
        var skip = False
        for each in exempt:
            if each == path:
                skip = True
        if skip:
            continue
        var text = String("")
        with open(path, "r") as file:
            text = file.read()
        for needle in needles:
            assert_false(_names(text, needle), path + " names " + needle)


def main() raises:
    test_the_scan_is_blind_to_letter_case_in_neither_direction()
    test_nothing_names_the_production_host()
    print("test_no_live_host: PASS")
