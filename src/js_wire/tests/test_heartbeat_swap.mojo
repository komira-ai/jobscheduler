# =============================================================================
# test_heartbeat_swap.mojo: the swap facts a heartbeat carries after the hello
# (`swap_bytes`, `zswap`) and the claim a server writes them over
# (`swap_claim`). The port of the heartbeat half of
# crates/js-agent-wire/tests/host_swap.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Resources, Shape, TextMap
from js_wire import Heartbeat, Phase, Rule, swap_claim
from js_wire.limits import MAX_MEMORY_BYTES
from js_wire.refusal import INVALID_HEARTBEAT


def _beat() -> Heartbeat:
    return Heartbeat("mac-01", 3, "s3cret-0", Phase.Draining)


def _claim(caps: List[String]) raises -> Shape:
    """A claim of 8 cores and 16 GiB with the capabilities `caps`, given as
    key, value, key, value."""
    var map = TextMap()
    var i = 0
    while i < len(caps):
        _ = map.insert(caps[i], caps[i + 1])
        i += 2
    return Shape(Resources.new(8_000, UInt64(16) << 30, 0, None), map^)


def test_a_heartbeat_swap_facts_are_additive() raises:
    """Unset, the two facts are not in the body; a body from before them
    decodes with them unset; set values survive a round trip under their
    names, zswap `false` written as `false`. Catches a field always written,
    one required of an older agent, and a `false` read as unset."""
    var body = _beat().encode()
    assert_false("swap_bytes" in body)
    assert_false("zswap" in body)
    var old = Heartbeat.decode(body)
    assert_false(Bool(old.swap_bytes))
    assert_false(Bool(old.zswap))
    var text = String(body[byte = 0 : body.byte_length() - 1]) + ',"swap_bytes":68719476736,"zswap":false}'
    var new = Heartbeat.decode(text)
    assert_equal(new.swap_bytes.value(), UInt64(64) << 30)
    assert_false(new.zswap.value())
    assert_equal(new.encode(), text)
    new.zswap = True
    assert_true('"zswap":true}' in new.encode())


def test_a_heartbeat_swap_size_is_bounded_like_the_hello() raises:
    """0 (no swap), 1 and the memory maximum pass; one more is refused as out
    of range under `swap_bytes` with `invalid-heartbeat`, as a hello's swap
    size is. Catches a beat that can say a swap a hello may not."""
    for ok in [UInt64(0), UInt64(1), MAX_MEMORY_BYTES]:
        var beat = _beat()
        beat.swap_bytes = ok
        beat.validate()
    var beat = _beat()
    beat.swap_bytes = MAX_MEMORY_BYTES + 1
    var field = String()
    var refused = False
    try:
        beat.validate()
    except e:
        refused = True
        field = String(e.field)
        assert_true(e.rule == Rule.OutOfRange)
        assert_equal(String(e.code), String(INVALID_HEARTBEAT))
    assert_true(refused)
    assert_equal(field, "swap_bytes")


def test_a_claim_takes_the_swap_facts_a_beat_changes_and_keeps_the_rest() raises:
    """None reported, or only what the claim already says, changes nothing; a
    new size is written as decimal bytes over the old one or where there was
    none; zswap `true` is written as `true` and `false` takes the key away;
    the resources and every other capability are kept. Catches a claim
    rewritten by a beat that changed nothing, a `false` written as a value,
    and a rewrite that drops the claim's other facts."""
    var before = _claim(["arch", "x86_64", "swap-bytes", "8589934592"])
    var on = _claim(["arch", "x86_64", "swap-bytes", "8589934592", "zswap", "true"])
    var none = _claim(["arch", "x86_64"])
    assert_false(Bool(swap_claim(before, None, None)))
    assert_false(Bool(swap_claim(before, UInt64(8) << 30, None)))
    assert_false(Bool(swap_claim(before, None, False)))
    assert_false(Bool(swap_claim(on, UInt64(8) << 30, True)))
    assert_false(Bool(swap_claim(none, None, False)))
    var big = swap_claim(before, UInt64(64) << 30, True).value().copy()
    assert_true(big == _claim(["arch", "x86_64", "swap-bytes", "68719476736", "zswap", "true"]))
    var off = swap_claim(on, None, False).value().copy()
    assert_true(off == before)
    var sized = swap_claim(none, UInt64(0), None).value().copy()
    assert_true(sized == _claim(["arch", "x86_64", "swap-bytes", "0"]))


def test_the_debug_text_names_the_swap_facts() raises:
    """The heartbeat's debug text names the swap facts it carries and still
    hides the session secret. Catches the fields left out of the written
    debug text."""
    var beat = _beat()
    beat.swap_bytes = UInt64(64) << 30
    beat.zswap = True
    var text = String(beat)
    assert_true("swap_bytes: Some(68719476736), zswap: Some(true)" in text, text)
    assert_false("s3cret-0" in text, text)


def main() raises:
    test_a_heartbeat_swap_facts_are_additive()
    test_a_heartbeat_swap_size_is_bounded_like_the_hello()
    test_a_claim_takes_the_swap_facts_a_beat_changes_and_keeps_the_rest()
    test_the_debug_text_names_the_swap_facts()
    print("test_heartbeat_swap: PASS")
