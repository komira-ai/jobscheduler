# =============================================================================
# test_golden_events.mojo: the text of the events of the known fixture is the
# recorder's part of the Rust golden.
#
# The golden is crates/js-lease-server/src/metrics/golden.prom, staged from
# there (`test_data` of the package's BUCK). The events are those of the Rust
# fixture (`fixture` of tests.rs), told as `js_server_metrics.testing` tells
# them; the part of the golden from `js_job_placements_total` up to the first
# family of the hosts is what the recorder writes, byte for byte.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_server_metrics import Recorder
from js_server_metrics.testing import feed_known_events

comptime _GOLDEN = "golden/golden.prom"
comptime _FIRST = "# HELP js_job_placements_total "
comptime _NEXT = "# HELP js_host_cpu_booked_millicores "


def _golden() raises -> String:
    with open(_GOLDEN, "r") as f:
        return f.read()


def test_the_events_of_the_known_fixture_are_written_as_the_golden_writes_them() raises:
    """The families of the recorder told the events of the fixture are, byte
    for byte, the part of the Rust golden between the jobs of the snapshot and
    the hosts of the snapshot."""
    var recorder = Recorder()
    feed_known_events(recorder)
    var text = String()
    recorder.write(text)
    var golden = _golden()
    var found_from = golden.find(_FIRST)
    var found_to = golden.find(_NEXT)
    assert_true(Bool(found_from) and Bool(found_to))
    var from_at = found_from.value()
    var to_at = found_to.value()
    assert_true(from_at > 0 and to_at > from_at)
    var bytes = golden.as_bytes()
    var want = String(StringSlice(unsafe_from_utf8=bytes[from_at:to_at]))
    assert_equal(text, want)


def main() raises:
    test_the_events_of_the_known_fixture_are_written_as_the_golden_writes_them()
    print("test_golden_events: PASS")
