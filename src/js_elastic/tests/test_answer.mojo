# =============================================================================
# test_answer.mojo: what a provider answers (`HostStatus`, `Held`, `Claim`,
# `RefusalCode`, `Reason`, `Refusal`, `Extra`, `Acquired`, `Released`,
# `Observed`).
#
# The port of the tests of crates/js-elastic/src/answer.rs, with the text of
# every variant, every predicate and every equality branch.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    Acquired,
    Claim,
    Extra,
    Held,
    HostRef,
    HostStatus,
    Observed,
    Reason,
    Refusal,
    RefusalCode,
    Released,
)


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _held(status: HostStatus) -> Held:
    return Held(
        id=HostRef("i-1"),
        acquire="a",
        name=Optional[String]("n"),
        offer="o",
        zone=Optional[String]("z"),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](5),
    )


def _bare_held() -> Held:
    return Held(
        id=HostRef("i-1"),
        acquire="a",
        name=Optional[String](),
        offer="o",
        zone=Optional[String](),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )


def test_every_documented_status_has_a_variant_and_any_other_is_unknown() raises:
    """Every documented status word parses to its variant and any other text
    is an unknown status cut to printable ASCII and to 40 characters; catches
    a missing word or an unfiltered unknown."""
    var words: List[String] = [
        "booting",
        "active",
        "unhealthy",
        "terminated",
        "terminating",
        "preempted",
    ]
    var statuses: List[HostStatus] = [
        HostStatus.Booting(),
        HostStatus.Active(),
        HostStatus.Unhealthy(),
        HostStatus.Terminated(),
        HostStatus.Terminating(),
        HostStatus.Preempted(),
    ]
    for i in range(len(words)):
        assert_true(HostStatus.parse(words[i]) == statuses[i], words[i])
        assert_false(HostStatus.parse(words[i]).is_unknown(), words[i])
    assert_true(HostStatus.parse("Active") == HostStatus.Unknown("Active"))
    var noisy = "a b" + chr(7) + "c"
    assert_true(HostStatus.parse(noisy) == HostStatus.Unknown("abc"))
    assert_true(
        HostStatus.parse(_rep("s", 100)) == HostStatus.Unknown(_rep("s", 40))
    )


def test_the_unknown_status_keeps_graphic_ascii_and_the_first_40() raises:
    """The unknown status drops spaces, controls and non-ASCII characters
    before it counts to 40, and an empty text is an empty unknown; catches a
    cut that counts what it drops."""
    assert_equal(HostStatus.parse("a é b").unknown_text(), "ab")
    assert_equal(HostStatus.parse("").unknown_text(), "")
    assert_true(HostStatus.parse("").is_unknown())
    assert_equal(HostStatus.parse(_rep("s ", 100)).unknown_text(), _rep("s", 40))
    assert_equal(HostStatus.parse(_rep("s", 40)).unknown_text(), _rep("s", 40))
    assert_equal(HostStatus.parse(_rep("s", 41)).unknown_text(), _rep("s", 40))
    assert_equal(HostStatus.parse("~!").unknown_text(), "~!")
    assert_equal(HostStatus.Active().unknown_text(), "")
    assert_equal(HostStatus.Unknown("x").unknown_text(), "x")


def test_every_status_is_written_as_its_variant() raises:
    """Each status writes Rust's `Debug` of its variant; catches a variant
    written as another."""
    assert_equal(String(HostStatus.Booting()), "Booting")
    assert_equal(String(HostStatus.Active()), "Active")
    assert_equal(String(HostStatus.Unhealthy()), "Unhealthy")
    assert_equal(String(HostStatus.Terminated()), "Terminated")
    assert_equal(String(HostStatus.Terminating()), "Terminating")
    assert_equal(String(HostStatus.Preempted()), "Preempted")
    assert_equal(String(HostStatus.Unknown("x")), 'Unknown("x")')


def test_statuses_compare_by_variant_and_unknown_text() raises:
    """Two statuses are equal when their variants are, and two unknown ones
    when their text is; catches an unknown that compares only its tag."""
    assert_true(HostStatus.Active() == HostStatus.Active())
    assert_true(HostStatus.Active() != HostStatus.Booting())
    assert_true(HostStatus.Unknown("a") == HostStatus.Unknown("a"))
    assert_true(HostStatus.Unknown("a") != HostStatus.Unknown("b"))
    assert_true(HostStatus.Unknown("a") != HostStatus.Active())
    assert_false(HostStatus.Active() == HostStatus.Unknown("Active"))


