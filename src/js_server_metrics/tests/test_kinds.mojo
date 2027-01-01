# =============================================================================
# test_kinds.mojo: the closed sets the events name (js_server_metrics.kinds).
#
# Moved from js_server_passes's test_metrics.mojo
# (`test_outcomes_and_changes_are_spelled_as_the_metric_spells_them`), with the
# slot of each kind, which is the order the text writes them in.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_server_metrics import (
    AgentRoute,
    MemoryEnd,
    PlacedClass,
    PlacementPass,
    RetryOutcome,
    StreakChange,
    SubmitPhase,
    TablesFrom,
)


def test_outcomes_and_changes_are_spelled_as_the_metric_spells_them() raises:
    """A retry outcome and a streak change have the label the metric writes and
    the name Rust's `Debug` writes."""
    assert_equal(RetryOutcome.StartFailed.label(), "start-failed")
    assert_equal(RetryOutcome.HostLost.label(), "host-lost")
    assert_equal(RetryOutcome.Memory.label(), "memory")
    assert_equal(RetryOutcome.HostMemory.label(), "host-memory")
    assert_equal(String(RetryOutcome.StartFailed), "StartFailed")
    assert_equal(String(RetryOutcome.HostLost), "HostLost")
    assert_equal(String(RetryOutcome.Memory), "Memory")
    assert_equal(String(RetryOutcome.HostMemory), "HostMemory")
    assert_equal(StreakChange.HeldBack.label(), "held-back")
    assert_equal(StreakChange.ProbeRefused.label(), "probe-refused")
    assert_equal(StreakChange.Recovered.label(), "recovered")
    assert_equal(String(StreakChange.HeldBack), "HeldBack")
    assert_equal(String(StreakChange.ProbeRefused), "ProbeRefused")
    assert_equal(String(StreakChange.Recovered), "Recovered")
    assert_false(RetryOutcome.Memory == RetryOutcome.HostMemory)
    assert_false(StreakChange.HeldBack == StreakChange.Recovered)


def test_each_kind_has_the_slot_the_text_writes_it_at() raises:
    """The slot of each variant is its place in the order the families write
    their series in."""
    assert_equal(RetryOutcome.HostMemory.slot(), 3)
    assert_equal(SubmitPhase.NoteInserted.slot(), 5)
    assert_equal(SubmitPhase.Validation.slot(), 0)
    assert_equal(AgentRoute.Heartbeat.slot(), 1)
    assert_equal(PlacementPass.IfChanged.slot(), 1)
    assert_equal(TablesFrom.Changed.slot(), 3)
    assert_equal(PlacedClass.MergeQueue.slot(), 2)
    assert_equal(PlacedClass.Other.slot(), 3)
    assert_equal(MemoryEnd.Never.slot(), -1)
    assert_equal(MemoryEnd.Final.slot(), 0)
    assert_equal(MemoryEnd.RetriedSucceeded.slot(), 2)
    assert_true(AgentRoute.Hello == AgentRoute.Hello)
    assert_false(SubmitPhase.Get == SubmitPhase.Admission)
    assert_false(PlacementPass.Always == PlacementPass.IfChanged)
    assert_false(TablesFrom.Store == TablesFrom.Kept)
    assert_false(PlacedClass.Release == PlacedClass.PrCheck)
    assert_false(MemoryEnd.Final == MemoryEnd.Never)


def main() raises:
    test_outcomes_and_changes_are_spelled_as_the_metric_spells_them()
    test_each_kind_has_the_slot_the_text_writes_it_at()
    print("test_kinds: PASS")
