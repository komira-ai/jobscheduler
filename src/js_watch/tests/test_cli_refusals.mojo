# =============================================================================
# test_cli_refusals.mojo: the command line of `js-watch`: usage failures, and
# every input `run` and `abort` refuse before they dial anything.
#
# The port of `help_succeeds_and_a_usage_error_exits_2`,
# `run_refuses_what_it_cannot_use_before_it_starts` and
# `abort_refuses_a_bad_id_and_fails_when_the_account_cannot_be_listed` of
# crates/js-watch/tests/cli.rs, and of the `run --config bare` case of
# `a_bad_file_is_refused_by_name`. The cloud and the status page are ports
# nothing listens on; nothing leaves 127.0.0.1.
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


def test_help_succeeds_and_a_usage_error_exits_2() raises:
    var help = _exec(_args("--help"))
    assert_equal(help.code, 0)
    assert_true("run" in help.out and "abort" in help.out, help.out)
    assert_equal(help.err, "")
    var none = _exec(List[String]())
    assert_equal(none.code, 2)
    assert_true("Usage" in none.err, none.err)
    assert_equal(none.out, "")
    var cloud = _exec(_args("abort", "--config", "x", "--cloud", "nowhere", "--scheduler-id", "s"))
    assert_equal(cloud.code, 2)
    assert_equal(cloud.out, "")


def test_a_flag_or_a_command_the_program_does_not_know_is_a_usage_error() raises:
    var typo = _exec(_args("run", "--confg", "x"))
    assert_equal(typo.code, 2)
    assert_true("Usage" in typo.err, typo.err)
    var command = _exec(_args("stop"))
    assert_equal(command.code, 2)
    var ticks = _exec(_args("run", "--config", "x", "--ticks", "many"))
    assert_equal(ticks.code, 2)
    var missing = _exec(_args("run"))
    assert_equal(missing.code, 2)
    assert_equal(missing.out, "")
    assert_equal(len(missing.sleeps), 0)


def test_run_refuses_what_it_cannot_use_before_it_starts() raises:
    var dir = _scratch("refuse")
    var hook = String("https://hook.example.org/SECRET")
    var good = _offline(dir, hook, "")
    var text = _text_of(good)
    var cases = List[String]()
    cases.append(
        _file(dir, "a.toml", _replace_first(text, 'scheduler_id = "sched-one"', 'scheduler_id = "bad id!"'), 0o600)
    )
    cases.append(_file(dir, "b.toml", _replace_first(text, "http://", "ftp://"), 0o600))
    cases.append(_file(dir, "c.toml", _replace_first(text, hook, "http://10.0.0.5/hook"), 0o600))
    cases.append(_file(dir, "e.toml", _replace_first(text, "/key", "/no-such-key"), 0o600))
    cases.append(_file(dir, "f.toml", _replace_first(text, "/token", "/no-such-token"), 0o600))
    for i in range(len(cases)):
        var ran = _exec(_args("run", "--config", cases[i], "--ticks", "1"))
        assert_equal(ran.code, 2, cases[i] + ": " + ran.err)
        assert_false("SECRET" in ran.err, ran.err)
        assert_equal(len(ran.sleeps), 0)
        assert_true(ran.err.startswith("js-watch: "), ran.err)
    # A key file that others can read is refused like the lease server's.
    _ = _file(dir, "key", "fixture-key\n", 0o644)
    var readable = _exec(_args("run", "--config", good, "--ticks", "1"))
    assert_equal(readable.code, 2, readable.err)
    assert_equal(len(readable.sleeps), 0)
    _ = _file(dir, "key", "fixture-key\n", 0o600)
    # And a plain-http API address that is not loopback.
    var remote = _file(
        dir,
        "g.toml",
        _replace_first(text, 'api_url = "http://127.0.0.1', 'api_url = "http://10.0.0.5'),
        0o600,
    )
    var plain = _exec(_args("run", "--config", remote, "--ticks", "1"))
    assert_equal(plain.code, 2, plain.err)
    assert_equal(len(plain.sleeps), 0)


