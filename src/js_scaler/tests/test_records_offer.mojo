# =============================================================================
# test_records_offer.mojo: the stored shape of an offer, and the phase of a
# record.
#
# The port of the Rust tests of crates/js-scaler/tests/records.rs on the stored
# offer (a_stored_offer_rebuilds_its_offer,
# a_stored_aarch64_offer_rebuilds_as_arm64,
# an_offer_with_an_accelerator_round_trips_through_the_record,
# a_stored_offer_of_an_unknown_model_keeps_every_fact_it_stated,
# the_accelerator_facts_never_reach_the_records_file) and on the phase
# (the_state_machine_allows_exactly_the_listed_transitions,
# only_some_phases_count).
#
# Catches: a rebuilt offer that differs from the one it was taken from, an
# `aarch64` that is kept, a facts field that reaches the records file (which the
# release before refuses), a transition the design does not list, and a failed
# acquire that never stops counting.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_scaler import (
    Phase,
    Record,
    Records,
    StoredExec,
    StoredOffer,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import (
    accel,
    demand,
    gb300_offer,
    gb300_request,
    has,
    offer,
    record,
)
from js_types import Accelerator, ExecMode, FormFactor

comptime _GIB: UInt64 = 1073741824


def test_a_stored_offer_rebuilds_its_offer() raises:
    """(ported) An offer's shape survives the file: both execution modes, a gpu
    class and none, and the stored offer prices and rebuilds the offer it was
    taken from."""
    var sandbox = offer("mac", 40)
    sandbox.exec = ExecMode.SandboxExec
    var bare = offer("cpu", 10)
    bare.accelerator = Optional[Accelerator]()
    var originals = List[Offer]()
    originals.append(offer("a10", 60))
    originals.append(sandbox^)
    originals.append(bare^)
    for original in originals:
        var stored = StoredOffer.from_offer(original)
        assert_true(stored.to_offer(original.price_cents_per_hour.value()) == original)
    var unknown = StoredOffer.nothing("x", Optional[String]())
    assert_true(unknown.exec == StoredExec.Container)
    var shown = unknown.to_offer(5)
    assert_equal(shown.cpu_millis, 0)
    assert_false(Bool(shown.accelerator))
    assert_false(unknown.is_recorded())


def test_a_stored_aarch64_offer_rebuilds_as_arm64() raises:
    """(ported) A record written when offers spelt Arm `aarch64` rebuilds an
    `arm64` offer, which fits an `arm64` demand; another architecture is kept as
    written."""
    var arm = offer("arm", 60)
    var stored = StoredOffer.from_offer(arm)
    stored.arch = String("aarch64")
    var rebuilt = stored.to_offer(60)
    assert_equal(rebuilt.arch, "arm64")
    assert_false(Bool(rebuilt.isa_level))
    var wanted = demand()
    wanted.arch = Optional[String]("arm64")
    rebuilt.fit(wanted)
    stored.arch = String("riscv64")
    assert_equal(stored.to_offer(60).arch, "riscv64")


def test_an_offer_with_an_accelerator_round_trips_through_the_record() raises:
    """(ported) An offer with a variant accelerator keeps its count, class,
    variant and memory through the stored shape, writes the keys of a stored
    offer and no others, and a class that is not a model rebuilds none."""
    var original = offer("a100", 300)
    original.accelerator = accel("nvidia-a100-sxm4-80gb", 4)
    var stored = StoredOffer.from_offer(original)
    assert_equal(stored.gpus, 4)
    assert_equal(stored.gpu_class.value(), "nvidia-a100-sxm4-80gb")
    var rebuilt = stored.to_offer(300)
    assert_true(rebuilt == original)
    var held = rebuilt.accelerator.value().copy()
    assert_equal(held.model.as_str(), "nvidia-a100")
    assert_equal(held.variant.value().as_str(), "nvidia-a100-sxm4-80gb")
    assert_equal(held.count, 4)
    assert_equal(held.memory_per_device.value(), 80 * _GIB)

    var records = Records()
    var made = record(Phase.Launching, 300, 0)
    made.offer = stored.copy()
    records.instances.append(made^)
    var text = encode_records(records)
    assert_true(has(text, '"gpus": 4,'))
    assert_true(has(text, '"gpu_class": "nvidia-a100-sxm4-80gb",'))
    var keys = List[String]()
    keys.append("id")
    keys.append("zone")
    keys.append("cpu_millis")
    keys.append("memory_bytes")
    keys.append("disk_bytes")
    keys.append("gpus")
    keys.append("gpu_class")
    keys.append("os")
    keys.append("arch")
    keys.append("exec")
    var at = text.find('"offer": {').or_else(-1)
    var close = text.find("}", at).or_else(-1)
    var body = String(text[byte=at:close])
    var seen = 0
    for key in keys:
        assert_true(has(body, '"' + key + '": '))
        seen += 1
    assert_equal(body.count('": '), seen + 1)

    var family = StoredOffer.from_offer(offer("a10", 60))
    assert_equal(family.gpu_class.value(), "nvidia-a10")
    var hand_edited = family.copy()
    hand_edited.gpu_class = Optional[String]("Not A Model")
    assert_false(Bool(hand_edited.to_offer(60).accelerator))