def test_a_held_machine_compares_by_every_field_and_is_written() raises:
    """A held machine is equal to a copy and differs in each field; its text
    shows the fields; catches an equality that skips a field."""
    var base = _held(HostStatus.Active())
    assert_true(base == base.copy())
    var changed = base.copy()
    changed.id = HostRef("i-2")
    assert_true(changed != base)
    changed = base.copy()
    changed.acquire = "b"
    assert_true(changed != base)
    changed = base.copy()
    changed.name = Optional[String]("m")
    assert_true(changed != base)
    changed = base.copy()
    changed.name = Optional[String]()
    assert_true(changed != base)
    changed = base.copy()
    changed.offer = "p"
    assert_true(changed != base)
    changed = base.copy()
    changed.zone = Optional[String]("y")
    assert_true(changed != base)
    changed = base.copy()
    changed.status = HostStatus.Booting()
    assert_true(changed != base)
    changed = base.copy()
    changed.ends_unix_seconds = Optional[UInt64](6)
    assert_true(changed != base)
    changed = base.copy()
    changed.ends_unix_seconds = Optional[UInt64]()
    assert_true(changed != base)
    assert_equal(
        String(base),
        'Held { id: HostRef("i-1"), acquire: "a", name: Some("n"), offer: "o",'
        ' zone: Some("z"), status: Active, ends_unix_seconds: Some(5) }',
    )
    assert_equal(
        String(_bare_held()),
        'Held { id: HostRef("i-1"), acquire: "a", name: None, offer: "o",'
        " zone: None, status: Active, ends_unix_seconds: None }",
    )


def test_claims_and_refusal_codes_are_written_as_their_variants() raises:
    """Each claim and each refusal code writes its variant and compares by it;
    catches two variants written alike."""
    assert_equal(String(Claim.Ours), "Ours")
    assert_equal(String(Claim.Suspect), "Suspect")
    assert_equal(String(Claim.Foreign), "Foreign")
    assert_true(Claim.Ours == Claim.Ours)
    assert_true(Claim.Ours != Claim.Foreign)
    assert_equal(String(RefusalCode.Quota), "Quota")
    assert_equal(String(RefusalCode.Capacity), "Capacity")
    assert_equal(String(RefusalCode.Shape), "Shape")
    assert_equal(String(RefusalCode.Denied), "Denied")
    assert_true(RefusalCode.Shape == RefusalCode.Shape)
    assert_true(RefusalCode.Shape != RefusalCode.Denied)


def test_every_reason_is_written_as_rust_debugs_it() raises:
    """Each reason writes Rust's `Debug` of its variant with its payload;
    catches a lost or swapped payload field."""
    assert_equal(String(Reason.Disabled()), "Disabled")
    assert_equal(String(Reason.DryRun()), "DryRun")
    assert_equal(String(Reason.NotAllowed()), "NotAllowed")
    assert_equal(String(Reason.Name()), "Name")
    assert_equal(
        String(Reason.PayloadTooLarge(9, 0)),
        "PayloadTooLarge { len: 9, limit: 0 }",
    )
    assert_equal(String(Reason.Label("l")), 'Label("l")')
    assert_equal(String(Reason.Firewall("f")), 'Firewall("f")')
    assert_equal(String(Reason.Boot("b")), 'Boot("b")')
    assert_equal(String(Reason.SshKey("k")), 'SshKey("k")')
    assert_equal(String(Reason.HalfMarked(3)), "HalfMarked { count: 3 }")
    assert_equal(
        String(Reason.AtMaxMachines(4, 5)),
        "AtMaxMachines { held: 4, max_machines: 5 }",
    )
    assert_equal(String(Reason.Api("x")), 'Api("x")')


