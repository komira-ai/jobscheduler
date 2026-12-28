# =============================================================================
# test_said.mojo: the dedupe, with time as an input.
#
# The port of the five inline tests of crates/js-alert/src/said.rs:
# `each_key_is_said_once_and_again_after_it_clears_and_returns`,
# `a_holding_alert_repeats_at_exactly_repeat_after`,
# `a_refused_alert_waits_longer_each_time_up_to_a_cap`,
# `a_refused_alert_is_delivered_even_if_it_has_cleared` and
# `an_answer_for_an_unknown_alert_is_ignored`, every assertion kept. Time is a
# `UInt64` of nanoseconds. Rust's `pass` is `consider` here (`pass` is a
# keyword of Mojo).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_alert import Alert, RETRY_BASE_NS, RETRY_CAP_NS, Said
from js_types import TextMap

comptime _SEC: UInt64 = 1_000_000_000
comptime _HOUR: UInt64 = 3600 * _SEC


def _secs(n: Int) -> UInt64:
    return UInt64(n) * _SEC


def _holding(keys: List[String]) -> TextMap:
    var found = TextMap()
    for key in keys:
        _ = found.insert(key, "about " + key)
    return found^


def _keys(sent: List[Alert]) -> List[String]:
    var out = List[String]()
    for alert in sent:
        out.append(alert.key)
    return out^


def _assert_keys(sent: List[Alert], *expected: String) raises:
    var got = _keys(sent)
    assert_equal(len(got), len(expected))
    for i in range(len(expected)):
        assert_equal(got[i], expected[i])


def test_the_retry_wait_constants() raises:
    """The first wait after a refusal is 5 s and the longest 600 s."""
    assert_equal(RETRY_BASE_NS, 5 * _SEC)
    assert_equal(RETRY_CAP_NS, 600 * _SEC)


def test_each_key_is_said_once_and_again_after_it_clears_and_returns() raises:
    """An alert that holds is returned once however many passes follow, a second
    alert when it appears and not before, and one that clears and returns after
    delivery is returned again."""
    var said = Said(_HOUR)
    var first = said.consider(_secs(0), _holding(["a"]))
    _assert_keys(first, "a")
    assert_equal(first[0].text, "about a")
    said.delivered("a", _secs(0))
    assert_true(len(said.consider(_secs(1), _holding(["a"]))) == 0)
    var second = said.consider(_secs(2), _holding(["a", "b"]))
    _assert_keys(second, "b")
    said.delivered("b", _secs(2))
    assert_true(len(said.consider(_secs(3), _holding(["b"]))) == 0)
    var again = said.consider(_secs(4), _holding(["a", "b"]))
    _assert_keys(again, "a")


def test_a_holding_alert_repeats_at_exactly_repeat_after() raises:
    """A holding alert is said again at exactly `repeat_after` after its
    delivery and not a second before, and each repeat starts the next period."""
    var said = Said(_HOUR)
    _ = said.consider(_secs(10), _holding(["a"]))
    said.delivered("a", _secs(10))
    assert_true(len(said.consider(_secs(10) + _HOUR - _secs(1), _holding(["a"]))) == 0)
    var due = said.consider(_secs(10) + _HOUR, _holding(["a"]))
    _assert_keys(due, "a")
    # In flight: not sent twice while the answer is awaited.
    assert_true(len(said.consider(_secs(10) + _HOUR + _secs(1), _holding(["a"]))) == 0)
    said.delivered("a", _secs(10) + _HOUR + _secs(1))
    assert_true(len(said.consider(_secs(10) + _HOUR + _HOUR, _holding(["a"]))) == 0)
    var next = said.consider(_secs(11) + _HOUR + _HOUR, _holding(["a"]))
    _assert_keys(next, "a")


