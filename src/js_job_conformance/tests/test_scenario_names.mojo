# =============================================================================
# test_scenario_names.mojo: the scenarios and their order are Rust's.
#
# `scenario_names` (suite.mojo) is a list kept by hand beside the scenario
# functions; Rust's `Scenario::ALL` (crates/js-conformance/src/jobs/scenarios.rs)
# names every scenario once, in the order a run takes them. This test reads that
# list from the Rust file (the test's `test_data` puts it at `scenarios.rs`) and
# holds the Mojo list to it: the same names, in the same order.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_true

from js_job_conformance.suite import SCENARIO_COUNT, scenario_names


def _rust_names() raises -> List[String]:
    """The names `Scenario::ALL` holds, in its order: one `Scenario::<Name>,`
    a line, up to the line that closes the array."""
    var text = Path("scenarios.rs").read_text()
    var start = text.find("pub const ALL: [Scenario;").or_else(-1)
    if start < 0:
        raise Error("scenarios.rs: no `pub const ALL` list")
    var names = List[String]()
    var lines = text[byte = start:].split("\n")
    for i in range(1, len(lines)):
        var line = String(String(lines[i]).strip())
        if line.startswith("]"):
            return names^
        if not line.startswith("Scenario::") or not line.endswith(","):
            raise Error("scenarios.rs: an entry that is not a scenario: " + line)
        names.append(String(line[byte = 10 : line.byte_length() - 1]))
    raise Error("scenarios.rs: the list is not closed")


def test_the_scenarios_are_the_rust_suites_in_its_order() raises:
    """`scenario_names` is `Scenario::ALL` of the Rust suite: the same names in
    the same order, and `SCENARIO_COUNT` of them. Catches a scenario the port
    leaves out, one misspelled against Rust, two swapped, or one Rust does
    not have."""
    var rust = _rust_names()
    var mojo = scenario_names()
    assert_true(len(rust) > 0, "the Rust list is empty")
    assert_equal(len(mojo), SCENARIO_COUNT)
    assert_equal(len(mojo), len(rust))
    for i in range(len(rust)):
        assert_equal(mojo[i], rust[i])


def main() raises:
    test_the_scenarios_are_the_rust_suites_in_its_order()
    print("test_scenario_names: PASS")
