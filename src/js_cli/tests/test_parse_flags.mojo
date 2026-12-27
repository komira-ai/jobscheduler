# =============================================================================
# test_parse_flags.mojo: what a command line of `js` gives: the command it
# names, the four global flags wherever they stand, and the command's own
# flags with their values (crates/js-cli/tests/cli/{jobs,flags,call}.rs).
# =============================================================================

from cli_flags import CliError, CliErrorKind
from std.testing import assert_equal, assert_false, assert_true

from js_cli import CommandLine, Given, parse_command_line


def _words(line: CommandLine) -> String:
    var out = String()
    for i in range(len(line.words)):
        if i > 0:
            out += " "
        out += line.words[i]
    return out^


def _given(line: CommandLine) -> String:
    """The flags given as `name=v1,v2` joined by spaces."""
    var out = String()
    for i in range(len(line.given)):
        if i > 0:
            out += " "
        out += line.given[i].name
        out += "="
        for j in range(len(line.given[i].values)):
            if j > 0:
                out += ","
            out += line.given[i].values[j]
    return out^


def _refused(var args: List[String]) raises -> CliError:
    try:
        _ = parse_command_line(args)
    except e:
        return e^
    raise Error("the command line was accepted")


def test_global_flags_before_the_subcommand_are_read() raises:
    var line = parse_command_line(
        ["--server", "http://127.0.0.1:7300", "--token-file", "/t", "--ca-cert", "/c", "--json", "pool", "list"]
    )
    assert_equal(_words(line), "pool list")
    assert_equal(line.server.value(), "http://127.0.0.1:7300")
    assert_equal(line.token_file.value(), "/t")
    assert_equal(line.ca_cert.value(), "/c")
    assert_true(line.json)
    assert_false(Bool(line.request))
    assert_false(Bool(line.method))
    assert_equal(len(line.given), 0)


def test_global_flags_after_the_subcommand_are_read() raises:
    var line = parse_command_line(
        ["pool", "list", "--server=http://127.0.0.1:7300", "--token-file", "/t", "--ca-cert=/c", "--json"]
    )
    assert_equal(_words(line), "pool list")
    assert_equal(line.server.value(), "http://127.0.0.1:7300")
    assert_equal(line.token_file.value(), "/t")
    assert_equal(line.ca_cert.value(), "/c")
    assert_true(line.json)


def test_global_flags_may_stand_at_every_depth() raises:
    var line = parse_command_line(["--server", "a", "job", "--token-file", "/t", "get", "--json", "--job-id", "j-1"])
    assert_equal(_words(line), "job get")
    assert_equal(line.server.value(), "a")
    assert_equal(line.token_file.value(), "/t")
    assert_true(line.json)
    assert_equal(_given(line), "job-id=j-1")


def test_the_deepest_global_flag_given_wins() raises:
    var line = parse_command_line(["--server", "a", "job", "--server", "b", "get", "--server=c", "--job-id", "j"])
    assert_equal(line.server.value(), "c")
    var shallow = parse_command_line(["--server", "a", "job", "--server", "b", "list"])
    assert_equal(shallow.server.value(), "b")


def test_a_global_flag_not_given_is_none_and_json_is_false() raises:
    var line = parse_command_line(["host", "list"])
    assert_false(Bool(line.server))
    assert_false(Bool(line.token_file))
    assert_false(Bool(line.ca_cert))
    assert_false(line.json)


def test_a_one_word_command_and_a_group_command_are_named_by_their_words() raises:
    assert_equal(_words(parse_command_line(["usage"])), "usage")
    assert_equal(_words(parse_command_line(["host", "host-taint", "--host-id", "h"])), "host host-taint")
    assert_equal(_words(parse_command_line(["provider", "list"])), "provider list")
    assert_equal(_words(parse_command_line(["job", "wait", "--job-id", "j"])), "job wait")
    assert_equal(_words(parse_command_line(["job", "follow", "--job-id", "j"])), "job follow")
    assert_equal(_words(parse_command_line(["job", "run"])), "job run")


def test_own_flags_are_reported_in_the_order_of_the_table() raises:
    var line = parse_command_line(
        ["job", "submit", "--spec.priority", "3", "--spec.image", "img@sha256:ab", "--id", "j-9", "--spec.args", "b", "--spec.args", "a"]
    )
    # The table names `id`, `spec.image`, `spec.command`, `spec.args`, ...
    # `spec.priority`, whatever order the line gives them in.
    assert_equal(_given(line), "id=j-9 spec.image=img@sha256:ab spec.args=b,a spec.priority=3")


def test_a_repeated_flag_keeps_every_value_in_order() raises:
    var line = parse_command_line(
        ["job", "list", "--labels", "a=1", "--states", "queued", "--labels=b=2", "--states", "running", "--labels", "c=3=4"]
    )
    assert_equal(_given(line), "states=queued,running labels=a=1,b=2,c=3=4")


def test_a_flag_reads_the_same_with_an_equals_sign_or_a_space() raises:
    var spaced = parse_command_line(["host", "cordon", "--host-id", "h-1", "--cordon-secs", "15m"])
    var joined = parse_command_line(["host", "cordon", "--host-id=h-1", "--cordon-secs=15m"])
    assert_equal(_given(spaced), "host-id=h-1 cordon-secs=15m")
    assert_equal(_given(joined), _given(spaced))


