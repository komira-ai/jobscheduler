# =============================================================================
# test_verify_checks.mojo: `verify`, the health checks, the host as another user,
# a bare host, the skipped certificate units, `compare` and a masked unit.
#
# Ports these tests of crates/js-mdm/tests/verify.rs, in its order:
# another_user_compares_readable_files_and_reports_the_rest_unreadable,
# each_health_check_fails_when_its_condition_does,
# a_bare_host_fails_every_check_and_reports_every_file_missing,
# without_acme_settings_the_certificate_units_are_skipped,
# compare_handles_odd_bytes_and_the_check_display_covers_each_form and
# a_masked_unit_is_reported_as_a_link. The first half is test_verify.mojo.
#
# `compare_handles_odd_bytes_and_the_check_display_covers_each_form` held one
# display form in Rust; the Mojo test asserts the three (`ok` with and without
# what it saw, and `FAIL`).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import Account, FakeHost, Ids, Kind, SYSTEMCTL
from js_mdm import (
    Check,
    ComparedKind,
    StringOutput,
    Want,
    checks,
    compare,
    verify_run,
)
from js_mdm.fixtures import (
    FakeEnv,
    FakeNet,
    SVC,
    Verified,
    argv,
    bytes_of,
    fake_env,
    installed_host,
    lines_starting,
    must_node,
    occurrences,
    verify_of,
)

comptime UNITS = "/etc/systemd/system"
comptime ETC = "/etc/js-mdm"
comptime STATE = "/var/lib/js-mdm"
comptime CERT = "/var/lib/js-mdm/lego/certificates/mdm.example.com.crt"


def _active() -> List[String]:
    return argv(
        "js-mdm-scep.service",
        "js-mdm-nanohub.service",
        "js-mdm-depserver.service",
        "js-mdm-proxy.service",
        "js-mdm-cert.timer",
        "js-mdm-proxy-reload.path",
    )


def _checkend() -> List[String]:
    return argv("/usr/bin/openssl", "x509", "-noout", "-checkend", "1814400", "-in", CERT)


def _go(mut env: FakeEnv, acme_on: Bool) raises -> Verified:
    var out = StringOutput()
    var v = verify_of(acme_on, List[String]())
    var ok = verify_run(env, v, out)
    return Verified(ok, out.text())


def test_another_user_compares_readable_files_and_reports_the_rest_unreadable() raises:
    """As another user the world-readable units compare, a file this user may
    not read is `unreadable`, and a note says why the checks of root-only files
    fail."""
    var h = installed_host()
    # The same machine seen by uid 1000.
    var other = FakeHost(1000)
    var paths = h.paths()
    for i in range(len(paths)):
        var n = must_node(h, paths[i])
        if n.kind == Kind.DIR:
            other.put_dir(paths[i], n.mode, Ids(n.uid, n.gid))
        else:
            other.put_file(paths[i], n.mode, Ids(n.uid, n.gid), n.bytes)
    other.add_user("js-mdm", SVC)
    other.reply(argv("/usr/bin/ss", "-Hltn"), 0, "")
    other.reply(_checkend(), 0, "")
    var active = _active()
    for i in range(len(active)):
        other.reply(argv(SYSTEMCTL, "is-active", active[i]), 0, "active\n")
    other.deny_read(ETC + "/Caddyfile")
    var env = fake_env(other^, FakeNet.empty())
    var ran = _go(env, True)
    assert_true(not ran.ok, ran.shown)
    assert_true(
        ran.shown.startswith("NOTE: not root: the checks of root-only files fail; run it as root\n"),
        ran.shown,
    )
    assert_true("same       /etc/systemd/system/js-mdm-scep.service\n" in ran.shown, ran.shown)
    assert_true(
        "unreadable /etc/js-mdm/Caddyfile: permission denied" in ran.shown, ran.shown
    )


