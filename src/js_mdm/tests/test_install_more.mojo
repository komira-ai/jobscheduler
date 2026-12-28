# =============================================================================
# test_install_more.mojo: `install`, second half: the secret files, a failing
# random source, `--uninstall`, the archive size cap and an unreadable archive.
#
# Ports these tests of crates/js-mdm/tests/install.rs, in its order:
# existing_secrets_are_kept_only_when_safe,
# a_failing_random_source_fails_the_run_and_writes_no_secret,
# uninstall_moves_units_aside_and_keeps_state_and_the_certificate,
# uninstall_with_nothing_installed_does_nothing,
# an_archive_above_the_size_cap_is_refused,
# a_secret_file_with_other_lines_and_no_value_is_not_overwritten and
# an_archive_that_cannot_be_read_fails_the_run.
#
# The test with no Rust counterpart, uninstall_without_root_is_refused, holds the
# half of install_without_root_is_refused_even_as_a_dry_run that the Rust test
# states for `--uninstall`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import FakeHost, Ids, Mode, SYSTEMCTL
from js_mdm import (
    Env,
    Install,
    MdmError,
    MdmErrorKind,
    StringOutput,
    install_run,
    install_run_uninstall,
)
from js_mdm.fixtures import (
    BrokenRandom,
    FakeEnv,
    FakeNet,
    Kit,
    Ran,
    SVC,
    argv,
    assert_file,
    assert_strings,
    bytes_of,
    changes,
    fake_env,
    kit,
    must_node,
    random_hex,
    ready_host,
    snapshot_of,
    text_of,
)
from js_mdm_core import render, render_tls, scep_ca_init_args
from js_mdm_core.testing import acme, config

comptime STATE = "/var/lib/js-mdm"
comptime ETC = "/etc/js-mdm"
comptime UNITS = "/etc/systemd/system"
comptime CA = "/var/lib/js-mdm/scep/depot/ca.pem"
comptime CERT = "/var/lib/js-mdm/lego/certificates/mdm.example.com.crt"


def _install(mut env: FakeEnv, k: Kit, mode: Mode) raises -> Ran:
    var a = Install(config(), "/srv/fetch", 1 << 30)
    var out = StringOutput()
    try:
        install_run(env, a, k.pins, mode, out)
    except e:
        return Ran(Optional[MdmError](e^), out.text())
    return Ran(Optional[MdmError](), out.text())


def _uninstall(mut env: FakeEnv, mode: Mode) raises -> Ran:
    var out = StringOutput()
    var settings = config()
    try:
        install_run_uninstall(env, settings, mode, out)
    except e:
        return Ran(Optional[MdmError](e^), out.text())
    return Ran(Optional[MdmError](), out.text())


def _ca_is_made_by_init(mut host: FakeHost) raises:
    var line = argv("/usr/sbin/runuser", "-u", "js-mdm", "--", "/opt/js-mdm/bin/scepserver")
    line.extend(scep_ca_init_args(config()))
    host.effect(line, CA, 0o600, Ids(SVC, SVC), bytes_of("CA"))


def test_existing_secrets_are_kept_only_when_safe() raises:
    """An existing secret file is kept only when it is 0600 and root's; one with
    the key but no value is made again."""
    var k = kit()
    var loose = ready_host(k)
    loose.put_file(ETC + "/nanohub.env", 0o644, Ids(0, 0), bytes_of("NANOHUB_API_KEY=old\n"))
    var env = fake_env(loose^, FakeNet.empty())
    var err = _install(env, k, Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.SECRET_MODE, err.text())
    assert_equal(err.mode, 0o644)
    assert_equal(err.uid, 0)
    assert_true("not 0600 and root: chmod 600" in err.text(), err.text())
    assert_file(env.host, ETC + "/nanohub.env", 0o644, 0, 0, bytes_of("NANOHUB_API_KEY=old\n"))

    var host = ready_host(k)
    host.put_file(ETC + "/nanohub.env", 0o600, Ids(0, 0), bytes_of("NANOHUB_API_KEY=old\n"))
    host.put_file(ETC + "/scep.env", 0o600, Ids(0, 0), bytes_of("SCEP_CHALLENGE_PASSWORD=\n"))
    var safe = fake_env(host^, FakeNet.empty())
    var ran = _install(safe, k, Mode.APPLY)
    ran.expect_ok()
    assert_file(safe.host, ETC + "/nanohub.env", 0o600, 0, 0, bytes_of("NANOHUB_API_KEY=old\n"))
    assert_true("secret NANOHUB_API_KEY: kept" in ran.shown, ran.shown)
    var scep = must_node(safe.host, ETC + "/scep.env")
    assert_equal(
        text_of(scep.bytes),
        "SCEP_CHALLENGE_PASSWORD=" + random_hex() + "\n",
    )


