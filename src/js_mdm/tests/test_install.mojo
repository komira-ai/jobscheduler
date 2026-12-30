# =============================================================================
# test_install.mojo: `install` on the fake host, first half: the plan a dry run
# prints, what an apply writes and runs, a rerun, the CA, an upgrade, the
# proxy and the checks that refuse before a change.
#
# Ports these tests of crates/js-mdm/tests/install.rs, in its order:
# a_dry_run_lists_names_sizes_and_modes_and_changes_nothing,
# install_without_root_is_refused_even_as_a_dry_run,
# apply_writes_exact_modes_the_core_render_and_keeps_secrets_off_argv,
# a_rerun_finds_nothing_to_do, an_existing_scep_ca_is_kept,
# an_upgraded_binary_keeps_the_old_one_and_restarts_its_service,
# the_proxy_starts_with_the_certificate_and_restarts_on_a_new_caddyfile and
# the_host_checks_refuse_before_anything_changes. The second half is
# test_install_more.mojo.
#
# `Env` owns the fake host and network; the commands the host recorded are read
# with `changes(env.host)`, which leaves out account lookups and `is-` queries.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import FakeHost, Ids, Mode, SYSTEMCTL
from js_mdm import Install, MdmError, MdmErrorKind, StringOutput, install_run
from js_mdm.fixtures import (
    FakeEnv,
    FakeNet,
    Kit,
    Ran,
    SVC,
    argv,
    assert_file,
    assert_node,
    assert_strings,
    binary_bytes,
    bytes_of,
    changes,
    fake_env,
    joined,
    kit,
    kit_with_binary,
    random_hex,
    ready_host,
    snapshot,
)
from js_mdm_core import render, scep_ca_init_args
from js_mdm_core.testing import config

comptime STATE = "/var/lib/js-mdm"
comptime ETC = "/etc/js-mdm"
comptime BIN = "/opt/js-mdm/bin"
comptime UNITS = "/etc/systemd/system"
comptime CA = "/var/lib/js-mdm/scep/depot/ca.pem"
comptime CERT = "/var/lib/js-mdm/lego/certificates/mdm.example.com.crt"
comptime IP_SHOW = "/usr/bin/ip -o -4 addr show"
comptime SS_LIST = "/usr/bin/ss -Hltn"


def _install(mut env: FakeEnv, k: Kit, mode: Mode) raises -> Ran:
    """Runs `install` of the example settings with the archives in
    `/srv/fetch`."""
    var a = Install(config(), "/srv/fetch", 1 << 30)
    var out = StringOutput()
    try:
        install_run(env, a, k.pins, mode, out)
    except e:
        return Ran(Optional[MdmError](e^), out.text())
    return Ran(Optional[MdmError](), out.text())


def _running(mut host: FakeHost, units: List[String]):
    """Tells the fake that each unit is enabled and active."""
    for i in range(len(units)):
        host.reply(argv(SYSTEMCTL, "is-enabled", units[i]), 0, "enabled\n")
        host.reply(argv(SYSTEMCTL, "is-active", units[i]), 0, "active\n")


def _core() -> List[String]:
    return argv("js-mdm-scep.service", "js-mdm-nanohub.service", "js-mdm-depserver.service")


def _ca_argv() raises -> List[String]:
    var out = argv(
        "/usr/sbin/runuser", "-u", "js-mdm", "--", "/opt/js-mdm/bin/scepserver"
    )
    out.extend(scep_ca_init_args(config()))
    return out^


def _ca_is_made_by_init(mut host: FakeHost) raises:
    """Tells the fake that the CA command leaves a CA, as the real one does."""
    host.effect(_ca_argv(), CA, 0o600, Ids(SVC, SVC), bytes_of("CA"))


def _probes() -> List[String]:
    """The two read-only commands every install run makes."""
    return argv(IP_SHOW, SS_LIST)


