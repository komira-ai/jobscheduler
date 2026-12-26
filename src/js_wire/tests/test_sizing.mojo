# =============================================================================
# test_sizing.mojo: where a job's booking came from (sizing.mojo): the source
# names, the sizing's wire form, and the class check.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import MAX_HISTORY_KEY_LEN

from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.sizing import BookedFrom, StartSizing


def _read(text: String) raises DecodeError -> BookedFrom:
    return BookedFrom.from_json(parse_document(text))


def _sizing(class_: String) -> StartSizing:
    return StartSizing(Optional[String](class_), BookedFrom.Class, BookedFrom.Cold)


def _sizing_text(s: StartSizing) -> String:
    var buf = List[UInt8]()
    s.write_json(buf)
    return text_of(buf)


def test_a_source_decodes_by_its_logged_name_and_an_unknown_one_as_unknown() raises:
    """Each known name reads as itself and writes back as the same name, an
    unknown name reads as `Unknown`, and `as_str` and `name` agree."""
    var names = ["named", "class", "fallback", "cold", "over-cap"]
    var froms = [BookedFrom.Named, BookedFrom.Class, BookedFrom.Fallback, BookedFrom.Cold, BookedFrom.OverCap]
    for i in range(len(names)):
        var from_ = _read('"' + String(names[i]) + '"')
        assert_true(from_ == froms[i])
        assert_equal(String(from_.as_str()), String(names[i]))
        var buf = List[UInt8]()
        from_.write_json(buf)
        assert_equal(text_of(buf), '"' + String(names[i]) + '"')
    assert_true(_read('"learned-twice"') == BookedFrom.Unknown)
    assert_equal(String(BookedFrom.Unknown.as_str()), "unknown")
    assert_equal(String(BookedFrom.OverCap), "over-cap")
    assert_true(BookedFrom.Named != BookedFrom.Class)
    var refused = False
    try:
        _ = _read("1")
    except e:
        refused = True
    assert_true(refused)


def test_a_class_that_is_no_history_key_is_left_out_and_the_rest_kept() raises:
    """A class with a line break, a tab, a byte above ASCII, empty or over the
    bound is dropped with the sources kept; a build target's full name with
    spaces, slashes and colon, and the longest key, are kept."""
    var long = String("a") * (MAX_HISTORY_KEY_LEN + 1)
    var bad = [String("two\nlines"), String("tab\there"), String("caf\u00e9"), String(""), long]
    for b in bad:
        var got = _sizing(b).checked()
        assert_false(Bool(got.class_))
        assert_true(got.cpu == BookedFrom.Class)
        assert_true(got.memory == BookedFrom.Cold)
        assert_true(got == StartSizing(None, BookedFrom.Class, BookedFrom.Cold))
    var edge = String("a") * MAX_HISTORY_KEY_LEN
    var good = [
        String("root.crates.js-sched.js-sched"),
        String("run-00ff00ff00ff00ff"),
        String("komira//src/json:json mojo_compile build"),
        String("-lead"),
        edge,
    ]
    for g in good:
        assert_true(_sizing(g).checked() == _sizing(g))
    assert_true(StartSizing(None, BookedFrom.Named, BookedFrom.Named).checked() == StartSizing(None, BookedFrom.Named, BookedFrom.Named))


def test_a_sizing_has_the_exact_wire_form() raises:
    """A sizing writes `class` only when present, then `cpu` and `memory` by
    name, and reads back as itself; `class` may be `null`."""
    var s = StartSizing(Optional[String]("run-1"), BookedFrom.OverCap, BookedFrom.Fallback)
    var text = _sizing_text(s)
    assert_equal(text, '{"class":"run-1","cpu":"over-cap","memory":"fallback"}')
    assert_true(StartSizing.from_json(parse_document(text)) == s)
    var bare = StartSizing(None, BookedFrom.Named, BookedFrom.Unknown)
    assert_equal(_sizing_text(bare), '{"cpu":"named","memory":"unknown"}')
    assert_true(StartSizing.from_json(parse_document(_sizing_text(bare))) == bare)
    assert_true(
        StartSizing.from_json(parse_document('{"class":null,"cpu":"named","memory":"unknown","extra":1}')) == bare
    )


def test_a_sizing_without_its_sources_does_not_decode() raises:
    """A sizing that is no object, misses `cpu` or `memory`, or has a class
    that is not text, fails to decode."""
    var refused = 0
    for bad in [
        "[]",
        '{"memory":"cold"}',
        '{"cpu":"cold"}',
        '{"class":1,"cpu":"cold","memory":"cold"}',
    ]:
        try:
            _ = StartSizing.from_json(parse_document(bad))
        except e:
            refused += 1
    assert_equal(refused, 4)


def test_equality_of_sizings_looks_at_every_field() raises:
    """Two sizings are equal only when class, cpu and memory all are."""
    var a = _sizing("x")
    assert_true(a == _sizing("x"))
    assert_true(a != _sizing("y"))
    assert_true(a != StartSizing(None, BookedFrom.Class, BookedFrom.Cold))
    assert_true(StartSizing(None, BookedFrom.Class, BookedFrom.Cold) != a)
    assert_true(a != StartSizing(Optional[String]("x"), BookedFrom.Named, BookedFrom.Cold))
    assert_true(a != StartSizing(Optional[String]("x"), BookedFrom.Class, BookedFrom.Named))


def main() raises:
    test_a_source_decodes_by_its_logged_name_and_an_unknown_one_as_unknown()
    test_a_class_that_is_no_history_key_is_left_out_and_the_rest_kept()
    test_a_sizing_has_the_exact_wire_form()
    test_a_sizing_without_its_sources_does_not_decode()
    test_equality_of_sizings_looks_at_every_field()
    print("test_sizing: PASS")
