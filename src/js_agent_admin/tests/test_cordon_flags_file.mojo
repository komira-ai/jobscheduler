# =============================================================================
# test_cordon_flags_file.mojo: `js-agent cordon --flags-file`: the verb reads the agent's own flags
# file and cordons the host the agent registers, with what the agent presents; and a refused
# certificate is told with what was sent and for which host (js_agent_admin.cordon,
# js_agent_admin.cordon_args).
#
# Ports crates/js-agent/tests/agent/cordon/flags_file.rs over the fake lease server: the server, the
# certificate to trust, the host id (from the facts file) and the host certificate and key all come
# from the file; a verb with no certificate ends 2 naming both flags; a flags file the agent would
# refuse and a second value beside it end 2 with the reason; a refusal of the certificate is told on
# standard error with the path sent and the host, and with how to send the agent's own when the verb's
# own flags chose it.
#
# Not ported, with the reason: `on_a_real_server_the_agents_flags_file_cordons_the_host_another_host_
# id_cannot` enrols a host on a real lease server, which this package does not have; the refusal it
# shows (403 `certificate-host-mismatch`, with the same words on standard error) is the first case of
# the refusal test here and is shown over HTTP by test_own_host_http.mojo.
#
# Catches: a verb that takes another identity than the certificate the flags file names, one that
# cordons with some other identity when the file names none, one that trusts a file the agent would
# not, one where a second value silently wins, and a refusal left without the words that say which
# identity the verb read.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_agent_host.seams import FileFacts

from js_agent_admin.cordon import EXIT_FAILED, EXIT_OK, EXIT_USAGE
from js_agent_admin.fake import (
    Effect,
    FakeLease,
    FakePace,
    KIND_CORDON,
    Machine,
    Ran,
    drive,
    linux_machine,
)
from js_agent_admin.own_host import LeaseError

comptime FLAGS = "/etc/js-agent/flags"
comptime FACTS = "/var/lib/hostkeeper/facts.json"
comptime CERT = "/var/lib/hostkeeper/identity/host.crt"
comptime KEY = "/var/lib/hostkeeper/identity/host.key"
comptime SAID = "js-agent cordon: --host-cert and --host-key: required, here or in the --flags-file that names them\n"


def _w(text: String) -> List[String]:
    var out = List[String]()
    for piece in text.split(" "):
        if piece.byte_length() > 0:
            out.append(String(piece))
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _root_file(text: String, mode: Int) -> FileFacts:
    """A root-owned file of `mode` holding `text`, as the flags file and the facts file are read."""
    return FileFacts(True, mode, UInt32(0), _bytes(text))


def _host_with(flags: String, mode: Int) -> Machine:
    """A Linux host whose agent flags file holds `flags` (mode `mode`) and whose facts file names the host `web-04`."""
    return linux_machine().with_facts(FLAGS, _root_file(flags, mode)).with_facts(
        FACTS, _root_file('{"schema":1,"host_id":"web-04","host_group":"web"}', 0o644)
    )


def _certified() -> String:
    """The flags file of a host hostkeeper manages: its id from the facts file, its certificate and key, and the
    lease server and pool."""
    return (
        "# the agent's flags\n--server=https://leases.example:7300\n--pool=farm\n--host-id-from-facts="
        + String(FACTS)
        + "\n--ca-cert=/etc/js-agent/ca.pem\n--host-cert="
        + String(CERT)
        + "\n--host-key="
        + String(KEY)
        + "\n"
    )


def _good() -> String:
    return "--server=https://leases.example:7300\n--pool=farm\n--host-id=node-5\n"


def _drive(flags: String, var machine: Machine, lease: FakeLease) raises -> Ran:
    return drive(_w(flags), machine^, lease, FakePace())