def test_a_dry_run_lists_names_sizes_and_modes_and_changes_nothing() raises:
    """A dry run changes nothing and lists no secret: the plan names paths,
    sizes and modes; a secret it would make appears by name and size; only
    read-only commands run."""
    var k = kit()
    var env = fake_env(ready_host(k), FakeNet.empty())
    var before = env.host.paths()
    var ran = _install(env, k, Mode.DRY_RUN)
    ran.expect_ok()
    assert_strings(env.host.paths(), before)
    assert_strings(changes(env.host), _probes())
    var size = String(("NANOHUB_API_KEY=" + random_hex() + "\n").byte_length())
    var lines = argv(
        "archives: every one matches its pin",
        "secret NANOHUB_API_KEY: makes /etc/js-mdm/nanohub.env (0600 root; never shown)",
        "proxy: not started; it waits for the TLS certificate /var/lib/js-mdm/lego/certificates/mdm.example.com.crt",
        "DRY-RUN: mkdir /var/lib/js-mdm mode 0700 owner js-mdm:js-mdm",
        "DRY-RUN: mkdir /var/lib/js-mdm/scep/depot mode 0700 owner js-mdm:js-mdm",
        "DRY-RUN: mkdir /etc/js-mdm mode 0750 owner root:js-mdm",
        "DRY-RUN: mkdir /opt/js-mdm/bin mode 0755 owner root:root",
        "DRY-RUN: write /opt/js-mdm/bin/scepserver mode 0755 owner root:root (",
        "DRY-RUN: write /etc/js-mdm/nanohub.env mode 0600 owner root:root (" + size + " bytes)",
        "DRY-RUN: write /etc/systemd/system/js-mdm-scep.service mode 0644 owner root:root (",
        "DRY-RUN: write /etc/js-mdm/Caddyfile mode 0640 owner root:js-mdm (",
        "DRY-RUN: systemctl daemon-reload",
        "DRY-RUN: systemctl enable -- js-mdm-scep.service",
        "DRY-RUN: systemctl restart -- js-mdm-depserver.service",
        "DRY-RUN: run /usr/sbin/runuser -u js-mdm -- /opt/js-mdm/bin/scepserver ca -init",
        "dry run: nothing changed; re-run with --apply to carry it out",
    )
    for i in range(len(lines)):
        assert_true(lines[i] in ran.shown, "missing " + lines[i] + " in\n" + ran.shown)
    assert_true(random_hex() not in ran.shown, "a secret is in the plan")
    assert_true("CHALLENGE_PASSWORD=" not in ran.shown, "a secret line is in the plan")


def test_install_without_root_is_refused_even_as_a_dry_run() raises:
    """Without root, install is refused before any command runs, even as a dry
    run (it reads root-only files), with exit 2 and nothing printed."""
    var k = kit()
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    for round in range(2):
        var mode = Mode.DRY_RUN
        if round == 1:
            mode = Mode.APPLY
        var ran = _install(env, k, mode)
        var err = ran.failed()
        assert_true(err.kind == MdmErrorKind.NEEDS_ROOT, err.text())
        assert_equal(err.euid, 1000)
        assert_equal(err.exit_code(), 2)
        assert_equal(ran.shown, "")
    assert_equal(len(env.host.calls()), 0)


def test_apply_writes_exact_modes_the_core_render_and_keeps_secrets_off_argv() raises:
    """Modes and owners are exact; the secrets are what the random source made;
    every unit and the Caddyfile are what js_mdm_core renders; the commands run
    in order and no secret reaches a command line or the output."""
    var k = kit()
    var env = fake_env(ready_host(k), FakeNet.empty())
    _ca_is_made_by_init(env.host)
    var ran = _install(env, k, Mode.APPLY)
    ran.expect_ok()

    assert_node(env.host, STATE, 0o700, SVC, SVC)
    var dirs = argv("nanohub", "scep", "scep/depot", "dep", "lego", "caddy", "www")
    for i in range(len(dirs)):
        assert_node(env.host, STATE + "/" + dirs[i], 0o700, SVC, SVC)
    assert_node(env.host, ETC, 0o750, 0, SVC)
    assert_node(env.host, BIN, 0o755, 0, 0)

    var names = argv("scepserver", "nanohub", "depserver", "depsyncer", "caddy", "lego", "mdmctl")
    for i in range(len(names)):
        assert_file(env.host, BIN + "/" + names[i], 0o755, 0, 0, binary_bytes(names[i]))

    var files = argv("nanohub.env", "nanodep.env", "scep.env")
    var keys = argv("NANOHUB_API_KEY", "NANODEP_API", "SCEP_CHALLENGE_PASSWORD")
    for i in range(len(files)):
        assert_file(
            env.host,
            ETC + "/" + files[i],
            0o600,
            0,
            0,
            bytes_of(keys[i] + "=" + random_hex() + "\n"),
        )

    var rendered = render(config())
    for i in range(len(rendered.units)):
        var unit = rendered.units[i].copy()
        assert_file(
            env.host, UNITS + "/" + unit.name, 0o644, 0, 0, bytes_of(unit.text)
        )
    assert_file(env.host, ETC + "/Caddyfile", 0o640, 0, SVC, bytes_of(rendered.caddyfile))

    # The commands: the CA as the service user, the units, in order; no secret on any line.
    var ran_lines = changes(env.host)
    assert_equal(ran_lines[2], joined(_ca_argv(), " "))
    assert_equal(ran_lines[3], "/usr/bin/systemctl daemon-reload")
    var tail = List[String]()
    for i in range(4, len(ran_lines)):
        tail.append(ran_lines[i])
    assert_strings(
        tail,
        argv(
            "/usr/bin/systemctl enable -- js-mdm-scep.service",
            "/usr/bin/systemctl restart -- js-mdm-scep.service",
            "/usr/bin/systemctl enable -- js-mdm-nanohub.service",
            "/usr/bin/systemctl restart -- js-mdm-nanohub.service",
            "/usr/bin/systemctl enable -- js-mdm-depserver.service",
            "/usr/bin/systemctl restart -- js-mdm-depserver.service",
        ),
    )
    var calls = env.host.calls()
    for i in range(len(calls)):
        var line = joined(calls[i], " ")
        assert_true(random_hex() not in line, line)
    assert_true(random_hex() not in ran.shown, "a secret is in the output")
    assert_true(
        "+ write /etc/js-mdm/scep.env mode 0600 owner root:root (" in ran.shown, ran.shown
    )


