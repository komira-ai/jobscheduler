# =============================================================================
# test_cordon_verb.mojo: `js-agent cordon` as a whole: its flags, the identity it presents, the
# host it names, and the exit status and words of each way the window can end, over a fake lease
# server and a clock moved by hand (js_agent_admin.cordon).
#
# Ports crates/js-agent/tests/agent/cordon/verb.rs: `--help`, every usage error (status 2 with the
# flag named, nothing printed, no connection made), a connector that refuses a flag, `--state-root`
# and `--token-file` accepted and ignored, the default host of Linux and of a Mac, the three ends of
# a window (0, 3, 1), the holder named on every call and a take-over asked once, a holder that is not
# an id, `--for` and `--lease-secs`, `--host-id-from-facts`, and the certificate the verb sends.
#
# Not ported, with the reason: `the_entry_point_answers_the_verb_and_reports_signal_handlers_that_
# cannot_be_set` tests `main_with` and `run_system`, the program's glue of signals and the system
# clock, which this package does not have (komira has no signal-handling seam the verb could use; the
# process entry is a later step). `default_holder_name` is the pure part of that glue and is tested here.
#
# Catches: a wrong flag that starts a window, a usage error reported as a server error, a connector
# refusal reported as a server error, a script of an earlier release refused, a default host that
# differs from the agent's, an exit status that does not tell a script which end happened, a holder
# parsed and not sent, a default holder that is not used, a take-over sent at each renewal, a unit read
# wrong, a facts file that falls back to the machine-id default, and a certificate sent without its key.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_host.facts import host_id, machine_id
from js_agent_host.seams import FileFacts
from js_types import CordonHolder
from js_client import JobError

from js_agent_admin.cordon import (
    EXIT_FAILED,
    EXIT_OK,
    EXIT_OTHER_HOLDER,
    EXIT_USAGE,
    default_holder_name,
)
from js_agent_admin.fake import (
    DEFAULT_HOLDER,
    Effect,
    FakeLease,
    FakePace,
    KIND_CORDON,
    Machine,
    Ran,
    bare_machine,
    drive,
    drive_named,
    drive_refusing,
    linux_machine,
    mac_machine,
)
from js_agent_admin.own_host import LeaseError

comptime BASE = "--server http://127.0.0.1:7300 --host-cert /host.crt --host-key /host.key --host-id h-1"


def _w(text: String) -> List[String]:
    var out = List[String]()
    for piece in text.split(" "):
        if piece.byte_length() > 0:
            out.append(String(piece))
    return out^


