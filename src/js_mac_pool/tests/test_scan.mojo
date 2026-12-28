# =============================================================================
# test_scan.mojo: the scan of a host's setuid and setgid files.
#
# Ports these tests of crates/js-mac-pool/tests/scan.rs, in its order:
# setuid_and_setgid_files_are_found_and_plain_ones_are_not,
# links_are_not_followed_and_missing_roots_hold_nothing and
# a_directory_that_cannot_be_read_holds_nothing.
#
# The fourth test of that file, the_scan_of_a_version_walks_the_directories_its_base_set_grants,
# is in test_allow_versions.mojo: `MacosMajor.scan` walks the host's own `/usr`, so the
# test reads the roots it would walk (`scan_roots`) and not the host.
#
# Differences from the Rust tests: the modes are set with `fchmodat`; the unreadable
# directory test states its reason and returns when the test runs as root, which reads
# every directory.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mac_pool import scan_privileged
from js_mac_pool.testing import Scratch, owner_of, strs


def _sorted(var paths: List[String]) -> List[String]:
    var out = List[String]()
    for i in range(len(paths)):
        var at = len(out)
        for k in range(len(out)):
            if paths[i] < out[k]:
                at = k
                break
        out.insert(at, paths[i])
    return out^


def test_setuid_and_setgid_files_are_found_and_plain_ones_are_not() raises:
    var scratch = Scratch()
    var uid = scratch.file("bin/uid", "x")
    var gid = scratch.file("bin/deep/gid", "x")
    var both = scratch.file("bin/both", "x")
    var plain = scratch.file("bin/plain", "x")
    var sticky = scratch.file("bin/sticky", "x")
    scratch.mode(uid, 0o4755)
    scratch.mode(gid, 0o2755)
    scratch.mode(both, 0o6755)
    scratch.mode(plain, 0o755)
    scratch.mode(sticky, 0o1755)
    var root = scratch.root + "/bin"
    var expected = _sorted(strs(uid, gid, both))
    var once = List[String]()
    once.append(root)
    assert_true(scan_privileged(once).paths() == expected)
    var twice = List[String]()
    twice.append(root)
    twice.append(root)
    assert_true(scan_privileged(twice).paths() == expected)


def test_links_are_not_followed_and_missing_roots_hold_nothing() raises:
    var scratch = Scratch()
    var target = scratch.file("real/uid", "x")
    scratch.mode(target, 0o4755)
    _ = scratch.dir("tree")
    scratch.link("tree/file-link", target)
    scratch.link("tree/dir-link", scratch.root + "/real")
    var roots = List[String]()
    roots.append(scratch.root + "/tree")
    roots.append(scratch.root + "/missing")
    assert_equal(len(scan_privileged(roots).paths()), 0)


def test_a_directory_that_cannot_be_read_holds_nothing() raises:
    var scratch = Scratch()
    if owner_of(scratch.root) == 0:
        print("test_scan: an unreadable directory is not tested as root: root reads every directory")
        return
    var hidden = scratch.file("tree/hidden/uid", "x")
    scratch.mode(hidden, 0o4755)
    var visible = scratch.file("tree/uid", "x")
    scratch.mode(visible, 0o4755)
    var dir = scratch.root + "/tree/hidden"
    scratch.mode(dir, 0o000)
    var roots = List[String]()
    roots.append(scratch.root + "/tree")
    var found = scan_privileged(roots)
    scratch.mode(dir, 0o755)
    assert_true(found.paths() == strs(visible))


def main() raises:
    test_setuid_and_setgid_files_are_found_and_plain_ones_are_not()
    test_links_are_not_followed_and_missing_roots_hold_nothing()
    test_a_directory_that_cannot_be_read_holds_nothing()
    print("test_scan: PASS")
