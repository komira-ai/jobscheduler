# =============================================================================
# test_cli.mojo: the command line: parsing, dispatch and exit codes, on the
# fake host.
#
# Ports crates/js-mdm/tests/cli.rs: bad_command_lines_exit_2_and_help_exits_0,
# fetch_runs_through_the_command_line and
# install_tls_and_verify_run_through_the_command_line.
#
# `cli_run_with(args, env, pins, out, err)` takes the arguments after the
# program's name (the Rust function takes them with it) and returns the exit
# code; the pins are the kit's, and `cli_run` uses the built-in pins.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import FakeHost, Ids
from js_mdm import StringOutput, cli_run, cli_run_with
from js_mdm.fixtures import (
    FakeEnv,
    FakeNet,
    Kit,
    argv,
    bytes_of,
    fake_env,
    kit,
    must_node,
    occurrences,
    ready_host,
    text_lines,
)
from js_mdm_core.testing import example


struct _Ran(Movable):
    var code: Int
    var out: String
    var err: String

    def __init__(out self, code: Int, var out_: String, var err: String):
        self.code = code
        self.out = out_^
        self.err = err^


def _cli(mut env: FakeEnv, k: Kit, words: List[String]) -> _Ran:
    """Runs the command line `words` on `env`: the exit code, standard output
    and standard error."""
    var out = StringOutput()
    var err = StringOutput()
    var code = cli_run_with(words, env, k.pins, out, err)
    return _Ran(code, out.text(), err.text())


def test_bad_command_lines_exit_2_and_help_exits_0() raises:
    """A missing or repeated flag, an unknown tool, a missing verb, and
    `install` with neither or both of `--bin-dir` and `--uninstall` each exit 2
    with the reason on stderr and nothing on stdout; help exits 0."""
    var k = kit()
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var bad = List[List[String]]()
    bad.append(List[String]())
    bad.append(argv("frobnicate"))
    bad.append(argv("fetch"))
    bad.append(argv("fetch", "--dir", "/d", "--only", "nonesuch"))
    bad.append(argv("install", "--config", "/c"))
    bad.append(argv("install", "--config", "/c", "--bin-dir", "/b", "--uninstall"))
    bad.append(argv("tls"))
    bad.append(argv("verify", "--config"))
    for i in range(len(bad)):
        var ran = _cli(env, k, bad[i])
        assert_equal(ran.code, 2, ran.err)
        assert_equal(ran.out, "")
        assert_true(ran.err.byte_length() > 0, "no reason for bad line " + String(i))
    var help = _cli(env, k, argv("--help"))
    assert_equal(help.code, 0)
    assert_equal(help.err, "")
    assert_true("Usage: js-mdm" in help.out, help.out)
    var verbs = argv("fetch", "install", "tls", "verify")
    for i in range(len(verbs)):
        assert_true(verbs[i] in help.out, verbs[i] + " is not in\n" + help.out)
    # The built-in pins are the default.
    var out = StringOutput()
    var err = StringOutput()
    assert_equal(cli_run(argv("--help"), env, out, err), 0)


def test_fetch_runs_through_the_command_line() raises:
    """A dry run prints the plan (exit 0), `--apply` writes the archives,
    `--only` is passed on, root is refused with REFUSED on stderr (exit 2) and a
    failed download with FAILED (exit 1)."""
    var k = kit()
    var env = fake_env(FakeHost(1000), k.net())
    var dry = _cli(env, k, argv("fetch", "--dir", "/home/op/a", "--only", "caddy"))
    assert_equal(dry.code, 0, dry.err)
    assert_equal(occurrences(dry.out, "DRY-RUN: download"), 1)
    assert_equal(len(env.host.paths()), 0)
    var applied = _cli(env, k, argv("fetch", "--dir", "/home/op/a", "--apply"))
    assert_equal(applied.code, 0, applied.err)
    _ = must_node(env.host, "/home/op/a/caddy-v1.0.0.tar.gz")

    var root = fake_env(FakeHost(0), k.net())
    var refused = _cli(root, k, argv("fetch", "--dir", "/d", "--apply"))
    assert_equal(refused.code, 2)
    assert_equal(refused.out, "")
    assert_equal(
        refused.err,
        "REFUSED: run fetch as yourself, not root: downloads never run as root\n",
    )

    var down = fake_env(FakeHost(1000), FakeNet.empty())
    var failed = _cli(down, k, argv("fetch", "--dir", "/d", "--apply"))
    assert_equal(failed.code, 1)
    assert_true(
        failed.err.startswith("FAILED: download of https://downloads.example.org/"), failed.err
    )


