# =============================================================================
# test_tree.mojo: the naming rules of a layer, `check_path` and
# `check_target`, with `NameDefect` and the length constants.
#
# The Rust tests of these functions run through the extractor (it calls them);
# here they are called directly. They port the checks of
# `absolute_paths_are_refused`, `dot_dot_components_are_refused`,
# `names_outside_the_allowed_bytes_are_refused`,
# `special_and_over_long_names_are_refused` and `bad_symlink_targets_are_refused`
# (crates/js-bundle/tests/unpack_hostile.rs: the `NameDefect` each name gets).
# What those tests assert about the file system is in test_unpack_names.mojo and
# test_unpack_limits.mojo; the duplicate, case, parent, walker and cap tests are
# in test_model.mojo. Step J33 adds here the error side of the model:
# `a_refusal_shows_the_path_escaped` (crates/js-bundle/tests/names_rules.rs),
# the messages of `EntryDefect`, `LinkDefect` and `TreeRefusal`, and `show`, the
# escaped, cut text of a path in an error.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import (
    EntryDefect,
    LinkDefect,
    TreeRefusal,
    show,
    MAX_COMPONENT_BYTES,
    MAX_DEPTH,
    MAX_PATH_BYTES,
    MAX_TARGET_BYTES,
    NameDefect,
    check_path,
    check_target,
)

comptime OK = "ok"


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _sized(total: Int) -> String:
    """A relative name of exactly `total` bytes whose components are at most
    255 bytes."""
    var out = String("")
    var rest = total
    while rest > 255:
        out += _rep("a", 254) + "/"
        rest -= 255
    return out + _rep("a", rest)


def _swap(text: String, to_upper: Bool) -> String:
    var out = List[UInt8]()
    for b in text.as_bytes():
        var c = b
        if to_upper and c >= UInt8(ord("a")) and c <= UInt8(ord("z")):
            c -= 32
        elif not to_upper and c >= UInt8(ord("A")) and c <= UInt8(ord("Z")):
            c += 32
        out.append(c)
    return String(unsafe_from_utf8=Span(out))


def _upper(text: String) -> String:
    return _swap(text, True)


def _lower(text: String) -> String:
    return _swap(text, False)


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _same(text: String, bytes: List[UInt8]) -> Bool:
    """Whether the returned text is the checked bytes."""
    var back = text.as_bytes()
    if len(back) != len(bytes):
        return False
    for i in range(len(bytes)):
        if back[i] != bytes[i]:
            return False
    return True


def _path(bytes: List[UInt8]) -> String:
    """`OK`, or the message of the defect `check_path` raises."""
    try:
        if _same(check_path(Span(bytes)), bytes):
            return String(OK)
        return String("returned other text")
    except e:
        return String(e)


def _target(bytes: List[UInt8]) -> String:
    try:
        if _same(check_target(Span(bytes)), bytes):
            return String(OK)
        return String("returned other text")
    except e:
        return String(e)


def _p(text: String) -> String:
    return _path(List[UInt8](Span(text.as_bytes())))


def _t(text: String) -> String:
    return _target(List[UInt8](Span(text.as_bytes())))


def test_the_messages_of_the_defects() raises:
    assert_equal(String(NameDefect.Empty), "is empty")
    assert_equal(String(NameDefect.Absolute), "is absolute")
    assert_equal(String(NameDefect.ForbiddenByte), "has a byte outside 0x21..=0x7e")
    assert_equal(String(NameDefect.EmptyComponent), "has an empty component")
    assert_equal(String(NameDefect.DotComponent), "has a `.` or `..` component")
    assert_equal(String(NameDefect.ComponentTooLong), "has a component over 255 bytes")
    assert_equal(String(NameDefect.AppleDouble), "has a component that starts with `._`")
    assert_equal(String(NameDefect.TooLong), "is over its length cap")
    assert_equal(String(NameDefect.TooDeep), "is deeper than 64 components")
    assert_equal(String(NameDefect.RootReserved), "names an entry the volume reserves at the tree root")
    assert_true(NameDefect.Empty == NameDefect.Empty)
    assert_true(NameDefect.Empty != NameDefect.Absolute)


def test_the_limits_are_the_documented_numbers() raises:
    assert_equal(MAX_PATH_BYTES, 512)
    assert_equal(MAX_COMPONENT_BYTES, 255)
    assert_equal(MAX_DEPTH, 64)
    assert_equal(MAX_TARGET_BYTES, 1024)