def test_each_health_check_fails_when_its_condition_does() raises:
    """An inactive unit, a listener on the wrong address, a missing listener,
    something on port 80, an expiring or absent certificate, a state directory
    with the wrong mode, a secret too open and a missing user each fail their
    check with the reason."""
    var env = fake_env(installed_host(), FakeNet.empty())
    env.host.reply(argv(SYSTEMCTL, "is-active", "js-mdm-proxy.service"), 3, "inactive\n")
    env.host.reply(
        argv("/usr/bin/ss", "-Hltn"),
        0,
        "LISTEN 0 1 0.0.0.0:9004 0.0.0.0:*\nLISTEN 0 1 127.0.0.1:9001 *:*\nLISTEN 0 1 0.0.0.0:443 *:*\nLISTEN 0 1 10.0.0.10:443 *:*\nLISTEN 0 1 0.0.0.0:80 *:*\nLISTEN 0 1 [::]:80 *:*\n",
    )
    env.host.reply(_checkend(), 1, "")
    env.host.put_dir(STATE, 0o755, Ids(SVC, SVC))
    env.host.put_file(ETC + "/dns.env", 0o644, Ids(0, 0), bytes_of("K=v\n"))
    var ran = _go(env, True)
    assert_true(not ran.ok, ran.shown)
    var lines = argv(
        "FAIL  js-mdm-proxy.service is active: is inactive\n",
        "FAIL  NanoHUB listens on 127.0.0.1:9004 only: listening on 0.0.0.0:9004\n",
        "FAIL  SCEP listens on 127.0.0.1:9005 only: nothing listens there\n",
        "ok    depserver listens on 127.0.0.1:9001 only\n",
        "FAIL  the proxy listens on 10.0.0.10:443 only: listening on 0.0.0.0:443, 10.0.0.10:443\n",
        "FAIL  nothing listens on port 80: listening on 0.0.0.0:80, [::]:80\n",
        "FAIL  the certificate is valid for 21 more days: expires sooner, or is not a certificate\n",
        "FAIL  /var/lib/js-mdm is a 0700 directory of js-mdm: is Dir 0755 uid 900, not Dir 0700 uid 900\n",
        "FAIL  /etc/js-mdm/dns.env is a 0600 file of root: is File 0644 uid 0, not File 0600 uid 0\n",
    )
    for i in range(len(lines)):
        assert_true(lines[i] in ran.shown, "missing " + lines[i] + " in\n" + ran.shown)

    # The certificate gone, and the service user gone.
    env.host.remove(CERT)
    env.host.reply(argv("/usr/bin/getent", "passwd", "js-mdm"), 2, "")
    var gone = _go(env, True)
    assert_true(
        ("FAIL  the certificate is valid for 21 more days: " + CERT + " is not there\n") in gone.shown,
        gone.shown,
    )
    assert_true("is a 0700 directory of js-mdm: no user js-mdm\n" in gone.shown, gone.shown)
    env.host.remove(ETC + "/nanohub.env")
    var secret = _go(env, True)
    assert_true(
        "nanohub.env is a 0600 file of root: /etc/js-mdm/nanohub.env is not there\n"
        in secret.shown,
        secret.shown,
    )
    # ss failing is reported on every listener check, not guessed.
    env.host.reply(argv("/usr/bin/ss", "-Hltn"), 1, "")
    var no_ss = _go(env, True)
    assert_equal(occurrences(no_ss.shown, "ss exited with status 1"), 5)


def test_a_bare_host_fails_every_check_and_reports_every_file_missing() raises:
    """On a host where no program answers every check that needs one fails with
    the reason, no file is `same`, and a command that could not be started for
    the certificate check is a failed check too."""
    var env = fake_env(FakeHost(0), FakeNet.empty())
    var ran = _go(env, True)
    assert_true(not ran.ok, ran.shown)
    assert_true(
        "FAIL  js-mdm-scep.service is active: fake host: unexpected command" in ran.shown,
        ran.shown,
    )
    assert_true(
        "FAIL  the certificate is valid for 21 more days: /var/lib/js-mdm/lego/certificates/mdm.example.com.crt is not there"
        in ran.shown,
        ran.shown,
    )
    assert_equal(occurrences(ran.shown, "missing    "), 11)
    assert_true("\nsame" not in ran.shown, ran.shown)

    # A command that could not be started for the certificate check is a failed check too.
    var v = verify_of(True, List[String]())
    var bare = FakeHost(0)
    bare.put_file(CERT, 0o644, Ids(0, 0), bytes_of("c"))
    var rows = checks(bare, v)
    var found = False
    for i in range(len(rows)):
        if rows[i].name.startswith("the certificate"):
            found = True
            assert_true(not rows[i].passed, rows[i].line())
            assert_true("unexpected command" in rows[i].detail, rows[i].detail)
    assert_true(found, "no check of the certificate")


