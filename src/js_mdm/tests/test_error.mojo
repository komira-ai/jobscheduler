# =============================================================================
# test_error.mojo: the exit code and the text of each error of a verb.
#
# Ports crates/js-mdm/tests/error.rs: failures_exit_1_and_refusals_exit_2.
#
# The test with no Rust counterpart, every_error_has_the_exact_text_of_the_rust_program,
# holds each of the 27 variants to the text of the Rust crate's `#[error(..)]`
# (crates/js-mdm/src/error.rs), which a script and an operator read.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import Cmd, ExecError, FakeHost, HostError, Mode, Plan, Sink, Step, StringSink, execute
from js_mdm import ArchiveError, MdmError
from js_mdm_core import MdmConfig, Packing


struct _BrokenSink(Sink):
    """A sink every write to which fails, as a closed pipe does."""

    def __init__(out self):
        pass

    def put(mut self, text: String) raises HostError:
        raise HostError.other("pipe")


def _not_root(euid: Int) raises -> ExecError:
    """The error of applying a plan as the user `euid`."""
    var host = FakeHost(euid)
    var sink = StringSink()
    try:
        execute(Plan(), Mode.APPLY, host, sink)
    except e:
        return e^
    raise Error("applying a plan as uid " + String(euid) + " was allowed")


def _step_failed() raises -> ExecError:
    """The error of a plan whose one step runs a program the fake host was not
    told about."""
    var host = FakeHost(0)
    var plan = Plan()
    plan.steps.append(Step.Run(Cmd("/bin/x")))
    var sink = StringSink()
    try:
        execute(plan, Mode.APPLY, host, sink)
    except e:
        return e^
    raise Error("a step of an unknown program succeeded")


def _write_failed() raises -> ExecError:
    """The error of a plan that cannot be written out."""
    var host = FakeHost(1000)
    var sink = _BrokenSink()
    try:
        execute(Plan(), Mode.DRY_RUN, host, sink)
    except e:
        return e^
    raise Error("a plan was written to a broken sink")


def test_failures_exit_1_and_refusals_exit_2() raises:
    """An error that is a step, a download, a program or the machine failing
    exits 1 (retry); one that is the input or the host refused exits 2 (fix
    the input). A script tells them apart by it."""
    var failed = List[MdmError]()
    failed.append(MdmError.exec(_step_failed()))
    failed.append(MdmError.exec(_write_failed()))
    failed.append(MdmError.io(HostError.other("x")))
    failed.append(MdmError.rejected("t", "", "", ""))
    failed.append(MdmError.download("", ""))
    failed.append(MdmError.command("", 1))
    failed.append(MdmError.no_certificate(""))
    failed.append(MdmError.not_certificate(""))
    for k in range(len(failed)):
        assert_equal(failed[k].exit_code(), 1, failed[k].text())

    var refused = List[MdmError]()
    var parsed = False
    try:
        _ = MdmConfig.parse("")
        parsed = True
    except e:
        refused.append(MdmError.config(e))
    assert_true(not parsed, "an empty settings file was accepted")
    refused.append(MdmError.exec(_not_root(5)))
    refused.append(MdmError.no_file("/x"))
    refused.append(MdmError.fetch_as_root())
    refused.append(MdmError.port_held(443))
    refused.append(MdmError.needs_root("v", 5))
    refused.append(MdmError.no_lego("/x"))
    for k in range(len(refused)):
        assert_equal(refused[k].exit_code(), 2, refused[k].text())


