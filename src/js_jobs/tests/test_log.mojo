# =============================================================================
# test_log.mojo: `LogSink` of js_jobs/_log.mojo: the lines a capturing sink
# keeps and the text the Rust tests read as `said`.
#
# The Rust tests of store/tests.rs and store/ending.rs read tracing's output
# through a `Lines` writer and check it with `contains`; these tests check the
# same reads on the sink. Differences from the Rust code: a line has no
# timestamp or module path.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs._log import LogField, LogLevel, LogSink, render_line


def test_a_capturing_sink_keeps_its_lines_in_order() raises:
    """Lines said to a capturing sink come back oldest first, each as its level
    and its text.

    Catches a sink that drops a line or reorders them.
    """
    var sink = LogSink.capturing()
    assert_true(sink.is_capturing())
    sink.say(LogLevel.Warn, "first key=job/later")
    sink.say(LogLevel.Info, "second again=3")
    var lines = sink.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "WARN first key=job/later")
    assert_equal(lines[1], "INFO second again=3")


def test_a_plain_sink_keeps_nothing() raises:
    """A sink made by `LogSink()` captures no line.

    Catches a production sink that grows a list of every line it says.
    """
    var sink = LogSink()
    assert_false(sink.is_capturing())
    sink.say(LogLevel.Info, "said to stderr only")
    assert_equal(len(sink.lines()), 0)
    assert_equal(sink.text(), "")


def test_say_fields_writes_the_message_then_each_field() raises:
    """A message with fields reads `message name=value ...` in the order of the
    fields, as the Rust tests find `key=job/later` and `collected=1`.

    Catches fields written before the message, out of order or without `=`.
    """
    var sink = LogSink.capturing()
    var fields = List[LogField]()
    fields.append(LogField("collected", "1"))
    sink.say_fields(LogLevel.Info, "freed allocations past their retention deleted", fields)
    var key = List[LogField]()
    key.append(LogField("key", "job/later"))
    key.append(LogField("error", "bad"))
    sink.say_fields(LogLevel.Warn, "a job row a later build wrote is left out of the list", key)
    sink.say_fields(LogLevel.Info, "bare", List[LogField]())
    var said = sink.text()
    assert_equal(
        said,
        "INFO freed allocations past their retention deleted collected=1\n"
        "WARN a job row a later build wrote is left out of the list key=job/later error=bad\n"
        "INFO bare\n",
    )
    assert_true("collected=1" in said)
    assert_true("key=job/later" in said)


def test_a_copy_of_a_sink_shares_its_lines() raises:
    """A copy of a capturing sink says into the same list, so the store's copy
    and the test's copy read alike.

    Catches a copy that keeps a list of its own.
    """
    var sink = LogSink.capturing()
    var copy = sink.copy()
    copy.say(LogLevel.Warn, "from the copy")
    assert_equal(len(sink.lines()), 1)
    assert_equal(sink.lines()[0], "WARN from the copy")
    assert_true(copy.is_capturing())


def test_render_line_and_level_names() raises:
    """`render_line` writes the level, the message and the fields; the levels
    are named as tracing names them.

    Catches a level named in lower case or a field written without a space.
    """
    var fields = List[LogField]()
    fields.append(LogField("again", "3"))
    assert_equal(render_line(LogLevel.Info, "m", fields), "INFO m again=3")
    assert_equal(render_line(LogLevel.Warn, "m", List[LogField]()), "WARN m")
    assert_equal(String(LogLevel.Warn), "WARN")
    assert_true(LogLevel.Warn == LogLevel.Warn)
    assert_true(LogLevel.Warn != LogLevel.Info)


def main() raises:
    test_a_capturing_sink_keeps_its_lines_in_order()
    test_a_plain_sink_keeps_nothing()
    test_say_fields_writes_the_message_then_each_field()
    test_a_copy_of_a_sink_shares_its_lines()
    test_render_line_and_level_names()
    print("test_log: PASS")