def test_a_failing_random_source_fails_the_run_and_writes_no_secret() raises:
    """A random source that fails fails the run (exit 1) and no secret file is
    written."""
    var k = kit()
    var env = Env(ready_host(k), FakeNet.empty(), BrokenRandom(), 0)
    var a = Install(config(), "/srv/fetch", 1 << 30)
    var out = StringOutput()
    var refused = False
    try:
        install_run(env, a, k.pins, Mode.APPLY, out)
    except e:
        refused = True
        assert_true(e.kind == MdmErrorKind.IO, e.text())
        assert_equal(e.exit_code(), 1)
        assert_equal(e.text(), "no entropy")
    assert_true(refused, "a failing random source did not fail the run")
    assert_true(not env.host.node(ETC + "/nanohub.env"), "a secret was written")


def test_uninstall_moves_units_aside_and_keeps_state_and_the_certificate() raises:
    """The units are stopped, disabled and moved aside (to a directory named by
    the time); the state, the TLS certificate, the CA, the secrets, the binaries
    and the user stay exactly as they were."""
    var k = kit()
    var host = ready_host(k)
    host.put_file(CERT, 0o644, Ids(SVC, SVC), bytes_of("CERT"))
    _ca_is_made_by_init(host)
    var env = fake_env(host^, FakeNet.empty())
    _install(env, k, Mode.APPLY).expect_ok()
    var tls = render_tls(config(), acme())
    for i in range(len(tls)):
        env.host.put_file(UNITS + "/" + tls[i].name, 0o644, Ids(0, 0), bytes_of(tls[i].text))
    var keep = List[String]()
    var kept_before = List[String]()
    var all = env.host.paths()
    for i in range(len(all)):
        if not all[i].startswith(UNITS):
            keep.append(all[i])
            kept_before.append(snapshot_of(env.host, all[i]))

    # Dry run first: it lists, and changes nothing.
    var before = env.host.paths()
    var dry = _uninstall(env, Mode.DRY_RUN)
    dry.expect_ok()
    assert_strings(env.host.paths(), before)
    assert_true(
        "DRY-RUN: systemctl disable --now -- js-mdm-scep.service js-mdm-nanohub.service js-mdm-depserver.service js-mdm-depsyncer.service js-mdm-proxy.service js-mdm-cert.timer js-mdm-proxy-reload.path"
        in dry.shown,
        dry.shown,
    )
    assert_true(
        "kept: /var/lib/js-mdm (database, SCEP CA, DEP token, TLS key and certificate), /etc/js-mdm (secrets), /opt/js-mdm/bin, the user js-mdm"
        in dry.shown,
        dry.shown,
    )

    env.host.clear_calls()
    _uninstall(env, Mode.APPLY).expect_ok()
    var rendered = render(config())
    var units = List[String]()
    var texts = List[String]()
    for i in range(len(rendered.units)):
        units.append(rendered.units[i].name)
        texts.append(rendered.units[i].text)
    for i in range(len(tls)):
        units.append(tls[i].name)
        texts.append(tls[i].text)
    var aside = STATE + "/removed/1700000000"
    for i in range(len(units)):
        assert_true(
            not env.host.node(UNITS + "/" + units[i]), units[i] + " is still installed"
        )
        # The copies are the service user's, so every directory on the way is root's or its.
        assert_file(env.host, aside + "/" + units[i], 0o644, SVC, SVC, bytes_of(texts[i]))
    for i in range(len(keep)):
        assert_equal(snapshot_of(env.host, keep[i]), kept_before[i], keep[i] + " changed")
    assert_true(Bool(env.host.node(CERT)) and Bool(env.host.node(CA)), "state was removed")
    var ran = changes(env.host)
    assert_true(ran[len(ran) - 1].endswith("systemctl daemon-reload"), ran[len(ran) - 1])
    assert_true(
        ran[0].startswith("/usr/bin/systemctl disable --now -- js-mdm-scep.service"), ran[0]
    )


