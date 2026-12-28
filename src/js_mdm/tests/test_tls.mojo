# =============================================================================
# test_tls.mojo: `tls` and the secret reader on the fake host.
#
# Ports crates/js-mdm/tests/tls.rs:
# a_dry_run_lists_the_units_and_the_first_issuance_and_shows_no_key,
# apply_writes_the_core_units_issues_once_then_starts_the_proxy,
# a_rerun_with_a_certificate_finds_nothing_to_do,
# a_dry_run_with_a_certificate_plans_the_proxy,
# a_missing_or_unreadable_certificate_fails_the_run,
# the_checks_refuse_before_anything_changes and
# a_secret_is_read_from_a_root_only_file_and_never_shown. The Rust tests print a
# `Secret` with `{:?}`; here it is `String(secret)`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import FakeHost, Ids, Mode, SYSTEMCTL
from js_mdm import (
    MdmError,
    MdmErrorKind,
    StringOutput,
    lego_flags,
    secret_has_value,
    secret_read,
    tls_run,
)
from js_mdm.fixtures import (
    FakeEnv,
    FakeNet,
    Ran,
    SVC,
    argv,
    assert_file,
    assert_strings,
    bytes_of,
    changes,
    fake_env,
    joined,
    kit,
    occurrences,
    ready_host,
)
from js_mdm_core import render_tls
from js_mdm_core.testing import acme, config

comptime DNS_ENV = "/etc/js-mdm/dns.env"
comptime LEGO = "/opt/js-mdm/bin/lego"
comptime CERT = "/var/lib/js-mdm/lego/certificates/mdm.example.com.crt"
comptime TOKEN = "tok-SECRET-1234"
comptime UNITS = "/etc/systemd/system"


def _openssl_show() -> List[String]:
    return argv(
        "/usr/bin/openssl", "x509", "-noout", "-subject", "-issuer", "-enddate", "-in", CERT
    )


def _tls_host() raises -> FakeHost:
    """A host ready for `tls`: root, the DNS key file, lego with every flag,
    nothing issued."""
    var host = ready_host(kit())
    host.put_file(
        DNS_ENV,
        0o600,
        Ids(0, 0),
        bytes_of("CLOUDFLARE_DNS_API_TOKEN=" + TOKEN + "\n"),
    )
    host.put_file(LEGO, 0o755, Ids(0, 0), bytes_of("lego"))
    host.reply(argv(LEGO, "run", "--help"), 0, joined(lego_flags(), "  "))
    host.reply(
        _openssl_show(),
        0,
        "subject=CN = mdm.example.com\nissuer=CN = Example CA\nnotAfter=Jan  1 00:00:00 2027 GMT\n",
    )
    return host^


def _go(mut env: FakeEnv, mode: Mode) raises -> Ran:
    var out = StringOutput()
    var settings = config()
    var keys = acme()
    try:
        tls_run(env, settings, keys, mode, out)
    except e:
        return Ran(Optional[MdmError](e^), out.text())
    return Ran(Optional[MdmError](), out.text())


def _issue_on_start(mut host: FakeHost):
    host.effect(
        argv(SYSTEMCTL, "start", "--", "js-mdm-cert.service"),
        CERT,
        0o644,
        Ids(SVC, SVC),
        bytes_of("CERT"),
    )


def _no_token_on_a_line(host: FakeHost) raises:
    var calls = host.calls()
    for i in range(len(calls)):
        assert_true(TOKEN not in joined(calls[i], " "), joined(calls[i], " "))


def test_a_dry_run_lists_the_units_and_the_first_issuance_and_shows_no_key() raises:
    """A dry run lists the unit writes, the timer and the first issuance, says
    the proxy waits for the certificate, runs only `lego run --help`, and the
    key appears neither in the output nor on a command line."""
    var env = fake_env(_tls_host(), FakeNet.empty())
    var before = env.host.paths()
    var ran = _go(env, Mode.DRY_RUN)
    ran.expect_ok()
    assert_strings(env.host.paths(), before)
    assert_strings(changes(env.host), argv(LEGO + " run --help"))
    var lines = argv(
        "dns.env: holds CLOUDFLARE_DNS_API_TOKEN (values not shown)",
        "DRY-RUN: write /etc/systemd/system/js-mdm-cert.service mode 0644 owner root:root (",
        "DRY-RUN: write /etc/systemd/system/js-mdm-cert.timer mode 0644 owner root:root (",
        "DRY-RUN: write /etc/systemd/system/js-mdm-proxy-reload.path mode 0644 owner root:root (",
        "DRY-RUN: systemctl daemon-reload",
        "DRY-RUN: systemctl enable -- js-mdm-proxy-reload.path",
        "DRY-RUN: systemctl restart -- js-mdm-cert.timer",
        "DRY-RUN: systemctl start -- js-mdm-cert.service",
        "proxy: started once " + CERT + " is there",
    )
    for i in range(len(lines)):
        assert_true(lines[i] in ran.shown, "missing " + lines[i] + " in\n" + ran.shown)
    assert_true(TOKEN not in ran.shown, "the key is in the plan")
    _no_token_on_a_line(env.host)


