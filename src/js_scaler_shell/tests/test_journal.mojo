# =============================================================================
# test_journal.mojo: the one handle the shell writes its log lines through.
#
# New tests (the Rust shell logs with `tracing`, and its tests read the log
# through a captured writer: crates/js-lease-server/tests/scaler/fakes.rs
# `Capture` and `logged()`). Mojo's `log` has one global engine, so the shell
# takes its lines through a `Journal`, which a test can read word for word.
#
# Catches: a line that loses its level, a copy of a journal that records
# somewhere else (the tick's copy would hide its lines from the test), a
# `contains` that matches nothing or everything, and a production journal that
# keeps lines in memory for ever.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler_shell.journal import Journal


def test_a_recording_journal_keeps_each_line_with_its_level() raises:
    """(new) A recording journal keeps each line in order, spelled with its
    level and the text word for word."""
    var journal = Journal.recording()
    assert_equal(len(journal.lines()), 0)
    journal.warn("the records could not be saved")
    journal.info("launched js-one")
    journal.debug("retry remove the host of a machine js-two")
    var lines = journal.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], "WARN the records could not be saved")
    assert_equal(lines[1], "INFO launched js-one")
    assert_equal(lines[2], "DEBUG retry remove the host of a machine js-two")


def test_a_copy_of_a_recording_journal_shares_the_lines() raises:
    """(new) A copy of a journal is the same journal: a line written through the
    copy is read through the original, and the other way."""
    var journal = Journal.recording()
    var copy = journal.copy()
    copy.warn("from the copy")
    journal.info("from the original")
    var lines = journal.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "WARN from the copy")
    assert_equal(lines[1], "INFO from the original")
    assert_equal(len(copy.lines()), 2)
    var apart = Journal.recording()
    assert_equal(len(apart.lines()), 0)


def test_contains_finds_a_part_of_a_line() raises:
    """(new) `contains` is true for a part of any line and false for text no line
    holds, an empty journal included."""
    var journal = Journal.recording()
    assert_false(journal.contains("silent"))
    journal.warn("host js-stuck has been silent")
    journal.info("another line")
    assert_true(journal.contains("js-stuck has been silent"))
    assert_true(journal.contains("WARN host"))
    assert_true(journal.contains("another"))
    assert_false(journal.contains("js-stuck has been silent and"))
    assert_false(journal.contains("DEBUG"))


def test_a_log_journal_keeps_nothing() raises:
    """(new) The journal of production writes through the log and keeps no line
    in memory: it lists none and contains nothing, whatever was written."""
    var journal = Journal.to_log()
    journal.warn("a line for the log")
    journal.info("another")
    journal.debug("and a third")
    assert_equal(len(journal.lines()), 0)
    assert_false(journal.contains("a line"))


def main() raises:
    test_a_recording_journal_keeps_each_line_with_its_level()
    print("test_a_recording_journal_keeps_each_line_with_its_level: PASS")
    test_a_copy_of_a_recording_journal_shares_the_lines()
    print("test_a_copy_of_a_recording_journal_shares_the_lines: PASS")
    test_contains_finds_a_part_of_a_line()
    print("test_contains_finds_a_part_of_a_line: PASS")
    test_a_log_journal_keeps_nothing()
    print("test_a_log_journal_keeps_nothing: PASS")
