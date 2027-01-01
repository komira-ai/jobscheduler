# =============================================================================
# test_daemon.mojo: the property lists of the package's two LaunchDaemons, against golden files, and the rules
# every one of them keeps.
#
# Ports the tests of crates/js-mac-provision/tests/daemon.rs, in its order:
# the_agents_plist_is_the_golden_file, the_pf_daemons_plist_is_the_golden_file,
# the_pf_daemon_reads_the_agents_flags_file_at_load_and_every_interval, the_labels_are_fixed,
# both_daemons_run_the_agent_program_in_the_package_bin_directory,
# the_agents_host_flags_come_from_the_flags_file_not_the_plist,
# the_agent_runs_only_while_the_gate_exists_and_not_at_load,
# the_gate_is_the_flags_file_and_the_agent_plist_names_no_token_file,
# the_logs_are_in_the_package_log_directory, the_pf_daemons_error_log_is_its_own_file_in_var_log,
# the_plists_carry_no_environment_variables, the_agent_starts_with_65536_open_files_soft_and_hard,
# a_plist_without_resource_limits_reads_as_none and
# the_agent_runs_above_its_jobs_at_nice_minus_ten_and_the_pf_daemon_at_the_default.
#
# The golden files are crates/js-mac-provision/tests/golden/agent.plist and pf-pool.plist, which BUCK `test_data`
# stages as `golden/agent.plist` and `golden/pf-pool.plist`.
#
# Tests with no Rust counterpart: a_daemon_equals_one_with_the_same_parts.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import Daemon, pf_pool_plist
from js_mac_provision.daemon import (
    AGENT_LABEL,
    BIN_DIR,
    FLAGS_FILE,
    GATE,
    LOG_DIR,
    PF_ANCHOR_VERB,
    PF_POOL_INTERVAL_SECS,
    PF_POOL_LABEL,
    THROTTLE_SECS,
)


def _has(text: String, part: String) -> Bool:
    return text.find(part).or_else(-1) >= 0


def _agent() -> Daemon:
    return Daemon.agent()


def _number_of_files(text: String, key: String) -> Optional[Int]:
    """The `NumberOfFiles` integer of the `key` dictionary of the plist `text`, or empty when the plist sets none."""
    var start = "\t<key>" + key + "</key>\n\t<dict>\n\t\t<key>NumberOfFiles</key>\n\t\t<integer>"
    var at = text.find(start).or_else(-1)
    if at < 0:
        return None
    var rest = String(text[byte = at + start.byte_length() :])
    var end = rest.find("</integer>").or_else(-1)
    if end < 0:
        return None
    var after = String(rest[byte = end + 10 :])
    if not after.startswith("\n\t</dict>\n"):
        return None
    var digits = String(rest[byte=0:end])
    if digits.byte_length() == 0:
        return None
    var value = 0
    for b in digits.as_bytes():
        if b < 48 or b > 57:
            return None
        value = value * 10 + Int(b) - 48
    return Optional[Int](value)


def _nice(text: String) -> Optional[Int]:
    """The integer of the top-level `Nice` key of the plist `text`, or empty when it sets none."""
    var start = "\n\t<key>Nice</key>\n\t<integer>"
    var at = text.find(start).or_else(-1)
    if at < 0:
        return None
    var rest = String(text[byte = at + start.byte_length() :])
    var end = rest.find("</integer>\n").or_else(-1)
    if end < 0:
        return None
    var digits = String(rest[byte=0:end])
    var negative = digits.startswith("-")
    if negative:
        var rest_digits = String(digits[byte=1:])
        digits = rest_digits^
    if digits.byte_length() == 0:
        return None
    var value = 0
    for b in digits.as_bytes():
        if b < 48 or b > 57:
            return None
        value = value * 10 + Int(b) - 48
    return Optional[Int](-value if negative else value)


def test_the_agents_plist_is_the_golden_file() raises:
    """The agent's plist is the golden file byte for byte."""
    assert_equal(_agent().render(), Path("golden/agent.plist").read_text())


def test_the_pf_daemons_plist_is_the_golden_file() raises:
    """The pf daemon's plist is the golden file byte for byte."""
    assert_equal(pf_pool_plist(), Path("golden/pf-pool.plist").read_text())


