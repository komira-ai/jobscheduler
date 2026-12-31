# =============================================================================
# test_cli_abort.mojo: the whole `abort` command, against a loopback stand-in
# for Lambda's API.
#
# The port of `abort_prints_a_plan_and_fails_loudly_when_a_stop_is_not_confirmed`
# of crates/js-watch/tests/cli.rs. The stand-in answers one status and one
# body to every request and records each request; the other addresses are
# ports nothing listens on.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_alert import Receiver, ReceiverLeg
from js_elastic import AcquireId, HostName, SchedulerId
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


def _abort_args(file: String, *extra: String) -> List[String]:
    """The arguments of `abort` for `sched-one` with the configuration at
    `file`, and `extra` after them."""
    var all = _args("abort", "--config", file, "--cloud", "lambda", "--scheduler-id", "sched-one")
    for word in extra:
        all.append(word.copy())
    return all^


def _one_instance() raises -> String:
    """The body of `GET /instances` with one running instance of `sched-one` in
    `region-a`."""
    var name = HostName.derive(SchedulerId.new("sched-one"), AcquireId.new("a"))
    return String(
        '{"data":[{"id":"i-aaa","name":"',
        name.as_str(),
        '","status":"active","region":{"name":"region-a"},"instance_type":{"name":"gpu_1x_sample"},',
        '"tags":[{"key":"jobscheduler:scheduler","value":"sched-one"},{"key":"jobscheduler:acquire","value":"a"}]}],',
        '"page_token":null}',
    )


def _config_for(dir: String, account: Receiver) raises -> String:
    return _config(
        dir,
        _Parts(String("http://", account.addr()), _closed(), _HOOK, ""),
    )


def test_abort_prints_a_plan_and_fails_loudly_when_a_stop_is_not_confirmed() raises:
    var dir = _scratch("abort")
    var account = Receiver.start_with(200, '{"data":[],"page_token":null}')
    var file = _config_for(dir, account)
    var empty = _exec_during(account, _abort_args(file))
    assert_equal(empty.code, 0, empty.err)
    assert_true("total: 0 instance(s)" in empty.out, empty.out)

    var listed = Receiver.start_with(200, _one_instance())
    var with_one = _config_for(dir, listed)
    var dry = _exec_during(listed, _abort_args(with_one))
    assert_equal(dry.code, 0, dry.err)
    assert_true("would stop i-aaa gpu_1x_sample region-a" in dry.out, dry.out)
    var seen = listed.requests()
    assert_true(len(seen) > 0)
    for i in range(len(seen)):
        assert_equal(seen[i].method, "GET")

    var apply = _exec_during(listed, _abort_args(with_one, "--apply"))
    assert_equal(apply.code, 1)
    assert_true("FAILED i-aaa" in apply.out, apply.out)
    assert_true("1 instance(s) were not stopped" in apply.err, apply.err)


def test_the_dry_run_and_the_failed_apply_print_the_lines_of_the_abort() raises:
    var dir = _scratch("lines")
    var listed = Receiver.start_with(200, _one_instance())
    var file = _config_for(dir, listed)
    var dry = _exec_during(listed, _abort_args(file))
    assert_equal(
        dry.out,
        (
            "abort (dry run): cloud lambda, scheduler sched-one\n"
            "would stop i-aaa gpu_1x_sample region-a price unknown\n"
            "total: 1 instance(s), 0.00 USD/hour (1 without a price)\n"
            "dry run: nothing was stopped; run again with --apply to stop them\n"
        ),
    )
    assert_equal(dry.err, "")
    var apply = _exec_during(listed, _abort_args(file, "--apply"))
    assert_equal(
        apply.out,
        (
            "abort (APPLY): cloud lambda, scheduler sched-one\n"
            "stopping i-aaa gpu_1x_sample region-a price unknown\n"
            "  FAILED i-aaa: no answer; run the abort again\n"
            "total: 1 instance(s), 0.00 USD/hour (1 without a price)\n"
            "stopped 0, failed 1; list again to see them gone\n"
        ),
    )
    assert_equal(apply.err, "js-watch: 1 instance(s) were not stopped; run it again\n")


def test_a_dry_run_of_an_empty_account_succeeds_and_prints_a_zero_total() raises:
    var dir = _scratch("empty")
    var account = Receiver.start_with(200, '{"data":[],"page_token":null}')
    var file = _config_for(dir, account)
    var ran = _exec_during(account, _abort_args(file))
    assert_equal(ran.code, 0, ran.err)
    assert_equal(
        ran.out,
        (
            "abort (dry run): cloud lambda, scheduler sched-one\n"
            "total: 0 instance(s), 0.00 USD/hour (0 without a price)\n"
            "dry run: nothing was stopped; run again with --apply to stop them\n"
        ),
    )


def test_an_account_that_answers_an_error_ends_the_abort_with_the_reason() raises:
    var dir = _scratch("denied")
    var account = Receiver.start_with(403, '{"error":{"code":"global/forbidden"}}')
    var file = _config_for(dir, account)
    var ran = _exec_during(account, _abort_args(file, "--apply"))
    assert_equal(ran.code, 1)
    assert_equal(ran.out, "")
    assert_equal(ran.err, "js-watch: the API answered 403 global/forbidden\n")
    for each in account.requests():
        assert_equal(each.method, "GET")


def main() raises:
    test_abort_prints_a_plan_and_fails_loudly_when_a_stop_is_not_confirmed()
    test_the_dry_run_and_the_failed_apply_print_the_lines_of_the_abort()
    test_a_dry_run_of_an_empty_account_succeeds_and_prints_a_zero_total()
    test_an_account_that_answers_an_error_ends_the_abort_with_the_reason()
    print("test_cli_abort: PASS")
