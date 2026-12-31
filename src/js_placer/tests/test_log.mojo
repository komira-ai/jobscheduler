# =============================================================================
# test_log.mojo: `PlaceLog`, its levels, its quoting and the lines it keeps.
#
# Covers the level labels, `quoted`, `enabled` and `say` of js_placer/log.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.log import LogField, LogLevel, PlaceLog, quoted


def _eq(got: String, want: String) raises:
    assert_equal(got, want)


def _fields() -> List[LogField]:
    var fields = List[LogField]()
    fields.append(LogField(String("n"), String("3")))
    fields.append(LogField(String("who"), quoted(String("ab"))))
    return fields^


# Asserts that each level writes its label right-aligned to five characters. Catches a label
# that is not padded or that names another level.
def test_each_level_writes_its_label() raises:
    _eq(LogLevel.Debug.label(), "DEBUG")
    _eq(LogLevel.Info.label(), " INFO")
    _eq(LogLevel.Warn.label(), " WARN")


# Asserts that a string is quoted with the escapes of a quote, a backslash, a newline, a carriage
# return, a tab and a zero character, and that plain text passes as it is. Catches a value
# written raw that breaks a line in two or hides a quote.
def test_quoted_escapes_what_rust_debug_escapes() raises:
    _eq(quoted(String("plain")), '"plain"')
    _eq(quoted(String("")), '""')
    var text = String('a"b\\c\nd\re\tf') + chr(0) + "g"
    _eq(quoted(text), '"a\\"b\\\\c\\nd\\re\\tf\\0g"')


# Asserts that a silent log keeps nothing and enables no level. Catches a silent log that
# collects lines.
def test_a_silent_log_keeps_nothing() raises:
    var log = PlaceLog.silent()
    assert_false(log.enabled(LogLevel.Warn))
    log.say(LogLevel.Warn, String("t"), String("lost"), _fields())
    assert_equal(len(log.lines()), 0)
    assert_equal(len(log.taken()), 0)


# Asserts that a capturing log keeps INFO and WARN lines without the target and drops DEBUG:
# the lines read ` INFO message n=3 who="ab"` and ` WARN message`. Catches a debug line kept
# at the info floor and a target written where the log has none.
def test_a_capturing_log_drops_debug_and_writes_no_target() raises:
    var log = PlaceLog.capturing()
    assert_false(log.enabled(LogLevel.Debug))
    assert_true(log.enabled(LogLevel.Info))
    assert_true(log.enabled(LogLevel.Warn))
    log.say(LogLevel.Debug, String("t"), String("quiet"), List[LogField]())
    log.say(LogLevel.Info, String("t"), String("message"), _fields())
    log.say(LogLevel.Warn, String("t"), String("message"), List[LogField]())
    var lines = log.lines()
    assert_equal(len(lines), 2)
    _eq(lines[0], ' INFO message n=3 who="ab"')
    _eq(lines[1], " WARN message")


# Asserts that the capturing logs with targets write `<L> <target>: <message>`, the info one
# dropping DEBUG and the debug one keeping it, and that `taken` hands the lines over once and
# empties the log while `lines` leaves them. Catches a target left out and a `taken` that keeps
# what it handed over.
def test_a_log_with_targets_writes_them_and_taken_empties_it() raises:
    var info = PlaceLog.capturing_targets()
    info.say(LogLevel.Debug, String("sizes"), String("quiet"), List[LogField]())
    info.say(LogLevel.Info, String("sizes"), String("learned"), _fields())
    assert_equal(len(info.lines()), 1)
    var got = info.taken()
    assert_equal(len(got), 1)
    _eq(got[0], ' INFO sizes: learned n=3 who="ab"')
    assert_equal(len(info.taken()), 0)

    var debug = PlaceLog.capturing_debug_targets()
    assert_true(debug.enabled(LogLevel.Debug))
    var copy = debug.copy()
    copy.say(LogLevel.Debug, String("store"), String("wrote"), List[LogField]())
    var seen = debug.taken()
    assert_equal(len(seen), 1)
    _eq(seen[0], "DEBUG store: wrote")


def main() raises:
    test_each_level_writes_its_label()
    test_quoted_escapes_what_rust_debug_escapes()
    test_a_silent_log_keeps_nothing()
    test_a_capturing_log_drops_debug_and_writes_no_target()
    test_a_log_with_targets_writes_them_and_taken_empties_it()
    print("test_log: PASS")
