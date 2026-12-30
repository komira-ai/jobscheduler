# =============================================================================
# test_records.mojo: what the provider remembers of the instances it holds, for
# the calls that answer with no request to the cloud, on `Records` directly.
#
# New (the Rust crate tests `Records` only through the provider; this port
# keeps the module covered by tests of its own): `seen`, `listed`, `launched`,
# `unresolved`, `released`, `observed`, `offered`, `counted`, `capacity` and
# `verify` of crates/js-provider-gce/src/provider/records.rs.
#
# The API these tests assume (js_provider_gce/records.mojo): `Records()` (empty;
# Movable); every method that changes it takes `mut self`:
#   seen(var rows: List[Tuple[Claim, Held]]): a read showed `rows`, each with
#     the claim its marks make; nothing it does not show is dropped; a row
#     named `Ours` is held (and is no longer a suspect), a `Suspect` row is a
#     suspect (and is no longer held), a `Foreign` row is not kept; a row clears
#     the pending mark of its reference.
#   listed(var rows): a list worked: the rows replace what is held and the
#     suspects, except the instances a launch answered with that the rows do not
#     show yet.
#   launched(held: Held): a launch answered with this instance (held, pending).
#   unresolved(names: List[String]): the names of the instances of the acquires
#     whose insert got no answer.
#   released(id: HostRef, released: Released), observed(id: HostRef, observed:
#     Observed): `Terminating(status)` and `Present(status)` set the status of
#     the held instance and of the suspect; `Gone` and `Absent` forget it; the
#     others change nothing.
#   offered(offers: List[Offer]); arches(self) -> List[String] and models(self)
#     -> List[Model], each sorted and without a repeat.
#   counted(self) -> Int: the held instances that are not terminated, the
#     suspects that are not terminated, and the unresolved names no held
#     instance carries, each once.
#   capacity(self, max_machines: Int) -> Capacity: supplied (held and not
#     terminating, terminated or preempted) and can_add (the cap less what is
#     counted, never below zero), both as UInt32.
#   verify(self, name: HostName, instance: Optional[String]) -> Optional[
#     HostRef]: with `instance`, the held instance of that name whose reference
#     is `instance` or whose id (the text after the last `/`) is; without it,
#     the one held instance of that name that is not ending, and none when there
#     are two or none.
#
# Catches: a read that drops what it did not show, a suspect counted as held or
# held as a suspect, a foreign row kept, a list that forgets a launch the list
# does not show yet or keeps one it shows no more, a pending mark that outlives
# the row that cleared it, an unresolved insert counted beside the machine it
# made, a terminated instance counted, a capacity that goes below zero, a guess
# between two machines of one name, and a machine on its way out matched by name.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireId,
    Capacity,
    Claim,
    Held,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    Released,
    SchedulerId,
)
from js_types import Accelerator, Model, accelerator_of

from js_provider_gce.records import Records
from js_provider_gce.testing import SCHEDULER, ZONE, candidate


def _ref(id_text: String) -> HostRef:
    return HostRef(ZONE + "/" + id_text)


