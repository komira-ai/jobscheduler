# =============================================================================
# test_agent_flags.mojo: the pf policy the macOS agent's flags file gives, read from facts a test hands in.
#
# Ports these tests of crates/js-mac-provision/src/agent_flags.rs, in its order:
# the_mac_flags_give_the_pool_its_endpoints_and_the_agents_defaults,
# the_anchor_the_state_directory_and_pfctl_are_read_when_given,
# a_ceiling_other_than_on_loads_nothing,
# a_pf_flag_beside_a_ceiling_other_than_on_is_refused_by_its_name,
# a_ceiling_the_agent_does_not_have_is_refused,
# a_flag_read_here_without_its_value_or_given_twice_is_refused,
# on_needs_the_pools_uids_as_whole_numbers_the_provisioner_accepts,
# an_anchor_an_endpoint_or_a_path_the_agent_refuses_is_refused,
# a_refusal_names_the_file_the_flag_and_why, a_file_that_is_not_there_is_no_file,
# a_file_the_agent_would_not_trust_is_refused and
# a_file_of_roots_is_trusted_whoever_runs_this.
# The last test of that file, the_system_reads_a_files_facts_and_does_not_open_a_directory, is in
# test_agent_flags_system.mojo.
#
# Differences from the Rust tests: `read` takes a `FactsSource`; the tests hand it `FixedFacts`. A refusal is
# held by its whole message (`_refused`), and `said` is the message of a refusal of `flag` for a fault.
#
# Tests with no Rust counterpart: a_pf_flag_beside_a_ceiling_is_refused_by_the_first_flag_in_the_order_the_agent_lists_them,
# the_flags_are_checked_in_the_order_network_uids_anchor_endpoints_pfctl_state_dir,
# every_flag_fault_writes_its_whole_message, every_flags_error_writes_its_whole_message,
# a_flag_line_with_other_text_around_it_is_not_that_flag and
# a_file_of_exactly_the_most_bytes_is_read_and_one_more_is_not.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import (
    AgentPf,
    AnchorName,
    Endpoint,
    FileFacts,
    FixedFacts,
    FlagFault,
    FlagsError,
    IoError,
    Ipv4,
    MAX_BYTES,
    Policy,
    PolicyError,
    UidRange,
    read,
)

comptime OWNER: UInt32 = 501
comptime PATH = "/etc/js-agent/flags"
comptime ON = "--native-network=on\n--native-pf-uid-start=600\n--native-pf-uid-count=1\n"
comptime MAC = (
    "# the Mac build host group\n"
    + "--server=https://leases.example:7300\n"
    + "--pool=mac\n"
    + "--host-id-from-facts=/var/lib/hostkeeper/facts.json\n"
    + "\n"
    + "--native-network=on\n"
    + "--native-pf-uid-start=600\n"
    + "\t--native-pf-uid-count=100  \n"
    + "--native-pf-endpoint=198.51.100.7:8443\n"
    + "--native-pf-endpoint=192.0.2.10:443\n"
)


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _file(text: String) -> FileFacts:
    """A file of `text` as the agent's own: regular, 0644, owned by `OWNER`."""
    return FileFacts(True, 0o644, OWNER, _bytes_of(text))


def _read_facts(var facts: FileFacts) raises -> AgentPf:
    return read(PATH, OWNER, FixedFacts(facts^))


def _read_text(text: String) raises -> AgentPf:
    return _read_facts(_file(text))


def _refusal(var facts: FileFacts) -> Optional[FlagsError]:
    """Why the file of `facts` is refused, or empty when it is read."""
    try:
        _ = read(PATH, OWNER, FixedFacts(facts^))
    except e:
        return Optional[FlagsError](e^)
    return None


def _refused(text: String) -> String:
    """The message of the refusal of a file of `text`; `accepted` when it is read."""
    var why = _refusal(_file(text))
    if not why:
        return String("accepted")
    return String(why.value())


def _said(flag: String, var fault: FlagFault) -> String:
    """What a refusal of `flag` for `fault` says, in the file `PATH`."""
    return String(FlagsError.of_flag(PATH, flag, fault^))


def _policy_error_of_range(start: UInt32, count: UInt32) -> PolicyError:
    try:
        _ = UidRange.new(start, count)
    except e:
        return e^
    return PolicyError.empty_range()  # cov: unreachable the caller gives a range that is refused


def _policy_error_of_anchor(name: String) -> PolicyError:
    try:
        _ = AnchorName.new(name)
    except e:
        return e^
    return PolicyError.empty_range()  # cov: unreachable the caller gives a name that is refused