def test_every_error_has_the_exact_text_of_the_rust_program() raises:
    """Each variant's text, as the Rust crate words it, with the fields it
    names; the octal mode is padded to four digits."""
    assert_equal(MdmError.no_file("/c").text(), "/c is not there")
    assert_equal(
        MdmError.fetch_as_root().text(),
        "run fetch as yourself, not root: downloads never run as root",
    )
    assert_equal(
        MdmError.in_git_tree("/d", "/d/.git").text(),
        "--dir /d is inside a git work tree (/d/.git exists): keep archives and keys outside every repository",
    )
    assert_equal(
        MdmError.kept_differs("/f", "aa", "bb").text(),
        "/f: sha256 aa is not the pin bb: delete it and re-run",
    )
    assert_equal(
        MdmError.rejected("caddy", "aa", "bb", "/f.rejected").text(),
        "caddy: the download's sha256 aa is not the pin bb (kept as /f.rejected for inspection)",
    )
    assert_equal(
        MdmError.download("https://u/x", "answered 404").text(),
        "download of https://u/x failed: answered 404",
    )
    assert_equal(
        MdmError.needs_root("tls", 1000).text(),
        "tls reads root-only files: run it as root, even for a dry run (effective uid is 1000)",
    )
    assert_equal(
        MdmError.no_archive("/a.zip").text(),
        "/a.zip is missing (js-mdm fetch --apply downloads it)",
    )
    assert_equal(
        MdmError.archive_differs("/a.zip", "aa", "bb").text(),
        "/a.zip: sha256 aa is not the pin bb",
    )
    assert_equal(
        MdmError.is_link("/var/lib/js-mdm").text(),
        "/var/lib/js-mdm is a symbolic link: name the real directory",
    )
    assert_equal(
        MdmError.archive_too_big("/a.zip", 10).text(),
        "/a.zip is larger than the 10 bytes an archive may be",
    )
    assert_equal(
        MdmError.secret_other("/e", "KEY").text(),
        "/e has no value for KEY but holds other lines: remove them or give KEY a value, and run again",
    )
    assert_equal(
        MdmError.bad_ignore("a\nb").text(),
        "--ignore \"a\\nb\" must be one non-empty line",
    )
    assert_equal(
        MdmError.not_carried("10.0.0.10").text(),
        "no interface carries MDM_BIND=10.0.0.10 (ip -4 addr)",
    )
    assert_equal(
        MdmError.port_held(9005).text(),
        "port 9005 is held by another process (ss -ltnp 'sport = :9005')",
    )
    assert_equal(
        MdmError.secret_mode("/s", 0o644, 0).text(),
        "/s has mode 0644 and uid 0, not 0600 and root: chmod 600 /s; chown root:root /s",
    )
    assert_equal(
        MdmError.secret_mode("/s", 0o7, 5).text(),
        "/s has mode 0007 and uid 5, not 0600 and root: chmod 600 /s; chown root:root /s",
    )
    assert_equal(
        MdmError.no_secret("/s", "KEY").text(), "/s has no KEY= line with a value"
    )
    assert_equal(
        MdmError.secret_value("/s", "KEY").text(),
        "/s: the value of KEY holds a control character",
    )
    assert_equal(
        MdmError.no_lego("/l").text(), "/l is missing: js-mdm install --apply installs it"
    )
    assert_equal(
        MdmError.lego_flag("/l", "--dns").text(),
        "/l run --help lists no --dns: not the lego the pins name",
    )
    assert_equal(MdmError.command("ip -o", 3).text(), "ip -o exited with status 3")
    assert_equal(
        MdmError.no_certificate("/c.crt").text(),
        "no certificate at /c.crt after the certificate unit ran: journalctl -u on its unit",
    )
    assert_equal(
        MdmError.not_certificate("/c.crt").text(),
        "/c.crt is there and is not a PEM certificate",
    )
    assert_equal(
        MdmError.io(HostError.permission_denied()).text(),
        "permission denied",
    )
    assert_equal(
        MdmError.exec(_not_root(5)).text(),
        "applying a plan needs root (effective uid is 5)",
    )
    assert_equal(
        MdmError.exec(_step_failed()).text(),
        "step 1 (run /bin/x) failed: fake host: unexpected command /bin/x",
    )
    assert_equal(
        MdmError.exec(_write_failed()).text(), "cannot write the plan out: pipe"
    )
    assert_equal(
        MdmError.archive(ArchiveError.no_member("a.zip", "m")).text(),
        "a.zip has no m, or it is empty",
    )
    assert_equal(
        MdmError.archive(ArchiveError.unreadable("a.zip", Packing.Zip, "malformed zip")).text(),
        "a.zip is not a readable Zip archive: malformed zip",
    )


def test_the_numbers_of_an_error_are_kept_in_its_fields() raises:
    """The fields a verb's caller reads: the uid of a refusal, the port, the
    status of a command, the mode of a secret file and the cap of an archive.
    (No Rust counterpart: Rust matches on the variant's fields.)"""
    assert_equal(MdmError.needs_root("install", 1000).euid, 1000)
    assert_equal(MdmError.port_held(9005).port, 9005)
    assert_equal(MdmError.command("x", 1).code, 1)
    var mode = MdmError.secret_mode("/s", 0o644, 5)
    assert_equal(mode.mode, 0o644)
    assert_equal(mode.uid, 5)
    assert_equal(MdmError.archive_too_big("/a", 10).max, 10)
    assert_equal(MdmError.lego_flag("/l", "--dns").flag, "--dns")


def main() raises:
    test_failures_exit_1_and_refusals_exit_2()
    test_every_error_has_the_exact_text_of_the_rust_program()
    test_the_numbers_of_an_error_are_kept_in_its_fields()