def test_reasons_compare_by_variant_and_the_payload_it_uses() raises:
    """Two reasons are equal when their variants and the payload of that
    variant are; catches an equality that skips a payload field."""
    var same: List[Reason] = [
        Reason.Disabled(),
        Reason.DryRun(),
        Reason.NotAllowed(),
        Reason.Name(),
    ]
    for i in range(len(same)):
        for j in range(len(same)):
            assert_equal(same[i] == same[j], i == j)
            assert_equal(same[i] != same[j], i != j)
    assert_true(Reason.PayloadTooLarge(9, 0) == Reason.PayloadTooLarge(9, 0))
    assert_true(Reason.PayloadTooLarge(9, 0) != Reason.PayloadTooLarge(9, 1))
    assert_true(Reason.PayloadTooLarge(9, 0) != Reason.PayloadTooLarge(8, 0))
    assert_true(Reason.HalfMarked(1) == Reason.HalfMarked(1))
    assert_true(Reason.HalfMarked(1) != Reason.HalfMarked(2))
    assert_true(Reason.AtMaxMachines(1, 2) == Reason.AtMaxMachines(1, 2))
    assert_true(Reason.AtMaxMachines(1, 2) != Reason.AtMaxMachines(2, 2))
    assert_true(Reason.AtMaxMachines(1, 2) != Reason.AtMaxMachines(1, 3))
    assert_true(Reason.Label("a") == Reason.Label("a"))
    assert_true(Reason.Label("a") != Reason.Label("b"))
    assert_true(Reason.Label("a") != Reason.Firewall("a"))
    assert_true(Reason.Firewall("a") == Reason.Firewall("a"))
    assert_true(Reason.Firewall("a") != Reason.Firewall("b"))
    assert_true(Reason.Boot("a") == Reason.Boot("a"))
    assert_true(Reason.Boot("a") != Reason.Boot("b"))
    assert_true(Reason.SshKey("a") == Reason.SshKey("a"))
    assert_true(Reason.SshKey("a") != Reason.SshKey("b"))
    assert_true(Reason.Api("a") == Reason.Api("a"))
    assert_true(Reason.Api("a") != Reason.Api("b"))
    assert_true(Reason.Api("a") != Reason.Name())


def test_answers_compare_by_value() raises:
    """The answers compare by value, so a caller can match a refusal on its
    code and reason, and a released machine carries what was read back;
    catches an answer that compares only its variant."""
    var refusal = Refusal(
        code=RefusalCode.Shape, reason=Reason.PayloadTooLarge(9, 0)
    )
    assert_true(
        Acquired.Refused(refusal.copy())
        == Acquired.Refused(
            Refusal(code=RefusalCode.Shape, reason=Reason.PayloadTooLarge(9, 0))
        )
    )
    assert_true(refusal.reason != Reason.PayloadTooLarge(9, 1))
    var extra = Extra(
        id=HostRef("i-2"), released=Released.Terminating(HostStatus.Terminating())
    )
    assert_true(extra.released != Released.Refused(Claim.Suspect))
    assert_true(Released.Unknown() != Released.Gone())
    assert_true(Observed.Unknown() != Observed.Absent())
    assert_true(
        Observed.Present(HostStatus.Terminated())
        != Observed.Present(HostStatus.Active())
    )


def test_a_refusal_and_an_extra_compare_by_each_field() raises:
    """A refusal differs in its code or its reason and an extra in its id or
    its release; catches an equality that skips a field."""
    var base = Refusal(code=RefusalCode.Quota, reason=Reason.Disabled())
    assert_true(base == base.copy())
    assert_true(
        base != Refusal(code=RefusalCode.Denied, reason=Reason.Disabled())
    )
    assert_true(
        base != Refusal(code=RefusalCode.Quota, reason=Reason.DryRun())
    )
    assert_equal(
        String(base), "Refusal { code: Quota, reason: Disabled }"
    )
    var extra = Extra(id=HostRef("i-2"), released=Released.Gone())
    assert_true(extra == extra.copy())
    assert_true(extra != Extra(id=HostRef("i-3"), released=Released.Gone()))
    assert_true(extra != Extra(id=HostRef("i-2"), released=Released.Unknown()))
    assert_equal(
        String(extra), 'Extra { id: HostRef("i-2"), released: Gone }'
    )


