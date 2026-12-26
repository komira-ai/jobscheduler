# =============================================================================
# test_host_mark.mojo: `HostMark` (how a host is set aside) and `HostState`
# (where a host's session stands).
#
# The Rust files crates/js-types/src/host_mark.rs and host_state.rs hold no
# tests; these cases show what each enum is: four marks and three states,
# told apart, equal to themselves, and written as their Rust names.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import HostMark, HostState


def test_each_host_mark_is_written_as_its_name() raises:
    """Each mark writes its variant name."""
    assert_equal(String(HostMark.Reserved), "Reserved")
    assert_equal(String(HostMark.Held), "Held")
    assert_equal(String(HostMark.Draining), "Draining")
    assert_equal(String(HostMark.Releasing), "Releasing")


def test_host_marks_are_told_apart() raises:
    """A mark equals itself and no other of the four."""
    var marks: List[HostMark] = [
        HostMark.Reserved,
        HostMark.Held,
        HostMark.Draining,
        HostMark.Releasing,
    ]
    for i in range(len(marks)):
        for j in range(len(marks)):
            assert_equal(marks[i] == marks[j], i == j, String(i) + " " + String(j))
            assert_equal(marks[i] != marks[j], i != j, String(i) + " " + String(j))


def test_each_host_state_is_written_as_its_name() raises:
    """Each state writes its variant name."""
    assert_equal(String(HostState.Awaiting), "Awaiting")
    assert_equal(String(HostState.Live), "Live")
    assert_equal(String(HostState.Lost), "Lost")


def test_host_states_are_told_apart() raises:
    """A state equals itself and no other of the three."""
    var states: List[HostState] = [HostState.Awaiting, HostState.Live, HostState.Lost]
    for i in range(len(states)):
        for j in range(len(states)):
            assert_equal(states[i] == states[j], i == j, String(i) + " " + String(j))
            assert_equal(states[i] != states[j], i != j, String(i) + " " + String(j))


def test_a_host_mark_or_state_copies_as_the_same_value() raises:
    """A copy of a mark or a state is equal to the original."""
    var mark = HostMark.Draining
    var copy = mark
    assert_true(copy == HostMark.Draining)
    assert_false(copy == HostMark.Releasing)
    var state = HostState.Lost
    var copied = state
    assert_true(copied == HostState.Lost)
    assert_false(copied == HostState.Live)


def main() raises:
    test_each_host_mark_is_written_as_its_name()
    test_host_marks_are_told_apart()
    test_each_host_state_is_written_as_its_name()
    test_host_states_are_told_apart()
    test_a_host_mark_or_state_copies_as_the_same_value()
    print("test_host_mark: PASS")