def test_a_text_takes_a_value_that_starts_with_a_dash() raises:
    var line = parse_command_line(["job", "submit", "--spec.args", "--fast", "--spec.args", "-x", "--spec.image", "-"])
    assert_equal(_given(line), "spec.image=- spec.args=--fast,-x")
    var json_value = parse_command_line(["job", "submit", "--spec.image", "--json"])
    assert_equal(_given(json_value), "spec.image=--json")
    assert_false(json_value.json)
    var joined = parse_command_line(["job", "submit", "--spec.image=-x"])
    assert_equal(_given(joined), "spec.image=-x")


def test_a_signed_number_may_be_negative() raises:
    var line = parse_command_line(["job", "submit", "--spec.priority", "-3"])
    assert_equal(_given(line), "spec.priority=-3")
    var joined = parse_command_line(["job", "submit", "--spec.priority=-3"])
    assert_equal(_given(joined), "spec.priority=-3")


def test_an_empty_value_is_a_value() raises:
    var line = parse_command_line(["job", "submit", "--id", "", "--spec.image="])
    assert_equal(_given(line), "id= spec.image=")


def test_the_stream_of_follow_is_stdout_unless_given() raises:
    var plain = parse_command_line(["job", "follow", "--job-id", "j-1"])
    assert_equal(_given(plain), "job-id=j-1 stream=stdout")
    var named = parse_command_line(["job", "follow", "--stream", "stderr", "--job-id", "j-1"])
    assert_equal(_given(named), "job-id=j-1 stream=stderr")


def test_a_command_without_flags_of_its_own_gives_none() raises:
    assert_equal(len(parse_command_line(["host", "list"]).given), 0)
    assert_equal(len(parse_command_line(["usage"]).given), 0)


def test_job_run_takes_the_flags_of_job_submit() raises:
    var line = parse_command_line(["job", "run", "--spec.image", "i", "--id", "j-2", "--spec.network", "none"])
    assert_equal(_given(line), "id=j-2 spec.image=i spec.network=none")


def test_request_stands_in_place_of_the_required_flags() raises:
    var line = parse_command_line(["job", "get", "--request", "req.json"])
    assert_equal(_words(line), "job get")
    assert_equal(line.request.value(), "req.json")
    assert_equal(len(line.given), 0)
    var stdin = parse_command_line(["host", "cordon", "--request", "-"])
    assert_equal(stdin.request.value(), "-")
    var after = parse_command_line(["host", "uncordon", "--request=r.json", "--json"])
    assert_equal(after.request.value(), "r.json")
    assert_true(after.json)


def test_request_allows_the_retry_key_flag_only() raises:
    var line = parse_command_line(["job", "submit", "--request", "r.json", "--id", "j-1"])
    assert_equal(line.request.value(), "r.json")
    assert_equal(_given(line), "id=j-1")
    var run = parse_command_line(["job", "run", "--id", "j-1", "--request", "-"])
    assert_equal(run.request.value(), "-")
    assert_equal(_given(run), "id=j-1")


def test_a_command_without_request_has_none() raises:
    assert_false(Bool(parse_command_line(["job", "get", "--job-id", "j"]).request))
    assert_false(Bool(parse_command_line(["job", "wait", "--job-id", "j"]).request))


def test_the_call_is_named_by_its_method_word_wherever_it_stands() raises:
    var method = "jobscheduler.v1.JobService/GetJob"
    var first = parse_command_line(["call", method, "--request", "-"])
    assert_equal(_words(first), "call")
    assert_equal(first.method.value(), method)
    assert_equal(first.request.value(), "-")
    assert_equal(len(first.given), 0)
    var last = parse_command_line(["call", "--request", "r.json", method])
    assert_equal(last.method.value(), method)
    assert_equal(last.request.value(), "r.json")
    var between = parse_command_line(["--server", "s", "call", "--server", "t", method, "--json", "--request=-"])
    assert_equal(between.method.value(), method)
    assert_equal(between.server.value(), "t")
    assert_true(between.json)


def test_the_value_of_a_flag_is_not_taken_for_the_method() raises:
    var line = parse_command_line(["call", "--request", "r.json", "--server", "http://127.0.0.1:1", "pkg.Svc/M"])
    assert_equal(line.method.value(), "pkg.Svc/M")
    assert_equal(line.server.value(), "http://127.0.0.1:1")
    var word = parse_command_line(["call", "help", "--request", "-"])
    assert_equal(word.method.value(), "help")


def test_a_command_that_is_not_call_has_no_method() raises:
    assert_false(Bool(parse_command_line(["job", "get", "--job-id", "j"]).method))


def main() raises:
    test_global_flags_before_the_subcommand_are_read()
    test_global_flags_after_the_subcommand_are_read()
    test_global_flags_may_stand_at_every_depth()
    test_the_deepest_global_flag_given_wins()
    test_a_global_flag_not_given_is_none_and_json_is_false()
    test_a_one_word_command_and_a_group_command_are_named_by_their_words()
    test_own_flags_are_reported_in_the_order_of_the_table()
    test_a_repeated_flag_keeps_every_value_in_order()
    test_a_flag_reads_the_same_with_an_equals_sign_or_a_space()
    test_a_text_takes_a_value_that_starts_with_a_dash()
    test_a_signed_number_may_be_negative()
    test_an_empty_value_is_a_value()
    test_the_stream_of_follow_is_stdout_unless_given()
    test_a_command_without_flags_of_its_own_gives_none()
    test_job_run_takes_the_flags_of_job_submit()
    test_request_stands_in_place_of_the_required_flags()
    test_request_allows_the_retry_key_flag_only()
    test_a_command_without_request_has_none()
    test_the_call_is_named_by_its_method_word_wherever_it_stands()
    test_the_value_of_a_flag_is_not_taken_for_the_method()
    test_a_command_that_is_not_call_has_no_method()