def _with(more: String) -> List[String]:
    """`BASE` and `more`."""
    return _w(String(BASE) + " " + more)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _repeat(ch: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += ch
    return out^


def _run(flags: List[String]) raises -> Ran:
    """Runs the verb on a Linux host against an idle fake server."""
    return drive(flags, linux_machine(), FakeLease(), FakePace())


def _no_lease_words() -> String:
    return "--host-cert and --host-key: required, here or in the --flags-file that names them"


def _usage(flags: List[String], var machine: Machine, word: String) raises:
    var ran = drive(flags, machine^, FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_USAGE, String(len(flags)) + " flags: " + ran.err)
    assert_true(ran.err.startswith("js-agent cordon: "), ran.err)
    assert_true((word in ran.err), word + ": " + ran.err)
    assert_equal(ran.out, "")
    assert_equal(len(ran.seen), 0)


def test_help_lists_the_lines_the_statuses_and_the_lapse_of_a_killed_verb() raises:
    """`--help` exits 0 with the text on standard output and nothing on standard error, connects to nothing, names every
    line the verb prints and every exit status, and says that a process killed with SIGKILL leaves its cordon to lapse
    within `--lease-secs`.

    Catches: a help that is an error, one that is silent about the lapse, and one that stops listing a line a script
    reads, the holder and the ways to recover from a stale one."""
    var ran = _run(_w("--help"))
    assert_equal(ran.status, EXIT_OK)
    assert_equal(ran.err, "")
    assert_equal(len(ran.seen), 0)
    for word in [
        "cordoned host=<id> holder=<h> expires_in_ms=<n> leases=<n>",
        "idle host=<id>",
        "lifted host=<id>",
        "lapsed host=<id>",
        "kept host=<id> reason=already_cordoned holder=<h|-> expires_in_ms=<n>",
        "kept host=<id> reason=taken_over holder=<h|->",
        "SIGHUP",
        "--take-over",
        "js host uncordon --host-id <id>",
        "SIGKILL",
        "lapses by itself within --lease-secs",
        "3 another holder's cordon",
        "--for <DURATION>",
        "--lease-secs <N>",
    ]:
        assert_true((String(word) in ran.out), String(word) + ": " + ran.out)


def test_a_wrong_flag_or_file_ends_with_status_2_and_names_the_flag() raises:
    """No server, no `--for`, a `--for` that is not a duration, a `--lease-secs` of 0 and of one more than the server's cut,
    a flag the verb does not have, no host certificate, a host id that cannot be one and a machine id that cannot be read
    each end with status 2 and a message naming what is wrong, print nothing, and ask the connector for nothing.

    Catches: a wrong flag that starts a window and one that reports a usage error as a server error."""
    _usage(_w(""), linux_machine(), "--server")
    _usage(_w(BASE), linux_machine(), "--for")
    _usage(_with("--for 2x"), linux_machine(), '"2x" is not a duration')
    _usage(_with("--for 1h --lease-secs 0"), linux_machine(), "--lease-secs")
    _usage(_with("--for 1h --lease-secs 3601"), linux_machine(), "--lease-secs")
    _usage(_with("--for 1h --nope"), linux_machine(), "--nope")
    _usage(
        _w("--server http://127.0.0.1:1 --for 1h --host-id h-1"),
        linux_machine(),
        _no_lease_words(),
    )
    _usage(
        _w("--server http://127.0.0.1:1 --host-cert /c --host-key /k --for 1h --host-id UPPER"),
        linux_machine(),
        "--host-id",
    )
    _usage(
        _w("--server http://127.0.0.1:1 --host-cert /c --host-key /k --for 1h"),
        bare_machine(),
        "pass --host-id",
    )


def test_a_flag_the_connector_refuses_ends_with_status_2() raises:
    """A connector that refuses a flag (an unreadable `--ca-cert`, a host key of the wrong mode) ends the verb with status 2
    and the connector's own words.

    Catches: a connection error reported as a server error, which would send an operator to the server."""
    var ran = drive_refusing(
        _with("--for 1h --ca-cert /ca.pem"),
        linux_machine(),
        JobError.flag_error("--ca-cert", "/ca.pem: no certificate found"),
        FakePace(),
    )
    assert_equal(ran.status, EXIT_USAGE)
    assert_equal(ran.err, "js-agent cordon: --ca-cert: /ca.pem: no certificate found\n")
    assert_equal(ran.out, "")
    assert_equal(ran.seen[0].ca_cert.value(), "/ca.pem")


def test_the_state_root_and_the_token_file_are_accepted_and_ignored() raises:
    """`--state-root` and `--token-file` given beside the host certificate and key are ignored: the connector is told the
    certificate and nothing else, and a state root that is not there changes nothing.

    Catches: a verb that reads a file of an earlier login, or one that refuses the flags a script written for an earlier
    release gives."""
    var ran = _run(_with("--token-file /no/such/token --state-root /no/such/state --for 1m"))
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(ran.seen[0].host_cert, "/host.crt")
    assert_equal(ran.seen[0].host_key, "/host.key")
    assert_equal(ran.err, "")


def _host_is_machines_id(var machine: Machine) raises:
    var found = machine_id(machine.platform, machine.commands, machine.files)
    var id = host_id(found)
    var lease = FakeLease()
    lease.set_id(id)
    var flags = _w("--server http://127.0.0.1:1 --host-cert /c --host-key /k --for 1m")
    var ran = drive(flags, machine^, lease, FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(ran.seen[0].host, id)
    assert_equal(ran.seen[0].host.byte_length(), 34)
    assert_true(id.startswith("h-"))


def test_the_default_host_is_the_one_the_agent_registers_under() raises:
    """Without `--host-id` the verb cordons the id the agent registers under (`h-` and a salted hash of the machine id), on
    Linux from `/etc/machine-id` and on a Mac from the platform UUID; with it, the id named.

    Catches: a default that differs from the agent's, which would cordon a host the agent is not."""
    _host_is_machines_id(linux_machine())
    _host_is_machines_id(mac_machine())
    var ran = _run(_with("--for 1m"))
    assert_equal(ran.seen[0].host, "h-1")


def test_the_statuses_tell_held_from_another_holders_cordon_from_an_error() raises:
    """The three ways the window ends, each as status, standard output and standard error: held and lifted (0, the three
    lines, nothing on stderr), another holder's cordon (3, the `kept` line, a message on stderr, the cordon left in place) and
    a server error (1, nothing on stdout, the message on stderr).

    Catches: an exit status that does not tell a script which of them happened."""
    var more = _with("--for 10m")

    var ran = drive(more, linux_machine(), FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_OK)
    assert_equal(
        ran.out,
        "cordoned host=h-1 holder=cordon-4242-1700000000000 expires_in_ms=300000 leases=0\nidle host=h-1\nlifted"
        " host=h-1\n",
    )
    assert_equal(ran.err, "")

    var found = FakeLease()
    found.set_cordoned(True)
    ran = drive(more, linux_machine(), found, FakePace())
    assert_equal(ran.status, EXIT_OTHER_HOLDER)
    assert_equal(ran.out, "kept host=h-1 reason=already_cordoned holder=- expires_in_ms=0\n")
    assert_equal(
        ran.err,
        "js-agent cordon: host h-1 is cordoned by another holder; it is left in place (--take-over takes it over)\n",
    )
    assert_true(found.cordoned())

    var down = FakeLease()
    down.on(KIND_CORDON, 0, Effect.fail(LeaseError.unreachable("cannot talk to the server")))
    ran = drive(more, linux_machine(), down, FakePace())
    assert_equal(ran.status, EXIT_FAILED)
    assert_equal(ran.out, "")
    assert_equal(ran.err, "js-agent cordon: server error: cannot cordon the host: cannot talk to the server\n")


def test_the_exit_statuses_are_0_1_2_and_3() raises:
    """The four statuses are the numbers the page and the help give.

    Catches: a status renumbered."""
    assert_equal(EXIT_OK, 0)
    assert_equal(EXIT_FAILED, 1)
    assert_equal(EXIT_USAGE, 2)
    assert_equal(EXIT_OTHER_HOLDER, 3)


def _cordoned(holder: String) -> String:
    return "cordoned host=h-1 holder=" + holder + " expires_in_ms=300000 leases=0"


def _first_line(text: String) -> String:
    return String(text.split("\n")[0])


def test_the_holder_is_named_on_every_call_and_a_take_over_is_asked_once() raises:
    """The holder given is sent on the cordon, every renewal and the lift, and printed on the `cordoned` line; with none the
    name the entry point made is used the same way; `--take-over` is sent on the first call only and takes a cordon that
    another holds, which is then lifted.

    Catches: a holder that is parsed and not sent, a default that is not used, and a take-over that is sent again at each
    renewal."""
    var lease = FakeLease()
    var ran = drive(_with("--for 200s --holder ops.alice-1"), linux_machine(), lease, FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(_first_line(ran.out), _cordoned("ops.alice-1"))
    assert_equal(len(lease.cordon_asks()), 2)
    assert_equal(lease.cordon_asks()[0], "ops.alice-1 take_over=false")
    assert_equal(lease.cordon_asks()[1], "ops.alice-1 take_over=false")
    assert_equal(len(lease.uncordon_asks()), 1)
    assert_equal(lease.uncordon_asks()[0], "ops.alice-1")

    lease = FakeLease()
    ran = drive(_with("--for 200s"), linux_machine(), lease, FakePace())
    assert_equal(_first_line(ran.out), _cordoned(DEFAULT_HOLDER))
    assert_equal(lease.uncordon_asks()[0], DEFAULT_HOLDER)

    lease = FakeLease()
    lease.set_cordoned(True)
    lease.set_holder(Optional[String]("dead-requester"))
    ran = drive(_with("--for 200s --holder me --take-over"), linux_machine(), lease, FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(_first_line(ran.out), _cordoned("me"))
    assert_equal(lease.cordon_asks()[0], "me take_over=true")
    assert_equal(lease.cordon_asks()[1], "me take_over=false")
    assert_false(lease.cordoned())


def test_a_holder_that_is_not_an_id_is_a_usage_error() raises:
    """A holder that is empty, upper case, spaced or too long is a usage error: status 2, the flag named on standard error,
    nothing printed and no connection made; and a default holder the entry point made badly is a usage error too.

    Catches: a holder sent to the server to be refused there."""
    var bads: List[String] = ["", "Ops", "a b"]
    bads.append(_repeat("x", 64))
    for bad in bads:
        var flags = _with("--for 10m --holder")
        flags.append(bad)
        var ran = drive(flags, linux_machine(), FakeLease(), FakePace())
        assert_equal(ran.status, EXIT_USAGE, bad)
        assert_true(("--holder" in ran.err), ran.err)
        assert_equal(ran.out, "")
        assert_equal(len(ran.seen), 0)

    var lease = FakeLease()
    var ran = drive_named(_with("--for 10m"), linux_machine(), lease, FakePace(), "Not A Holder")
    assert_equal(ran.status, EXIT_USAGE)
    assert_true(ran.err.startswith("js-agent cordon: --holder: "), ran.err)
    assert_equal(len(lease.calls()), 0)


def _window_passes(text: String, seconds: UInt64) raises:
    var lease = FakeLease()
    var pace = FakePace()
    var ran = drive(_with("--for " + text), linux_machine(), lease, pace)
    assert_equal(ran.status, EXIT_OK, text + ": " + ran.err)
    assert_equal(pace.elapsed_ms(), seconds * 1000, text)
    assert_equal(lease.calls()[0], "cordon 300")


def test_for_and_lease_secs_set_the_window_and_the_request() raises:
    """Each duration form is the number of seconds it says (the window passes on the clock to the second), `--lease-secs` is
    what each cordon request asks for, and the default is 300.

    Catches: a unit read wrong and a flag that is parsed and not used."""
    _window_passes("45s", 45)
    _window_passes("90m", 5400)
    _window_passes("2h", 7200)
    _window_passes("1h30m5s", 5405)
    _window_passes("1d", 86400)
    var lease = FakeLease()
    var pace = FakePace()
    _ = drive(_with("--for 2h --lease-secs 3600"), linux_machine(), lease, pace)
    assert_equal(lease.calls()[0], "cordon 3600")
    assert_equal(pace.waits()[0], UInt64(1_200_000), "a third of 3600 s")
    var short = FakeLease()
    var quick = FakePace()
    _ = drive(_with("--for 1m --lease-secs 1"), linux_machine(), short, quick)
    assert_equal(short.calls()[0], "cordon 1")
    assert_equal(quick.waits()[0], UInt64(333))


def _facts_file(text: String) -> FileFacts:
    """A facts file of hostkeeper's daemon, as a root-owned file."""
    return FileFacts(True, 0o644, UInt32(0), _bytes(text))


def test_the_facts_file_names_the_host_to_cordon() raises:
    """`--host-id-from-facts` cordons the host the facts file's `host_id` names, the id an agent started with the same flag
    registers under.

    Catches: a cordon verb that keeps the machine-id default for such a host, and so cordons a host the agent is not."""
    var machine = linux_machine().with_facts(
        "/facts.json", _facts_file('{"schema":1,"host_id":"web-04","host_group":"web"}')
    )
    var lease = FakeLease()
    lease.set_id("web-04")
    var flags = _w("--server http://127.0.0.1:1 --host-cert /c --host-key /k --host-id-from-facts /facts.json --for 1m")
    var ran = drive(flags, machine^, lease, FakePace())
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(ran.seen[0].host, "web-04")


def test_a_facts_file_that_cannot_be_used_or_a_second_id_flag_is_a_usage_error() raises:
    """A facts file that cannot be used, and `--host-id` given beside `--host-id-from-facts`, end the verb with status 2, the
    reason on standard error and no connection made.

    Catches: a refused file that falls back to the machine-id default, and a pair of flags where one silently wins."""
    var flags = _w("--server http://127.0.0.1:1 --host-cert /c --host-key /k --host-id-from-facts /facts.json --for 1m")
    var machine = linux_machine().with_facts("/facts.json", _facts_file('{"schema":2,"host_id":"web-04"}'))
    var ran = drive(flags, machine^, FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_USAGE)
    assert_equal(ran.err, "js-agent cordon: --host-id-from-facts /facts.json: schema 2, this agent reads 1\n")
    assert_equal(len(ran.seen), 0)

    var other = linux_machine().with_facts("/facts.json", _facts_file('{"schema":2,"host_id":"web-04"}'))
    ran = drive(_with("--host-id-from-facts /facts.json --for 1m"), other^, FakeLease(), FakePace())
    assert_equal(ran.status, EXIT_USAGE)
    assert_true(("cannot be used with" in ran.err), ran.err)
    assert_equal(len(ran.seen), 0)

    var absent = drive(flags, linux_machine(), FakeLease(), FakePace())
    assert_equal(absent.status, EXIT_USAGE)
    assert_true(absent.err.startswith("js-agent cordon: --host-id-from-facts /facts.json: cannot be read: "), absent.err)


def test_the_host_certificate_is_what_the_verb_sends() raises:
    """The connector is told the server, the host certificate and the key it was given, over a loopback or any other server.

    Catches: a verb that connects with another identity than the one hostkeeper keeps."""
    var flags = _w(
        "--server https://leases.example:7300 --host-cert /run/hostkeeper/host.pem --host-key /run/hostkeeper/host.key"
        " --host-id h-1 --for 1m"
    )
    var ran = _run(flags)
    assert_equal(ran.status, EXIT_OK, ran.err)
    assert_equal(ran.seen[0].server, "https://leases.example:7300")
    assert_equal(ran.seen[0].host_cert, "/run/hostkeeper/host.pem")
    assert_equal(ran.seen[0].host_key, "/run/hostkeeper/host.key")
    assert_false(Bool(ran.seen[0].ca_cert))
    assert_equal(len(ran.seen), 1)


def test_one_host_flag_without_the_other_ends_the_verb_naming_the_other() raises:
    """One of the two host flags without the other ends the verb with status 2, naming the flag that is missing, in both
    directions, and connects to nothing.

    Catches: a certificate sent without its key."""
    _usage(
        _w("--server https://leases.example:7300 --host-cert /run/hostkeeper/host.file --host-id h-1 --for 1m"),
        linux_machine(),
        "the following required arguments were not provided:\n  --host-key <PATH>",
    )
    _usage(
        _w("--server https://leases.example:7300 --host-key /run/hostkeeper/host.file --host-id h-1 --for 1m"),
        linux_machine(),
        "the following required arguments were not provided:\n  --host-cert <PATH>",
    )


def test_the_default_holder_is_the_pid_and_the_unix_millis() raises:
    """The name made for a run is `cordon-<pid>-<unix millis>`, a valid holder id at the widest pid and time there are.

    Catches: a default holder that is not an id, which would fail every run that gives none."""
    assert_equal(default_holder_name(4242, 1_700_000_000_000), "cordon-4242-1700000000000")
    var widest = default_holder_name(UInt64(4_294_967_295), UInt64.MAX)
    assert_equal(widest, "cordon-4294967295-18446744073709551615")
    assert_equal(String(CordonHolder.new(widest)), widest)
    assert_equal(String(CordonHolder.new(default_holder_name(0, 0))), "cordon-0-0")


def main() raises:
    test_help_lists_the_lines_the_statuses_and_the_lapse_of_a_killed_verb()
    test_a_wrong_flag_or_file_ends_with_status_2_and_names_the_flag()
    test_a_flag_the_connector_refuses_ends_with_status_2()
    test_the_state_root_and_the_token_file_are_accepted_and_ignored()
    test_the_default_host_is_the_one_the_agent_registers_under()
    test_the_statuses_tell_held_from_another_holders_cordon_from_an_error()
    test_the_exit_statuses_are_0_1_2_and_3()
    test_the_holder_is_named_on_every_call_and_a_take_over_is_asked_once()
    test_a_holder_that_is_not_an_id_is_a_usage_error()
    test_for_and_lease_secs_set_the_window_and_the_request()
    test_the_facts_file_names_the_host_to_cordon()
    test_a_facts_file_that_cannot_be_used_or_a_second_id_flag_is_a_usage_error()
    test_the_host_certificate_is_what_the_verb_sends()
    test_one_host_flag_without_the_other_ends_the_verb_naming_the_other()
    test_the_default_holder_is_the_pid_and_the_unix_millis()
    print("test_cordon_verb: PASS")
