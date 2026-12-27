# =============================================================================
# test_support.mojo: the helpers the port is built on (text quoting, UTF-8 checks, the
# file-system walk) and the comparison of the values a policy is made of.
#
# Has no Rust counterpart as a file: Rust gets these from `std` (`{:?}`, `str::from_utf8`,
# `std::fs::canonicalize`, derived `PartialEq` and `Ord`). Each test states the Rust
# behaviour it pins.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import assert_equal, assert_false, assert_true

from js_bundle import ReadGrantKind
from js_mac_pool import (
    AbsPath,
    AllowGrants,
    MacosMajor,
    MountGrant,
    Net,
    PinnedTree,
    Policy,
    Profile,
    ReadGrant,
    ReadModel,
    Caps,
    MountTrees,
    SlotLayout,
)
from js_mac_pool._fs import IoError, IoKind, canonicalize, io_kind_of, stat_of
from js_mac_pool._text import debug_str, is_utf8
from js_mac_pool.testing import (
    Scratch,
    TREE_A,
    TREE_B,
    allow_caps,
    assurance,
    caps,
    diff_id,
    find_in,
    job_trees,
    layout,
    mount,
    path,
    ports,
    position_of,
    strs,
    tree,
    u16s,
    xcode_host,
    STORE,
)


def test_a_string_is_quoted_as_rust_quotes_it_with_debug() raises:
    assert_equal(debug_str("plain"), '"plain"')
    assert_equal(debug_str('a"b\\c'), '"a\\"b\\\\c"')
    assert_equal(debug_str("a\nb\rc\td"), '"a\\nb\\rc\\td"')
    assert_equal(debug_str("a" + chr(0) + "b"), '"a\\0b"')
    assert_equal(debug_str("a" + chr(1) + "b"), '"a\\u{1}b"')
    assert_equal(debug_str(chr(31)), '"\\u{1f}"')
    assert_equal(debug_str(chr(127)), '"\\u{7f}"')
    assert_equal(debug_str(chr(16)), '"\\u{10}"')
    assert_equal(debug_str("é€"), '"é€"')
    assert_equal(debug_str(""), '""')


def _bytes(*items: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(items)):
        out.append(UInt8(items[i]))
    return out^


def test_utf8_is_checked_as_str_from_utf8_checks_it() raises:
    assert_true(is_utf8(_bytes()))
    assert_true(is_utf8(_bytes(0x61, 0x7F)))
    assert_true(is_utf8(_bytes(0xC3, 0xA9)))
    assert_true(is_utf8(_bytes(0xC2, 0x80)))
    assert_true(is_utf8(_bytes(0xDF, 0xBF)))
    assert_true(is_utf8(_bytes(0xE2, 0x82, 0xAC)))
    assert_true(is_utf8(_bytes(0xE0, 0xA0, 0x80)))
    assert_true(is_utf8(_bytes(0xED, 0x9F, 0xBF)))
    assert_true(is_utf8(_bytes(0xEE, 0x80, 0x80)))
    assert_true(is_utf8(_bytes(0xF0, 0x9F, 0x98, 0x80)))
    assert_true(is_utf8(_bytes(0xF0, 0x90, 0x80, 0x80)))
    assert_true(is_utf8(_bytes(0xF1, 0x80, 0x80, 0x80)))
    assert_true(is_utf8(_bytes(0xF3, 0xBF, 0xBF, 0xBF)))
    assert_true(is_utf8(_bytes(0xF4, 0x8F, 0xBF, 0xBF)))
    assert_true(is_utf8(_bytes(0x61, 0xC3, 0xA9, 0x62)))

    var bad = List[List[UInt8]]()
    bad.append(_bytes(0x80))
    bad.append(_bytes(0xBF))
    bad.append(_bytes(0xC0, 0x80))
    bad.append(_bytes(0xC1, 0xBF))
    bad.append(_bytes(0xF5, 0x80, 0x80, 0x80))
    bad.append(_bytes(0xFF))
    bad.append(_bytes(0xC3))
    bad.append(_bytes(0xC3, 0x41))
    bad.append(_bytes(0xE2, 0x82))
    bad.append(_bytes(0xE2, 0x82, 0x41))
    bad.append(_bytes(0xE2, 0x41, 0x82))
    bad.append(_bytes(0xE0, 0x80, 0x80))
    bad.append(_bytes(0xED, 0xA0, 0x80))
    bad.append(_bytes(0xF0, 0x9F, 0x98))
    bad.append(_bytes(0xF0, 0x80, 0x80, 0x80))
    bad.append(_bytes(0xF1, 0x80, 0x80, 0x41))
    bad.append(_bytes(0xF1, 0x80, 0x41, 0x80))
    bad.append(_bytes(0xF4, 0x90, 0x80, 0x80))
    bad.append(_bytes(0x61, 0xC3))
    for i in range(len(bad)):
        assert_false(is_utf8(bad[i]), String(i))