def test_good_paths_pass_and_come_back_as_text() raises:
    assert_equal(_p("a"), OK)
    assert_equal(_p("bin/zig"), OK)
    assert_equal(_p("lib/libz.1.2.dylib"), OK)
    assert_equal(_p(".hidden/x"), OK)
    assert_equal(_p("a/.b"), OK)
    assert_equal(_p("a./.b."), OK)
    assert_equal(_p("..a"), OK)
    assert_equal(_p("a..b/c"), OK)
    var text = String("share/man/man1/x.1")
    var back = check_path(text.as_bytes())
    assert_equal(back, text)


def test_absolute_paths_are_refused() raises:
    assert_equal(_p("/etc/passwd"), "is absolute")
    assert_equal(_p("/"), "is absolute")
    assert_equal(_p("//a"), "is absolute")


def test_dot_dot_components_are_refused() raises:
    var names = List[String]()
    names.append("../outside/x")
    names.append("a/../../outside/x")
    names.append("a/..")
    names.append("..")
    names.append(".")
    names.append("./a")
    names.append("a/./b")
    for name in names:
        assert_equal(_p(name), "has a `.` or `..` component", name)


def test_names_outside_the_allowed_bytes_are_refused() raises:
    assert_equal(_path(_bytes(0xFF, 0xFE)), "has a byte outside 0x21..=0x7e")
    assert_equal(_p("caf\u00e9"), "has a byte outside 0x21..=0x7e")
    assert_equal(_p("a b"), "has a byte outside 0x21..=0x7e")
    assert_equal(_p("a\tb"), "has a byte outside 0x21..=0x7e")
    assert_equal(_p("a\x7fb"), "has a byte outside 0x21..=0x7e")
    assert_equal(_path(_bytes(0x61, 0x00, 0x62)), "has a byte outside 0x21..=0x7e")
    assert_equal(_p(" "), "has a byte outside 0x21..=0x7e")


def test_every_ascii_byte_of_a_component_is_judged_by_its_range() raises:
    for code in range(0, 128):
        var inside = code >= 0x21 and code <= 0x7E
        var path = _path(_bytes(0x61, code, 0x62))
        var target = _target(_bytes(0x61, code, 0x62))
        if code == 0x2F:
            assert_equal(path, OK, "path /")
            assert_equal(target, OK, "target /")
        elif inside:
            assert_equal(path, OK, String("path byte ", code))
            assert_equal(target, OK, String("target byte ", code))
        else:
            assert_equal(path, "has a byte outside 0x21..=0x7e", String("path byte ", code))
            assert_equal(target, "has a byte outside 0x21..=0x7e", String("target byte ", code))
    for code in range(128, 256):
        assert_equal(_path(_bytes(0x61, code, 0x62)), "has a byte outside 0x21..=0x7e", String("path byte ", code))
        assert_equal(_target(_bytes(0x61, code, 0x62)), "has a byte outside 0x21..=0x7e", String("target byte ", code))