def test_a_refused_alert_waits_longer_each_time_up_to_a_cap() raises:
    """A refusal is retried after a wait that doubles (5 s, 10 s, 20 s) and is
    capped, and a delivery resets it."""
    var said = Said(_HOUR)
    var now = _secs(0)
    _assert_keys(said.consider(now, _holding(["a"])), "a")
    var waits: List[Int] = [5, 10, 20]
    for wait in waits:
        said.refused("a", now)
        assert_true(len(said.consider(now + _secs(wait - 1), _holding(["a"]))) == 0)
        now += _secs(wait)
        _assert_keys(said.consider(now, _holding(["a"])), "a")
    for _ in range(20):
        said.refused("a", now)
    assert_true(len(said.consider(now + RETRY_CAP_NS - _secs(1), _holding(["a"]))) == 0)
    now += RETRY_CAP_NS
    _assert_keys(said.consider(now, _holding(["a"])), "a")
    said.delivered("a", now)
    _ = said.consider(now, _holding([]))
    _assert_keys(said.consider(now, _holding(["a"])), "a")
    said.refused("a", now)
    assert_true(len(said.consider(now + _secs(4), _holding(["a"]))) == 0)
    _assert_keys(said.consider(now + _secs(5), _holding(["a"])), "a")


def test_a_refused_alert_is_delivered_even_if_it_has_cleared() raises:
    """An alert refused and then cleared before the next pass is still delivered,
    once, and forgotten after; one refused and cleared that returns before its
    retry is one pending alert, not two."""
    var said = Said(_HOUR)
    _ = said.consider(_secs(0), _holding(["a"]))
    said.refused("a", _secs(0))
    assert_true(len(said.consider(_secs(1), _holding([]))) == 0)
    var retry = said.consider(_secs(5), _holding([]))
    _assert_keys(retry, "a")
    assert_equal(retry[0].text, "about a")
    said.delivered("a", _secs(5))
    assert_true(len(said.consider(_secs(6), _holding([]))) == 0)
    # Forgotten: it holds again, so it is said again at once.
    _assert_keys(said.consider(_secs(7), _holding(["a"])), "a")

    var other = Said(_HOUR)
    _ = other.consider(_secs(0), _holding(["b"]))
    other.refused("b", _secs(0))
    _ = other.consider(_secs(1), _holding([]))
    assert_true(len(other.consider(_secs(2), _holding(["b"]))) == 0)
    _assert_keys(other.consider(_secs(5), _holding(["b"])), "b")


def test_an_answer_for_an_unknown_alert_is_ignored() raises:
    """An answer for an alert nobody tracks changes nothing."""
    var said = Said(_HOUR)
    said.delivered("x", _secs(0))
    said.refused("x", _secs(0))
    assert_true(len(said.consider(_secs(1), _holding([]))) == 0)


def test_the_text_of_a_holding_alert_follows_the_latest_pass() raises:
    """An alert due later is sent with the words of the pass that sent it, not the
    words it was first seen with."""
    var said = Said(_HOUR)
    var first = TextMap()
    _ = first.insert("a", "old words")
    _ = said.consider(_secs(0), first)
    said.refused("a", _secs(0))
    var later = TextMap()
    _ = later.insert("a", "new words")
    var due = said.consider(_secs(5), later)
    assert_equal(due[0].text, "new words")


def test_alerts_due_in_one_pass_come_in_key_order() raises:
    """Several alerts that are due at one pass are returned in ascending key
    order, whatever order they were inserted in."""
    var said = Said(_HOUR)
    var found = TextMap()
    _ = found.insert("c", "x")
    _ = found.insert("a", "x")
    _ = found.insert("b", "x")
    _assert_keys(said.consider(_secs(0), found), "a", "b", "c")


def main() raises:
    test_the_retry_wait_constants()
    test_each_key_is_said_once_and_again_after_it_clears_and_returns()
    test_a_holding_alert_repeats_at_exactly_repeat_after()
    test_a_refused_alert_waits_longer_each_time_up_to_a_cap()
    test_a_refused_alert_is_delivered_even_if_it_has_cleared()
    test_an_answer_for_an_unknown_alert_is_ignored()
    test_the_text_of_a_holding_alert_follows_the_latest_pass()
    test_alerts_due_in_one_pass_come_in_key_order()
    print("test_said: PASS")
