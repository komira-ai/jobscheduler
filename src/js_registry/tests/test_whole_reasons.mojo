# Ported from the inline tests of crates/js-registry/src/whole/reasons.rs.
# Difference: Rust indexes the table by the reason's position; a Mojo reason has
# none, so the first test checks that each reason finds its own row and that no
# two reasons share a position in the table.

from std.testing import assert_equal, assert_true

from js_registry.whole import Cause, rows
from js_wire import RefusalReason


# (ported)
def test_rows_sit_at_their_reasons_position() raises:
    var table = rows()
    assert_equal(len(table), 5)
    for i in range(len(table)):
        assert_true(Cause.Refused(table[i].reason).row() == table[i].row)
        for j in range(i + 1, len(table)):
            assert_true(table[i].reason != table[j].reason)


# (ported)
def test_a_timeout_acts_as_setup_failed() raises:
    assert_true(Cause.Timeout().row() == Cause.Refused(RefusalReason.SetupFailed).row())


def main() raises:
    test_rows_sit_at_their_reasons_position()
    test_a_timeout_acts_as_setup_failed()
    print("test_whole_reasons: PASS")