def test_a_stored_offer_of_an_unknown_model_keeps_every_fact_it_stated() raises:
    """(ported) An offer for a model the alias table does not know keeps every
    fact it states through the stored shape (memory per device, vendor,
    interconnect and form factor), and still meets an 80 GiB need."""
    var original = gb300_offer("gb", 60)
    var stored = StoredOffer.from_offer(original)
    assert_equal(stored.gpu_class.value(), "nvidia-gb300")
    assert_true(stored.accelerator_facts.value() == original.accelerator.value())
    var rebuilt = stored.to_offer(60)
    assert_true(rebuilt == original)
    var held = rebuilt.accelerator.value().copy()
    assert_equal(held.memory_per_device.value(), 80 * _GIB)
    assert_equal(held.vendor.as_str(), "nvidia")
    assert_true(held.form_factor.value() == FormFactor.Sxm)
    assert_equal(held.interconnect.value().kind(), "nvlink")
    rebuilt.fit(gb300_request("r1").demand)


def _text_of(record_: Record) -> String:
    var records = Records()
    records.instances.append(record_.copy())
    return encode_records(records)


def test_the_accelerator_facts_never_reach_the_records_file() raises:
    """(ported) The facts held in memory are not part of the records file: the
    text of a record of an unknown model has the same keys as that of an alias
    offer and names none of the facts, a decoded record holds none, and one
    that spells a class the table knows holds none either."""
    var unknown = record(Phase.Launching, 60, 0)
    unknown.offer = StoredOffer.from_offer(gb300_offer("gb", 60))
    var alias = unknown.copy()
    alias.offer = StoredOffer.from_offer(offer("gb", 60))
    alias.offer.gpu_class = unknown.offer.gpu_class.copy()
    assert_false(Bool(alias.offer.accelerator_facts))
    var written = _text_of(unknown)
    assert_equal(written, _text_of(alias))
    var banned = List[String]()
    banned.append("accelerator_facts")
    banned.append("memory_per_device")
    banned.append("interconnect")
    banned.append("nvlink")
    for key in banned:
        assert_false(has(written, key), key)
    var read = decode_records(written)
    assert_false(Bool(read.instances[0].offer.accelerator_facts))
    assert_equal(read.instances[0].offer.gpu_class.value(), "nvidia-gb300")
    var table = record(Phase.Launching, 60, 0)
    table.offer = StoredOffer.from_offer(offer("a10", 60))
    var again = decode_records(_text_of(table))
    assert_true(again.instances[0] == table)