def test_a_rerun_finds_nothing_to_do() raises:
    """With the services running and the CA made, a second run finds nothing to
    do, runs no change and keeps the secrets as they were; the held ports are
    the kit's own active units, so they are not a refusal."""
    var k = kit()
    var env = fake_env(ready_host(k), FakeNet.empty())
    _ca_is_made_by_init(env.host)
    _install(env, k, Mode.APPLY).expect_ok()
    _running(env.host, _core())
    env.host.reply(
        argv("/usr/bin/ss", "-Hltn"),
        0,
        "LISTEN 0 4096 127.0.0.1:9004 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:9005 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:9001 0.0.0.0:*\n",
    )
    var before = snapshot(env.host)
    env.host.clear_calls()
    var ran = _install(env, k, Mode.APPLY)
    ran.expect_ok()
    assert_true("port 9004: held by js-mdm-nanohub.service (a rerun)" in ran.shown, ran.shown)
    assert_true("secret NANOHUB_API_KEY: kept (/etc/js-mdm/nanohub.env)" in ran.shown, ran.shown)
    assert_true("SCEP CA: kept (/var/lib/js-mdm/scep/depot/ca.pem)" in ran.shown, ran.shown)
    assert_true(ran.shown.endswith("nothing to do\n"), ran.shown)
    assert_strings(changes(env.host), _probes())
    assert_strings(snapshot(env.host), before)


def test_an_existing_scep_ca_is_kept() raises:
    """When `ca.pem` is there the init command is not planned and the file is
    untouched."""
    var k = kit()
    var host = ready_host(k)
    host.put_file(CA, 0o600, Ids(SVC, SVC), bytes_of("EXISTING CA"))
    var env = fake_env(host^, FakeNet.empty())
    var ran = _install(env, k, Mode.APPLY)
    ran.expect_ok()
    assert_true("SCEP CA: kept (/var/lib/js-mdm/scep/depot/ca.pem)" in ran.shown, ran.shown)
    var calls = env.host.calls()
    for i in range(len(calls)):
        assert_true(calls[i][0] != "/usr/sbin/runuser", joined(calls[i], " "))
    assert_file(env.host, CA, 0o600, SVC, SVC, bytes_of("EXISTING CA"))


def test_an_upgraded_binary_keeps_the_old_one_and_restarts_its_service() raises:
    """A new binary keeps the old one as `.previous`, and only the service that
    runs it is restarted."""
    var k = kit()
    var env = fake_env(ready_host(k), FakeNet.empty())
    _ca_is_made_by_init(env.host)
    _install(env, k, Mode.APPLY).expect_ok()
    _running(env.host, _core())
    var v2 = kit_with_binary("nanohub", bytes_of("nanohub v2"))
    for i in range(len(v2.archives)):
        env.host.put_file(
            "/srv/fetch/" + v2.archives[i].name,
            0o644,
            Ids(1000, 1000),
            v2.archives[i].bytes,
        )
    env.host.clear_calls()
    var ran = _install(env, v2, Mode.APPLY)
    ran.expect_ok()
    assert_true(
        "write /opt/js-mdm/bin/nanohub.previous mode 0755 owner root:root" in ran.shown,
        ran.shown,
    )
    assert_file(
        env.host, "/opt/js-mdm/bin/nanohub.previous", 0o755, 0, 0, binary_bytes("nanohub")
    )
    assert_file(env.host, "/opt/js-mdm/bin/nanohub", 0o755, 0, 0, bytes_of("nanohub v2"))
    var want = _probes()
    want.append("/usr/bin/systemctl restart -- js-mdm-nanohub.service")
    assert_strings(changes(env.host), want)