def test_an_error_text_of_libc_is_read_by_its_errno_name() raises:
    assert_true(io_kind_of("lstat /x: ENOENT") == IoKind.NotFound)
    assert_true(io_kind_of("open: EACCES") == IoKind.PermissionDenied)
    assert_true(io_kind_of("open: EPERM") == IoKind.PermissionDenied)
    assert_true(io_kind_of("lstat: ENOTDIR") == IoKind.NotADirectory)
    assert_true(io_kind_of("lstat: EIO") == IoKind.Other)
    assert_equal(IoKind.NotFound.name(), "NotFound")
    assert_equal(IoKind.PermissionDenied.name(), "PermissionDenied")
    assert_equal(IoKind.NotADirectory.name(), "NotADirectory")
    assert_equal(IoKind.Other.name(), "Other")
    assert_equal(String(IoKind.NotADirectory), "NotADirectory")
    assert_true(IoKind.NotFound != IoKind.Other)
    assert_equal(String(IoError(IoKind.Other, "the words")), "the words")


def _kind_of_failure(path: String) raises -> IoKind:
    try:
        _ = canonicalize(path)
    except e:
        return e.kind
    raise Error("resolved: " + path)


def test_a_path_is_resolved_by_its_real_location_as_canonicalize_resolves_it() raises:
    var scratch = Scratch()
    var real = scratch.dir("real/deep")
    _ = scratch.file("real/file", "x")
    scratch.link("abs", real)
    scratch.link("chain", scratch.root + "/abs")
    scratch.link("rel", "real/deep")
    scratch.link("up", "real/deep/..")
    assert_equal(canonicalize(real), real)
    assert_equal(canonicalize(scratch.root + "/abs"), real)
    assert_equal(canonicalize(scratch.root + "/chain"), real)
    assert_equal(canonicalize(scratch.root + "/chain/"), real)
    assert_equal(canonicalize(scratch.root + "/rel"), real)
    assert_equal(canonicalize(scratch.root + "/up"), scratch.root + "/real")
    assert_equal(canonicalize(scratch.root + "/real/deep/../file"), scratch.root + "/real/file")
    assert_equal(canonicalize(scratch.root + "/./real//deep"), real)
    assert_equal(canonicalize("/"), "/")
    assert_equal(canonicalize("/.."), "/")
    assert_equal(canonicalize(scratch.root + "/real/.."), scratch.root)

    scratch.link("loop", scratch.root + "/loop")
    assert_true(_kind_of_failure(scratch.root + "/loop") == IoKind.Other)
    assert_true(_kind_of_failure(scratch.root + "/missing") == IoKind.NotFound)
    assert_true(_kind_of_failure(scratch.root + "/real/file/inside") == IoKind.NotADirectory)
    assert_true(stat_of(real).kind == FileKind.DIRECTORY)
    var missing = False
    try:
        _ = stat_of(scratch.root + "/missing")
    except e:
        missing = e.kind == IoKind.NotFound
    assert_true(missing)


def test_the_scratch_helpers_make_what_they_say() raises:
    var scratch = Scratch()
    var made = scratch.dir("a//b/")
    assert_equal(made, scratch.root + "/a//b/")
    assert_true(stat_of(scratch.root + "/a/b").kind == FileKind.DIRECTORY)
    var lines = strs("x", "y")
    assert_equal(position_of(lines, "y"), 1)
    assert_equal(position_of(lines, "z"), -1)
    assert_equal(find_in("abc", "c"), 2)


def _open(l: SlotLayout) raises -> Policy:
    return Policy.base(l, caps(Net.off()))


def test_policies_are_equal_only_when_every_part_is_equal() raises:
    var base = _open(layout())
    assert_true(base == _open(layout()))
    assert_false(base != _open(layout()))

    var no_uid = layout()
    no_uid.uid_entry = None
    var other_uid = layout()
    other_uid.uid_entry = Optional[AbsPath](path("/private/var/folders/zz/other"))
    assert_true(base != _open(no_uid))
    assert_true(_open(no_uid) != base)
    assert_true(_open(no_uid) == _open(no_uid))
    assert_true(base != _open(other_uid))

    var with_a = layout()
    with_a.trees = Optional[MountTrees](job_trees(strs(TREE_A)))
    var with_b = layout()
    with_b.trees = Optional[MountTrees](job_trees(strs(TREE_B)))
    assert_true(base != _open(with_a))
    assert_true(_open(with_a) != base)
    assert_true(_open(with_a) == _open(with_a))
    assert_true(_open(with_a) != _open(with_b))

    var hosted = base.with_host_ports(ports(u16s(80)))
    assert_true(base != hosted)
    assert_true(hosted != base)
    assert_true(hosted == base.with_host_ports(ports(u16s(80))))
    assert_true(hosted != base.with_host_ports(ports(u16s(81))))

    assert_true(base != Policy.base(layout(), caps(Net.on())))
    assert_true(base != Policy.base(layout(), allow_caps(Net.off())))

    var allow = Policy.base(layout(), allow_caps(Net.off()))
    var plain = List[ReadGrant]()
    plain.append(ReadGrant.tree(tree(STORE, "a")))
    var other = List[ReadGrant]()
    other.append(ReadGrant.tree(tree(STORE, "b")))
    var granted = allow.granting(MacosMajor.Macos14, plain)
    assert_true(allow != granted)
    assert_true(granted != allow)
    assert_true(granted == allow.granting(MacosMajor.Macos14, plain))
    assert_true(granted != allow.granting(MacosMajor.Macos14, other))
    assert_false(Bool(allow.allow()))
    assert_true(Bool(granted.allow()))
    assert_true(assurance().major() == MacosMajor.Macos14)


