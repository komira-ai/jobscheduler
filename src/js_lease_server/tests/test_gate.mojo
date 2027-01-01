# =============================================================================
# test_gate.mojo: the phases of the readiness route (js_lease_server.gate), the
# levels of the program's log (js_lease_server.log) and the scripted signals.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.numbers import LogLevel
from js_server_update_hook.verb import StringOutput

from js_lease_server.gate import Gate, Phase, phase_reply, sizes_reply
from js_lease_server.log import log, shown
from js_lease_server.signals import ScriptedSignals, SignalSource, SystemSignals


def test_each_phase_has_its_status_and_body() raises:
    """Starting and draining are 503 `starting` and `draining`; ready is 200
    `ready`."""
    assert_equal(phase_reply(Phase.Starting).status, 503)
    assert_equal(phase_reply(Phase.Starting).body, "starting")
    assert_equal(phase_reply(Phase.Ready).status, 200)
    assert_equal(phase_reply(Phase.Ready).body, "ready")
    assert_equal(phase_reply(Phase.Draining).status, 503)
    assert_equal(phase_reply(Phase.Draining).body, "draining")
    assert_equal(sizes_reply().status, 200)
    assert_equal(sizes_reply().body, "nothing to teach")


def test_a_copy_of_the_gate_shares_its_phase() raises:
    """Setting the phase on one copy is seen through the other."""
    var gate = Gate(Phase.Starting)
    var other = gate.copy()
    assert_true(other.phase() == Phase.Starting)
    gate.set(Phase.Ready)
    assert_true(other.phase() == Phase.Ready)
    assert_true(other.phase() != Phase.Draining)


def test_a_line_is_written_at_or_above_the_floor_only() raises:
    """With the floor at `warn` an ERROR and a WARN line are written and an
    INFO, DEBUG or TRACE line is not; with `trace` all are."""
    assert_true(shown(LogLevel.Warn, LogLevel.Error))
    assert_true(shown(LogLevel.Warn, LogLevel.Warn))
    assert_false(shown(LogLevel.Warn, LogLevel.Info))
    assert_false(shown(LogLevel.Warn, LogLevel.Debug))
    assert_false(shown(LogLevel.Warn, LogLevel.Trace))
    assert_true(shown(LogLevel.Trace, LogLevel.Trace))
    var err = StringOutput()
    log(err, LogLevel.Info, LogLevel.Error, "a")
    log(err, LogLevel.Info, LogLevel.Warn, "b")
    log(err, LogLevel.Info, LogLevel.Info, "c")
    log(err, LogLevel.Info, LogLevel.Debug, "d")
    log(err, LogLevel.Trace, LogLevel.Trace, "e")
    assert_equal(err.text, "ERROR a\nWARN b\nINFO c\nTRACE e\n")
    log(err, LogLevel.Trace, LogLevel.Debug, "f")
    assert_true(err.text.endswith("DEBUG f\n"))


def test_scripted_signals_stop_after_their_polls() raises:
    """A script stops from the poll after `stop_after` and counts its polls."""
    var signals = ScriptedSignals(2, hangup=True)
    assert_false(signals.installed)
    signals.install()
    assert_true(signals.installed)
    assert_false(signals.stop_requested())
    assert_false(signals.stop_requested())
    assert_true(signals.stop_requested())
    assert_true(signals.hangup_seen())
    var quiet = ScriptedSignals(0)
    assert_false(quiet.hangup_seen())


def test_the_real_signals_are_quiet_until_one_arrives() raises:
    """With no signal sent, the process's stop and hangup flags are unset."""
    var signals = SystemSignals()
    signals.install()
    assert_false(signals.stop_requested())
    assert_false(signals.hangup_seen())


def main() raises:
    test_each_phase_has_its_status_and_body()
    test_a_copy_of_the_gate_shares_its_phase()
    test_a_line_is_written_at_or_above_the_floor_only()
    test_scripted_signals_stop_after_their_polls()
    test_the_real_signals_are_quiet_until_one_arrives()
    print("test_gate: PASS")