def _policy_error_of_endpoint(text: String) -> PolicyError:
    try:
        _ = Endpoint.parse(text)
    except e:
        return e^
    return PolicyError.empty_range()  # cov: unreachable the caller gives an endpoint that is refused


def _policy(
    pfctl: String, anchor: String, state_dir: String, start: UInt32, count: UInt32, endpoints: List[String]
) raises -> AgentPf:
    var eps = List[Endpoint]()
    for i in range(len(endpoints)):
        eps.append(Endpoint.parse(endpoints[i]))
    return AgentPf.on(Policy(pfctl, AnchorName.new(anchor), state_dir, UidRange.new(start, count), eps^))


def test_the_mac_flags_give_the_pool_its_endpoints_and_the_agents_defaults() raises:
    """The flags of a Mac give the pool 600-699, its two endpoints in the file's order, and the agent's defaults
    for the anchor, the state directory and `pfctl`; the agent's own flags and comments are skipped."""
    var eps: List[String] = ["198.51.100.7:8443", "192.0.2.10:443"]
    var want = _policy("/sbin/pfctl", "com.apple/com.komira.js.pool", "/var/db/com.komira.js-pf", 600, 100, eps)
    assert_true(_read_text(MAC) == want)


def test_the_anchor_the_state_directory_and_pfctl_are_read_when_given() raises:
    """The anchor, the state directory and `pfctl` the file names are the ones read."""
    var text = String(ON).replace("uid-start=600", "uid-start=700") + "--native-pf-anchor=com.apple/other\n"
    text += "--native-pf-state-dir=/var/db/other\n--native-pfctl=/opt/pfctl\n"
    var want = _policy("/opt/pfctl", "com.apple/other", "/var/db/other", 700, 1, List[String]())
    assert_true(_read_text(text) == want)


def test_a_ceiling_other_than_on_loads_nothing() raises:
    """A file with no ceiling is `off`, and `off`, `loopback` and `open` each load nothing, naming the ceiling."""
    var none = _read_text("--server=https://x:1\n")
    assert_equal(none.kind, AgentPf.OFF)
    assert_equal(none.network, "off")
    var ceilings: List[String] = ["off", "loopback", "open"]
    for i in range(len(ceilings)):
        var found = _read_text("--native-network=" + ceilings[i] + "\n")
        assert_true(found == AgentPf.off(ceilings[i]), ceilings[i])
        assert_false(Bool(found.policy))


def test_a_pf_flag_beside_a_ceiling_other_than_on_is_refused_by_its_name() raises:
    """A pf flag beside a ceiling that is not `on` is refused, naming the flag."""
    assert_equal(
        _refused("--native-network=open\n--native-pf-uid-start=600\n"),
        _said("--native-pf-uid-start", FlagFault.needs_on()),
    )
    assert_equal(
        _refused("--native-pf-endpoint=192.0.2.10:443\n"),
        _said("--native-pf-endpoint", FlagFault.needs_on()),
    )


def test_a_ceiling_the_agent_does_not_have_is_refused() raises:
    """A ceiling the agent does not have is refused, naming it."""
    assert_equal(
        _refused("--native-network=yes\n"),
        _said("--native-network", FlagFault.network("yes")),
    )


def test_a_flag_read_here_without_its_value_or_given_twice_is_refused() raises:
    """A flag with no `=value` is refused, and so is a flag given twice (the endpoint excepted)."""
    assert_equal(_refused("--native-network\n"), _said("--native-network", FlagFault.no_value()))
    assert_equal(
        _refused("--native-network=on\n--native-network=on\n"),
        _said("--native-network", FlagFault.repeated()),
    )
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=600\n--native-pf-uid-start=600\n"),
        _said("--native-pf-uid-start", FlagFault.repeated()),
    )


def test_on_needs_the_pools_uids_as_whole_numbers_the_provisioner_accepts() raises:
    """With `on`, both uid flags are required and whole numbers the provisioner takes."""
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-count=100\n"),
        _said("--native-pf-uid-start", FlagFault.missing()),
    )
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=600\n"),
        _said("--native-pf-uid-count", FlagFault.missing()),
    )
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=6x\n--native-pf-uid-count=1\n"),
        _said("--native-pf-uid-start", FlagFault.not_a_number("6x")),
    )
    var below = _policy_error_of_range(400, 1)
    assert_true(String(below).find("below 500").or_else(-1) >= 0, String(below))
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=400\n--native-pf-uid-count=1\n"),
        _said("--native-pf-uid-start", FlagFault.of_policy(below^)),
    )