def test_bytes_that_are_not_utf8_are_forbidden_before_any_other_rule() raises:
    # Valid UTF-8 after a `/` is an absolute path (the first rule that is not
    # about the encoding); invalid UTF-8 is a forbidden byte first.
    var valid = List[List[Int]]()
    valid.append([0xC3, 0xA9])
    valid.append([0xE2, 0x82, 0xAC])
    valid.append([0xF0, 0x9F, 0x98, 0x80])
    valid.append([0xC2, 0x80])
    valid.append([0xDF, 0xBF])
    valid.append([0xE0, 0xA0, 0x80])
    valid.append([0xED, 0x9F, 0xBF])
    valid.append([0xEE, 0x80, 0x80])
    valid.append([0xF0, 0x90, 0x80, 0x80])
    valid.append([0xF4, 0x8F, 0xBF, 0xBF])
    for seq in valid:
        var input = _bytes(0x2F)
        for v in seq:
            input.append(UInt8(v))
        assert_equal(_path(input), "is absolute", String(len(seq)))
        assert_equal(_target(input), "is absolute", String(len(seq)))
    var invalid = List[List[Int]]()
    invalid.append([0x80])
    invalid.append([0xBF])
    invalid.append([0xC0, 0x80])
    invalid.append([0xC1, 0xBF])
    invalid.append([0xC3])
    invalid.append([0xC3, 0x28])
    invalid.append([0xE0, 0x80, 0x80])
    invalid.append([0xE0, 0x9F, 0xBF])
    invalid.append([0xE2, 0x82])
    invalid.append([0xE2, 0x28, 0xA1])
    invalid.append([0xE2, 0x82, 0x28])
    invalid.append([0xED, 0xA0, 0x80])
    invalid.append([0xF0, 0x80, 0x80, 0x80])
    invalid.append([0xF0, 0x8F, 0xBF, 0xBF])
    invalid.append([0xF0, 0x9F, 0x98])
    invalid.append([0xF0, 0x28, 0x8C, 0xBC])
    invalid.append([0xF0, 0x9F, 0x28, 0xBC])
    invalid.append([0xF0, 0x9F, 0x98, 0x28])
    invalid.append([0xF4, 0x90, 0x80, 0x80])
    invalid.append([0xF5, 0x80, 0x80, 0x80])
    invalid.append([0xFF])
    for seq in invalid:
        var input = _bytes(0x2F)
        for v in seq:
            input.append(UInt8(v))
        assert_equal(_path(input), "has a byte outside 0x21..=0x7e", String(seq[0]))
        assert_equal(_target(input), "has a byte outside 0x21..=0x7e", String(seq[0]))
    # Invalid UTF-8 also beats the length cap.
    var long = _bytes(0xFF)
    for _ in range(2000):
        long.append(UInt8(0x61))
    assert_equal(_path(long), "has a byte outside 0x21..=0x7e")
    assert_equal(_target(long), "has a byte outside 0x21..=0x7e")


def test_special_and_over_long_names_are_refused() raises:
    var reserved = List[String]()
    reserved.append(".fseventsd")
    reserved.append(".Spotlight-V100")
    reserved.append(".Trashes")
    reserved.append(".DocumentRevisions-V100")
    reserved.append(".TemporaryItems")
    reserved.append(".metadata_never_index")
    for name in reserved:
        assert_equal(_p(name), "names an entry the volume reserves at the tree root", name)
        assert_equal(_p(_upper(name)), "names an entry the volume reserves at the tree root", name)
        assert_equal(_p(_lower(name)), "names an entry the volume reserves at the tree root", name)
        assert_equal(_p(name + "/x"), "names an entry the volume reserves at the tree root", name)
        # Only at the root; a longer first component is another name.
        assert_equal(_p("d/" + name), OK, name)
        assert_equal(_p(name + "x"), OK, name)
        assert_equal(_p(String(name[byte=0 : name.byte_length() - 1])), OK, name)
        # A target may name them: the walker, not the naming rule, judges where it leads.
        assert_equal(_t(name), OK, name)
    assert_equal(_p("d/._x"), "has a component that starts with `._`")
    assert_equal(_p("._x"), "has a component that starts with `._`")
    assert_equal(_p("d/._"), "has a component that starts with `._`")
    assert_equal(_p("d/_x"), OK)
    assert_equal(_p("d/.x"), OK)
    assert_equal(_t("d/._x"), OK)
    assert_equal(_p(_rep("a", 256)), "has a component over 255 bytes")
    assert_equal(_p(_rep("a", 255)), OK)
    assert_equal(_p("a/" + _rep("a", 256)), "has a component over 255 bytes")
    assert_equal(_p(_rep("a", 255) + "/" + _rep("a", 254) + "/ab"), "is over its length cap")
    assert_equal(_p(_rep("a", 255) + "/" + _rep("a", 254) + "/a"), OK)
    var deep = _rep("a/", 64) + "a"
    assert_equal(_p(deep), "is deeper than 64 components")
    assert_equal(_p(_rep("a/", 63) + "a"), OK)


def test_the_path_length_cap_is_512_bytes() raises:
    assert_equal(_p(_sized(512)), OK)
    assert_equal(_p(_sized(513)), "is over its length cap")
    assert_equal(_p(_sized(511)), OK)
    assert_equal(_sized(512).byte_length(), 512)


def test_the_target_length_cap_is_1024_bytes() raises:
    assert_equal(_t(_sized(1024)), OK)
    assert_equal(_t(_sized(1025)), "is over its length cap")
    assert_equal(_t(_sized(1023)), OK)
    assert_equal(_sized(1024).byte_length(), 1024)
    # A target that is over 512 but within 1024 is a fine target and a refused path.
    assert_equal(_t(_sized(900)), OK)
    assert_equal(_p(_sized(900)), "is over its length cap")


