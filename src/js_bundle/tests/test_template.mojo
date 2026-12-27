# =============================================================================
# test_template.mojo: the placeholder grammar and its normalisation.
#
# Ports crates/js-bundle/tests/template.rs:
#   accepted_values, refused_values, accessors_describe_the_parse,
#   expansion_substitutes_and_reports_missing_pieces and
#   control_characters_are_refused,
# with the message each `TemplateError` and `ExpandError` writes.
#
# What differs from Rust: the map of trees `expand` takes is a list of
# `NamedPath`s, and the control characters are written as code points and
# encoded by `chr`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import (
    ExpandError,
    MAX_VALUE_BYTES,
    NamedPath,
    Segment,
    Template,
    TemplateError,
    TreeName,
)
from js_bundle._testing import rep


def _refusal(text: String) raises -> Optional[TemplateError]:
    """The refusal of `Template.parse`, or none when `text` is accepted."""
    try:
        _ = Template.parse(text)
    except e:
        return Optional[TemplateError](e.copy())
    return Optional[TemplateError](None)


def _refused_with(text: String, want: TemplateError) raises -> Bool:
    var got = _refusal(text)
    return Bool(got) and got.value() == want


def _tree(name: String) raises -> TreeName:
    return TreeName.parse(name)


def test_accepted_values() raises:
    var texts = List[String](
        "",
        "plain",
        "$HOME",
        "{tree:a}",
        "${tree:a}",
        "${tree:a}/bin",
        "${tree:a}/bin:${tree:b}/lib",
        "-I${tree:a}/include",
        "--sysroot=${tree:sdk}/usr",
        "${developer_dir}/usr/bin",
        "/usr/bin",
        "${tree:a}/.hidden/..x/x.",
        rep("x", MAX_VALUE_BYTES),
    )
    for text in texts:
        assert_equal(Template.parse(text).as_str(), text)


def test_refused_values() raises:
    var rows = List[(String, TemplateError)]()
    rows.append(("${tree:a}/../x", TemplateError.parent_dir()))
    rows.append(("${tree:a}/x/..", TemplateError.parent_dir()))
    rows.append(("/a/../b", TemplateError.parent_dir()))
    rows.append(("${tree:a}/./x", TemplateError.current_dir()))
    rows.append(("${tree:a}//x", TemplateError.empty_component()))
    rows.append(("${tree:a}/", TemplateError.empty_component()))
    rows.append(("/", TemplateError.empty_component()))
    rows.append(("//x", TemplateError.empty_component()))
    rows.append(("${tree:a}x", TemplateError.attached()))
    rows.append(("${tree:a},${tree:b}", TemplateError.attached()))
    rows.append(("${tree:a}${tree:b}", TemplateError.attached()))
    rows.append(("${tree:a}${developer_dir}", TemplateError.attached()))
    rows.append(("${developer_dir}${tree:a}", TemplateError.attached()))
    rows.append(("${tree:A}", TemplateError.bad_tree_name("A")))
    rows.append(("${tree:}", TemplateError.bad_tree_name("")))
    rows.append(("${tree:a", TemplateError.unterminated()))
    rows.append(("${", TemplateError.unterminated()))
    rows.append(("${HOME}", TemplateError.unknown("HOME")))
    rows.append(("${}", TemplateError.unknown("")))
    rows.append(("${tree}", TemplateError.unknown("tree")))
    rows.append(("${developer_dir }", TemplateError.unknown("developer_dir ")))
    rows.append(("${Developer_dir}", TemplateError.unknown("Developer_dir")))
    rows.append(("a\x00b", TemplateError.nul()))
    rows.append(("a\nb", TemplateError.newline()))
    rows.append(("a\rb", TemplateError.newline()))
    rows.append((rep("x", MAX_VALUE_BYTES + 1), TemplateError.too_long(MAX_VALUE_BYTES)))
    for row in rows:
        assert_true(_refused_with(row[0], row[1]), row[0])


def test_the_messages_of_the_template_errors() raises:
    assert_equal(String(TemplateError.too_long(4096)), "value is longer than 4096 bytes")
    assert_equal(String(TemplateError.nul()), "value holds a NUL byte")
    assert_equal(String(TemplateError.newline()), "value holds a newline")
    assert_equal(String(TemplateError.control(0x1B)), "value holds the control character U+001B")
    assert_equal(String(TemplateError.control(0x202E)), "value holds the control character U+202E")
    assert_equal(String(TemplateError.unterminated()), "placeholder is not closed")
    assert_equal(String(TemplateError.unknown("HOME")), "unknown placeholder ${HOME}")
    assert_equal(String(TemplateError.bad_tree_name("A")), 'placeholder names no valid tree: "A"')
    assert_equal(String(TemplateError.attached()), "text is attached to a placeholder without a '/'")
    assert_equal(String(TemplateError.empty_component()), "path has an empty component")
    assert_equal(String(TemplateError.current_dir()), "path has a '.' component")
    assert_equal(String(TemplateError.parent_dir()), "path has a '..' component")
    assert_true(TemplateError.too_long(1) != TemplateError.too_long(2))
    assert_true(TemplateError.unknown("a") != TemplateError.bad_tree_name("a"))