def test_the_agents_flags_file_names_the_server_the_host_and_the_host_certificate() raises:
    """With `--flags-file` the verb connects to the file's server, trusts the file's certificate, cordons the host of the
    file's `--host-id-from-facts` and presents the file's host certificate and key, with `--state-root` and `--token-file`
    given beside it and ignored; and the window then runs as always: one cordon, the lift, the lines.

    Catches: a verb that takes another identity than the certificate the file names."""
    var lease = FakeLease()
    lease.set_id("web-04")
    var ran = _drive(
        "--flags-file " + String(FLAGS) + " --state-root /elsewhere --token-file /token --for 1m",
        _host_with(_certified(), 0o644),
        lease,
    )
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(len(ran.seen), 1)
    assert_equal(ran.seen[0].server, "https://leases.example:7300")
    assert_equal(ran.seen[0].host_cert, String(CERT))
    assert_equal(ran.seen[0].host_key, String(KEY))
    assert_equal(ran.seen[0].ca_cert.value(), "/etc/js-agent/ca.pem")
    assert_equal(ran.seen[0].host, "web-04")
    assert_equal(len(lease.calls()), 2)
    assert_equal(lease.calls()[0], "cordon 300")
    assert_equal(lease.calls()[1], "uncordon")
    assert_equal(
        ran.out,
        "cordoned host=web-04 holder=cordon-4242-1700000000000 expires_in_ms=300000 leases=0\nidle host=web-04\nlifted"
        " host=web-04\n",
    )
    assert_equal(ran.err, "")


def test_the_host_id_of_the_file_is_the_host_cordoned() raises:
    """A flags file that names `--host-id=node-5` and a certificate cordons `node-5`.

    Catches: a verb that cordons the machine-id default when the file names a host."""
    var lease = FakeLease()
    lease.set_id("node-5")
    var text = _good() + "--host-cert=" + String(CERT) + "\n--host-key=" + String(KEY) + "\n"
    var ran = _drive("--flags-file " + String(FLAGS) + " --for 1m", _host_with(text, 0o644), lease)
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(ran.seen[0].host, "node-5")
    assert_equal(ran.seen[0].host_cert, String(CERT))
    assert_true(not Bool(ran.seen[0].ca_cert))


def test_without_a_host_certificate_the_verb_ends_with_status_2_naming_both_flags() raises:
    """A verb with no host certificate and key ends with status 2 naming both flags and connects to nothing, whether the
    flags file names none, or the verb's own flags do, and whatever `--state-root` and `--token-file` are given beside:
    they identify no host.

    Catches: a verb that cordons with some other identity."""
    for flags in [
        "--flags-file " + String(FLAGS) + " --for 1m",
        "--flags-file " + String(FLAGS) + " --state-root /state --token-file /token --for 1m",
        "--server https://leases.example:7300 --host-id node-5 --state-root /state --for 1m",
    ]:
        var ran = _drive(String(flags), _host_with(_good(), 0o644), FakeLease())
        assert_equal(ran.status, EXIT_USAGE, String(flags) + ": " + ran.err)
        assert_equal(ran.err, SAID, String(flags))
        assert_equal(len(ran.seen), 0, String(flags))


def _refused_file(file: String, mode: Int, beside: String, said: String, exact: Bool) raises:
    var flags = "--flags-file " + String(FLAGS) + " --for 1m " + beside
    var ran = _drive(flags, _host_with(file, mode), FakeLease())
    assert_equal(ran.status, EXIT_USAGE, flags + ": " + ran.err)
    if exact:
        assert_equal(ran.err, said, flags)
    else:
        assert_true((said in ran.err), flags + ": " + ran.err)
    assert_equal(len(ran.seen), 0, flags)


