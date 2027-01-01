# =============================================================================
# test_help_check.mojo: the check that each HELP line of a scrape is the Rust
# text of its own family (js_server_metrics.help_check), over small Rust
# sources written in the tests.
#
# Each form the Rust text of a family is written in has a test, and each way a
# scrape fails the check has one: a text that is another family's, a family
# with no Rust text, two families with one text, and a source that cannot be
# read.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_server_metrics.help_check import (
    DIFFERS,
    NO_RUST_TEXT,
    SHARED_TEXT,
    UNREADABLE,
    check_help_lines,
    report,
    rust_help,
    rust_source_paths,
)


def _one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def _none() -> List[String]:
    return List[String]()


def _want_text(source: String, name: String) raises -> String:
    """The one Rust text the source gives the family `name`, found by a scrape
    of it with an empty text: the check names it."""
    var found = rust_help(_none(), _one(source))
    var problems = check_help_lines("# HELP " + name + " \n", found)
    assert_equal(len(problems), 1, report(problems))
    assert_equal(problems[0].kind, String(DIFFERS))
    return problems[0].want.copy()


def test_a_text_that_is_another_familys_is_named_with_both_texts() raises:
    """A scrape whose HELP line for a family holds the text of another family
    is one problem naming the family, the text it wrote and the Rust text."""
    var source = 'family(out, "js_a", "gauge", "Text of a.");\nfamily(out, "js_b", "gauge", "Text of b.");\n'
    var rust = rust_help(_none(), _one(source))
    var problems = check_help_lines("# HELP js_a Text of a.\n# HELP js_b Text of a.\n", rust)
    assert_equal(len(problems), 2, report(problems))
    assert_equal(problems[0].family, "js_b")
    assert_equal(problems[0].kind, String(DIFFERS))
    assert_equal(problems[0].got, "Text of a.")
    assert_equal(problems[0].want, "Text of b.")
    assert_equal(problems[1].kind, String(SHARED_TEXT))
    var message = report(problems)
    assert_true("js_b: help differs from the Rust text\n  got:  Text of a.\n  want: Text of b.\n" in message, message)
    assert_equal(len(check_help_lines("# HELP js_a Text of a.\n# HELP js_b Text of b.\n", rust)), 0)


def test_a_family_with_no_rust_text_is_named() raises:
    """A HELP line of a family no golden or source gives a text is a problem
    naming it, even when it has no text at all."""
    var rust = rust_help(_none(), _one('family(out, "js_a", "gauge", "Text of a.");'))
    var problems = check_help_lines("# TYPE js_z gauge\n# HELP js_z Some text.\n# HELP js_y\n", rust)
    assert_equal(len(problems), 2, report(problems))
    assert_equal(problems[0].family, "js_z")
    assert_equal(problems[0].kind, String(NO_RUST_TEXT))
    assert_equal(problems[0].got, "Some text.")
    assert_equal(problems[1].family, "js_y")
    assert_equal(problems[1].got, "")
    assert_true("js_z: no Rust text for the family\n  got:  Some text.\n  want: \n" in report(problems))


def test_two_families_with_one_text_are_named() raises:
    """Two families of one scrape that both match a Rust text, the same text,
    are a problem naming the second and the first."""
    var source = 'family(out, "js_a", "gauge", "Same.");\nfamily(out, "js_b", "gauge", "Same.");\n'
    var problems = check_help_lines("# HELP js_a Same.\n# HELP js_b Same.\n", rust_help(_none(), _one(source)))
    assert_equal(len(problems), 1, report(problems))
    assert_equal(problems[0].family, "js_b")
    assert_equal(problems[0].kind, String(SHARED_TEXT))
    assert_equal(problems[0].got, "js_a")
    assert_equal(problems[0].want, "Same.")


def test_a_golden_help_line_is_the_text_of_its_family_over_the_sources() raises:
    """A family the golden holds has the golden's text, whatever the sources
    pair it with; another family of the golden is not the first's."""
    var golden = "# HELP js_a From the golden.\n# TYPE js_a gauge\njs_a 1\n# HELP js_nospace\n"
    var source = 'family(out, "js_a", "gauge", "From the source.");\n'
    var rust = rust_help(_one(golden), _one(source))
    assert_equal(len(check_help_lines("# HELP js_a From the golden.\n", rust)), 0)
    var problems = check_help_lines("# HELP js_a From the source.\n", rust)
    assert_equal(len(problems), 1)
    assert_equal(problems[0].want, "From the golden.")