def test_the_rules_are_tried_in_the_order_of_the_rust_checks() raises:
    # Path: empty, absolute, length, byte, depth, then each component in turn.
    assert_equal(_p(""), "is empty")
    assert_equal(_p("/" + _rep("a", 600)), "is absolute")
    assert_equal(_p(_rep("a", 600) + " "), "is over its length cap")
    assert_equal(_p("a b/" + _rep("a/", 70)), "has a byte outside 0x21..=0x7e")
    assert_equal(_p(_rep("a/", 70) + "a"), "is deeper than 64 components")
    assert_equal(_p("a//" + _rep("a", 300)), "has an empty component")
    assert_equal(_p("./" + _rep("a", 300)), "has a `.` or `..` component")
    assert_equal(_p("._a/" + _rep("a", 300)), "has a component that starts with `._`")
    assert_equal(_p(".Trashes//"), "has an empty component")
    assert_equal(_p(".Trashes/._x"), "has a component that starts with `._`")
    assert_equal(_p("a/b/"), "has an empty component")
    assert_equal(_p("/"), "is absolute")
    # Target: empty, length, absolute, byte, then each component in turn.
    assert_equal(_t(""), "is empty")
    assert_equal(_t("/" + _rep("a", 1100)), "is over its length cap")
    assert_equal(_t("/etc"), "is absolute")
    assert_equal(_t("a b//"), "has a byte outside 0x21..=0x7e")
    assert_equal(_t("a//" + _rep("a", 300)), "has an empty component")
    assert_equal(_t("a/" + _rep("a", 300) + "//"), "has a component over 255 bytes")


def test_bad_symlink_targets_are_refused() raises:
    assert_equal(_t("/etc/passwd"), "is absolute")
    assert_equal(_t(""), "is empty")
    var long = _rep("b", 1000) + "/" + _rep("c", 25)
    assert_equal(_t(long), "is over its length cap")
    var nul = _bytes()
    for _ in range(120):
        nul.append(UInt8(0x61))
    nul.append(UInt8(0))
    nul.append(UInt8(0x62))
    assert_equal(_target(nul), "has a byte outside 0x21..=0x7e")
    assert_equal(_t("a//b"), "has an empty component")
    assert_equal(_t("a/"), "has an empty component")
    assert_equal(_t("a/" + _rep("a", 256)), "has a component over 255 bytes")


def test_a_target_may_climb_and_stay() raises:
    assert_equal(_t(".."), OK)
    assert_equal(_t("."), OK)
    assert_equal(_t("../../lib/x"), OK)
    assert_equal(_t("./a/../b"), OK)
    assert_equal(_t(_rep("a/", 100) + "a"), OK)
    assert_equal(_t("a/" + _rep("a", 255)), OK)


def test_a_refused_name_is_raised_as_the_typed_defect() raises:
    var seen_path = False
    var text = String("/abs")
    try:
        _ = check_path(text.as_bytes())
    except e:
        seen_path = e == NameDefect.Absolute
    assert_true(seen_path)
    var seen_target = False
    try:
        _ = check_target(String("a//b").as_bytes())
    except e:
        seen_target = e == NameDefect.EmptyComponent
    assert_true(seen_target)


def test_a_refusal_shows_the_path_escaped() raises:
    var refusal = TreeRefusal.path("a\nb", NameDefect.ForbiddenByte)
    assert_equal(String(refusal), 'path "a\\nb" has a byte outside 0x21..=0x7e')


def test_the_messages_of_the_entry_and_link_defects() raises:
    assert_equal(String(EntryDefect.Duplicate), "appears twice")
    assert_equal(String(EntryDefect.CaseCollision), "differs only in case from an earlier entry")
    assert_equal(String(EntryDefect.ParentMissing), "comes before its parent directory")
    assert_equal(String(EntryDefect.ParentNotDirectory), "has a parent that is not a directory")
    assert_equal(String(EntryDefect.ModelTooLarge), "is past the cap on the bytes of paths the tree model holds")
    assert_equal(String(LinkDefect.Escapes), "resolves above the tree root")
    assert_equal(String(LinkDefect.NotDirectory), "resolves through a file")
    assert_equal(String(LinkDefect.TooManyHops), "follows more than 8 symlinks")
    assert_equal(String(LinkDefect.Dangling), "dangles and then climbs")
    assert_equal(String(LinkDefect.OverBudget), "is where the walker ran out of steps")
    assert_true(EntryDefect.Duplicate != EntryDefect.CaseCollision)
    assert_true(LinkDefect.Escapes != LinkDefect.Dangling)


