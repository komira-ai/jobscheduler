# =============================================================================
# test_sink.mojo: the alert, the sink error and the recording sink.
#
# The port of the inline test of crates/js-alert/src/sink.rs
# (`the_fake_keeps_alerts_in_order_and_refuses_on_demand`), with the cases of
# the Mojo form added: a copy of the fake shares what it keeps, an error reads
# as its words, and a generic caller can hold any `AlertSink`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import Alert, AlertSink, FakeSink, SinkError


def _alert(key: String) -> Alert:
    return Alert(key, "text of " + key)


def test_the_fake_keeps_alerts_in_order_and_refuses_on_demand() raises:
    """The fake keeps what it is given in order, refuses exactly as many sends as
    it was told to and then takes them again, and a refusal reads as its words."""
    var sink = FakeSink()
    sink.send(_alert("a"))
    sink.refuse_next(1)
    var refused = False
    try:
        sink.send(_alert("b"))
    except e:
        refused = True
        assert_equal(String(e), "the fake sink was told to refuse")
        assert_equal(e.message, "the fake sink was told to refuse")
    assert_true(refused)
    sink.send(_alert("b"))
    var keys = sink.keys()
    assert_equal(len(keys), 2)
    assert_equal(keys[0], "a")
    assert_equal(keys[1], "b")
    assert_equal(sink.sent()[1].text, "text of b")


def test_a_refusal_count_counts_down_to_zero() raises:
    """`refuse_next(3)` refuses three sends and takes the fourth; a refused alert
    is not kept."""
    var sink = FakeSink()
    sink.refuse_next(3)
    var refusals = 0
    for _ in range(3):
        try:
            sink.send(_alert("x"))
        except _:
            refusals += 1
    assert_equal(refusals, 3)
    assert_equal(len(sink.sent()), 0)
    sink.send(_alert("x"))
    assert_equal(len(sink.sent()), 1)


def test_a_copy_of_the_fake_shares_what_it_keeps() raises:
    """The handle a test keeps and the one it hands over see the same alerts and
    the same refusals."""
    var kept = FakeSink()
    var handed = kept.copy()
    handed.send(_alert("a"))
    assert_equal(len(kept.sent()), 1)
    kept.refuse_next(1)
    var refused = False
    try:
        handed.send(_alert("b"))
    except _:
        refused = True
    assert_true(refused)


def test_an_alert_and_an_error_compare_by_value() raises:
    """Two alerts with the same key and text are equal; two errors with the same
    words are equal; the words of an error are what it writes."""
    assert_true(_alert("a") == _alert("a"))
    assert_false(_alert("a") == _alert("b"))
    assert_false(_alert("a") == Alert("a", "other"))
    assert_true(SinkError("x") == SinkError("x"))
    assert_false(SinkError("x") == SinkError("y"))
    assert_equal(String(SinkError("the webhook answered 500")), "the webhook answered 500")


def _send_through[K: AlertSink](mut sink: K, key: String) raises SinkError:
    sink.send(_alert(key))


def test_a_generic_caller_holds_any_sink() raises:
    """A function generic over `AlertSink` sends through the fake."""
    var sink = FakeSink()
    _send_through(sink, "k")
    assert_equal(sink.keys()[0], "k")


def main() raises:
    test_the_fake_keeps_alerts_in_order_and_refuses_on_demand()
    test_a_refusal_count_counts_down_to_zero()
    test_a_copy_of_the_fake_shares_what_it_keeps()
    test_an_alert_and_an_error_compare_by_value()
    test_a_generic_caller_holds_any_sink()
    print("test_sink: PASS")
