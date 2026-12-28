# The log of a finished container, ported from crates/js-agent/src/cli_runtime/logs.rs and
# crates/js-agent/tests/agent/cli_runtime/logs.rs: the flags that bound the log on the host, the tail of the
# two streams as text (each at most `MAX_LOG_STREAM_LEN` bytes of UTF-8, cut at a character boundary,
# invalid bytes replaced), and the one `logs` call the runtime makes before it removes the container.
#
# The Rust tests start a stub program and read its two streams through the bounded system runner. Here the
# cut is tested on the bytes themselves (`tail_of`, `text_of`) and the call through the scripted engine,
# which records the byte limit and the time limit each `logs` call was given. Not ported: the stub that
# never exits and must be killed at its limit (a race with a real timeout, and the kill is the system
# runner's, tested with it in js_agent_core); the test that /proc no longer lists the stub.
#
# Catches: the two streams merged, swapped or read from one pipe, a head kept in place of the tail, a cut
# at a byte that leaves a broken character (U+FFFD, longer than the byte it replaced, so over the wire's
# bound), a bound that is off by one at the cap, a `dropped` stream that is not marked truncated, a log
# that grows without end on the host, a failing `logs` call read as an empty log, a program's output in an
# error text, and a log read through a short id.

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook.runner import Streams

from js_agent_core.runtime import RunHandle, Runtime
from js_agent_engine.engine import CALL_LIMIT_MS, Engine
from js_agent_engine.fake import (
    PINNED_PATH,
    docker,
    open_docker,
    start,
)
from js_agent_engine.logs import LOGS_LIMIT_MS, LOG_MAX_SIZE, log_args, tail_of, text_of
from js_wire.limits import MAX_LOG_STREAM_LEN

