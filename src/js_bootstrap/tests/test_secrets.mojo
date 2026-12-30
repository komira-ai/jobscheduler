# =============================================================================
# test_secrets.mojo: the secrets set holds several slots in slot order, however
# they were given.
#
# Added beside the Rust tests (which hold one slot): the secrets of two slots
# given in reverse order print in slot order, and both fill their files; of
# two slots each filled twice, the one filled again first is named; lists of
# slots and secrets of unequal length are refused, naming both lengths (the
# Rust set is built from pairs, so it has no such case).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bootstrap import BootSecrets, RenderError, render_filled
from js_elastic import (
    AcquireId,
    Artifact,
    BootPlan,
    BootStep,
    HostName,
    SchedulerId,
    Secret,
    SlotName,
)


def _plan() raises -> BootPlan:
    """A plan whose network steps write the secrets of the slots `a` and `b`."""
    var digest = List[UInt8]()
    for _ in range(32):
        digest.append(0xAB)
    var plan = BootPlan(
        agent=Artifact(url="https://sched.example.org:7301/agent", sha256=digest^),
        scheduler_url="https://sched.example.org:7301",
        pool="gpu",
        host=HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1")),
        host_prep=List[BootStep](),
        network=List[BootStep](),
    )
    plan.network.append(BootStep.SecretFile("/etc/a.key", SlotName(value="a")))
    plan.network.append(BootStep.SecretFile("/etc/b.key", SlotName(value="b")))
    return plan^


def _two() raises -> BootSecrets:
    """The secrets of `b` and `a`, given in that order."""
    var slots = List[SlotName]()
    var secrets = List[Secret]()
    slots.append(SlotName(value="b"))
    slots.append(SlotName(value="a"))
    secrets.append(Secret("second"))
    secrets.append(Secret("first"))
    return BootSecrets.new(slots^, secrets^)


def test_secrets_print_in_slot_order_whatever_the_order_given() raises:
    """Asserts that the text form of two slots given as `b`, `a` lists `a` first
    and shows `***` for each secret. Catches a set that keeps the order given or
    shows a secret."""
    assert_equal(
        String(_two()),
        'BootSecrets { slots: {SlotName("a"): ***, SlotName("b"): ***} }',
    )


def test_each_secret_fills_its_own_slot() raises:
    """Asserts that, with the secrets of `b` and `a` given in reverse order, the
    file of `a` gets the secret of `a` and the file of `b` that of `b`. Catches
    a set that pairs a secret with the wrong slot when it sorts them."""
    var text = render_filled(_plan(), _two())
    assert_true("printf '%s' 'first' > /etc/a.key\n" in text, text)
    assert_true("printf '%s' 'second' > /etc/b.key\n" in text, text)


def test_the_first_slot_filled_again_is_the_one_named() raises:
    """Asserts that the slots `a`, `b`, `a`, `b` are refused as
    `DuplicateSlot("a")`, the first slot that is filled again in the order
    given, as Rust's walk of the pairs names it. Catches a set that reads the
    pairs from the end and names `b`."""
    var slots = List[SlotName]()
    var secrets = List[Secret]()
    for name in ["a", "b", "a", "b"]:
        slots.append(SlotName(value=String(name)))
        secrets.append(Secret("s"))
    var twice = RenderError.EmptyRun()
    var refused = False
    try:
        _ = BootSecrets.new(slots^, secrets^)
    except e:
        twice = e
        refused = True
    assert_true(refused, "two secrets for one slot were accepted")
    assert_equal(String(twice), "the slot a is filled twice")


def _unequal(slots_n: Int, secrets_n: Int) raises -> String:
    """The refusal of `slots_n` slots (`s0`, `s1`, ...) and `secrets_n`
    secrets, as text."""
    var slots = List[SlotName]()
    var secrets = List[Secret]()
    for i in range(slots_n):
        slots.append(SlotName(value="s" + String(i)))
    for _ in range(secrets_n):
        secrets.append(Secret("s"))
    var text = String("")
    var refused = False
    try:
        _ = BootSecrets.new(slots^, secrets^)
    except e:
        text = String(e)
        refused = True
    assert_true(
        refused,
        String(slots_n) + " slots and " + String(secrets_n) + " secrets were accepted",
    )
    return text


def test_lists_of_unequal_length_are_refused_naming_both_lengths() raises:
    """Asserts that two slots with one secret, one slot with two secrets, and
    no slot with one secret are each refused with a message naming the slots'
    length and then the secrets'. Catches a set that drops the extra entries
    of the longer list, and one that names the lengths the wrong way round."""
    assert_equal(
        _unequal(2, 1), "the slots and the secrets must be lists of one length, not 2 and 1"
    )
    assert_equal(
        _unequal(1, 2), "the slots and the secrets must be lists of one length, not 1 and 2"
    )
    assert_equal(
        _unequal(0, 1), "the slots and the secrets must be lists of one length, not 0 and 1"
    )


def main() raises:
    test_secrets_print_in_slot_order_whatever_the_order_given()
    test_each_secret_fills_its_own_slot()
    test_the_first_slot_filled_again_is_the_one_named()
    test_lists_of_unequal_length_are_refused_naming_both_lengths()
