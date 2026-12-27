# =============================================================================
# test_allow_versions.mojo: the macOS versions that have a base set, how a
# `sw_vers` text names one, the refusal of a host without one, and the base
# sets of macOS 14 and 15 read against each other.
#
# Ports these tests of crates/js-mac-pool/tests/allow.rs, in its order:
# the_macos_15_base_set_is_what_the_trace_produced,
# the_macos_15_base_set_reads_nothing_the_macos_14_set_does_not,
# macos_versions_are_read_from_a_product_version,
# every_macos_the_pool_admits_has_a_base_set,
# a_major_version_without_a_base_set_fails_closed and
# a_version_without_a_base_set_is_refused_with_the_version_named.
#
# Differences from the Rust tests: a table row is made by a helper that takes the
# text and the major it names (0 for none), and `MacosMajor.from_product_version`
# raises `NoBaseSet`.
#
# Tests with no Rust counterpart: a_version_orders_by_its_major and
# the_scan_of_a_version_walks_the_directories_its_base_set_grants.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import MacosMajor, Match, MatchRule, NoBaseSet


def _lit(path: String) -> MatchRule:
    return MatchRule(Match.Literal, path)


def _sub(path: String) -> MatchRule:
    return MatchRule(Match.Subpath, path)


def _has_rule(list: List[MatchRule], rule: MatchRule) -> Bool:
    for i in range(len(list)):
        if list[i] == rule:
            return True
    return False


def _has(list: List[String], text: String) -> Bool:
    for i in range(len(list)):
        if list[i] == text:
            return True
    return False


def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def test_the_macos_15_base_set_is_what_the_trace_produced() raises:
    var base = MacosMajor.Macos15.base()
    assert_true(base.names() == _strs("/etc", "/usr", "/var"))
    var want = List[MatchRule]()
    want.append(_lit("/"))
    want.append(_sub("/System/Library"))
    want.append(_sub("/System/Volumes/Preboot/Cryptexes"))
    want.append(_sub("/usr/lib"))
    want.append(_sub("/usr/bin"))
    want.append(_sub("/usr/share"))
    want.append(_sub("/bin"))
    want.append(_sub("/private/var/db/timezone"))
    want.append(_lit("/dev/null"))
    want.append(_lit("/dev/zero"))
    want.append(_lit("/dev/random"))
    want.append(_lit("/dev/urandom"))
    want.append(_lit("/dev/tty"))
    assert_true(base.reads() == want)
    assert_true(
        base.setuid()
        == _strs(
            "/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent",
            "/bin/ps",
            "/usr/bin/at",
            "/usr/bin/atq",
            "/usr/bin/atrm",
            "/usr/bin/batch",
            "/usr/bin/crontab",
            "/usr/bin/login",
            "/usr/bin/newgrp",
            "/usr/bin/quota",
            "/usr/bin/su",
            "/usr/bin/sudo",
            "/usr/bin/top",
            "/usr/bin/write",
        )
    )


def test_the_macos_15_base_set_reads_nothing_the_macos_14_set_does_not() raises:
    var old = MacosMajor.Macos14.base()
    var new = MacosMajor.Macos15.base()
    for i in range(len(new.reads())):
        assert_true(_has_rule(old.reads(), new.reads()[i]), new.reads()[i].path)
    for i in range(len(new.names())):
        assert_true(_has(old.names(), new.names()[i]), new.names()[i])
    for i in range(len(new.setuid())):
        assert_true(_has(old.setuid(), new.setuid()[i]), new.setuid()[i])
    var granted = List[String]()
    for i in range(len(new.reads())):
        if new.reads()[i].how == Match.Subpath:
            granted.append(new.reads()[i].path)
    for i in range(len(old.setuid())):
        var file = old.setuid()[i]
        var under = False
        for d in range(len(granted)):
            if file.startswith(granted[d] + "/"):
                under = True
        assert_equal(_has(new.setuid(), file), under, file)


def _major_of(text: String) -> Int:
    """The major of the version `text` names, or 0 when it has no base set."""
    try:
        return Int(MacosMajor.from_product_version(text).major())
    except:
        return 0


def test_macos_versions_are_read_from_a_product_version() raises:
    assert_equal(_major_of("14.5"), 14)
    assert_equal(_major_of("14"), 14)
    assert_equal(_major_of(" 14.5.1\n"), 14)
    assert_equal(_major_of("15.0"), 15)
    assert_equal(_major_of("15.8.2"), 15)
    assert_equal(_major_of("26.4"), 26)
    assert_equal(_major_of("26.6"), 26)
    assert_equal(_major_of("26.7.2"), 26)
    assert_equal(_major_of("27.0.1"), 27)
    assert_equal(_major_of("27.2.1"), 27)
    assert_equal(_major_of("16.0"), 0)
    assert_equal(_major_of("25.0"), 0)
    assert_equal(_major_of("28.0"), 0)
    assert_equal(_major_of("13.6"), 0)
    assert_equal(_major_of("fourteen"), 0)
    assert_equal(_major_of(""), 0)
    assert_true(MacosMajor.from_major(14).value() == MacosMajor.Macos14)
    assert_true(MacosMajor.from_major(15).value() == MacosMajor.Macos15)
    assert_true(MacosMajor.from_major(26).value() == MacosMajor.Macos26)
    assert_true(MacosMajor.from_major(27).value() == MacosMajor.Macos27)
    assert_equal(MacosMajor.Macos14.major(), UInt32(14))
    assert_equal(MacosMajor.Macos15.major(), UInt32(15))
    assert_equal(MacosMajor.Macos26.major(), UInt32(26))
    assert_equal(MacosMajor.Macos27.major(), UInt32(27))