comptime FFFD = "�"
comptime EURO = "€"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _repeat(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


def _streams(stdout: List[UInt8], stderr: List[UInt8], dropped: Bool) -> Streams:
    var s = Streams()
    s.stdout = stdout.copy()
    s.stderr = stderr.copy()
    s.dropped = dropped
    return s^


def test_the_log_is_bounded_by_the_flags_of_each_engine() raises:
    assert_equal(String(LOG_MAX_SIZE), "1048576")
    var podman = log_args(Engine.PODMAN)
    var podman_want: List[String] = ["--log-driver", "k8s-file", "--log-opt", "max-size=1048576"]
    assert_equal(len(podman), len(podman_want))
    for i in range(len(podman_want)):
        assert_equal(podman[i], podman_want[i])
    var docker_args = log_args(Engine.DOCKER)
    var docker_want: List[String] = [
        "--log-driver", "json-file", "--log-opt", "max-size=1048576", "--log-opt", "max-file=2",
    ]
    assert_equal(len(docker_args), len(docker_want))
    for i in range(len(docker_want)):
        assert_equal(docker_args[i], docker_want[i])
    assert_true(LOGS_LIMIT_MS < CALL_LIMIT_MS, "the logs call is inside the worker's bound for a call")
    assert_equal(LOGS_LIMIT_MS, 30_000)


def test_stdout_and_stderr_are_kept_apart() raises:
    var tail = tail_of(_streams(_bytes("to stdout\n"), _bytes("to stderr\n"), False))
    assert_equal(tail.stdout, "to stdout\n")
    assert_equal(tail.stderr, "to stderr\n")
    assert_false(tail.truncated, "a short log is not truncated")
    var swapped = tail_of(_streams(_bytes("err"), _bytes("out"), False))
    assert_equal(swapped.stdout, "err")
    assert_equal(swapped.stderr, "out")


def test_a_long_stream_is_cut_to_its_tail_and_marked() raises:
    var body = _repeat(97, 100_000)
    body.extend(_bytes("THE-END"))
    var tail = tail_of(_streams(body, _bytes("err"), False))
    assert_equal(tail.stdout.byte_length(), MAX_LOG_STREAM_LEN)
    assert_true(tail.stdout.endswith("aaaTHE-END"), "the end is kept")
    assert_true(tail.stdout.startswith("a"))
    assert_equal(tail.stderr, "err", "the other stream is untouched")
    assert_true(tail.truncated)


def test_a_multibyte_character_at_the_cut_is_not_split() raises:
    var all = String()
    for _ in range(8192):
        all += EURO
    var tail = tail_of(_streams(_bytes(all), List[UInt8](), False))
    assert_true(tail.truncated)
    assert_false(FFFD in tail.stdout, "no broken character")
    assert_true(tail.stdout.byte_length() <= MAX_LOG_STREAM_LEN)
    assert_true(tail.stdout.byte_length() >= MAX_LOG_STREAM_LEN - 2, "only the cut character is lost")
    assert_equal(tail.stdout.byte_length() % 3, 0, "whole characters of three bytes only")
    assert_equal(tail.stdout, String(EURO) * (tail.stdout.byte_length() // 3), "nothing but whole euro signs")


def test_a_reader_that_dropped_older_bytes_leaves_the_rest_of_a_character_out() raises:
    var all = _bytes(String(EURO) * 8192)
    var kept = List[UInt8]()
    for i in range(len(all) - 8192, len(all)):
        kept.append(all[i])
    var tail = tail_of(_streams(kept, List[UInt8](), True))
    assert_true(tail.truncated, "the reader dropped bytes, whatever the cut found")
    assert_false(FFFD in tail.stdout, "the first two bytes were the rest of a character")
    assert_equal(tail.stdout.byte_length(), 8190)
    var rest = List[UInt8]()
    rest.append(0x82)
    rest.append(0xAC)
    rest.extend(_bytes("abc"))
    var started_inside = text_of(rest, True)
    assert_equal(started_inside.text, "abc")
    assert_false(started_inside.cut)


def test_only_three_continuation_bytes_are_skipped_and_only_when_bytes_were_dropped() raises:
    var five = _repeat(0x80, 5)
    five.extend(_bytes("abc"))
    var inside = text_of(five, True)
    assert_equal(inside.text, String(FFFD) * 2 + "abc", "a character is at most 4 bytes: 3 continuation bytes at most")
    var whole = text_of(five, False)
    assert_equal(whole.text, String(FFFD) * 5 + "abc", "nothing is skipped when nothing was dropped")


def test_invalid_bytes_are_replaced_and_the_text_still_fits() raises:
    var tail = tail_of(_streams(_repeat(0xFF, 20_000), List[UInt8](), False))
    assert_true(tail.stdout.startswith(FFFD))
    assert_true(tail.stdout.byte_length() <= MAX_LOG_STREAM_LEN)
    assert_true(tail.truncated)


def test_text_one_byte_over_the_cap_is_cut_and_at_the_cap_is_kept() raises:
    var one_over = _repeat(0xFF, 1)
    one_over.extend(_repeat(97, MAX_LOG_STREAM_LEN - 2))
    var cut = text_of(one_over, False)
    assert_equal(cut.text, String("a") * (MAX_LOG_STREAM_LEN - 2), "the bad byte became three, one over")
    assert_true(cut.cut)
    var exact = text_of(_repeat(97, MAX_LOG_STREAM_LEN), False)
    assert_equal(exact.text.byte_length(), MAX_LOG_STREAM_LEN)
    assert_false(exact.cut, "exactly the cap is not cut")
    var over = text_of(_repeat(97, MAX_LOG_STREAM_LEN + 1), False)
    assert_equal(over.text.byte_length(), MAX_LOG_STREAM_LEN)
    assert_true(over.cut)


def test_a_dropped_stream_marks_the_tail_truncated_even_when_nothing_is_cut() raises:
    assert_true(tail_of(_streams(_bytes("a"), List[UInt8](), True)).truncated)
    assert_true(tail_of(_streams(_bytes("a"), _repeat(97, 9000), False)).truncated, "either stream may be cut")
    assert_false(tail_of(_streams(List[UInt8](), List[UInt8](), False)).truncated)


# ---- the call --------------------------------------------------------------


def test_the_logs_call_is_one_bounded_read_of_both_streams() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    world.say_streams("to stdout\n", "to stderr\n", False)
    var tail = rt.log_tail(id).value().copy()
    assert_equal(tail.stdout, "to stdout\n")
    assert_equal(tail.stderr, "to stderr\n")
    assert_false(tail.truncated)
    var calls = world.calls_of("logs")
    assert_equal(len(calls), 1)
    var want: List[String] = ["logs", "--", id.id]
    assert_equal(len(calls[0]), 3)
    for i in range(3):
        assert_equal(calls[0][i], want[i])
    var asked = world.streams_calls()
    assert_equal(len(asked), 1, "the log is read through run_streams and nothing else")
    assert_equal(asked[0].keep, MAX_LOG_STREAM_LEN)
    assert_equal(asked[0].limit_ms, LOGS_LIMIT_MS)
    var pinned: List[String] = ["PATH=" + String(PINNED_PATH)]
    assert_equal(len(asked[0].env), 1)
    assert_equal(asked[0].env[0], pinned[0], "the engine's environment, nothing inherited")


def test_a_runtime_given_another_logs_limit_passes_it_on() raises:
    var world = docker()
    var rt = open_docker(world).with_logs_limit_ms(500)
    var id = start(rt, world, "r1")
    _ = rt.log_tail(id)
    assert_equal(world.streams_calls()[0].limit_ms, 500)


def test_a_dropped_log_is_marked_truncated_by_the_runtime() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    world.say_streams("tail", "", True)
    assert_true(rt.log_tail(id).value().truncated)


def test_a_failing_logs_call_is_an_error_naming_the_call_and_nothing_it_printed() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    world.say_streams("secret-output", "secret-err", False)
    world.fail("logs", 1)
    var said = String("accepted")
    try:
        _ = rt.log_tail(id)
    except e:
        said = e.message.copy()
    assert_equal(said, "logs: " + world.failed_text())
    assert_false("secret" in said)


def test_a_short_or_bad_id_is_refused_before_any_call() raises:
    var world = docker()
    var rt = open_docker(world)
    var id = start(rt, world, "r1")
    var before = len(world.calls())
    var bad: List[String] = [String(id.id[byte=0:12]), "", "--all"]
    for text in bad:
        var said = String("accepted")
        try:
            _ = rt.log_tail(RunHandle(text.copy()))
        except e:
            said = e.message.copy()
        assert_equal(said, "not a container id", text)
    assert_equal(len(world.calls()), before, "no call was made")


def main() raises:
    test_the_log_is_bounded_by_the_flags_of_each_engine()
    test_stdout_and_stderr_are_kept_apart()
    test_a_long_stream_is_cut_to_its_tail_and_marked()
    test_a_multibyte_character_at_the_cut_is_not_split()
    test_a_reader_that_dropped_older_bytes_leaves_the_rest_of_a_character_out()
    test_only_three_continuation_bytes_are_skipped_and_only_when_bytes_were_dropped()
    test_invalid_bytes_are_replaced_and_the_text_still_fits()
    test_text_one_byte_over_the_cap_is_cut_and_at_the_cap_is_kept()
    test_a_dropped_stream_marks_the_tail_truncated_even_when_nothing_is_cut()
    test_the_logs_call_is_one_bounded_read_of_both_streams()
    test_a_runtime_given_another_logs_limit_passes_it_on()
    test_a_dropped_log_is_marked_truncated_by_the_runtime()
    test_a_failing_logs_call_is_an_error_naming_the_call_and_nothing_it_printed()
    test_a_short_or_bad_id_is_refused_before_any_call()
    print("test_engine_logs: PASS")
