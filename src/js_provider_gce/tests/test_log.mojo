# =============================================================================
# test_log.mojo: where the provider says what it passes over, and the lines a
# test reads back.
#
# New: the Mojo form of the `tracing` events of crates/js-provider-gce (the
# Rust tests that read warnings read them through a capturing subscriber).
# A line is `<LEVEL> <message>` and then ` <name>=<value>` for each field in
# the order given, as js_jobs' and js_placer's logs write them; a log made by
# `GceLog.capturing()` keeps every line of every level, one made by
# `GceLog.silent()` keeps none; a copy of a log is the same log.
#
# Catches: a silent log that keeps lines, a capturing log that drops a level
# (the dry-run test reads a debug line), fields written out of order or
# without their names, a copy that has a list of its own, and two logs that
# share one.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_provider_gce.log import GceLog, LogField, LogLevel


def _none() -> List[LogField]:
    return List[LogField]()


def _field(name: String, value: String) -> List[LogField]:
    var out = List[LogField]()
    out.append(LogField(name=name, value=value))
    return out^


def test_a_silent_log_keeps_nothing() raises:
    """A silent log keeps no line of any level, whatever is said to it."""
    var log = GceLog.silent()
    log.say(LogLevel.Debug, "a debug line", _none())
    log.say(LogLevel.Info, "an info line", _none())
    log.say(LogLevel.Warn, "a warning", _field("name", "n1"))
    log.say(LogLevel.Error, "an error", _none())
    assert_equal(len(log.lines()), 0)


def test_a_capturing_log_keeps_each_line_as_level_message_and_fields() raises:
    """A capturing log keeps every line of every level, oldest first, written
    `<LEVEL> <message>` and ` <name>=<value>` per field in the order given; a
    line with no field has no trailing space."""
    var log = GceLog.capturing()
    assert_equal(len(log.lines()), 0)
    log.say(LogLevel.Debug, "dry run: an insert would be sent", _field("name", "js-abc-0123"))
    log.say(LogLevel.Info, "an insert is sent", _none())
    var two = List[LogField]()
    two.append(LogField(name="region", value="region-one"))
    two.append(LogField(name="error", value="the call timed out"))
    log.say(LogLevel.Warn, "a quota read failed", two^)
    log.say(LogLevel.Error, "a machine is unaccounted for", _field("count", "2"))
    var lines = log.lines()
    assert_equal(len(lines), 4)
    assert_equal(lines[0], "DEBUG dry run: an insert would be sent name=js-abc-0123")
    assert_equal(lines[1], "INFO an insert is sent")
    assert_equal(lines[2], "WARN a quota read failed region=region-one error=the call timed out")
    assert_equal(lines[3], "ERROR a machine is unaccounted for count=2")
    # Reading the lines does not take them.
    assert_equal(len(log.lines()), 4)
    log.say(LogLevel.Info, "later", _none())
    assert_equal(len(log.lines()), 5)
    assert_equal(log.lines()[4], "INFO later")


def test_the_levels_are_written_in_upper_case() raises:
    """Each level is written as its name in upper case and two levels are
    equal only when they are the same level."""
    assert_equal(LogLevel.Debug.name(), "DEBUG")
    assert_equal(LogLevel.Info.name(), "INFO")
    assert_equal(LogLevel.Warn.name(), "WARN")
    assert_equal(LogLevel.Error.name(), "ERROR")
    assert_equal(String(LogLevel.Warn), "WARN")
    assert_true(LogLevel.Debug == LogLevel.Debug)
    assert_true(LogLevel.Debug != LogLevel.Info)
    assert_true(LogLevel.Warn != LogLevel.Error)


def test_a_copy_of_a_log_is_the_same_log() raises:
    """A copy of a capturing log says into the same list as the log it was
    copied from, in either direction; a log made apart has a list of its
    own."""
    var log = GceLog.capturing()
    var copy = log.copy()
    log.say(LogLevel.Info, "from the original", _none())
    copy.say(LogLevel.Warn, "from the copy", _none())
    var lines = log.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "INFO from the original")
    assert_equal(lines[1], "WARN from the copy")
    assert_equal(len(copy.lines()), 2)
    var apart = GceLog.capturing()
    assert_equal(len(apart.lines()), 0)
    apart.say(LogLevel.Info, "only here", _none())
    assert_equal(len(log.lines()), 2)
    assert_equal(len(apart.lines()), 1)
    var silent = GceLog.silent()
    var silent_copy = silent.copy()
    silent_copy.say(LogLevel.Warn, "dropped", _none())
    assert_equal(len(silent.lines()), 0)


def main() raises:
    test_a_silent_log_keeps_nothing()
    test_a_capturing_log_keeps_each_line_as_level_message_and_fields()
    test_the_levels_are_written_in_upper_case()
    test_a_copy_of_a_log_is_the_same_log()
    print("test_log: PASS")
