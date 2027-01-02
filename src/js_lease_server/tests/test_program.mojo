# =============================================================================
# test_program.mojo: the program over its arguments, streams and signals
# (js_lease_server.program and js_lease_server.serve).
#
# The port of the cases of crates/js-lease-server/tests/server/binary.rs,
# binary_log_level.rs and ready_listen.rs that concern the listeners this
# program has, with the signals scripted and the clock manual:
#   * the verb `update-hook` reaches the hook before any flag is read, and
#     `job-store` is refused before any flag;
#   * `--version` goes to stdout with status 0, a bad flag and a refused
#     configuration to stderr with status 2 and nothing on stdout;
#   * an unserved flag is refused by name with status 2;
#   * a start serves until the stop and exits 0, writing `ready on` and
#     `listening on` with the kernel's ports;
#   * the listener lines, the warnings and the SIGHUP line follow the log level;
#   * an address in use is refused naming its flag, with status 2;
#   * the serving loop answers the readiness route while it runs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock, MonotonicClock

from js_config.program import configure

from js_server_update_hook.verb import StringOutput

from js_lease_server.gate import Phase
from js_lease_server.program import run_with
from js_lease_server.serve import start
from js_lease_server.signals import ScriptedSignals
from js_lease_server.testing import Client, MemoryFiles, ScriptedHook, body_of, get, start_args

comptime _STEPS = 400


def _run(
    args: List[String], mut signals: ScriptedSignals, mut out: StringOutput, mut err: StringOutput
) -> Int:
    return run_with(args, String("1.2.3"), MemoryFiles(), signals, ScriptedHook(), MonotonicClock(), out, err)


def _words(text: String) -> List[String]:
    var out = List[String]()
    for word in text.split(" "):
        out.append(String(word))
    return out^


def test_the_update_hook_verb_reaches_the_hook_before_any_flag() raises:
    """`update-hook` runs the hook and returns its status, reading no flag."""
    var hook = ScriptedHook()
    var signals = ScriptedSignals(0)
    var out = StringOutput()
    var err = StringOutput()
    var args = _words("update-hook --not-a-flag")
    var status = run_with(args, String("1.2.3"), MemoryFiles(), signals, hook, MonotonicClock(), out, err)
    assert_equal(status, 75)
    assert_equal(hook.count(), 1)
    assert_equal(out.text, "")
    assert_equal(err.text, "")
    assert_false(signals.installed)


def test_the_job_store_verb_is_refused_with_status_2() raises:
    """`job-store` writes its refusal to stderr, nothing to stdout, status 2."""
    var signals = ScriptedSignals(0)
    var out = StringOutput()
    var err = StringOutput()
    assert_equal(_run(_words("job-store"), signals, out, err), 2)
    assert_equal(
        err.text,
        "js-lease-server: job-store: the job-store cutover is not served by this release yet; the Rust release of"
        " js-lease-server serves it\n",
    )
    assert_equal(out.text, "")


def test_the_version_goes_to_stdout_with_status_0() raises:
    """`--version` prints to stdout and exits 0, leaving stderr empty."""
    var signals = ScriptedSignals(0)
    var out = StringOutput()
    var err = StringOutput()
    assert_equal(_run(_words("--version"), signals, out, err), 0)
    assert_true("1.2.3" in out.text, out.text)
    assert_equal(err.text, "")
    assert_false(signals.installed)


def test_a_bad_flag_goes_to_stderr_with_status_2() raises:
    """A flag the parser refuses exits 2 with stdout empty."""
    var signals = ScriptedSignals(0)
    var out = StringOutput()
    var err = StringOutput()
    assert_equal(_run(_words("--not-a-flag"), signals, out, err), 2)
    assert_equal(out.text, "")
    assert_true(err.text.byte_length() > 0)


def test_an_unserved_flag_is_refused_by_name_with_status_2() raises:
    """A start that asks for a store with no job service is refused naming
    `--store` before any handler is installed or any address printed."""
    var signals = ScriptedSignals(0)
    var out = StringOutput()
    var err = StringOutput()
    var extra = List[String]()
    extra.append("--store")
    extra.append("/p/store")
    extra.append("--allow-sqlite-store")
    assert_equal(_run(start_args(extra), signals, out, err), 2)
    assert_equal(
        err.text,
        "js-lease-server: --store: a store without the job service is not served by this release yet; the Rust"
        " release of js-lease-server serves it\n",
    )
    assert_equal(out.text, "")
    assert_false(signals.installed)