def test_an_anchor_an_endpoint_or_a_path_the_agent_refuses_is_refused() raises:
    """An anchor, an endpoint or a path the provisioner refuses is refused, naming the flag."""
    assert_equal(
        _refused(String(ON) + "--native-pf-anchor=a/*\n"),
        _said("--native-pf-anchor", FlagFault.of_policy(_policy_error_of_anchor("a/*"))),
    )
    var metadata = _policy_error_of_endpoint("169.254.169.254:80")
    assert_true(String(metadata).find("link-local").or_else(-1) >= 0, String(metadata))
    assert_equal(
        _refused(String(ON) + "--native-pf-endpoint=169.254.169.254:80\n"),
        _said("--native-pf-endpoint", FlagFault.of_policy(metadata^)),
    )
    assert_equal(
        _refused(String(ON) + "--native-pfctl=pfctl\n"),
        _said("--native-pfctl", FlagFault.relative("pfctl")),
    )
    assert_equal(
        _refused(String(ON) + "--native-pf-state-dir=state\n"),
        _said("--native-pf-state-dir", FlagFault.relative("state")),
    )


def test_a_refusal_names_the_file_the_flag_and_why() raises:
    """A refusal writes the file, the flag and why, in that order."""
    assert_equal(
        _refused("--native-network=on\n--native-network=off\n"),
        "/etc/js-agent/flags: --native-network: given more than once",
    )


def test_a_file_that_is_not_there_is_no_file() raises:
    """A file the facts source says is not there is `NO_FILE`."""
    var found = read("/x", OWNER, FixedFacts(IoError(IoError.NOT_FOUND, "gone")))
    assert_equal(found.kind, AgentPf.NO_FILE)
    assert_true(found == AgentPf.no_file())


def test_a_file_the_agent_would_not_trust_is_refused() raises:
    """A file that cannot be read, is not regular, is writable by group, belongs to another user, is larger than the
    most bytes or is not UTF-8 is refused, each by its whole message."""
    var unreadable: Optional[FlagsError]
    try:
        _ = read("/x", OWNER, FixedFacts(IoError(IoError.PERMISSION_DENIED, "denied")))
        unreadable = None
    except e:
        unreadable = Optional[FlagsError](e^)
    assert_true(Bool(unreadable))
    assert_equal(unreadable.value().kind, FlagsError.UNREADABLE)
    assert_equal(String(unreadable.value()), "/x: cannot be read: denied")
    var facts = _file(ON)
    facts.regular = False
    assert_equal(String(_refusal(facts^).value()), "/etc/js-agent/flags: not a regular file")
    facts = _file(ON)
    facts.mode = 0o664
    assert_equal(
        String(_refusal(facts^).value()),
        "/etc/js-agent/flags: writable by group or others (mode 0664)",
    )
    facts = _file(ON)
    facts.mode = 0o602
    assert_equal(
        String(_refusal(facts^).value()),
        "/etc/js-agent/flags: writable by group or others (mode 0602)",
    )
    facts = _file(ON)
    facts.uid = OWNER + 1
    assert_equal(
        String(_refusal(facts^).value()),
        "/etc/js-agent/flags: owned by user 502, not by root or the user running this program",
    )
    facts = _file(String(ON) + "#" + String("x") * (64 * 1024) + "\n")
    assert_equal(String(_refusal(facts^).value()), "/etc/js-agent/flags: larger than 65536 bytes")
    facts = _file(ON)
    facts.bytes.append(0xFF)
    assert_equal(String(_refusal(facts^).value()), "/etc/js-agent/flags: not UTF-8 text")


def test_a_file_of_roots_is_trusted_whoever_runs_this() raises:
    """A file that root owns is trusted whoever runs the program."""
    var facts = _file(ON)
    facts.uid = 0
    assert_equal(_read_facts(facts^).kind, AgentPf.ON)


def test_a_pf_flag_beside_a_ceiling_is_refused_by_the_first_flag_in_the_order_the_agent_lists_them() raises:
    """With several pf flags beside a ceiling that is not `on`, the one named is the first of the agent's list:
    `--native-pfctl`, `--native-pf-anchor`, `--native-pf-state-dir`, the uids, then the endpoint."""
    assert_equal(
        _refused("--native-pf-endpoint=192.0.2.10:443\n--native-pf-anchor=a\n--native-pfctl=/p\n"),
        _said("--native-pfctl", FlagFault.needs_on()),
    )
    assert_equal(
        _refused("--native-pf-uid-count=1\n--native-pf-state-dir=/s\n"),
        _said("--native-pf-state-dir", FlagFault.needs_on()),
    )
    assert_equal(
        _refused("--native-pf-uid-count=1\n--native-pf-endpoint=192.0.2.10:443\n"),
        _said("--native-pf-uid-count", FlagFault.needs_on()),
    )