def test_the_pf_daemon_reads_the_agents_flags_file_at_load_and_every_interval() raises:
    """The pf daemon runs the agent's `__pf-anchor --flags-file` with the agent's own flags file, at load and
    every 30 seconds, under a label of the js-agent service, and writes no policy of its own."""
    var text = pf_pool_plist()
    assert_equal(PF_POOL_LABEL, "js-agent.pf-pool")
    assert_true(String(PF_POOL_LABEL).startswith(String(AGENT_LABEL) + "."))
    assert_true(_has(text, "<string>" + String(PF_POOL_LABEL) + "</string>"))
    assert_true(
        _has(
            text,
            "<string>"
            + String(BIN_DIR)
            + "/js-agent</string>\n\t\t<string>"
            + String(PF_ANCHOR_VERB)
            + "</string>\n\t\t<string>--flags-file</string>\n\t\t<string>"
            + String(FLAGS_FILE)
            + "</string>\n\t</array>",
        )
    )
    assert_true(_has(text, "<key>RunAtLoad</key>\n\t<true/>"))
    assert_equal(PF_POOL_INTERVAL_SECS, 30)
    assert_true(_has(text, "<key>StartInterval</key>\n\t<integer>30</integer>"))
    var words: List[String] = ["--uid-start", "--endpoint", "EnvironmentVariables", "UserName"]
    for i in range(len(words)):
        assert_false(_has(text, words[i]), words[i])


def test_the_labels_are_fixed() raises:
    """The agent's label is `js-agent` and the pf daemon's is `js-agent.pf-pool`."""
    assert_equal(_agent().label, "js-agent")
    assert_equal(AGENT_LABEL, "js-agent")
    assert_equal(PF_POOL_LABEL, "js-agent.pf-pool")


def test_both_daemons_run_the_agent_program_in_the_package_bin_directory() raises:
    """Both daemons run the package's one program, the agent, in its `bin` directory, and no `js-mac-` program."""
    assert_equal(_agent().program, String(BIN_DIR) + "/js-agent")
    assert_equal(BIN_DIR, "/Library/Application Support/js-agent/bin")
    assert_equal(PF_ANCHOR_VERB, "__pf-anchor")
    var text = pf_pool_plist()
    assert_true(_has(text, "<string>" + String(BIN_DIR) + "/js-agent</string>"))
    assert_false(_has(text, "js-mac-"), text)


def test_the_agents_host_flags_come_from_the_flags_file_not_the_plist() raises:
    """The agent's plist names the flags file and none of the host's own flags."""
    var text = _agent().render()
    assert_true(_has(text, "<string>--flags-file</string>\n\t\t<string>" + String(FLAGS_FILE) + "</string>"))
    var flags: List[String] = ["--server", "--pool", "SET-THE-SERVER"]
    for i in range(len(flags)):
        assert_false(_has(text, flags[i]), flags[i])


def test_the_agent_runs_only_while_the_gate_exists_and_not_at_load() raises:
    """The agent does not run at load, keeps alive while the gate path exists, root runs it, and launchd waits
    `THROTTLE_SECS` between starts."""
    var text = _agent().render()
    assert_true(_has(text, "<key>RunAtLoad</key>\n\t<false/>"), text)
    assert_true(
        _has(
            text,
            "<key>KeepAlive</key>\n\t<dict>\n\t\t<key>PathState</key>\n\t\t<dict>\n\t\t\t<key>"
            + String(GATE)
            + "</key>\n\t\t\t<true/>",
        ),
        text,
    )
    assert_true(_has(text, "<integer>" + String(THROTTLE_SECS) + "</integer>"))
    assert_true(_has(text, "<key>UserName</key>\n\t<string>root</string>"))


def test_the_gate_is_the_flags_file_and_the_agent_plist_names_no_token_file() raises:
    """The gate is the host's flags file, and the agent plist names no token file."""
    assert_equal(GATE, "/etc/js-agent/flags")
    assert_equal(GATE, FLAGS_FILE)
    var text = _agent().render()
    assert_false(_has(text, "<key>/etc/js-agent/token</key>"), text)
    assert_false(_has(text, "--token-file"), text)
    assert_false(_has(text, "/etc/js-agent/token"), text)


def test_the_logs_are_in_the_package_log_directory() raises:
    """The agent's output and error logs are in the package's log directory, named for its stem."""
    var text = _agent().render()
    assert_true(_has(text, "<string>" + String(LOG_DIR) + "/js-agent.log</string>"))
    assert_true(_has(text, "<string>" + String(LOG_DIR) + "/js-agent.err.log</string>"))


def test_the_pf_daemons_error_log_is_its_own_file_in_var_log() raises:
    """The pf daemon's error output goes to its own file in `/var/log`, named for its label."""
    assert_true(
        _has(
            pf_pool_plist(),
            "<key>StandardErrorPath</key>\n\t<string>/var/log/js-agent.pf-pool.log</string>",
        )
    )


def test_the_plists_carry_no_environment_variables() raises:
    """Neither plist holds an environment."""
    assert_false(_has(_agent().render(), "EnvironmentVariables"))
    assert_false(_has(pf_pool_plist(), "EnvironmentVariables"))


