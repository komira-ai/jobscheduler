# =============================================================================
# test_sched_phase.mojo: NodePhase: which phases are a lease switch, and the
# operator name of each phase.
#
# Ports the tests of crates/js-types/src/sched/phase.rs.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types.sched import LeaseId, NodePhase


def _phases(lease: LeaseId) -> List[NodePhase]:
    """One of every phase, the two switches naming `lease`."""
    var out = List[NodePhase]()
    out.append(NodePhase.Serving())
    out.append(NodePhase.Preparing(lease))
    out.append(NodePhase.Restoring(lease))
    out.append(NodePhase.Quarantined(String("why")))
    out.append(NodePhase.MemoryPressure())
    out.append(NodePhase.Draining())
    return out^


def test_only_preparing_and_restoring_are_switching_and_name_their_lease() raises:
    var lease = LeaseId(term=3, seq=9)
    var preparing = NodePhase.Preparing(lease).switching()
    assert_true(Bool(preparing))
    assert_true(preparing.value() == lease)
    var restoring = NodePhase.Restoring(lease).switching()
    assert_true(Bool(restoring))
    assert_true(restoring.value() == lease)
    var rest = List[NodePhase]()
    rest.append(NodePhase.Serving())
    rest.append(NodePhase.Quarantined(String("cleanup failed")))
    rest.append(NodePhase.MemoryPressure())
    rest.append(NodePhase.Draining())
    for phase in rest:
        assert_false(Bool(phase.switching()), String(phase.name()))


def test_each_phase_has_its_own_operator_name() raises:
    var lease = LeaseId(term=1, seq=1)
    var phases = _phases(lease)
    var names: List[String] = [
        "serving",
        "preparing",
        "restoring",
        "quarantined",
        "memory_pressure",
        "draining",
    ]
    for i in range(len(phases)):
        assert_equal(String(phases[i].name()), names[i])
    for i in range(len(names)):
        for j in range(i + 1, len(names)):
            assert_true(names[i] != names[j])
    assert_equal(String(NodePhase.default().name()), "serving")


def test_each_phase_is_its_own_variant() raises:
    var lease = LeaseId(term=1, seq=1)
    assert_true(NodePhase.Serving().is_serving())
    assert_true(NodePhase.Preparing(lease).is_preparing())
    assert_true(NodePhase.Restoring(lease).is_restoring())
    assert_true(NodePhase.Quarantined(String("x")).is_quarantined())
    assert_true(NodePhase.MemoryPressure().is_memory_pressure())
    assert_true(NodePhase.Draining().is_draining())
    assert_false(NodePhase.Serving().is_draining())
    assert_false(NodePhase.Preparing(lease).is_restoring())
    assert_false(NodePhase.Draining().is_serving())


def test_the_default_phase_serves() raises:
    assert_true(NodePhase.default().is_serving())
    assert_true(NodePhase.default() == NodePhase.Serving())


def test_phases_equal_only_when_tag_and_payload_agree() raises:
    var a = LeaseId(term=1, seq=1)
    var b = LeaseId(term=1, seq=2)
    assert_true(NodePhase.Preparing(a) == NodePhase.Preparing(a))
    assert_true(NodePhase.Preparing(a) != NodePhase.Preparing(b))
    assert_true(NodePhase.Preparing(a) != NodePhase.Restoring(a))
    assert_true(
        NodePhase.Quarantined(String("x")) == NodePhase.Quarantined(String("x"))
    )
    assert_true(
        NodePhase.Quarantined(String("x")) != NodePhase.Quarantined(String("y"))
    )
    assert_true(NodePhase.Draining() == NodePhase.Draining())
    assert_true(NodePhase.Draining() != NodePhase.MemoryPressure())


def test_a_quarantine_keeps_its_reason() raises:
    var phase = NodePhase.Quarantined(String("cleanup failed"))
    assert_equal(phase.value, "cleanup failed")


def test_each_phase_writes_its_debug_form() raises:
    var lease = LeaseId(term=3, seq=9)
    assert_equal(String(NodePhase.Serving()), "Serving")
    assert_equal(
        String(NodePhase.Preparing(lease)),
        "Preparing(LeaseId { term: 3, seq: 9 })",
    )
    assert_equal(
        String(NodePhase.Restoring(lease)),
        "Restoring(LeaseId { term: 3, seq: 9 })",
    )
    assert_equal(
        String(NodePhase.Quarantined(String("a \"b\""))),
        "Quarantined(\"a \\\"b\\\"\")",
    )
    assert_equal(String(NodePhase.MemoryPressure()), "MemoryPressure")
    assert_equal(String(NodePhase.Draining()), "Draining")


def main() raises:
    test_only_preparing_and_restoring_are_switching_and_name_their_lease()
    test_each_phase_has_its_own_operator_name()
    test_each_phase_is_its_own_variant()
    test_the_default_phase_serves()
    test_phases_equal_only_when_tag_and_payload_agree()
    test_a_quarantine_keeps_its_reason()
    test_each_phase_writes_its_debug_form()
    print("test_sched_phase: PASS")