def test_the_flags_are_checked_in_the_order_network_uids_anchor_endpoints_pfctl_state_dir() raises:
    """A file with several faults is refused for the first of the agent's order: the ceiling's value, the uids,
    the anchor, the endpoints, the `pfctl` path, the state directory."""
    var bad_all = String(ON) + "--native-pf-anchor=a/*\n--native-pf-endpoint=nope\n--native-pfctl=x\n--native-pf-state-dir=y\n"
    assert_equal(
        _refused(bad_all),
        _said("--native-pf-anchor", FlagFault.of_policy(_policy_error_of_anchor("a/*"))),
    )
    var bad_endpoint = String(ON) + "--native-pf-endpoint=nope\n--native-pfctl=x\n--native-pf-state-dir=y\n"
    assert_equal(
        _refused(bad_endpoint),
        _said("--native-pf-endpoint", FlagFault.of_policy(_policy_error_of_endpoint("nope"))),
    )
    var bad_paths = String(ON) + "--native-pfctl=x\n--native-pf-state-dir=y\n"
    assert_equal(_refused(bad_paths), _said("--native-pfctl", FlagFault.relative("x")))
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=600\n--native-pf-uid-start=600\n--native-network=on\n"),
        _said("--native-network", FlagFault.repeated()),
    )
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=-1\n--native-pf-uid-count=1\n"),
        _said("--native-pf-uid-start", FlagFault.not_a_number("-1")),
    )
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=\n--native-pf-uid-count=1\n"),
        _said("--native-pf-uid-start", FlagFault.not_a_number("")),
    )
    assert_equal(
        _refused("--native-network=on\n--native-pf-uid-start=600\n--native-pf-uid-count=4294967296\n"),
        _said("--native-pf-uid-count", FlagFault.not_a_number("4294967296")),
    )


def test_every_flag_fault_writes_its_whole_message() raises:
    """Each fault of a flag writes its message, byte for byte, and equal faults are equal."""
    assert_equal(String(FlagFault.repeated()), "given more than once")
    assert_equal(String(FlagFault.no_value()), "has no value: the line must be the flag, = and the value")
    assert_equal(String(FlagFault.network("yes")), '"yes" is not one of off, loopback, on, open')
    assert_equal(String(FlagFault.needs_on()), "needs --native-network on")
    assert_equal(String(FlagFault.missing()), "required with --native-network on")
    assert_equal(String(FlagFault.not_a_number("6x")), '"6x" is not a whole number')
    assert_equal(String(FlagFault.relative("pfctl")), "pfctl is not an absolute path")
    assert_equal(String(FlagFault.of_policy(PolicyError.empty_range())), "the uid range is empty (a count of 0)")
    assert_true(FlagFault.network("a") == FlagFault.network("a"))
    assert_true(FlagFault.network("a") != FlagFault.network("b"))
    assert_true(FlagFault.of_policy(PolicyError.empty_range()) == FlagFault.of_policy(PolicyError.empty_range()))
    assert_true(FlagFault.of_policy(PolicyError.empty_range()) != FlagFault.of_policy(PolicyError.zero_port(Ipv4.new(1, 2, 3, 4))))


def test_every_flags_error_writes_its_whole_message() raises:
    """Each refusal of a flags file writes its message, byte for byte."""
    assert_equal(
        String(FlagsError.unreadable("/f", IoError(IoError.OTHER, "boom"))),
        "/f: cannot be read: boom",
    )
    assert_equal(String(FlagsError.not_regular("/f")), "/f: not a regular file")
    assert_equal(String(FlagsError.writable("/f", 0o20)), "/f: writable by group or others (mode 0020)")
    assert_equal(String(FlagsError.writable("/f", 0o7777)), "/f: writable by group or others (mode 7777)")
    assert_equal(String(FlagsError.owner("/f", 7)), "/f: owned by user 7, not by root or the user running this program")
    assert_equal(String(FlagsError.too_large("/f")), "/f: larger than 65536 bytes")
    assert_equal(String(FlagsError.not_utf8("/f")), "/f: not UTF-8 text")
    assert_equal(String(FlagsError.of_flag("/f", "--x", FlagFault.missing())), "/f: --x: required with --native-network on")