def _allowed(from_: Phase, to: Phase) -> Bool:
    var pairs = List[Phase]()
    # Pairs of the table in section 6.2 of the design, as from, to, from, to...
    pairs.append(Phase.Planned)
    pairs.append(Phase.Launching)
    pairs.append(Phase.Launching)
    pairs.append(Phase.Planned)
    pairs.append(Phase.Launching)
    pairs.append(Phase.Booting)
    pairs.append(Phase.Launching)
    pairs.append(Phase.Refused)
    pairs.append(Phase.Launching)
    pairs.append(Phase.Unresolved)
    pairs.append(Phase.Launching)
    pairs.append(Phase.Failed)
    pairs.append(Phase.Unresolved)
    pairs.append(Phase.Booting)
    pairs.append(Phase.Unresolved)
    pairs.append(Phase.Failed)
    pairs.append(Phase.Booting)
    pairs.append(Phase.Registered)
    pairs.append(Phase.Booting)
    pairs.append(Phase.Releasing)
    pairs.append(Phase.Registered)
    pairs.append(Phase.Draining)
    pairs.append(Phase.Registered)
    pairs.append(Phase.Releasing)
    pairs.append(Phase.Draining)
    pairs.append(Phase.Registered)
    pairs.append(Phase.Draining)
    pairs.append(Phase.Releasing)
    pairs.append(Phase.Releasing)
    pairs.append(Phase.Gone)
    pairs.append(Phase.Failed)
    pairs.append(Phase.Releasing)
    pairs.append(Phase.Orphan)
    pairs.append(Phase.Gone)
    for i in range(0, len(pairs), 2):
        if pairs[i] == from_ and pairs[i + 1] == to:
            return True
    return False


def test_the_state_machine_allows_exactly_the_listed_transitions() raises:
    """(ported) The state machine's table, pair by pair: exactly the transitions
    of section 6.2 of the design are allowed, and every other pair is refused."""
    var all = Phase.all()
    assert_equal(len(all), 11)
    for from_ in all:
        for to in all:
            assert_equal(
                from_.may_become(to),
                _allowed(from_, to),
                String(from_, " to ", to),
            )


def test_only_some_phases_count() raises:
    """(ported) What counts as a machine that exists or may exist, by phase, and
    that a failed acquire stops counting at its second clean list."""
    var counted = List[Phase]()
    for phase in Phase.all():
        if record(phase, 60, 0).counts():
            counted.append(phase)
    var expected = List[Phase]()
    expected.append(Phase.Planned)
    expected.append(Phase.Launching)
    expected.append(Phase.Unresolved)
    expected.append(Phase.Booting)
    expected.append(Phase.Registered)
    expected.append(Phase.Draining)
    expected.append(Phase.Releasing)
    expected.append(Phase.Failed)
    expected.append(Phase.Orphan)
    assert_equal(len(counted), len(expected))
    for i in range(len(expected)):
        assert_true(counted[i] == expected[i])
    var settled = record(Phase.Failed, 60, 0)
    settled.clean_lists = 2
    assert_false(settled.counts())


def test_a_phase_has_its_one_spelling() raises:
    """A phase writes its name as Rust's `Debug` does (CamelCase), is named in
    the records file in lower which with an underscore, and that name parses back
    to the phase; a name that is no phase parses to none."""
    var debug = List[String]()
    debug.append("Planned")
    debug.append("Launching")
    debug.append("Unresolved")
    debug.append("Booting")
    debug.append("Registered")
    debug.append("Draining")
    debug.append("Releasing")
    debug.append("Refused")
    debug.append("Failed")
    debug.append("Gone")
    debug.append("Orphan")
    var all = Phase.all()
    for i in range(len(all)):
        assert_equal(String(all[i]), debug[i])
        assert_equal(all[i].name(), debug[i].lower())
        assert_true(Phase.parse(all[i].name()).value() == all[i])
    assert_false(Bool(Phase.parse("Planned")))
    assert_equal(StoredExec.Container.name(), "container")
    assert_equal(StoredExec.SandboxExec.name(), "sandbox-exec")
    assert_true(StoredExec.parse("sandbox-exec").value() == StoredExec.SandboxExec)
    assert_false(Bool(StoredExec.parse("native")))
    assert_equal(String(StoredExec.SandboxExec), "SandboxExec")


def main() raises:
    test_a_stored_offer_rebuilds_its_offer()
    test_a_stored_aarch64_offer_rebuilds_as_arm64()
    test_an_offer_with_an_accelerator_round_trips_through_the_record()
    test_a_stored_offer_of_an_unknown_model_keeps_every_fact_it_stated()
    test_the_accelerator_facts_never_reach_the_records_file()
    test_the_state_machine_allows_exactly_the_listed_transitions()
    test_only_some_phases_count()
    test_a_phase_has_its_one_spelling()
    print("test_records_offer: PASS")