def test_install_tls_and_verify_run_through_the_command_line() raises:
    """The settings file is read through the host: a missing one or one with an
    unknown key is REFUSED (exit 2), and `verify` exits 1 when a check fails. A
    settings file without the ACME keys still verifies (the certificate job is
    skipped)."""
    var k = kit()
    var host = ready_host(k)
    host.put_file("/cfg", 0o644, Ids(0, 0), bytes_of(example()))
    var env = fake_env(host^, FakeNet.empty())

    var plan = _cli(
        env, k, argv("install", "--config", "/cfg", "--bin-dir", "/srv/fetch")
    )
    assert_equal(plan.code, 0, plan.err)
    assert_true("DRY-RUN: mkdir /var/lib/js-mdm mode 0700" in plan.out, plan.out)
    assert_true(not env.host.node("/etc/js-mdm"), "a dry run made /etc/js-mdm")
    var gone = _cli(env, k, argv("install", "--config", "/cfg", "--uninstall"))
    assert_equal(gone.code, 0, gone.err)
    assert_true("no unit of the kit is installed" in gone.out, gone.out)
    var applied = _cli(
        env,
        k,
        argv("install", "--config", "/cfg", "--bin-dir", "/srv/fetch", "--apply"),
    )
    assert_equal(applied.code, 0, applied.err)
    _ = must_node(env.host, "/etc/js-mdm/Caddyfile")

    var tls = _cli(env, k, argv("tls", "--config", "/cfg"))
    assert_equal(tls.code, 2)
    assert_true(
        tls.err.startswith("REFUSED: /etc/js-mdm/dns.env has no CLOUDFLARE_DNS_API_TOKEN="),
        tls.err,
    )

    var verify = _cli(
        env,
        k,
        argv("verify", "--config", "/cfg", "--ignore", "zzz-absent", "--ignore", "qqq-absent"),
    )
    assert_equal(verify.code, 1)
    assert_true(
        "same       /etc/systemd/system/js-mdm-scep.service" in verify.out, verify.out
    )
    assert_true("verify: " in verify.out, verify.out)

    var nope = _cli(env, k, argv("verify", "--config", "/nope"))
    assert_equal(nope.code, 2)
    assert_equal(nope.out, "")
    assert_equal(nope.err, "REFUSED: /nope is not there\n")

    env.host.put_file("/bad", 0o644, Ids(0, 0), bytes_of(example() + "BOGUS_KEY=1\n"))
    var bogus = _cli(env, k, argv("install", "--config", "/bad", "--uninstall"))
    assert_equal(bogus.code, 2)
    assert_true(bogus.err.startswith("REFUSED: ") and "BOGUS_KEY" in bogus.err, bogus.err)

    # A settings file without the ACME keys still verifies (the certificate job is skipped).
    var plain = String("")
    var lines = text_lines(example())
    for i in range(len(lines)):
        if not lines[i].startswith("MDM_ACME_"):
            plain += lines[i] + "\n"
    env.host.put_file("/plain", 0o644, Ids(0, 0), bytes_of(plain))
    var skipped = _cli(env, k, argv("verify", "--config", "/plain"))
    assert_equal(skipped.code, 1)
    assert_true("skipped  the certificate job's units" in skipped.out, skipped.out)


def test_install_names_what_it_lacks_in_the_clap_words() raises:
    """`install` with neither `--bin-dir` nor `--uninstall` is refused with
    clap's text for a missing flag, the usage line and the pointer to `--help`.
    (No Rust counterpart: Rust asserts only the exit code and a non-empty
    stderr, and cli_flags has no `required_unless_present`, so the program
    words this refusal itself.)"""
    var k = kit()
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var ran = _cli(env, k, argv("install", "--config", "/c"))
    assert_equal(ran.code, 2)
    assert_true(
        ran.err.startswith(
            "error: the following required arguments were not provided:\n  --bin-dir <BIN_DIR>\n"
        ),
        ran.err,
    )
    assert_true(ran.err.endswith("\nFor more information, try '--help'.\n"), ran.err)
    assert_true("Usage: js-mdm install" in ran.err, ran.err)
    assert_equal(ran.out, "")


def test_install_lacking_both_names_both_in_one_error() raises:
    """`install` with neither `--config` nor `--bin-dir` lists both missing
    arguments in one refusal, as clap does."""
    var k = kit()
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var ran = _cli(env, k, argv("install"))
    assert_equal(ran.code, 2)
    assert_true(
        ran.err.startswith(
            "error: the following required arguments were not provided:\n  --config <CONFIG>\n  --bin-dir <BIN_DIR>\n"
        ),
        ran.err,
    )
    var only_uninstall = _cli(env, k, argv("install", "--uninstall"))
    assert_equal(only_uninstall.code, 2)
    assert_true("--bin-dir <BIN_DIR>" not in only_uninstall.err, only_uninstall.err)


def test_only_refusal_escapes_the_name_as_rust_debug_does() raises:
    """A tool name with a quote or a tab is written Debug-escaped."""
    var k = kit()
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var ran = _cli(env, k, argv("fetch", "--dir", "/d", "--only", 'a"b\tc'))
    assert_equal(ran.code, 2)
    assert_true('"a\\"b\\tc" is not a pinned tool' in ran.err, ran.err)


def main() raises:
    test_bad_command_lines_exit_2_and_help_exits_0()
    test_fetch_runs_through_the_command_line()
    test_install_tls_and_verify_run_through_the_command_line()
    test_install_names_what_it_lacks_in_the_clap_words()
    test_install_lacking_both_names_both_in_one_error()
    test_only_refusal_escapes_the_name_as_rust_debug_does()