def test_a_family_of_two_texts_accepts_either_and_repeats_are_one() raises:
    """Two different texts for one name are both the family's Rust text; the
    same text twice is held once."""
    var source = 'family(out, "js_a", "gauge", "One.");\nfamily(out, "js_a", "gauge", "Two.");\nfamily(out, "js_a", "gauge", "One.");\n'
    var rust = rust_help(_none(), _one(source))
    assert_equal(len(check_help_lines("# HELP js_a One.\n", rust)), 0)
    assert_equal(len(check_help_lines("# HELP js_a Two.\n", rust)), 0)
    assert_equal(_want_text(source, "js_a"), "One. | Two.")


def test_a_literal_is_paired_with_the_help_of_the_call_that_names_it() raises:
    """The forms of a family's name: the family call with a literal help, the
    family call after a kind, a name bound to a constant or a let, and the
    tuple forms."""
    assert_equal(_want_text('family(out, "js_a", "gauge", "Lit.");', "js_a"), "Lit.")
    assert_equal(_want_text('counter(out, "js_a", "Counted.", 1);', "js_a"), "Counted.")
    assert_equal(_want_text('const NAME: &str = "js_a";\nhistogram(out, NAME, "Hist.", 1);', "js_a"), "Hist.")
    assert_equal(_want_text('let name = "js_a";\nfamily(out, name, "counter", "Bound.");', "js_a"), "Bound.")
    assert_equal(_want_text('("js_a", "gauge", "Kind tuple.")', "js_a"), "Kind tuple.")
    assert_equal(_want_text('("js_a", "Plain tuple.")', "js_a"), "Plain tuple.")
    assert_equal(_want_text('let h = "By ident.";\n("js_a", "gauge", h)', "js_a"), "By ident.")
    assert_equal(_want_text('let help = "Ident.";\nfamily(out, "js_a", "gauge", help);', "js_a"), "Ident.")
    assert_equal(_want_text('let help = "Ident.";\n("js_a", help)', "js_a"), "Ident.")


def test_an_identifier_help_is_its_latest_binding_before_the_call() raises:
    """An identifier help is the latest string binding before the call; a
    binding of anything else, or none, gives no text."""
    var source = 'let help = "First.";\nlet help = "Second.";\nfamily(out, "js_a", "gauge", help);\n'
    assert_equal(_want_text(source, "js_a"), "Second.")
    var other = 'let help = format!("x");\nfamily(out, "js_a", "gauge", help);\n'
    var problems = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one(other)))
    assert_equal(problems[0].kind, String(NO_RUST_TEXT))
    var unbound = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('family(out, "js_a", "gauge", missing);')))
    assert_equal(unbound[0].kind, String(NO_RUST_TEXT))
    var number = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('family(out, "js_a", "gauge", 7);')))
    assert_equal(number[0].kind, String(NO_RUST_TEXT))
    var kind_then_number = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('("js_a", "gauge", (1))')))
    assert_equal(kind_then_number[0].kind, String(NO_RUST_TEXT))


def test_a_name_bound_to_a_constant_is_paired_with_the_call_that_uses_it() raises:
    """A bound name skips a call of another name and a call that is not a
    family call, and is given no text once its identifier is bound again or no
    call uses it."""
    var skip = 'const A: &str = "js_a";\ncounter(out, OTHER, "Not a.", 1);\nnote(A);\ncounter(out, A, "Is a.", 1);\n'
    assert_equal(_want_text(skip, "js_a"), "Is a.")
    var rebound = 'const A: &str = "js_a";\nlet A = 3;\ncounter(out, A, "Late.", 1);\n'
    var problems = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one(rebound)))
    assert_equal(problems[0].kind, String(NO_RUST_TEXT))
    var unused = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('const A: &str = "js_a";\n')))
    assert_equal(unused[0].kind, String(NO_RUST_TEXT))
    var equals = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('if x == "js_a" {}')))
    assert_equal(equals[0].kind, String(NO_RUST_TEXT))
    var lone = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('= "js_a"')))
    assert_equal(lone[0].kind, String(NO_RUST_TEXT))
    var alone = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('use("js_a");')))
    assert_equal(alone[0].kind, String(NO_RUST_TEXT))
    var number = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one('("js_a", (1))')))
    assert_equal(number[0].kind, String(NO_RUST_TEXT))


