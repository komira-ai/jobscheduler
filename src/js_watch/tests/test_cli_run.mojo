# =============================================================================
# test_cli_run.mojo: the whole `run` command, with nothing real behind it.
#
# The port of `run_wires_the_cloud_the_status_and_the_sink_and_stops_after_its_ticks`
# of crates/js-watch/tests/cli.rs, and of the `--ticks 0` rule of section 4.2
# of the port plan. The cloud and the status page are ports nothing listens
# on; the alert receiver is a loopback server on a port the system picks.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_alert import Receiver, ReceiverLeg
from js_watch import MemoryOutput, RecordingSleeper, run_with

comptime _HOOK: String = "https://hook.example.org/x"


def _scratch(name: String) raises -> String:
    """A new directory `name` in the run's scratch directory."""
    var path = test_tmpdir() + "/watch_cli_" + name
    _ = mkdirat(at_cwd(), path, 0o700)
    return path^


def _file(dir: String, name: String, text: String, mode: Int) raises -> String:
    """A file `name` in `dir` holding `text`, with exactly `mode`."""
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(text.as_bytes())
    fchmod(file.raw(), mode)
    file.close()
    return path^


def _text_of(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _replace_first(text: String, old: String, new: String) raises -> String:
    var at = text.find(old).or_else(-1)
    if at < 0:
        raise Error(String(old, " not found"))
    return String(text[byte=0:at], new, text[byte = at + old.byte_length() : text.byte_length()])


def _closed() raises -> String:
    """An address nothing listens on: a receiver's, given up before the call."""
    var receiver = Receiver.start(200)
    return String("http://127.0.0.1:", Int(receiver.port()))


def _args(*words: String) -> List[String]:
    var all = List[String]()
    for word in words:
        all.append(word.copy())
    return all^


@fieldwise_init
struct _Ran(Copyable, Movable):
    """What one run of the program did: its exit status, what it wrote to its
    two streams and the pauses it made, in nanoseconds."""

    var code: Int
    var out: String
    var err: String
    var sleeps: List[UInt64]


struct _Leg(ReceiverLeg):
    """One run of the program, made on the thread that is not serving."""

    var args: List[String]
    var out: MemoryOutput
    var err: MemoryOutput
    var sleeper: RecordingSleeper
    var code: Int

    def __init__(out self, args: List[String]):
        self.args = args.copy()
        self.out = MemoryOutput()
        self.err = MemoryOutput()
        self.sleeper = RecordingSleeper()
        self.code = -1

    def run(mut self) raises:
        self.code = run_with(self.args.copy(), self.out.copy(), self.err.copy(), self.sleeper)

    def ran(self) -> _Ran:
        return _Ran(self.code, self.out.text(), self.err.text(), self.sleeper.sleeps())


def _exec(args: List[String]) raises -> _Ran:
    """Runs the program with `args` (those after its name)."""
    var leg = _Leg(args)
    leg.run()
    return leg.ran()


def _exec_during(mut receiver: Receiver, args: List[String]) raises -> _Ran:
    """Runs the program with `args` while `receiver` serves."""
    var leg = _Leg(args)
    receiver.during(leg)
    return leg.ran()


@fieldwise_init
struct _Parts(Copyable, Movable):
    """The URLs and the extra lines of one configuration."""

    var lambda_url: String
    var status: String
    var hook: String
    var extra: String


def _config(dir: String, parts: _Parts) raises -> String:
    var key = _file(dir, "key", "fixture-key\n", 0o600)
    var token = _file(dir, "token", "hook-token\n", 0o600)
    var text = String(
        'scheduler_id = "sched-one"\ncloud = "lambda"\nstatus_url = "',
        parts.status,
        '"\n',
        parts.extra,
        '\n[lambda]\napi_key_file = "',
        key,
        '"\napi_url = "',
        parts.lambda_url,
        '"\n\n[alerts]\nwebhook_url = "',
        parts.hook,
        '"\nwebhook_token_file = "',
        token,
        '"\n',
    )
    return _file(dir, "watch.toml", text, 0o600)


def _offline(dir: String, hook: String, extra: String) raises -> String:
    """A configuration whose cloud and status page are closed ports."""
    return _config(dir, _Parts(_closed(), _closed(), hook, extra))


def _without_token_line(text: String) -> String:
    """`text` without the `webhook_token_file` line."""
    var kept = String()
    var lines = text.split("\n")
    for i in range(len(lines)):
        if not String(lines[i]).startswith("webhook_token_file"):
            kept += lines[i]
            if i + 1 < len(lines):
                kept += "\n"
    return kept^


def _hook_of(receiver: Receiver) -> String:
    return String("http://", receiver.addr(), "/alert")


def test_run_wires_the_cloud_the_status_and_the_sink_and_stops_after_its_ticks() raises:
    var dir = _scratch("run")
    var receiver = Receiver.start(200)
    var file = _offline(dir, _hook_of(receiver), "interval_secs = 9")
    var ran = _exec_during(receiver, _args("run", "--config", file, "--ticks", "2"))
    assert_equal(ran.code, 0, ran.err)
    assert_equal(len(ran.sleeps), 1)
    assert_equal(ran.sleeps[0], 9_000_000_000)
    var seen = receiver.requests()
    assert_equal(len(seen), 2)
    for i in range(len(seen)):
        assert_equal(seen[i].method, "POST")
        assert_equal(seen[i].path, "/alert")
        assert_equal(seen[i].header("authorization").value(), "Bearer hook-token")
        assert_true('"source":"js-watch"' in seen[i].body, seen[i].body)
    assert_true('"key":"list:lambda"' in seen[0].body, seen[0].body)
    assert_true('"key":"sweep:lambda"' in seen[1].body, seen[1].body)

    var one = _exec_during(receiver, _args("run", "--config", file, "--ticks", "1"))
    assert_equal(one.code, 0, one.err)
    assert_equal(len(one.sleeps), 0)

    # Without a token file the alert goes out with no authorization header.
    var bare = _file(dir, "bare.toml", _without_token_line(_text_of(file)), 0o600)
    var before = len(receiver.requests())
    var again = _exec_during(receiver, _args("run", "--config", bare, "--ticks", "1"))
    assert_equal(again.code, 0, again.err)
    var after = receiver.requests()
    assert_equal(len(after), before + 2)
    assert_false(after[before].header("authorization"))


def test_ticks_zero_runs_one_tick_and_pauses_never() raises:
    var dir = _scratch("zero")
    var receiver = Receiver.start(200)
    var file = _offline(dir, _hook_of(receiver), "interval_secs = 9")
    var ran = _exec_during(receiver, _args("run", "--config", file, "--ticks", "0"))
    assert_equal(ran.code, 0, ran.err)
    assert_equal(len(ran.sleeps), 0)
    assert_equal(len(receiver.requests()), 2)


def test_three_ticks_pause_twice_by_the_interval_between_them() raises:
    var dir = _scratch("three")
    var receiver = Receiver.start(200)
    var file = _offline(dir, _hook_of(receiver), "interval_secs = 4")
    var ran = _exec_during(receiver, _args("run", "--config", file, "--ticks", "3"))
    assert_equal(ran.code, 0, ran.err)
    assert_equal(len(ran.sleeps), 2)
    assert_equal(ran.sleeps[0], 4_000_000_000)
    assert_equal(ran.sleeps[1], 4_000_000_000)
    # The alerts of the first tick hold at the next two: each is sent once.
    assert_equal(len(receiver.requests()), 2)


def test_a_receiver_that_refuses_does_not_stop_the_run() raises:
    var dir = _scratch("refusing")
    var receiver = Receiver.start(500)
    var file = _offline(dir, _hook_of(receiver), "")
    var ran = _exec_during(receiver, _args("run", "--config", file, "--ticks", "1"))
    assert_equal(ran.code, 0, ran.err)
    assert_equal(len(receiver.requests()), 2)


def main() raises:
    test_run_wires_the_cloud_the_status_and_the_sink_and_stops_after_its_ticks()
    test_ticks_zero_runs_one_tick_and_pauses_never()
    test_three_ticks_pause_twice_by_the_interval_between_them()
    test_a_receiver_that_refuses_does_not_stop_the_run()
    print("test_cli_run: PASS")