def test_apply_writes_the_core_units_issues_once_then_starts_the_proxy() raises:
    """An apply writes the units js_mdm_core renders, makes the first issuance,
    and only then starts the proxy; the certificate it prints is public data."""
    var host = _tls_host()
    _issue_on_start(host)
    var env = fake_env(host^, FakeNet.empty())
    var ran = _go(env, Mode.APPLY)
    ran.expect_ok()
    var units = render_tls(config(), acme())
    for i in range(len(units)):
        assert_file(
            env.host, UNITS + "/" + units[i].name, 0o644, 0, 0, bytes_of(units[i].text)
        )
    var done = changes(env.host)
    var issue = -1
    var proxy = -1
    for i in range(len(done)):
        if done[i].endswith("start -- js-mdm-cert.service"):
            issue = i
        if done[i].endswith("start -- js-mdm-proxy.service"):
            proxy = i
    assert_true(issue >= 0 and proxy >= 0 and issue < proxy, joined(done, " | "))
    assert_true("certificate: subject=CN = mdm.example.com\n" in ran.shown, ran.shown)
    assert_true("certificate: issuer=CN = Example CA\n" in ran.shown, ran.shown)
    assert_true(TOKEN not in ran.shown, "the key is in the output")
    _no_token_on_a_line(env.host)


def test_a_rerun_with_a_certificate_finds_nothing_to_do() raises:
    """With the certificate there and the units, timer and proxy running, a
    rerun finds nothing to do (twice, once per plan), does not issue again and
    still shows the certificate."""
    var host = _tls_host()
    _issue_on_start(host)
    var env = fake_env(host^, FakeNet.empty())
    _go(env, Mode.APPLY).expect_ok()
    var running = argv("js-mdm-proxy-reload.path", "js-mdm-cert.timer", "js-mdm-proxy.service")
    for i in range(len(running)):
        env.host.reply(argv(SYSTEMCTL, "is-enabled", running[i]), 0, "enabled\n")
        env.host.reply(argv(SYSTEMCTL, "is-active", running[i]), 0, "active\n")
    env.host.clear_calls()
    var ran = _go(env, Mode.APPLY)
    ran.expect_ok()
    assert_equal(occurrences(ran.shown, "nothing to do\n"), 2)
    assert_true("certificate: subject=" in ran.shown, ran.shown)
    assert_strings(
        changes(env.host), argv(LEGO + " run --help", joined(_openssl_show(), " "))
    )


def test_a_dry_run_with_a_certificate_plans_the_proxy() raises:
    """A dry run with a certificate shows the proxy start and shows nothing of
    the certificate, since nothing was applied."""
    var host = _tls_host()
    host.put_file(CERT, 0o644, Ids(SVC, SVC), bytes_of("CERT"))
    var env = fake_env(host^, FakeNet.empty())
    var ran = _go(env, Mode.DRY_RUN)
    ran.expect_ok()
    assert_true("DRY-RUN: systemctl start -- js-mdm-proxy.service" in ran.shown, ran.shown)
    assert_true("certificate:" not in ran.shown, ran.shown)
    assert_true("started once" not in ran.shown, ran.shown)


def test_a_missing_or_unreadable_certificate_fails_the_run() raises:
    """An issuance that leaves no certificate fails the run before the proxy,
    and a certificate openssl cannot read fails it too; both exit 1."""
    var env = fake_env(_tls_host(), FakeNet.empty())
    var err = _go(env, Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.NO_CERTIFICATE, err.text())
    assert_equal(err.exit_code(), 1)
    var done = changes(env.host)
    for i in range(len(done)):
        assert_true(not done[i].endswith("js-mdm-proxy.service"), done[i])

    var host = _tls_host()
    _issue_on_start(host)
    host.reply(_openssl_show(), 1, "")
    var unreadable = fake_env(host^, FakeNet.empty())
    var second = _go(unreadable, Mode.APPLY).failed()
    assert_true(second.kind == MdmErrorKind.NOT_CERTIFICATE, second.text())
    assert_equal(second.exit_code(), 1)


def _refused(mut env: FakeEnv) raises -> MdmError:
    """The error of an apply that must change nothing."""
    var before = env.host.paths()
    var err = _go(env, Mode.APPLY).failed()
    assert_strings(env.host.paths(), before)
    return err^