def test_a_flag_line_with_other_text_around_it_is_not_that_flag() raises:
    """Only a whole line that names a flag is read: a flag name with a suffix, a comment about a flag and an
    indented flag (which is trimmed) are told apart, and a value may hold an `=`."""
    var found = _read_text(
        "# --native-pf-uid-start=999\n--native-pf-uid-start-x=1\n  --native-network=on  \n"
        + "--native-pf-uid-start=600\n--native-pf-uid-count=1\n--native-pf-state-dir=/state/a=b\n"
    )
    assert_equal(found.kind, AgentPf.ON)
    assert_equal(found.policy.value().uids.first(), 600)
    assert_equal(found.policy.value().state_dir, "/state/a=b")
    assert_equal(
        _refused(String(ON) + "--native-pf-anchor=a=b\n"),
        _said("--native-pf-anchor", FlagFault.of_policy(_policy_error_of_anchor("a=b"))),
    )


def test_a_file_of_exactly_the_most_bytes_is_read_and_one_more_is_not() raises:
    """A file of exactly 65536 bytes is read; one byte more is too large."""
    var padding = String("#") + String("x") * (MAX_BYTES - ON.byte_length() - 2) + "\n"
    var exact = String(ON) + padding
    assert_equal(exact.byte_length(), MAX_BYTES)
    assert_equal(_read_text(exact).kind, AgentPf.ON)
    assert_equal(
        _refused(exact + "\n"),
        "/etc/js-agent/flags: larger than 65536 bytes",
    )


def test_two_answers_are_equal_only_when_every_part_is() raises:
    """Two answers differ by their kind, by whether they hold a policy, by the number of the policy's endpoints or by
    one endpoint; two faults differ when only one holds a policy error. Catches: an equality that ignores the
    endpoints or the policy, which a test comparing answers would then pass on."""
    var one: List[String] = ["192.0.2.10:443"]
    var other: List[String] = ["192.0.2.11:443"]
    var a = _policy("/sbin/pfctl", "com.apple/a", "/s", 600, 1, one)
    assert_true(a == _policy("/sbin/pfctl", "com.apple/a", "/s", 600, 1, one))
    assert_false(a == _policy("/sbin/pfctl", "com.apple/a", "/s", 600, 1, List[String]()))
    assert_false(a == _policy("/sbin/pfctl", "com.apple/a", "/s", 600, 1, other))
    assert_false(a == AgentPf.no_file())
    assert_false(a == AgentPf(AgentPf.ON, String("on"), Optional[Policy]()))
    var fault = FlagFault.of_policy(_policy_error_of_anchor("a=b"))
    assert_true(fault == FlagFault.of_policy(_policy_error_of_anchor("a=b")))
    assert_false(fault == FlagFault(FlagFault.POLICY, String(), Optional[PolicyError]()))
    assert_false(fault == FlagFault.missing())


def main() raises:
    test_the_mac_flags_give_the_pool_its_endpoints_and_the_agents_defaults()
    test_the_anchor_the_state_directory_and_pfctl_are_read_when_given()
    test_a_ceiling_other_than_on_loads_nothing()
    test_a_pf_flag_beside_a_ceiling_other_than_on_is_refused_by_its_name()
    test_a_ceiling_the_agent_does_not_have_is_refused()
    test_a_flag_read_here_without_its_value_or_given_twice_is_refused()
    test_on_needs_the_pools_uids_as_whole_numbers_the_provisioner_accepts()
    test_an_anchor_an_endpoint_or_a_path_the_agent_refuses_is_refused()
    test_a_refusal_names_the_file_the_flag_and_why()
    test_a_file_that_is_not_there_is_no_file()
    test_a_file_the_agent_would_not_trust_is_refused()
    test_a_file_of_roots_is_trusted_whoever_runs_this()
    test_a_pf_flag_beside_a_ceiling_is_refused_by_the_first_flag_in_the_order_the_agent_lists_them()
    test_the_flags_are_checked_in_the_order_network_uids_anchor_endpoints_pfctl_state_dir()
    test_every_flag_fault_writes_its_whole_message()
    test_every_flags_error_writes_its_whole_message()
    test_a_flag_line_with_other_text_around_it_is_not_that_flag()
    test_a_file_of_exactly_the_most_bytes_is_read_and_one_more_is_not()
    test_two_answers_are_equal_only_when_every_part_is()
    print("test_agent_flags: PASS")
