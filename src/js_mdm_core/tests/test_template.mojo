# =============================================================================
# test_template.mojo: the `@KEY@` substitution the units are rendered with.
#
# Ports these tests of crates/js-mdm-core/tests/render.rs, in its order:
# every_placeholder_is_replaced_once and an_unknown_placeholder_or_a_stray_at_is_refused.
#
# Tests with no Rust counterpart: a_set_value_replaces_the_one_before_it,
# a_key_is_upper_case_letters_digits_and_underscores_from_a_letter and
# a_carriage_return_and_newline_end_a_line_and_nothing_renders_as_nothing.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import TemplateError, Values, render_template


def _values() raises -> Values:
    var v = Values()
    v.set("ETC", "/etc/x")
    v.set("IMAGE", "docker://r@sha256:ab")
    v.set("S3_KEY", "k")
    return v^


def _refusal(name: String, text: String) raises -> TemplateError:
    try:
        _ = render_template(name, text, _values())
    except e:
        return e^
    raise Error("accepted: " + text)


def test_every_placeholder_is_replaced_once() raises:
    var text = "# at @ETC@\n  --ca=@ETC@/ca.pem --image=@IMAGE@ --key=@ETC@/k\nlast @ETC@@S3_KEY@"
    assert_equal(
        render_template("t", text, _values()),
        "# at /etc/x\n  --ca=/etc/x/ca.pem --image=docker://r@sha256:ab --key=/etc/x/k\nlast /etc/xk\n",
    )


def test_an_unknown_placeholder_or_a_stray_at_is_refused() raises:
    var unknown = _refusal("u.slice", "A=1\nB=@KBF_UID@\n")
    assert_true(unknown == TemplateError.unknown("u.slice", 2, "KBF_UID"))
    assert_equal(String(unknown), "u.slice:2: placeholder @KBF_UID@ has no value")
    var texts: List[String] = ["A=@ETC/ca.pem\n", "A=@etc@\n", "A=user@\n", "A=@@\n", "A=@1X@\n", "A=@Etc@\n"]
    for i in range(len(texts)):
        assert_true(_refusal("s", texts[i]) == TemplateError.stray("s", 1), texts[i])
    assert_equal(String(_refusal("s", "A\nB=@\n")), "s:2: an @ that starts no @KEY@ placeholder")


def test_a_set_value_replaces_the_one_before_it() raises:
    var v = Values()
    v.set("A", "one")
    v.set("A", "two")
    assert_equal(v.get("A").value(), "two")
    assert_false(Bool(v.get("B")))
    assert_equal(render_template("t", "@A@\n", v), "two\n")


def test_a_key_is_upper_case_letters_digits_and_underscores_from_a_letter() raises:
    var v = Values()
    v.set("A_1", "x")
    v.set("Z9", "y")
    assert_equal(render_template("t", "@A_1@@Z9@\n", v), "xy\n")
    var bad: List[String] = ["@_A@", "@a_1@", "@A-1@", "@A 1@", "@@A@", "@1@"]
    for i in range(len(bad)):
        var refused = False
        try:
            _ = render_template("t", "x" + bad[i] + "\n", v)
        except e:
            refused = e == TemplateError.stray("t", 1)
        assert_true(refused, bad[i])


def test_a_carriage_return_and_newline_end_a_line_and_nothing_renders_as_nothing() raises:
    var v = Values()
    v.set("A", "x")
    assert_equal(render_template("t", "a\r\n@A@\r\n", v), "a\nx\n")
    assert_equal(render_template("t", "", v), "")
    assert_equal(render_template("t", "\n", v), "\n")


def main() raises:
    test_every_placeholder_is_replaced_once()
    test_an_unknown_placeholder_or_a_stray_at_is_refused()
    test_a_set_value_replaces_the_one_before_it()
    test_a_key_is_upper_case_letters_digits_and_underscores_from_a_letter()
    test_a_carriage_return_and_newline_end_a_line_and_nothing_renders_as_nothing()
    print("test_template: PASS")