def test_without_acme_settings_the_certificate_units_are_skipped() raises:
    """When the settings have no ACME keys the certificate job's units are
    skipped, said so, and not counted as missing."""
    var env = fake_env(installed_host(), FakeNet.empty())
    var ran = _go(env, False)
    assert_true(ran.ok, ran.shown)
    assert_true(
        "skipped  the certificate job's units: the settings have no ACME keys\n" in ran.shown,
        ran.shown,
    )
    assert_equal(lines_starting(ran.shown, "same       "), 6 + 1)


def _want(path: String, text: String) -> Want:
    return Want(path, text, 0o644, Account.root())


def test_compare_handles_odd_bytes_and_the_check_display_covers_each_form() raises:
    """Invalid UTF-8 is compared as text with replacement characters, a missing
    file is `Missing`, a stat that fails is `Unreadable`, and a `Check` is shown
    as `ok`, `ok` with what it saw, or `FAIL` with why."""
    var host = FakeHost(0)
    var odd = List[UInt8]()
    odd.append(0xFF)
    odd.append(0xFE)
    odd.append(10)
    host.put_file("/f", 0o644, Ids(0, 0), odd)
    var none = List[String]()
    var differs = compare(host, _want("/f", "x\n"), none)
    assert_true(differs.how.kind == ComparedKind.DIFFERS, "the odd bytes equal x")
    var same = compare(host, _want("/f", "\ufffd\ufffd\n"), none)
    assert_true(same.how.is_same(), "the odd bytes are not their replacement characters")
    var absent = compare(host, _want("/none", "x"), none)
    assert_true(absent.how.kind == ComparedKind.MISSING, "a missing file")
    host.put_file("/hidden", 0o644, Ids(0, 0), bytes_of("x"))
    host.deny_stat("/hidden")
    var hidden = compare(host, _want("/hidden", "x"), none)
    assert_true(hidden.how.kind == ComparedKind.UNREADABLE, "a denied stat")
    assert_equal(hidden.how.why, "permission denied")
    assert_equal(Check("n", True, "seen").line(), "ok    n: seen")
    assert_equal(Check("n", True, "").line(), "ok    n")
    assert_equal(Check("n", False, "why").line(), "FAIL  n: why")


def test_a_masked_unit_is_reported_as_a_link() raises:
    """A unit an admin masked, a link to /dev/null, is neither `same` nor
    `missing` but `wrong` (a link), and fails the run."""
    var env = fake_env(installed_host(), FakeNet.empty())
    var path = UNITS + "/js-mdm-scep.service"
    env.host.put_symlink(path, "/dev/null")
    var ran = _go(env, True)
    assert_true(not ran.ok, ran.shown)
    assert_true(
        ("wrong      " + path + ": is Other 0777 owner 0:0, not File 0644 owner root:root\n")
        in ran.shown,
        ran.shown,
    )
    assert_true(("same       " + path) not in ran.shown, ran.shown)
    assert_true(("missing    " + path) not in ran.shown, ran.shown)


def main() raises:
    test_another_user_compares_readable_files_and_reports_the_rest_unreadable()
    test_each_health_check_fails_when_its_condition_does()
    test_a_bare_host_fails_every_check_and_reports_every_file_missing()
    test_without_acme_settings_the_certificate_units_are_skipped()
    test_compare_handles_odd_bytes_and_the_check_display_covers_each_form()
    test_a_masked_unit_is_reported_as_a_link()