def test_a_refusal_is_one_line_with_the_program_name_and_the_reason() raises:
    var dir = _scratch("one_line")
    var missing = dir + "/absent.toml"
    var ran = _exec(_args("run", "--config", missing, "--ticks", "1"))
    assert_equal(ran.code, 2)
    assert_equal(ran.out, "")
    assert_true(ran.err.startswith(String("js-watch: ", missing, ": cannot be read: ")), ran.err)
    assert_true(ran.err.endswith("\n"))
    assert_equal(len(ran.err.split("\n")), 2)
    var bad_id = _offline(dir, _HOOK, "")
    var text = _text_of(bad_id)
    var odd = _file(dir, "odd.toml", _replace_first(text, "sched-one", "bad id!"), 0o600)
    var id = _exec(_args("run", "--config", odd))
    assert_equal(id.err, "js-watch: an id is 1 to 64 letters, digits, '.', '_' or '-'\n")


def test_run_without_a_lambda_table_says_so() raises:
    var dir = _scratch("no_lambda")
    var bare = _file(
        dir,
        "bare.toml",
        'scheduler_id = "s"\ncloud = "lambda"\nstatus_url = "http://127.0.0.1:1"\n[alerts]\nwebhook_url = "https://h.example.org"\n',
        0o600,
    )
    var ran = _exec(_args("run", "--config", bare))
    assert_equal(ran.code, 2)
    assert_true("[lambda] is required" in ran.err, ran.err)
    assert_equal(len(ran.sleeps), 0)


def test_abort_refuses_a_bad_id_and_fails_when_the_account_cannot_be_listed() raises:
    var dir = _scratch("abort_fail")
    var file = _offline(dir, _HOOK, "")
    var down = _exec(
        _args("abort", "--config", file, "--cloud", "lambda", "--scheduler-id", "sched-one", "--apply")
    )
    assert_equal(down.code, 1)
    assert_equal(down.out, "")
    assert_true(down.err.startswith("js-watch: "), down.err)
    # An id other than the one the file names is refused, whatever it is.
    var other = _exec(
        _args("abort", "--config", file, "--cloud", "lambda", "--scheduler-id", "someone-else")
    )
    assert_equal(other.code, 2, other.err)
    assert_equal(
        other.err,
        (
            "js-watch: --scheduler-id someone-else differs from scheduler_id sched-one in the configuration; an abort"
            " is for the scheduler the file names\n"
        ),
    )
    # The same id, if it is not an id at all.
    var text = _text_of(file)
    var odd = _file(dir, "odd.toml", _replace_first(text, "sched-one", "bad id!"), 0o600)
    var bad = _exec(_args("abort", "--config", odd, "--cloud", "lambda", "--scheduler-id", "bad id!"))
    assert_equal(bad.code, 2, bad.err)
    assert_false("differs" in bad.err, bad.err)
    var bare = _file(
        dir,
        "bare.toml",
        'scheduler_id = "s"\ncloud = "lambda"\nstatus_url = "http://127.0.0.1:1"\n[alerts]\nwebhook_url = "https://h.example.org"\n',
        0o600,
    )
    var none = _exec(_args("abort", "--config", bare, "--cloud", "lambda", "--scheduler-id", "s"))
    assert_equal(none.code, 2, none.err)

    var absent = dir + "/absent.toml"
    var missing = _exec(_args("abort", "--config", absent, "--cloud", "lambda", "--scheduler-id", "sched-one"))
    assert_equal(missing.code, 2, missing.err)
    var no_key = _file(dir, "no-key.toml", _replace_first(text, "/key", "/no-such-key"), 0o600)
    var nokey = _exec(_args("abort", "--config", no_key, "--cloud", "lambda", "--scheduler-id", "sched-one"))
    assert_equal(nokey.code, 2, nokey.err)
    var remote = _file(
        dir,
        "remote.toml",
        _replace_first(text, 'api_url = "http://127.0.0.1', 'api_url = "http://10.0.0.5'),
        0o600,
    )
    var plain = _exec(_args("abort", "--config", remote, "--cloud", "lambda", "--scheduler-id", "sched-one"))
    assert_equal(plain.code, 2, plain.err)


def main() raises:
    test_help_succeeds_and_a_usage_error_exits_2()
    test_a_flag_or_a_command_the_program_does_not_know_is_a_usage_error()
    test_run_refuses_what_it_cannot_use_before_it_starts()
    test_a_refusal_is_one_line_with_the_program_name_and_the_reason()
    test_run_without_a_lambda_table_says_so()
    test_abort_refuses_a_bad_id_and_fails_when_the_account_cannot_be_listed()
    print("test_cli_refusals: PASS")