def test_released_answers_are_told_written_and_compared() raises:
    """Each release answer answers its own predicate, keeps what it carries,
    is written as Rust debugs it and compares by variant and payload; catches
    a predicate that answers for another variant."""
    var gone = Released.Gone()
    var going = Released.Terminating(HostStatus.Active())
    var refused = Released.Refused(Claim.Foreign)
    var unknown = Released.Unknown()
    assert_true(gone.is_gone())
    assert_false(gone.is_terminating() or gone.is_refused() or gone.is_unknown())
    assert_true(going.is_terminating())
    assert_false(going.is_gone() or going.is_refused() or going.is_unknown())
    assert_true(refused.is_refused())
    assert_false(refused.is_gone() or refused.is_terminating() or refused.is_unknown())
    assert_true(unknown.is_unknown())
    assert_false(unknown.is_gone() or unknown.is_terminating() or unknown.is_refused())
    assert_true(going.status == HostStatus.Active())
    assert_true(refused.claim == Claim.Foreign)
    assert_equal(String(gone), "Gone")
    assert_equal(String(going), "Terminating(Active)")
    assert_equal(String(refused), "Refused(Foreign)")
    assert_equal(String(unknown), "Unknown")
    assert_true(going == Released.Terminating(HostStatus.Active()))
    assert_true(going != Released.Terminating(HostStatus.Booting()))
    assert_true(refused == Released.Refused(Claim.Foreign))
    assert_true(refused != Released.Refused(Claim.Ours))
    assert_true(gone == Released.Gone())
    assert_true(unknown == Released.Unknown())
    assert_true(gone != going)
    assert_true(gone != refused)
    assert_true(gone != unknown)


def test_observed_answers_are_told_written_and_compared() raises:
    """Each read answer answers its own predicate, keeps its status, is
    written as Rust debugs it and compares by variant and status; catches a
    predicate that answers for another variant."""
    var present = Observed.Present(HostStatus.Terminated())
    var absent = Observed.Absent()
    var unknown = Observed.Unknown()
    assert_true(present.is_present())
    assert_false(present.is_absent() or present.is_unknown())
    assert_true(absent.is_absent())
    assert_false(absent.is_present() or absent.is_unknown())
    assert_true(unknown.is_unknown())
    assert_false(unknown.is_present() or unknown.is_absent())
    assert_true(present.status == HostStatus.Terminated())
    assert_equal(String(present), "Present(Terminated)")
    assert_equal(String(absent), "Absent")
    assert_equal(String(unknown), "Unknown")
    assert_true(present == Observed.Present(HostStatus.Terminated()))
    assert_true(absent == Observed.Absent())
    assert_true(unknown == Observed.Unknown())
    assert_true(present != absent)
    assert_true(absent != unknown)


def test_acquired_answers_are_told_written_and_compared() raises:
    """Each acquire answer answers its own predicate, keeps what it carries,
    is written as Rust debugs it and compares by variant and payload; catches
    a predicate that answers for another variant or a skipped payload."""
    var extras = List[Extra]()
    extras.append(Extra(id=HostRef("i-2"), released=Released.Gone()))
    var accepted = Acquired.Accepted(_held(HostStatus.Active()), extras.copy())
    var refused = Acquired.Refused(
        Refusal(code=RefusalCode.Capacity, reason=Reason.NotAllowed())
    )
    var unknown = Acquired.Unknown()
    var deferred = Acquired.Deferred(1500)
    assert_true(accepted.is_accepted())
    assert_false(
        accepted.is_refused() or accepted.is_unknown() or accepted.is_deferred()
    )
    assert_true(refused.is_refused())
    assert_false(
        refused.is_accepted() or refused.is_unknown() or refused.is_deferred()
    )
    assert_true(unknown.is_unknown())
    assert_false(
        unknown.is_accepted() or unknown.is_refused() or unknown.is_deferred()
    )
    assert_true(deferred.is_deferred())
    assert_false(
        deferred.is_accepted() or deferred.is_refused() or deferred.is_unknown()
    )
    assert_true(accepted.held.value() == _held(HostStatus.Active()))
    assert_equal(len(accepted.extras), 1)
    assert_equal(deferred.wait_ms, 1500)
    assert_true(refused.refusal.value().code == RefusalCode.Capacity)
    assert_equal(String(unknown), "Unknown")
    assert_equal(
        String(refused),
        "Refused(Refusal { code: Capacity, reason: NotAllowed })",
    )
    assert_equal(String(deferred), "Deferred { wait_ms: 1500 }")
    assert_equal(
        String(accepted),
        "Accepted { held: " + String(_held(HostStatus.Active()))
        + ', extras: [Extra { id: HostRef("i-2"), released: Gone }] }',
    )
    var none = Acquired.Accepted(_bare_held(), List[Extra]())
    assert_true(String(none).endswith("extras: [] }"))
    var two = extras.copy()
    two.append(Extra(id=HostRef("i-3"), released=Released.Unknown()))
    assert_true(
        String(Acquired.Accepted(_bare_held(), two^)).endswith(
            'released: Gone }, Extra { id: HostRef("i-3"), released: Unknown }] }'
        )
    )
    assert_true(accepted == Acquired.Accepted(_held(HostStatus.Active()), extras.copy()))
    assert_true(
        accepted != Acquired.Accepted(_held(HostStatus.Booting()), extras.copy())
    )
    assert_true(
        accepted != Acquired.Accepted(_held(HostStatus.Active()), List[Extra]())
    )
    assert_true(refused != Acquired.Refused(Refusal(code=RefusalCode.Quota, reason=Reason.NotAllowed())))
    assert_true(deferred == Acquired.Deferred(1500))
    assert_true(deferred != Acquired.Deferred(1501))
    assert_true(unknown == Acquired.Unknown())
    assert_true(accepted != unknown)
    assert_true(refused != deferred)
    assert_true(unknown != deferred)