def test_the_checks_refuse_before_anything_changes() raises:
    """Not root, a DNS key file that is missing, too open, lacking a variable or
    holding a control character, lego missing, and a lego without a flag the
    unit passes are each refused before any change; a flag that is only a prefix
    of another is not found."""
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var err = _refused(env)
    assert_true(err.kind == MdmErrorKind.NEEDS_ROOT, err.text())
    assert_equal(err.euid, 1000)
    assert_equal(err.exit_code(), 2)

    var gone = _tls_host()
    gone.remove(DNS_ENV)
    env = fake_env(gone^, FakeNet.empty())
    err = _refused(env)
    assert_true(err.kind == MdmErrorKind.NO_SECRET, err.text())

    var open = _tls_host()
    open.put_file(DNS_ENV, 0o644, Ids(0, 0), bytes_of("CLOUDFLARE_DNS_API_TOKEN=x\n"))
    env = fake_env(open^, FakeNet.empty())
    err = _refused(env)
    assert_true(err.kind == MdmErrorKind.SECRET_MODE, err.text())
    assert_equal(err.mode, 0o644)

    var empty = _tls_host()
    empty.put_file(DNS_ENV, 0o600, Ids(0, 0), bytes_of("OTHER=x\nCLOUDFLARE_DNS_API_TOKEN=\n"))
    env = fake_env(empty^, FakeNet.empty())
    err = _refused(env)
    assert_true(err.kind == MdmErrorKind.NO_SECRET, err.text())

    var control = _tls_host()
    control.put_file(
        DNS_ENV,
        0o600,
        Ids(0, 0),
        bytes_of("CLOUDFLARE_DNS_API_TOKEN=a" + chr(7) + "b\n"),
    )
    env = fake_env(control^, FakeNet.empty())
    err = _refused(env)
    assert_true(err.kind == MdmErrorKind.SECRET_VALUE, err.text())
    assert_true(chr(7) not in err.text(), "the value is in the text")

    var no_lego = _tls_host()
    no_lego.remove(LEGO)
    env = fake_env(no_lego^, FakeNet.empty())
    err = _refused(env)
    assert_equal(err.text(), LEGO + " is missing: js-mdm install --apply installs it")

    var old = _tls_host()
    var without_dns = List[String]()
    var flags = lego_flags()
    for i in range(len(flags)):
        if flags[i] != "--dns":
            without_dns.append(flags[i])
    old.reply(argv(LEGO, "run", "--help"), 0, joined(without_dns, ", "))
    env = fake_env(old^, FakeNet.empty())
    err = _refused(env)
    assert_true(err.kind == MdmErrorKind.LEGO_FLAG, err.text())
    assert_equal(err.flag, "--dns")
    assert_equal(err.exit_code(), 2)


def test_the_lego_flags_are_the_nine_the_certificate_unit_passes() raises:
    """The flags `lego run --help` must list, in the Rust crate's order. (No
    Rust counterpart: Rust asserts them through the unit text.)"""
    assert_strings(
        lego_flags(),
        argv(
            "--accept-tos",
            "--email",
            "--server",
            "--path",
            "--key-type",
            "--dns",
            "--domains",
            "--dns.resolvers",
            "--dns.propagation.wait",
        ),
    )


def test_a_secret_is_read_from_a_root_only_file_and_never_shown() raises:
    """The value is exposed only by `expose`, `String(secret)` hides it, and a
    file that is not 0600 root's is refused."""
    var host = FakeHost(0)
    host.put_file("/s", 0o600, Ids(0, 0), bytes_of("A=1\nKEY=value\n"))
    var s = secret_read(host, "/s", "KEY")
    assert_equal(s.expose(), "value")
    assert_equal(String(s), "Secret(..)")
    var missing = False
    try:
        _ = secret_read(host, "/s", "NOPE")
    except e:
        missing = True
        assert_true(e.kind == MdmErrorKind.NO_SECRET, e.text())
    assert_true(missing, "a key that is not there was read")
    host.put_file("/s", 0o600, Ids(5, 0), bytes_of("KEY=value\n"))
    var wrong_owner = False
    try:
        _ = secret_read(host, "/s", "KEY")
    except e:
        wrong_owner = True
        assert_true(e.kind == MdmErrorKind.SECRET_MODE, e.text())
        assert_equal(e.uid, 5)
    assert_true(wrong_owner, "a file of another owner was read")
    assert_true(secret_has_value(bytes_of("KEY=v\n"), "KEY"), "KEY=v")
    assert_true(not secret_has_value(bytes_of("KEY=\nOTHER=v\n"), "KEY"), "KEY= then OTHER=v")


def main() raises:
    test_a_dry_run_lists_the_units_and_the_first_issuance_and_shows_no_key()
    test_apply_writes_the_core_units_issues_once_then_starts_the_proxy()
    test_a_rerun_with_a_certificate_finds_nothing_to_do()
    test_a_dry_run_with_a_certificate_plans_the_proxy()
    test_a_missing_or_unreadable_certificate_fails_the_run()
    test_the_checks_refuse_before_anything_changes()
    test_the_lego_flags_are_the_nine_the_certificate_unit_passes()
    test_a_secret_is_read_from_a_root_only_file_and_never_shown()