def test_a_flags_file_the_agent_would_refuse_or_a_second_value_is_a_usage_error() raises:
    """A file group or others can write; a file without the agent's required `--pool`; a file naming one of the host flags
    without the other; `--server`, `--host-id` or `--ca-cert` beside `--flags-file`; a file that is not there; and neither
    `--flags-file` nor `--server` each end with status 2, the reason on standard error and no connection made.

    Catches: a verb that trusts a file the agent would not, and one where a second value silently wins."""
    _refused_file(
        _good(),
        0o664,
        "",
        "js-agent cordon: --flags-file /etc/js-agent/flags: writable by group or others (mode 0664)\n",
        True,
    )
    _refused_file(
        "--server=https://leases.example:7300\n--host-id=node-5\n",
        0o644,
        "",
        "--pool <NAME>",
        False,
    )
    _refused_file(_good() + "--host-cert=" + String(CERT) + "\n", 0o644, "", "--host-key <PATH>", False)
    _refused_file(_good(), 0o644, "--server https://other:7300", "cannot be used with", False)
    _refused_file(_good(), 0o644, "--host-id node-6", "cannot be used with", False)
    _refused_file(_good(), 0o644, "--ca-cert /ca.pem", "cannot be used with", False)
    _refused_file(_good(), 0o644, "--host-cert /c", "cannot be used with", False)

    var missing = drive(
        _w("--flags-file " + String(FLAGS) + " --for 1m"), linux_machine(), FakeLease(), FakePace()
    )
    assert_equal(missing.status, EXIT_USAGE)
    assert_true(
        missing.err.startswith("js-agent cordon: --flags-file /etc/js-agent/flags: cannot be read: "), missing.err
    )
    assert_equal(len(missing.seen), 0)

    var neither = drive(_w("--host-id h-1 --for 1m"), linux_machine(), FakeLease(), FakePace())
    assert_equal(neither.status, EXIT_USAGE)
    assert_true(("--server" in neither.err), neither.err)
    assert_equal(len(neither.seen), 0)

    var twice = drive(
        _w("--flags-file " + String(FLAGS) + " --flags-file " + String(FLAGS) + " --for 1m"),
        _host_with(_good(), 0o644),
        FakeLease(),
        FakePace(),
    )
    assert_equal(twice.status, EXIT_USAGE)
    assert_true(("--flags-file" in twice.err), twice.err)


def _refusal(code: String) -> String:
    return (
        "js-agent cordon: credential error: cannot cordon the host: the server refused the host certificate ("
        + code
        + ")\n"
    )


def _refused_run(flags: String, code: String, said: String) raises:
    var lease = FakeLease()
    lease.on(KIND_CORDON, 0, Effect.fail(LeaseError.refused(code)))
    var ran = _drive(flags, _host_with(_certified(), 0o644), lease)
    assert_equal(ran.status, EXIT_FAILED, flags)
    assert_equal(ran.err, said, flags)
    assert_equal(ran.out, "", flags)
    assert_equal(len(lease.calls()), 1, flags)
    assert_equal(lease.calls()[0], "cordon 300", flags)


def test_a_refused_certificate_is_told_with_what_was_sent_and_for_which_host() raises:
    """What standard error says when the server refuses the host certificate: the refusal, then what was sent and for which
    host. Without `--flags-file` it adds how to send what the agent sends; with it, it does not. A refusal that is not of
    the certificate (`invalid-cordon`) gets no such line. Each run makes the one cordon call that was refused and lifts
    nothing.

    Catches: a refusal that leaves an operator guessing which identity the verb read."""
    var own = (
        "--server https://leases.example:7300 --host-cert "
        + String(CERT)
        + " --host-key "
        + String(KEY)
        + " --host-id-from-facts "
        + String(FACTS)
        + " --for 15m"
    )
    var from_file = "--flags-file " + String(FLAGS) + " --for 15m"
    var how = (
        "; to cordon with what the agent on this host presents, give the agent's flags file with --flags-file (such as"
        " /etc/js-agent/flags)"
    )
    var sent = "js-agent cordon: it sent the host certificate " + String(CERT) + " for host web-04"
    _refused_run(own, "certificate-host-mismatch", _refusal("certificate-host-mismatch") + sent + how + "\n")
    _refused_run(own, "http-401", _refusal("http-401") + sent + how + "\n")
    _refused_run(from_file, "host-certificate-required", _refusal("host-certificate-required") + sent + "\n")
    _refused_run(
        own,
        "invalid-cordon",
        "js-agent cordon: server error: cannot cordon the host: the server refused (invalid-cordon)\n",
    )


def main() raises:
    test_the_agents_flags_file_names_the_server_the_host_and_the_host_certificate()
    test_the_host_id_of_the_file_is_the_host_cordoned()
    test_without_a_host_certificate_the_verb_ends_with_status_2_naming_both_flags()
    test_a_flags_file_the_agent_would_refuse_or_a_second_value_is_a_usage_error()
    test_a_refused_certificate_is_told_with_what_was_sent_and_for_which_host()
    print("test_cordon_flags_file: PASS")