def test_the_proxy_starts_with_the_certificate_and_restarts_on_a_new_caddyfile() raises:
    """A proxy is not started without its certificate and is started once the
    certificate is there; a changed Caddyfile restarts it, and an untouched
    running proxy is left alone."""
    var k = kit()
    var host = ready_host(k)
    host.put_file(CERT, 0o644, Ids(SVC, SVC), bytes_of("CERT"))
    var env = fake_env(host^, FakeNet.empty())
    _ca_is_made_by_init(env.host)
    var ran = _install(env, k, Mode.APPLY)
    ran.expect_ok()
    assert_true("proxy: not started" not in ran.shown, ran.shown)
    var started = False
    var first = changes(env.host)
    for i in range(len(first)):
        if first[i] == "/usr/bin/systemctl restart -- js-mdm-proxy.service":
            started = True
    assert_true(started, "the proxy was not started")
    _running(env.host, _core())
    _running(env.host, argv("js-mdm-proxy.service"))
    env.host.put_file(ETC + "/Caddyfile", 0o640, Ids(0, SVC), bytes_of("edited by hand"))
    env.host.clear_calls()
    _install(env, k, Mode.APPLY).expect_ok()
    var second = changes(env.host)
    assert_equal(second[len(second) - 1], "/usr/bin/systemctl restart -- js-mdm-proxy.service")
    # Untouched, the running proxy is left alone.
    env.host.clear_calls()
    _install(env, k, Mode.APPLY).expect_ok()
    assert_strings(changes(env.host), _probes())


def _refused(mut env: FakeEnv, k: Kit) raises -> MdmError:
    """The error of an apply that must change nothing."""
    var before = env.host.paths()
    var ran = _install(env, k, Mode.APPLY)
    var err = ran.failed()
    assert_strings(env.host.paths(), before)
    return err^


def test_the_host_checks_refuse_before_anything_changes() raises:
    """A missing or altered archive, a bind address no interface carries, a port
    held by another process, a failing `ip` and a link where a directory
    should be are each refused before a change, with the exit code that tells
    fix-the-input from retry."""
    var k = kit()

    var missing = ready_host(k)
    missing.remove("/srv/fetch/caddy-v1.0.0.tar.gz")
    var env = fake_env(missing^, FakeNet.empty())
    var err = _refused(env, k)
    assert_true(err.kind == MdmErrorKind.NO_ARCHIVE, err.text())
    assert_equal(err.exit_code(), 2)

    var tampered = ready_host(k)
    tampered.put_file("/srv/fetch/lego-v1.0.0.tar.gz", 0o644, Ids(0, 0), bytes_of("tampered"))
    env = fake_env(tampered^, FakeNet.empty())
    err = _refused(env, k)
    assert_true(err.kind == MdmErrorKind.ARCHIVE_DIFFERS, err.text())

    var elsewhere = ready_host(k)
    elsewhere.reply(
        argv("/usr/bin/ip", "-o", "-4", "addr", "show"),
        0,
        "2: eth0    inet 10.0.0.99/24 scope global eth0\n1: lo inet6 ::1/128\n",
    )
    env = fake_env(elsewhere^, FakeNet.empty())
    err = _refused(env, k)
    assert_equal(err.text(), "no interface carries MDM_BIND=10.0.0.10 (ip -4 addr)")

    var held = ready_host(k)
    held.reply(
        argv("/usr/bin/ss", "-Hltn"),
        0,
        "LISTEN 0 4096 0.0.0.0:9005 0.0.0.0:*\nLISTEN 0 1 [::]:22 [::]:*\n",
    )
    held.reply(argv(SYSTEMCTL, "is-active", "js-mdm-scep.service"), 3, "inactive\n")
    env = fake_env(held^, FakeNet.empty())
    err = _refused(env, k)
    assert_true(err.kind == MdmErrorKind.PORT_HELD, err.text())
    assert_equal(err.port, 9005)
    assert_equal(err.exit_code(), 2)

    var broken = ready_host(k)
    broken.reply(argv("/usr/bin/ip", "-o", "-4", "addr", "show"), 1, "")
    env = fake_env(broken^, FakeNet.empty())
    err = _refused(env, k)
    assert_true(err.kind == MdmErrorKind.COMMAND, err.text())
    assert_equal(err.code, 1)
    assert_equal(err.exit_code(), 1)

    var links = argv(STATE, ETC, BIN)
    for i in range(len(links)):
        var linked = ready_host(k)
        linked.put_link(links[i])
        env = fake_env(linked^, FakeNet.empty())
        err = _refused(env, k)
        assert_equal(err.text(), links[i] + " is a symbolic link: name the real directory")


def main() raises:
    test_a_dry_run_lists_names_sizes_and_modes_and_changes_nothing()
    test_install_without_root_is_refused_even_as_a_dry_run()
    test_apply_writes_exact_modes_the_core_render_and_keeps_secrets_off_argv()
    test_a_rerun_finds_nothing_to_do()
    test_an_existing_scep_ca_is_kept()
    test_an_upgraded_binary_keeps_the_old_one_and_restarts_its_service()
    test_the_proxy_starts_with_the_certificate_and_restarts_on_a_new_caddyfile()
    test_the_host_checks_refuse_before_anything_changes()
