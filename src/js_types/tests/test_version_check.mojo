# =============================================================================
# test_version_check.mojo: `Version.check`, whether a build is a commit's
# release build, and `understood`, whether an installer may take a component
# that declares its version numbers.
#
# The ported cases of `a_version_must_name_the_commit_and_be_a_release_build`,
# `a_component_is_understood_when_it_declares_no_more_than_the_installer_does`
# and `the_first_number_past_the_installer_is_the_one_named`
# (crates/js-types/src/sched/version.rs), with the boundaries of the commit's
# first 12 bytes.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import (
    VERSION_COMMIT,
    VERSION_PROFILE,
    Supported,
    TooNew,
    Version,
    VersionFault,
    understood,
)

comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _build(commit: String, profile: String) raises -> Version:
    """The build of the Rust tests' `json(commit, profile)`: `commit` is the
    short commit it names."""
    var text = (
        String('{"admin_protocol":1,"commit":"')
        + commit
        + '","meta_log":4,"min_protocol":3,"profile":"'
        + profile
        + '","protocol":4,"state_schema":7,"version":"0.1.0"}'
    )
    return Version.parse(_bytes(text))


def _check(build: Version, commit: String) -> VersionFault:
    """The fault `build.check(commit)` raises; the code `accepted` when none."""
    try:
        build.check(commit)
    except e:
        return e.copy()
    return VersionFault("accepted", String(""))


def _refusal(supported: Supported, declared: Supported) -> TooNew:
    """The refusal `understood` raises; the field `accepted` when none."""
    try:
        understood(supported, declared)
    except e:
        return e.copy()
    return TooNew(String("accepted"), UInt64(0), UInt64(0))


def _numbers(protocol: Int, min_protocol: Int, state_schema: Int) -> Supported:
    return Supported(UInt64(protocol), UInt64(min_protocol), UInt64(state_schema))


def test_the_release_build_of_the_commit_passes() raises:
    var release = _build("0123456789ab", "release")
    assert_equal(_check(release, COMMIT).code, "accepted")
    # A commit of exactly 12 bytes is compared whole.
    assert_equal(_check(release, "0123456789ab").code, "accepted")


def test_another_commit_is_refused_naming_both() raises:
    var other = _build("fedcba987654", "release")
    var fault = _check(other, COMMIT)
    assert_equal(fault.code, String(VERSION_COMMIT))
    assert_equal(fault.message, "it says commit fedcba987654, and the release is 0123456789ab")
    # The comparison is of the first 12 digits: a build naming 13 is another commit.
    var longer = _build("0123456789abc", "release")
    assert_equal(
        _check(longer, COMMIT).message,
        "it says commit 0123456789abc, and the release is 0123456789ab",
    )


def test_a_commit_shorter_than_12_digits_is_compared_whole() raises:
    var release = _build("0123456789ab", "release")
    assert_equal(
        _check(release, "0123").message,
        "it says commit 0123456789ab, and the release is 0123",
    )
    assert_equal(_check(_build("0123", "release"), "0123").code, "accepted")


def test_a_commit_whose_byte_12_is_inside_a_character_is_compared_whole() raises:
    # Bytes 11 and 12 are the two bytes of one character, so the first 12
    # bytes are not text and Rust compares the whole commit.
    var odd = String("0123456789aéf")
    assert_equal(odd.byte_length(), 14)
    var release = _build("0123456789ab", "release")
    assert_equal(
        _check(release, odd).message,
        String("it says commit 0123456789ab, and the release is ") + odd,
    )
    assert_equal(_check(_build(odd, "release"), odd).code, "accepted")
    # Byte 12 starting a character: the first 12 bytes are taken.
    var wide = String("0123456789abé")
    assert_equal(_check(release, wide).code, "accepted")


def test_a_build_that_is_not_a_release_is_refused() raises:
    var debug = _build("0123456789ab", "debug")
    var fault = _check(debug, COMMIT)
    assert_equal(fault.code, String(VERSION_PROFILE))
    assert_equal(fault.message, 'it says profile "debug", not "release"')
    # The profile is quoted as Rust's `{:?}` quotes it: each escape of ASCII,
    # and a non-ASCII character copied.
    var odd = _build("0123456789ab", 'a\\"b\\\\c\\nd\\re\\tf\\u0000g\\u0008h\\u007fi\\u001bjé')
    assert_equal(
        _check(odd, COMMIT).message,
        'it says profile "a\\"b\\\\c\\nd\\re\\tf\\0g\\u{8}h\\u{7f}i\\u{1b}jé", not "release"',
    )
    # The commit is checked first.
    assert_equal(_check(_build("fedcba987654", "debug"), COMMIT).code, String(VERSION_COMMIT))


def test_a_component_declaring_no_more_than_the_installer_is_understood() raises:
    var ceiling = _numbers(2, 2, 4)
    assert_equal(_refusal(ceiling, _numbers(2, 2, 4)).field, "accepted")
    assert_equal(_refusal(ceiling, _numbers(1, 1, 3)).field, "accepted")
    assert_equal(_refusal(ceiling, _numbers(0, 0, 0)).field, "accepted")


def test_each_number_past_the_installer_is_refused_naming_it() raises:
    var ceiling = _numbers(2, 2, 4)
    var protocol = _refusal(ceiling, _numbers(3, 2, 4))
    assert_equal(protocol.field, "protocol")
    assert_equal(protocol.got, UInt64(3))
    assert_equal(protocol.most, UInt64(2))
    var min_protocol = _refusal(ceiling, _numbers(2, 3, 4))
    assert_equal(min_protocol.field, "min_protocol")
    assert_equal(min_protocol.got, UInt64(3))
    assert_equal(min_protocol.most, UInt64(2))
    var state_schema = _refusal(ceiling, _numbers(2, 2, 5))
    assert_equal(state_schema.field, "state_schema")
    assert_equal(state_schema.got, UInt64(5))
    assert_equal(state_schema.most, UInt64(4))
    assert_equal(String(protocol), "protocol 3; this installer understands up to 2")


def test_the_first_number_past_the_installer_is_the_one_named() raises:
    var ceiling = _numbers(1, 1, 1)
    assert_equal(_refusal(ceiling, _numbers(2, 2, 2)).field, "protocol")
    assert_equal(_refusal(ceiling, _numbers(1, 2, 2)).field, "min_protocol")


def main() raises:
    test_the_release_build_of_the_commit_passes()
    test_another_commit_is_refused_naming_both()
    test_a_commit_shorter_than_12_digits_is_compared_whole()
    test_a_commit_whose_byte_12_is_inside_a_character_is_compared_whole()
    test_a_build_that_is_not_a_release_is_refused()
    test_a_component_declaring_no_more_than_the_installer_is_understood()
    test_each_number_past_the_installer_is_refused_naming_it()
    test_the_first_number_past_the_installer_is_the_one_named()
    print("test_version_check: PASS")