def test_a_tree_refusal_reads_as_its_kind_and_compares_by_value() raises:
    assert_equal(
        String(TreeRefusal.target("l", NameDefect.Absolute)), 'target of the symlink "l" is absolute'
    )
    assert_equal(String(TreeRefusal.entry("a/b", EntryDefect.Duplicate)), 'entry "a/b" appears twice')
    assert_equal(
        String(TreeRefusal.link("t", LinkDefect.Escapes)), 'symlink "t" resolves above the tree root'
    )
    assert_equal(String(TreeRefusal.path("", NameDefect.Empty)), 'path "" is empty')
    assert_true(TreeRefusal.path("a", NameDefect.Empty) == TreeRefusal.path("a", NameDefect.Empty))
    assert_true(TreeRefusal.path("a", NameDefect.Empty) != TreeRefusal.path("b", NameDefect.Empty))
    assert_true(TreeRefusal.path("a", NameDefect.Empty) != TreeRefusal.target("a", NameDefect.Empty))
    assert_true(TreeRefusal.entry("a", EntryDefect.Duplicate) != TreeRefusal.entry("a", EntryDefect.CaseCollision))
    var refusal = TreeRefusal.link("t", LinkDefect.TooManyHops)
    assert_true(refusal.kind == TreeRefusal.LINK)
    assert_equal(refusal.path_text, "t")
    assert_true(refusal.link_defect == LinkDefect.TooManyHops)


def test_show_keeps_a_short_path_and_cuts_a_long_one_at_128_bytes() raises:
    assert_equal(show(String("bin/tool").as_bytes()), "bin/tool")
    assert_equal(show(Span(_rep("a", 128).as_bytes())), _rep("a", 128))
    assert_equal(show(Span(_rep("a", 129).as_bytes())), _rep("a", 128))
    assert_equal(show(Span(_rep("a", 100_000).as_bytes())), _rep("a", 128))


def test_show_reads_bytes_that_are_not_utf8_as_replacement_characters() raises:
    var raw = _bytes(0x61, 0xFF, 0x62)
    assert_equal(show(Span(raw)), "a\uFFFDb")
    # a character cut in the middle by the 128-byte limit is a replacement character too
    var cut = List[UInt8]()
    for _ in range(127):
        cut.append(UInt8(ord("a")))
    cut.append(0xC3)
    cut.append(0xA9)
    assert_equal(show(Span(cut)), _rep("a", 127) + "\uFFFD")


def _is(got: String, defect: NameDefect) -> Bool:
    return got == String(defect)


def test_ordinary_paths_and_paths_at_the_caps_are_admitted() raises:
    for path in ["a", "bin/tool", "a.b/c-d_e/+x~", ".hidden", "a/.fseventsd"]:
        assert_equal(_p(path), String(OK), path)
    assert_equal(_p(_rep("a", 255)), String(OK))
    var longest = _rep("a", 255) + "/" + _rep("a", 254) + "/a"
    assert_equal(longest.byte_length(), 512)
    assert_equal(_p(longest), String(OK))
    var deepest = _rep("a/", 63) + "a"
    assert_equal(_p(deepest), String(OK))


def test_each_broken_path_rule_is_named() raises:
    var too_long = _rep("a", 255) + "/" + _rep("a", 254) + "/ab"
    var too_deep = _rep("a/", 64) + "a"
    assert_true(_is(_p(""), NameDefect.Empty))
    assert_true(_is(_p("/etc/passwd"), NameDefect.Absolute))
    for dots in ["a/../b", "../a", "./a", "."]:
        assert_true(_is(_p(dots), NameDefect.DotComponent), dots)
    assert_true(_is(_p("a//b"), NameDefect.EmptyComponent))
    assert_true(_is(_p("a/"), NameDefect.EmptyComponent))
    assert_true(_is(_p("a b"), NameDefect.ForbiddenByte))
    assert_true(_is(_p("a\tb"), NameDefect.ForbiddenByte))
    assert_true(_is(_path(_bytes(0x61, 0x7F, 0x62)), NameDefect.ForbiddenByte))
    assert_true(_is(_path(_bytes(0x61, 0, 0x62)), NameDefect.ForbiddenByte))
    assert_true(_is(_path(_bytes(0xFF, 0xFE)), NameDefect.ForbiddenByte))
    assert_true(_is(_p("caf\u00e9"), NameDefect.ForbiddenByte))
    assert_true(_is(_p(_rep("a", 256)), NameDefect.ComponentTooLong))
    assert_true(_is(_p(too_long), NameDefect.TooLong))
    assert_true(_is(_p(too_deep), NameDefect.TooDeep))
    assert_true(_is(_p("._x"), NameDefect.AppleDouble))
    assert_true(_is(_p("a/._x"), NameDefect.AppleDouble))