def test_uninstall_with_nothing_installed_does_nothing() raises:
    """An uninstall on a host with nothing installed says so and has nothing to
    do."""
    var k = kit()
    var env = fake_env(ready_host(k), FakeNet.empty())
    var ran = _uninstall(env, Mode.APPLY)
    ran.expect_ok()
    assert_true(ran.shown.startswith("no unit of the kit is installed\nkept: "), ran.shown)
    assert_true(ran.shown.endswith("nothing to do\n"), ran.shown)
    assert_equal(len(changes(env.host)), 0)


def test_uninstall_without_root_is_refused() raises:
    """`--uninstall` reads root-only files too: another user is refused with
    `NeedsRoot` and no command runs."""
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var err = _uninstall(env, Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.NEEDS_ROOT, err.text())
    assert_equal(err.exit_code(), 2)
    assert_equal(len(env.host.calls()), 0)


def test_an_archive_above_the_size_cap_is_refused() raises:
    """An archive above the cap is refused (exit 2) before it is read, and
    nothing is planned."""
    var k = kit()
    var env = fake_env(ready_host(k), FakeNet.empty())
    var a = Install(config(), "/srv/fetch", 10)
    var out = StringOutput()
    var refused = False
    try:
        install_run(env, a, k.pins, Mode.APPLY, out)
    except e:
        refused = True
        assert_true(e.kind == MdmErrorKind.ARCHIVE_TOO_BIG, e.text())
        assert_equal(e.max, 10)
        assert_true("is larger than the 10 bytes an archive may be" in e.text(), e.text())
        assert_equal(e.exit_code(), 2)
    assert_true(refused, "an archive above the cap was read")
    assert_true(not env.host.node(ETC + "/nanohub.env"), "a secret was written")


def test_a_secret_file_with_other_lines_and_no_value_is_not_overwritten() raises:
    """An empty value is made again only when nothing else is in the file;
    otherwise the run is refused (exit 2) and the file is untouched."""
    var k = kit()
    var host = ready_host(k)
    var path = ETC + "/nanohub.env"
    host.put_file(path, 0o600, Ids(0, 0), bytes_of("EXTRA_SETTING=1\nNANOHUB_API_KEY=\n"))
    var env = fake_env(host^, FakeNet.empty())
    var err = _install(env, k, Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.SECRET_OTHER, err.text())
    assert_true("holds other lines" in err.text(), err.text())
    assert_equal(err.exit_code(), 2)
    assert_file(env.host, path, 0o600, 0, 0, bytes_of("EXTRA_SETTING=1\nNANOHUB_API_KEY=\n"))


def test_an_archive_that_cannot_be_read_fails_the_run() raises:
    """An archive that cannot be read is a failure (exit 1), not a missing one,
    and nothing is planned."""
    var k = kit()
    var host = ready_host(k)
    host.deny_read("/srv/fetch/caddy-v1.0.0.tar.gz")
    var env = fake_env(host^, FakeNet.empty())
    var err = _install(env, k, Mode.APPLY).failed()
    assert_true(err.kind == MdmErrorKind.IO, err.text())
    assert_equal(err.exit_code(), 1)
    assert_true(not env.host.node(ETC + "/nanohub.env"), "a secret was written")


def main() raises:
    test_existing_secrets_are_kept_only_when_safe()
    test_a_failing_random_source_fails_the_run_and_writes_no_secret()
    test_uninstall_moves_units_aside_and_keeps_state_and_the_certificate()
    test_uninstall_with_nothing_installed_does_nothing()
    test_uninstall_without_root_is_refused()
    test_an_archive_above_the_size_cap_is_refused()
    test_a_secret_file_with_other_lines_and_no_value_is_not_overwritten()
    test_an_archive_that_cannot_be_read_fails_the_run()