def test_a_start_serves_until_the_stop_and_exits_0() raises:
    """A start with a ready and a metrics listener writes `ready on` and
    `listening on` to stdout, the listener lines to stderr, and exits 0."""
    var signals = ScriptedSignals(3)
    var out = StringOutput()
    var err = StringOutput()
    var extra = List[String]()
    extra.append("--ready-listen")
    extra.append("127.0.0.1:0")
    extra.append("--metrics-listen")
    extra.append("127.0.0.1:0")
    assert_equal(_run(start_args(extra), signals, out, err), 0)
    assert_true(signals.installed)
    var lines = out.text.split("\n")
    assert_true(String(lines[0]).startswith("ready on 127.0.0.1:"), out.text)
    assert_true(String(lines[1]).startswith("listening on 127.0.0.1:"), out.text)
    assert_false("127.0.0.1:0\n" in out.text)
    assert_true("INFO starting 1.2.3\n" in err.text, err.text)
    assert_true("INFO serving the readiness route addr=127.0.0.1:" in err.text, err.text)
    assert_true("INFO serving the metrics addr=127.0.0.1:" in err.text, err.text)
    assert_false("listening on" in err.text)
    assert_false("listening for" in err.text)


def test_the_log_level_and_the_warnings_and_the_hangup_line() raises:
    """With `--log-level warn` the INFO lines are not written; a SIGHUP of a
    server without TLS logs that there is nothing to reload, and the warnings of
    the configuration are logged."""
    var signals = ScriptedSignals(2, hangup=True)
    var out = StringOutput()
    var err = StringOutput()
    var extra = List[String]()
    extra.append("--log-level")
    extra.append("warn")
    assert_equal(_run(start_args(extra), signals, out, err), 0)
    assert_false("INFO" in err.text, err.text)
    assert_equal(
        err.text,
        "WARN --tls-cert: the server was started without TLS, so there is nothing to reload\n",
    )


def test_a_listener_that_cannot_be_bound_is_refused_naming_its_flag() raises:
    """A `--metrics-listen` address this host does not hold (a private one)
    exits 2 naming the flag, with stdout empty."""
    var signals = ScriptedSignals(0)
    var out = StringOutput()
    var err = StringOutput()
    var extra = List[String]()
    extra.append("--metrics-listen")
    extra.append("10.255.255.254:0")
    assert_equal(_run(start_args(extra), signals, out, err), 2)
    assert_true("\njs-lease-server: --metrics-listen: " in err.text, err.text)
    assert_equal(out.text, "")


def test_the_loop_answers_the_readiness_route_while_it_runs() raises:
    """A started server answers `/readyz` ready, and `draining` from the drain
    on."""
    var extra = List[String]()
    extra.append("--ready-listen")
    extra.append("127.0.0.1:0")
    var config = configure(start_args(extra), String("1.2.3"), MemoryFiles())
    var out = StringOutput()
    var err = StringOutput()
    var listeners = start(config, String("1.2.3"), ManualClock(), out, err)
    var port = listeners.ready.value().local_port()
    var client = Client(port)
    client.send(get("/readyz"))
    for _ in range(_STEPS):
        listeners.step()
        client.pull()
        if client.answered():
            break
    assert_equal(body_of(client.text()), "ready")
    listeners.drain(ManualClock())
    assert_true(listeners.gate.phase() == Phase.Draining)


def main() raises:
    test_the_update_hook_verb_reaches_the_hook_before_any_flag()
    test_the_job_store_verb_is_refused_with_status_2()
    test_the_version_goes_to_stdout_with_status_0()
    test_a_bad_flag_goes_to_stderr_with_status_2()
    test_an_unserved_flag_is_refused_by_name_with_status_2()
    test_a_start_serves_until_the_stop_and_exits_0()
    test_the_log_level_and_the_warnings_and_the_hangup_line()
    test_a_listener_that_cannot_be_bound_is_refused_naming_its_flag()
    test_the_loop_answers_the_readiness_route_while_it_runs()
    print("test_program: PASS")