def test_volume_names_are_refused_at_the_tree_root_only() raises:
    for name in [
        ".fseventsd", ".Spotlight-V100", ".Trashes", ".DocumentRevisions-V100", ".TemporaryItems", ".metadata_never_index"
    ]:
        assert_true(_is(_p(name), NameDefect.RootReserved), name)
        assert_true(_is(_p(name + "/x"), NameDefect.RootReserved), name)
        assert_equal(_p("dir/" + name), String(OK), name)


def test_targets_are_checked_for_shape_only() raises:
    var part = _rep("a", 200)
    var longest = part + "/" + part + "/" + part + "/" + part + "/" + part + "/" + _rep("b", 19)
    assert_equal(longest.byte_length(), 1024)
    for target in ["tool", "../lib", "a/b/./c", "..", "a/..", _rep("a", 255), longest]:
        assert_equal(_t(target), String(OK), target)
    assert_true(_is(_t(""), NameDefect.Empty))
    assert_true(_is(_t("/etc"), NameDefect.Absolute))
    assert_true(_is(_t("a//b"), NameDefect.EmptyComponent))
    assert_true(_is(_t("a/"), NameDefect.EmptyComponent))
    assert_true(_is(_t("a b"), NameDefect.ForbiddenByte))
    assert_true(_is(_target(_bytes(0x61, 0, 0x62)), NameDefect.ForbiddenByte))
    assert_true(_is(_target(_bytes(0xFF)), NameDefect.ForbiddenByte))
    assert_true(_is(_t(_rep("a", 256)), NameDefect.ComponentTooLong))
    assert_true(_is(_t(longest + "b"), NameDefect.TooLong))


def test_volume_names_are_refused_in_any_letter_case() raises:
    for name in [
        ".FSEVENTSD", ".spotlight-v100", ".TRASHES", ".Metadata_Never_Index", ".documentrevisions-v100/x", ".temporaryitems"
    ]:
        assert_true(_is(_p(name), NameDefect.RootReserved), name)


def main() raises:
    test_the_messages_of_the_defects()
    test_the_limits_are_the_documented_numbers()
    test_good_paths_pass_and_come_back_as_text()
    test_absolute_paths_are_refused()
    test_dot_dot_components_are_refused()
    test_names_outside_the_allowed_bytes_are_refused()
    test_every_ascii_byte_of_a_component_is_judged_by_its_range()
    test_bytes_that_are_not_utf8_are_forbidden_before_any_other_rule()
    test_special_and_over_long_names_are_refused()
    test_the_path_length_cap_is_512_bytes()
    test_the_target_length_cap_is_1024_bytes()
    test_the_rules_are_tried_in_the_order_of_the_rust_checks()
    test_bad_symlink_targets_are_refused()
    test_a_target_may_climb_and_stay()
    test_a_refused_name_is_raised_as_the_typed_defect()
    test_a_refusal_shows_the_path_escaped()
    test_the_messages_of_the_entry_and_link_defects()
    test_a_tree_refusal_reads_as_its_kind_and_compares_by_value()
    test_show_keeps_a_short_path_and_cuts_a_long_one_at_128_bytes()
    test_show_reads_bytes_that_are_not_utf8_as_replacement_characters()
    test_ordinary_paths_and_paths_at_the_caps_are_admitted()
    test_each_broken_path_rule_is_named()
    test_volume_names_are_refused_at_the_tree_root_only()
    test_targets_are_checked_for_shape_only()
    test_volume_names_are_refused_in_any_letter_case()
    print("test_tree: PASS")