def test_the_agent_starts_with_65536_open_files_soft_and_hard() raises:
    """The agent starts with 65536 open files, soft and hard, above launchd's default soft limit of 256."""
    var text = _agent().render()
    var soft = _number_of_files(text, "SoftResourceLimits")
    var hard = _number_of_files(text, "HardResourceLimits")
    assert_true(Bool(soft), text)
    assert_true(Bool(hard), text)
    assert_equal(soft.value(), 65536)
    assert_equal(hard.value(), 65536)
    assert_true(soft.value() > 256 and soft.value() <= hard.value())


def test_a_plist_without_resource_limits_reads_as_none() raises:
    """A plist with no resource limits reads as none, and so does a malformed dictionary, so the test above cannot
    pass on either."""
    var pf = pf_pool_plist()
    assert_false(Bool(_number_of_files(pf, "SoftResourceLimits")))
    assert_false(Bool(_number_of_files(pf, "HardResourceLimits")))
    var head = "\t<key>SoftResourceLimits</key>\n\t<dict>\n\t\t<key>NumberOfFiles</key>\n\t\t<integer>"
    var unclosed = head + "65536</integer>\n\t<key>Label</key>\n"
    assert_false(Bool(_number_of_files(unclosed, "SoftResourceLimits")))
    var not_a_number = head + "many</integer>\n\t</dict>\n"
    assert_false(Bool(_number_of_files(not_a_number, "SoftResourceLimits")))
    var unterminated = head + "65536"
    assert_false(Bool(_number_of_files(unterminated, "SoftResourceLimits")))
    var empty = head + "</integer>\n\t</dict>\n"
    assert_false(Bool(_number_of_files(empty, "SoftResourceLimits")))
    assert_equal(_number_of_files(head + "7</integer>\n\t</dict>\n", "SoftResourceLimits").value(), 7)


def test_the_agent_runs_above_its_jobs_at_nice_minus_ten_and_the_pf_daemon_at_the_default() raises:
    """The agent runs at nice -10 and sets no `ProcessType`; the pf daemon keeps launchd's default; a malformed
    `Nice` reads as none."""
    var text = _agent().render()
    assert_equal(_nice(text).value(), -10)
    assert_false(_has(text, "ProcessType"), text)
    assert_false(Bool(_nice(pf_pool_plist())))
    assert_false(Bool(_nice("\n\t<key>Nice</key>\n\t<integer>low</integer>\n")))
    assert_false(Bool(_nice("\n\t<key>Nice</key>\n\t<integer>-10")))
    assert_false(Bool(_nice("\n\t<key>Nice</key>\n\t<integer></integer>\n")))
    assert_equal(_nice("\n\t<key>Nice</key>\n\t<integer>5</integer>\n").value(), 5)


def test_a_daemon_equals_one_with_the_same_parts() raises:
    """A daemon equals one with the same label, program, arguments, timeout and log stem, and not one that differs
    in any part."""
    var base = Daemon.agent()
    assert_true(base == Daemon.agent())
    var label = Daemon.agent()
    label.label = "other"
    assert_true(base != label)
    var program = Daemon.agent()
    program.program = "/other"
    assert_true(base != program)
    var args = Daemon.agent()
    args.args.append("--x")
    assert_true(base != args)
    var timeout = Daemon.agent()
    timeout.exit_timeout_secs = 1
    assert_true(base != timeout)
    var stem = Daemon.agent()
    stem.log_stem = "other"
    assert_true(base != stem)


def main() raises:
    test_the_agents_plist_is_the_golden_file()
    test_the_pf_daemons_plist_is_the_golden_file()
    test_the_pf_daemon_reads_the_agents_flags_file_at_load_and_every_interval()
    test_the_labels_are_fixed()
    test_both_daemons_run_the_agent_program_in_the_package_bin_directory()
    test_the_agents_host_flags_come_from_the_flags_file_not_the_plist()
    test_the_agent_runs_only_while_the_gate_exists_and_not_at_load()
    test_the_gate_is_the_flags_file_and_the_agent_plist_names_no_token_file()
    test_the_logs_are_in_the_package_log_directory()
    test_the_pf_daemons_error_log_is_its_own_file_in_var_log()
    test_the_plists_carry_no_environment_variables()
    test_the_agent_starts_with_65536_open_files_soft_and_hard()
    test_a_plist_without_resource_limits_reads_as_none()
    test_the_agent_runs_above_its_jobs_at_nice_minus_ten_and_the_pf_daemon_at_the_default()
    test_a_daemon_equals_one_with_the_same_parts()
    print("test_daemon: PASS")