def test_accessors_describe_the_parse() raises:
    var t = Template.parse("-I${tree:a}/x:${tree:b}/y")
    var segments = t.segments()
    assert_equal(len(segments), 5)
    assert_true(segments[0] == Segment.lit("-I"))
    assert_true(segments[1] == Segment.tree(_tree("a")))
    assert_true(segments[2] == Segment.lit("/x:"))
    assert_true(segments[3] == Segment.tree(_tree("b")))
    assert_true(segments[4] == Segment.lit("/y"))
    var names = t.trees()
    assert_equal(len(names), 2)
    assert_equal(names[0].as_str(), "a")
    assert_equal(names[1].as_str(), "b")
    assert_false(t.uses_developer_dir())
    assert_true(Template.parse("${developer_dir}/bin").uses_developer_dir())
    var only = Template.parse("${developer_dir}/bin").segments()
    assert_true(only[0] == Segment.developer_dir())
    assert_true(only[1] == Segment.lit("/bin"))
    assert_true(Segment.lit("a") != Segment.developer_dir())


def _trees() raises -> List[NamedPath]:
    return List[NamedPath](NamedPath("a", "/s/a"), NamedPath("b", "/s/b"))


def _expand(text: String, developer_dir: Optional[String]) raises -> String:
    return Template.parse(text).expand(_trees(), developer_dir)


def _expand_refusal(text: String, developer_dir: Optional[String]) raises -> ExpandError:
    """The refusal of `expand`; raises `Error` when it expands."""
    var template = Template.parse(text)
    try:
        _ = template.expand(_trees(), developer_dir)
    except e:
        return e.copy()
    raise Error("expanded " + text)


def test_expansion_substitutes_and_reports_missing_pieces() raises:
    var none = Optional[String](None)
    assert_equal(_expand("-I${tree:a}/i:${tree:b}/j", none), "-I/s/a/i:/s/b/j")
    assert_equal(_expand("${developer_dir}/bin", Optional[String]("/X")), "/X/bin")
    assert_equal(_expand("plain", none), "plain")
    assert_true(_expand_refusal("${tree:c}/x", none) == ExpandError.unknown_tree(_tree("c")))
    assert_true(_expand_refusal("${developer_dir}", none) == ExpandError.no_developer_dir())


def test_the_messages_of_the_expand_errors() raises:
    assert_equal(String(ExpandError.template(TemplateError.nul())), "value holds a NUL byte")
    assert_equal(String(ExpandError.unknown_tree(_tree("c"))), 'the bundle has no tree "c"')
    assert_equal(String(ExpandError.no_developer_dir()), "no Xcode is selected for ${developer_dir}")
    assert_true(ExpandError.no_developer_dir() != ExpandError.unknown_tree(_tree("c")))


def _control_codes() -> List[Int]:
    var codes = List[Int]()
    for c in range(0x01, 0x20):
        codes.append(c)
    for c in range(0x7F, 0xA0):
        codes.append(c)
    codes.append(0x2028)
    codes.append(0x2029)
    for c in range(0x202A, 0x202F):
        codes.append(c)
    for c in range(0x2066, 0x206A):
        codes.append(c)
    return codes^


def test_control_characters_are_refused() raises:
    for code in _control_codes():
        var c = String(chr(code))
        var want = TemplateError.control(UInt32(code))
        if code == 0x0A or code == 0x0D:
            want = TemplateError.newline()
        for text in List[String]("a" + c + "b", "${tree:a}/x" + c, c):
            assert_true(_refused_with(text, want), "U+" + String(code))
    assert_true(_refused_with("a\x00b", TemplateError.nul()))
    var fine = List[String](
        "caf\u00e9", "\u200d", "\u2027", "\u202f", "\u2065", "\u206a", "\u00a0"
    )
    for ok in fine:
        assert_false(Bool(_refusal(ok)), ok)


def main() raises:
    test_accepted_values()
    test_refused_values()
    test_the_messages_of_the_template_errors()
    test_accessors_describe_the_parse()
    test_expansion_substitutes_and_reports_missing_pieces()
    test_the_messages_of_the_expand_errors()
    test_control_characters_are_refused()
    print("test_template: PASS")