def test_an_accepted_answer_differs_in_the_extra_at_any_place() raises:
    """Two accepted answers with as many extras differ when one extra differs and are equal when every extra is. Catches an equality that compares the count of extras only."""
    var one = List[Extra]()
    one.append(Extra(id=HostRef("i-2"), released=Released.Gone()))
    var other = List[Extra]()
    other.append(Extra(id=HostRef("i-2"), released=Released.Unknown()))
    var a = Acquired.Accepted(_bare_held(), one.copy())
    assert_true(a != Acquired.Accepted(_bare_held(), other^))
    assert_true(a == Acquired.Accepted(_bare_held(), one.copy()))


def test_a_reason_reports_the_numbers_of_its_own_variant_and_zero_for_any_other() raises:
    """`len`, `limit`, `count`, `held` and `max_machines` read the numbers of `PayloadTooLarge`, `HalfMarked` and `AtMaxMachines` and are zero for every other reason. Catches an accessor that reads another variant's number."""
    var big = Reason.PayloadTooLarge(9, 4)
    assert_equal(big.len(), 9)
    assert_equal(big.limit(), 4)
    assert_equal(big.count(), 0)
    assert_equal(big.held(), 0)
    assert_equal(big.max_machines(), 0)
    var half = Reason.HalfMarked(3)
    assert_equal(half.count(), 3)
    assert_equal(half.len(), 0)
    assert_equal(half.limit(), 0)
    assert_equal(half.held(), 0)
    assert_equal(half.max_machines(), 0)
    var full = Reason.AtMaxMachines(5, 6)
    assert_equal(full.held(), 5)
    assert_equal(full.max_machines(), 6)
    assert_equal(full.len(), 0)
    assert_equal(full.limit(), 0)
    assert_equal(full.count(), 0)
    var other = Reason.Disabled()
    assert_equal(other.len(), 0)
    assert_equal(other.limit(), 0)
    assert_equal(other.count(), 0)
    assert_equal(other.held(), 0)
    assert_equal(other.max_machines(), 0)


def main() raises:
    test_every_documented_status_has_a_variant_and_any_other_is_unknown()
    test_the_unknown_status_keeps_graphic_ascii_and_the_first_40()
    test_every_status_is_written_as_its_variant()
    test_statuses_compare_by_variant_and_unknown_text()
    test_a_held_machine_compares_by_every_field_and_is_written()
    test_claims_and_refusal_codes_are_written_as_their_variants()
    test_every_reason_is_written_as_rust_debugs_it()
    test_reasons_compare_by_variant_and_the_payload_it_uses()
    test_answers_compare_by_value()
    test_a_refusal_and_an_extra_compare_by_each_field()
    test_released_answers_are_told_written_and_compared()
    test_observed_answers_are_told_written_and_compared()
    test_acquired_answers_are_told_written_and_compared()
    test_an_accepted_answer_differs_in_the_extra_at_any_place()
    test_a_reason_reports_the_numbers_of_its_own_variant_and_zero_for_any_other()
    print("test_answer: PASS")