def test_allow_grants_are_equal_only_when_every_part_is_equal() raises:
    var full = List[ReadGrant]()
    full.append(ReadGrant.tree(tree(STORE, "a")))
    full.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    full.append(ReadGrant.kind(ReadGrantKind.Timezone))
    var bare = List[ReadGrant]()
    bare.append(ReadGrant.tree(tree(STORE, "a")))
    bare.append(ReadGrant.kind(ReadGrantKind.Timezone))
    var moved = List[ReadGrant]()
    moved.append(ReadGrant.tree(tree(STORE, "a")))
    moved.append(ReadGrant.xcode(xcode_host("Xcode_15.3.app")))
    moved.append(ReadGrant.kind(ReadGrantKind.Timezone))
    var other_tree = List[ReadGrant]()
    other_tree.append(ReadGrant.tree(tree(STORE, "b")))
    other_tree.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    other_tree.append(ReadGrant.kind(ReadGrantKind.Timezone))
    var other_kind = List[ReadGrant]()
    other_kind.append(ReadGrant.tree(tree(STORE, "a")))
    other_kind.append(ReadGrant.xcode(xcode_host("Xcode_15.4.app")))
    other_kind.append(ReadGrant.kind(ReadGrantKind.Locale))

    var a = AllowGrants.new(MacosMajor.Macos14, full)
    assert_true(a == AllowGrants.new(MacosMajor.Macos14, full))
    assert_false(a != AllowGrants.new(MacosMajor.Macos14, full))
    assert_true(a != AllowGrants.new(MacosMajor.Macos14, bare))
    assert_true(AllowGrants.new(MacosMajor.Macos14, bare) != a)
    assert_true(AllowGrants.new(MacosMajor.Macos14, bare) == AllowGrants.new(MacosMajor.Macos14, bare))
    assert_true(a != AllowGrants.new(MacosMajor.Macos14, moved))
    assert_true(a != AllowGrants.new(MacosMajor.Macos14, other_tree))
    assert_true(a != AllowGrants.new(MacosMajor.Macos14, other_kind))
    assert_true(a != AllowGrants.new(MacosMajor.Macos15, full))


def test_pinned_trees_and_mount_grants_are_ordered_by_their_parts() raises:
    var id = diff_id("a")
    var low = PinnedTree.new(path("/Volumes/a"), id)
    var high = PinnedTree.new(path("/Volumes/b"), id)
    assert_true(low < high)
    assert_true(high > low)
    assert_false(low > high)
    assert_true(low <= low)
    assert_true(low == low.copy())
    assert_true(PinnedTree.new(path("/Volumes/z"), diff_id("a")) < PinnedTree.new(path("/Volumes/a"), diff_id("b")))

    var l = layout()
    l.mounts.append(mount("/Volumes/b", False, True))
    l.mounts.append(mount("/Volumes/a", False, True))
    l.mounts.append(mount("/Volumes/b", False, True))
    var mounts = _open(l).mounts()
    assert_equal(len(mounts), 2)
    assert_equal(mounts[0].path.as_str(), "/Volumes/a")
    assert_equal(mounts[1].path.as_str(), "/Volumes/b")


def test_host_ports_added_to_a_port_list_are_ruled_lowest_first() raises:
    var policy = Policy.base(layout(), caps(Net.with_ports(ports(u16s(9000))))).with_host_ports(ports(u16s(80)))
    var text = Profile.for_policy(policy).text()
    var low = find_in(text, 'localhost:80"')
    var high = find_in(text, 'localhost:9000"')
    assert_true(low >= 0 and high >= 0)
    assert_true(low < high)


def main() raises:
    test_a_string_is_quoted_as_rust_quotes_it_with_debug()
    test_utf8_is_checked_as_str_from_utf8_checks_it()
    test_an_error_text_of_libc_is_read_by_its_errno_name()
    test_a_path_is_resolved_by_its_real_location_as_canonicalize_resolves_it()
    test_the_scratch_helpers_make_what_they_say()
    test_policies_are_equal_only_when_every_part_is_equal()
    test_allow_grants_are_equal_only_when_every_part_is_equal()
    test_pinned_trees_and_mount_grants_are_ordered_by_their_parts()
    test_host_ports_added_to_a_port_list_are_ruled_lowest_first()
    print("test_support: PASS")