def test_the_escapes_and_continuations_of_a_rust_literal_are_read() raises:
    """A literal's escapes are read (a line feed, a tab, a carriage return, a
    quote, an apostrophe, a backslash; another is kept with its backslash) and
    a backslash at the end of a line joins the next line, its indentation
    skipped."""
    assert_equal(_want_text('family(out, "js_a", "gauge", "a\\nb\\tc\\rd\\"e\\\'f\\\\g\\xh");', "js_a"), "a\nb\tc\rd\"e'f\\g\\xh")
    assert_equal(_want_text('family(out, "js_a", "gauge", "one \\\n      two \\\n\n   three");', "js_a"), "one two three")


def test_comments_characters_and_lifetimes_do_not_hide_a_literal() raises:
    """A comment holds no literal; a quote inside a character literal does not
    open a string; a lifetime's apostrophe and a character of several bytes are
    passed over."""
    var source = (
        '// family(out, "js_c", "gauge", "In a comment.");\n'
        + "fn f<'a>(x: &'a str) { let q = '\"'; let e = '\\''; let u = '" + chr(233) + "'; let v = '" + chr(0x20AC) + "'; let w = '" + chr(0x1F600) + "'; let n = '\\n'; }\n"
        + 'family(out, "js_a", "gauge", "Found."); // trailing "quote\n'
    )
    assert_equal(_want_text(source, "js_a"), "Found.")
    var hidden = check_help_lines("# HELP js_c x\n", rust_help(_none(), _one(source)))
    assert_equal(hidden[0].kind, String(NO_RUST_TEXT))
    var short = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one("let a = '")))
    assert_equal(short[0].kind, String(NO_RUST_TEXT))
    var empty = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one("let a = ''")))
    assert_equal(empty[0].kind, String(NO_RUST_TEXT))
    var dangling = check_help_lines("# HELP js_a x\n", rust_help(_none(), _one("let a = '\\")))
    assert_equal(dangling[0].kind, String(NO_RUST_TEXT))


def test_only_names_of_families_are_paired() raises:
    """A literal that is not a family name (no `js_` prefix, nothing after it,
    or a byte outside a name) is not paired."""
    for name in ["gauge", "js_", "js_Upper", "js-dash", "js_a b"]:
        var source = 'family(out, "' + String(name) + '", "gauge", "Text.");'
        var problems = check_help_lines("# HELP " + String(name) + " x\n", rust_help(_none(), _one(source)))
        assert_equal(problems[0].kind, String(NO_RUST_TEXT), String(name))


def test_a_source_that_never_closes_a_literal_is_a_problem() raises:
    """A Rust source with a string that never ends is a problem of its own in
    the check of any scrape, and the tokens before it still count."""
    var source = 'family(out, "js_a", "gauge", "Before.");\nlet s = "never closed'
    var problems = check_help_lines("# HELP js_a Before.\n", rust_help(_none(), _one(source)))
    assert_equal(len(problems), 1, report(problems))
    assert_equal(problems[0].kind, String(UNREADABLE))
    var backslash_end = check_help_lines("", rust_help(_none(), _one('let s = "abc\\')))
    assert_equal(backslash_end[0].kind, String(UNREADABLE))


def test_the_rust_sources_a_test_stages_are_the_non_test_files_of_the_metrics_directory() raises:
    """The paths a test stages are the thirteen non-test sources, in sorted
    order, under rust/."""
    var paths = rust_source_paths()
    assert_equal(len(paths), 13)
    assert_equal(paths[0], "rust/absent.rs")
    assert_equal(paths[12], "rust/work.rs")
    for i in range(1, len(paths)):
        assert_true(paths[i - 1] < paths[i], paths[i])


def main() raises:
    test_a_text_that_is_another_familys_is_named_with_both_texts()
    test_a_family_with_no_rust_text_is_named()
    test_two_families_with_one_text_are_named()
    test_a_golden_help_line_is_the_text_of_its_family_over_the_sources()
    test_a_family_of_two_texts_accepts_either_and_repeats_are_one()
    test_a_literal_is_paired_with_the_help_of_the_call_that_names_it()
    test_an_identifier_help_is_its_latest_binding_before_the_call()
    test_a_name_bound_to_a_constant_is_paired_with_the_call_that_uses_it()
    test_the_escapes_and_continuations_of_a_rust_literal_are_read()
    test_comments_characters_and_lifetimes_do_not_hide_a_literal()
    test_only_names_of_families_are_paired()
    test_a_source_that_never_closes_a_literal_is_a_problem()
    test_the_rust_sources_a_test_stages_are_the_non_test_files_of_the_metrics_directory()
    print("test_help_check: PASS")