def test_every_macos_the_pool_admits_has_a_base_set() raises:
    assert_true(MacosMajor.from_product_version("26.4") == MacosMajor.Macos26)
    assert_true(MacosMajor.from_product_version("26.6") == MacosMajor.Macos26)
    assert_true(MacosMajor.from_product_version("26.7.2") == MacosMajor.Macos26)
    assert_true(MacosMajor.from_product_version("27.0.1") == MacosMajor.Macos27)
    assert_true(MacosMajor.from_product_version("27.2.1") == MacosMajor.Macos27)


def test_a_major_version_without_a_base_set_fails_closed() raises:
    var majors = List[UInt32]()
    for m in range(14):
        majors.append(UInt32(m))
    majors.append(16)
    majors.append(17)
    majors.append(24)
    majors.append(25)
    majors.append(28)
    majors.append(4294967295)
    for i in range(len(majors)):
        assert_false(Bool(MacosMajor.from_major(majors[i])), String(majors[i]))
        assert_equal(_major_of(String(majors[i]) + ".0.1"), 0, String(majors[i]))
    var known = List[UInt32]()
    var all = MacosMajor.all()
    for i in range(len(all)):
        known.append(all[i].major())
    assert_equal(len(known), 4)
    assert_equal(known[0], UInt32(14))
    assert_equal(known[1], UInt32(15))
    assert_equal(known[2], UInt32(26))
    assert_equal(known[3], UInt32(27))


def _refusal(text: String) raises -> NoBaseSet:
    try:
        _ = MacosMajor.from_product_version(text)
    except e:
        return e^
    raise Error("accepted: " + text)


def _refusal_text(version: String) -> String:
    return (
        "macOS " + version + " has no Seatbelt base set (there are sets for macOS 14, 15, 26, 27): the allow read"
        " model is refused on this host"
    )


def test_a_version_without_a_base_set_is_refused_with_the_version_named() raises:
    assert_equal(String(_refusal("28.0.1\n")), _refusal_text('"28.0.1"'))
    assert_equal(String(_refusal("16.4")), _refusal_text('"16.4"'))
    assert_equal(String(_refusal("13")), _refusal_text('"13"'))
    assert_equal(String(_refusal("fourteen")), _refusal_text('"fourteen"'))
    assert_equal(String(_refusal(" ")), _refusal_text('""'))
    assert_equal(String(_refusal("")), _refusal_text('""'))
    assert_true(_refusal("28.0") == _refusal("28.0"))
    assert_true(_refusal("28.0") != _refusal("29.0"))


def test_a_version_orders_by_its_major() raises:
    assert_true(MacosMajor.Macos14 < MacosMajor.Macos15)
    assert_true(MacosMajor.Macos15 <= MacosMajor.Macos26)
    assert_true(MacosMajor.Macos27 > MacosMajor.Macos26)
    assert_true(MacosMajor.Macos27 >= MacosMajor.Macos27)
    assert_true(MacosMajor.Macos14 != MacosMajor.Macos27)
    assert_equal(String(MacosMajor.Macos26), "macOS 26")


def test_the_scan_of_a_version_walks_the_directories_its_base_set_grants() raises:
    var roots = MacosMajor.Macos14.scan_roots()
    var want = List[String]()
    var reads = MacosMajor.Macos14.base().reads()
    for i in range(len(reads)):
        if reads[i].how == Match.Subpath:
            want.append(reads[i].path)
    assert_true(roots == want)
    assert_true(_has(roots, "/usr/lib"))
    assert_false(_has(roots, "/"))


def main() raises:
    test_the_macos_15_base_set_is_what_the_trace_produced()
    test_the_macos_15_base_set_reads_nothing_the_macos_14_set_does_not()
    test_macos_versions_are_read_from_a_product_version()
    test_every_macos_the_pool_admits_has_a_base_set()
    test_a_major_version_without_a_base_set_fails_closed()
    test_a_version_without_a_base_set_is_refused_with_the_version_named()
    test_a_version_orders_by_its_major()
    test_the_scan_of_a_version_walks_the_directories_its_base_set_grants()
    print("test_allow_versions: PASS")