def _held(id_text: String, name: String, status: HostStatus) -> Held:
    return Held(
        id=_ref(id_text),
        acquire="",
        name=Optional[String](name),
        offer="q9-standard-2",
        zone=Optional[String](ZONE),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


def _rows(claim: Claim, held: Held) -> List[Tuple[Claim, Held]]:
    var rows = List[Tuple[Claim, Held]]()
    rows.append((claim, held.copy()))
    return rows^


def _capacity(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def _name(acquire: String) raises -> HostName:
    return HostName.derive(SchedulerId.new(SCHEDULER), AcquireId.new(acquire))


def _verifies(records: Records, name: HostName, instance: Optional[String], want: HostRef) -> Bool:
    var found = records.verify(name, instance)
    return Bool(found) and found.value() == want


def test_a_row_is_held_when_ours_a_suspect_when_half_ours_and_dropped_when_foreign() raises:
    """A read that shows a row of ours holds it; the same instance shown as a
    suspect is a suspect and no longer held (still counted once, no longer
    supplied); shown as ours again it is held again; a foreign row is not kept;
    and a read does not drop what it does not show. It catches a suspect counted
    as held, a foreign row kept, and a read that drops what it did not show."""
    var records = Records()
    records.seen(_rows(Claim.Ours, _held("1", "js-a", HostStatus.Active())))
    assert_equal(records.counted(), 1)
    assert_equal(records.capacity(3), _capacity(1, 2))
    records.seen(_rows(Claim.Foreign, _held("2", "other", HostStatus.Active())))
    assert_equal(records.counted(), 1)
    records.seen(_rows(Claim.Suspect, _held("1", "js-a", HostStatus.Active())))
    assert_equal(records.counted(), 1)
    assert_equal(records.capacity(3), _capacity(0, 2))
    records.seen(_rows(Claim.Ours, _held("3", "js-b", HostStatus.Active())))
    assert_equal(records.counted(), 2)
    assert_equal(records.capacity(3), _capacity(1, 1))
    records.seen(_rows(Claim.Ours, _held("1", "js-a", HostStatus.Active())))
    assert_equal(records.capacity(3), _capacity(2, 1))


def test_a_list_replaces_what_is_held_but_keeps_a_launch_it_does_not_show_yet() raises:
    """A list replaces what is held and the suspects; an instance a launch
    answered with that the list does not show yet is kept; once a list shows it,
    a list that no longer shows it drops it. It catches a list that forgets a
    launch a lagging read does not show, and one that keeps what it shows no
    more."""
    var records = Records()
    records.launched(_held("1", "js-a", HostStatus.Booting()))
    records.seen(_rows(Claim.Ours, _held("2", "js-b", HostStatus.Active())))
    records.seen(_rows(Claim.Suspect, _held("3", "js-c", HostStatus.Active())))
    assert_equal(records.counted(), 3)
    records.listed(List[Tuple[Claim, Held]]())
    assert_equal(records.counted(), 1)
    assert_equal(records.capacity(5), _capacity(1, 4))
    records.listed(_rows(Claim.Ours, _held("1", "js-a", HostStatus.Active())))
    assert_equal(records.capacity(5), _capacity(1, 4))
    records.listed(List[Tuple[Claim, Held]]())
    assert_equal(records.counted(), 0)
    assert_equal(records.capacity(5), _capacity(0, 5))


def test_an_unresolved_insert_counts_unless_a_held_instance_carries_its_name() raises:
    """An unresolved name counts once while no held instance carries it, and
    not at all once one does; a terminated instance and a terminated suspect do
    not count; the capacity never goes below zero. It catches an unresolved
    insert counted beside the machine it made, a terminated instance counted,
    and a bound that wraps."""
    var records = Records()
    records.unresolved(["js-a", "js-b"])
    assert_equal(records.counted(), 2)
    records.seen(_rows(Claim.Ours, _held("1", "js-a", HostStatus.Booting())))
    assert_equal(records.counted(), 2)
    records.seen(_rows(Claim.Ours, _held("2", "js-b", HostStatus.Terminated())))
    assert_equal(records.counted(), 1)
    records.seen(_rows(Claim.Suspect, _held("3", "js-c", HostStatus.Terminated())))
    assert_equal(records.counted(), 1)
    records.seen(_rows(Claim.Suspect, _held("4", "js-d", HostStatus.Active())))
    assert_equal(records.counted(), 2)
    assert_equal(records.capacity(1), _capacity(1, 0))
    assert_equal(records.capacity(2), _capacity(1, 0))
    assert_equal(records.capacity(3), _capacity(1, 1))
    records.unresolved(List[String]())
    assert_equal(records.counted(), 2)


def test_a_release_or_a_read_sets_the_status_or_forgets_the_instance() raises:
    """A release that read the instance back terminating, or a read that found
    it present, sets its status (a terminating instance is no longer supplied);
    a release that found it gone, or a read that found it absent, forgets it;
    a refused or unknown release and an unknown read change nothing. It catches
    a record left stale by a read or a release."""
    var records = Records()
    records.seen(_rows(Claim.Ours, _held("1", "js-a", HostStatus.Active())))
    records.seen(_rows(Claim.Suspect, _held("2", "js-b", HostStatus.Active())))
    records.seen(_rows(Claim.Ours, _held("3", "js-c", HostStatus.Active())))
    records.released(_ref("1"), Released.Unknown())
    records.released(_ref("1"), Released.Refused(Claim.Foreign))
    records.observed(_ref("1"), Observed.Unknown())
    assert_equal(records.capacity(9), _capacity(2, 6))
    records.released(_ref("1"), Released.Terminating(HostStatus.Terminating()))
    assert_equal(records.capacity(9), _capacity(1, 6))
    records.observed(_ref("2"), Observed.Present(HostStatus.Terminated()))
    assert_equal(records.counted(), 2)
    records.observed(_ref("3"), Observed.Absent())
    assert_equal(records.counted(), 1)
    records.released(_ref("1"), Released.Gone())
    assert_equal(records.counted(), 0)
    assert_equal(records.capacity(9), _capacity(0, 9))


def test_the_catalog_leaves_its_architectures_and_models_without_a_repeat() raises:
    """What the catalog carried is kept as the architectures and the
    accelerator models of its offers, each once and in order. It catches
    capabilities that lose what a catalog carried or list it twice."""
    var records = Records()
    assert_equal(len(records.arches()), 0)
    assert_equal(len(records.models()), 0)
    var offers = List[Offer]()
    var plain = candidate()
    offers.append(plain.copy())
    var arm = candidate()
    arm.arch = "arm64"
    offers.append(arm^)
    var gpu = candidate()
    gpu.accelerator = Optional[Accelerator](accelerator_of(Model.parse("nvidia-h100"), 2, Optional[UInt64]()))
    offers.append(gpu.copy())
    offers.append(gpu^)
    records.offered(offers)
    var arches = records.arches()
    assert_equal(len(arches), 2)
    assert_equal(arches[0], "arm64")
    assert_equal(arches[1], "x86_64")
    var models = records.models()
    assert_equal(len(models), 1)
    assert_true(models[0] == Model.parse("nvidia-h100"))
    records.offered(offers)
    assert_equal(len(records.arches()), 2)
    assert_equal(len(records.models()), 1)


def test_a_hello_is_matched_by_name_and_instance_without_a_guess() raises:
    """A hello's instance is the held one of its name whose reference or id is
    the hello's; with no instance it is the one held instance of that name that
    is not ending, and none when two are or none. It catches a guess between two
    machines of one name, a machine on its way out matched by name, and a match
    on the name's prefix."""
    var records = Records()
    var name = _name("a1")
    var one = _held("1", name.as_str(), HostStatus.Active())
    var two = _held("2", name.as_str(), HostStatus.Active())
    records.seen(_rows(Claim.Ours, one))
    assert_true(_verifies(records, name, Optional[String](), one.id))
    assert_true(_verifies(records, name, Optional[String]("1"), one.id))
    assert_true(_verifies(records, name, Optional[String](one.id.as_str()), one.id))
    assert_false(Bool(records.verify(name, Optional[String]("2"))))
    assert_false(Bool(records.verify(_name("a2"), Optional[String]())))
    records.seen(_rows(Claim.Ours, two))
    assert_false(Bool(records.verify(name, Optional[String]())))
    assert_true(_verifies(records, name, Optional[String]("2"), two.id))
    records.observed(two.id, Observed.Present(HostStatus.Terminating()))
    assert_true(_verifies(records, name, Optional[String](), one.id))
    records.observed(one.id, Observed.Present(HostStatus.Preempted()))
    assert_false(Bool(records.verify(name, Optional[String]())))
    assert_true(_verifies(records, name, Optional[String]("1"), one.id))


def main() raises:
    test_a_row_is_held_when_ours_a_suspect_when_half_ours_and_dropped_when_foreign()
    test_a_list_replaces_what_is_held_but_keeps_a_launch_it_does_not_show_yet()
    test_an_unresolved_insert_counts_unless_a_held_instance_carries_its_name()
    test_a_release_or_a_read_sets_the_status_or_forgets_the_instance()
    test_the_catalog_leaves_its_architectures_and_models_without_a_repeat()
    test_a_hello_is_matched_by_name_and_instance_without_a_guess()
    print("test_records: PASS")
