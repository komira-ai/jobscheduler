# =============================================================================
# test_apply.mojo: `apply`: loads the anchor the agent's flags file names, unless it is in force already.
#
# Ports the tests of crates/js-mac-provision/src/apply.rs, in its order:
# a_flags_file_loads_the_agents_anchor_and_then_reloads_nothing,
# a_flags_file_whose_endpoints_changed_loads_the_new_rules,
# a_flags_file_that_is_absent_or_not_on_runs_no_pfctl,
# a_flags_file_names_the_anchor_and_the_pfctl, a_refused_flags_file_runs_no_pfctl,
# a_failed_step_is_a_provision_error and
# a_flags_file_with_no_uids_is_refused_with_the_flag_named.
#
# Differences from the Rust tests: the runner is the `RoutingPfctl` below, which answers every program with the
# `FakePfctl` but `/nonexistent/pfctl`, which it gives to the real `SystemPfctl` (a program that is not there),
# and notes each program asked for in `asked`; the files are in a `mkdtemp()` directory made by the same user who
# runs the test, so the user running is the owner `apply` is given, and the file is written 0600.
# =============================================================================

from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from libc.path_calls import lstat
from js_mac_provision import (
    Applied,
    ApplyError,
    FakePfctl,
    IoError,
    Output,
    Pfctl,
    SystemFacts,
    SystemPfctl,
    apply,
)


struct RoutingPfctl(Pfctl):
    """The fake for every program but `/nonexistent/pfctl`, which the real runner gets; notes each program."""

    var fake: FakePfctl
    var asked: List[String]

    def __init__(out self, var fake: FakePfctl):
        self.fake = fake^
        self.asked = List[String]()

    def run(mut self, program: String, args: List[String]) raises IoError -> Output:
        self.asked.append(program)
        if program == "/nonexistent/pfctl":
            var real = SystemPfctl()
            return real.run(program, args)
        return self.fake.run(program, args)


def _owner(dir: String) raises -> UInt32:
    """The user who owns `dir`: the one running the test."""
    return lstat(dir).value().uid


def _flags(dir: String) -> String:
    """The agent's flags for the pool 600-699 and one endpoint, with the state directory `dir`."""
    return (
        "--server=https://leases.example:7300\n--native-network=on\n"
        + "--native-pf-uid-start=600\n--native-pf-uid-count=100\n"
        + "--native-pf-endpoint=192.0.2.10:443\n--native-pf-state-dir="
        + dir
        + "\n"
    )


def _write_flags(path: String, text: String) raises:
    """Writes a flags file as the agent's own: not writable by group or others, whatever the umask."""
    Path(path).write_text(text)
    fchmodat(at_cwd(), path, 0o600)


def _run(dir: String, file: String, mut pf: RoutingPfctl) raises -> Applied:
    return apply(file, _owner(dir), SystemFacts(), pf)


def _run_error(dir: String, file: String, mut pf: RoutingPfctl) raises -> Optional[ApplyError]:
    """Why `apply` fails, or empty when it does not."""
    var owner = _owner(dir)
    try:
        _ = apply(file, owner, SystemFacts(), pf)
    except e:
        return Optional[ApplyError](e^)
    return None


def _count(items: List[String], what: String) -> Int:
    var n = 0
    for i in range(len(items)):
        if items[i] == what:
            n += 1
    return n


def test_a_flags_file_loads_the_agents_anchor_and_then_reloads_nothing() raises:
    """A flags file loads its anchor once and says so; the next run finds it in force and loads nothing."""
    var dir = mkdtemp()
    var file = dir + "/flags"
    _write_flags(file, _flags(dir))
    var pf = RoutingPfctl(FakePfctl(dir))
    var applied = _run(dir, file, pf)
    assert_equal(applied.kind, Applied.INSTALLED)
    assert_equal(String(applied), "installed com.apple/com.komira.js.pool for uids 600-699")
    var load = "-a com.apple/com.komira.js.pool -f " + dir + "/pool.pf"
    assert_equal(_count(pf.fake.calls, load), 1)
    var rules = Path(dir + "/pool.pf").read_text()
    assert_true(rules.find("to 192.0.2.10 port 443 user { 600, 601, ").or_else(-1) >= 0, rules)
    applied = _run(dir, file, pf)
    assert_equal(applied.kind, Applied.IN_FORCE)
    assert_equal(
        String(applied),
        "in force: com.apple/com.komira.js.pool holds the rules for uids 600-699",
    )
    assert_equal(_count(pf.fake.calls, load), 1)


def test_a_flags_file_whose_endpoints_changed_loads_the_new_rules() raises:
    """A flags file whose endpoint changed is loaded again, and the rules have the new endpoint and not the old."""
    var dir = mkdtemp()
    var file = dir + "/flags"
    _write_flags(file, _flags(dir))
    var pf = RoutingPfctl(FakePfctl(dir))
    _ = _run(dir, file, pf)
    _write_flags(file, _flags(dir).replace("192.0.2.10:443", "198.51.100.7:8443"))
    var applied = _run(dir, file, pf)
    assert_equal(String(applied), "installed com.apple/com.komira.js.pool for uids 600-699")
    var rules = Path(dir + "/pool.pf").read_text()
    assert_true(rules.find("to 198.51.100.7 port 8443 user").or_else(-1) >= 0, rules)
    assert_equal(rules.find("192.0.2.10").or_else(-1), -1)


def test_a_flags_file_that_is_absent_or_not_on_runs_no_pfctl() raises:
    """An absent flags file, and one whose ceiling is `open`, run no `pfctl` and write nothing."""
    var dir = mkdtemp()
    var pf = RoutingPfctl(FakePfctl(dir))
    var absent = dir + "/absent"
    var applied = _run(dir, absent, pf)
    assert_true(applied == Applied.no_file(absent))
    assert_equal(String(applied), "no flags file " + absent + ": nothing to install")
    assert_equal(len(pf.asked), 0)
    var off = dir + "/off"
    _write_flags(off, "--server=https://leases.example:7300\n--native-network=open\n")
    applied = _run(dir, off, pf)
    assert_true(applied == Applied.off(off, "open"))
    assert_equal(
        String(applied),
        off + ": --native-network=open: the agent checks no anchor, nothing to install",
    )
    assert_equal(len(pf.asked), 0)
    assert_equal(len(pf.fake.calls), 0)
    assert_false(Path(dir + "/pool.pf").exists())


def test_a_flags_file_names_the_anchor_and_the_pfctl() raises:
    """The anchor, the state directory and the `pfctl` are the ones the flags file names: the default `pfctl` runs
    for the other anchor, and a `pfctl` that is not there is a provision error, run by its own path."""
    var dir = mkdtemp()
    var pf = RoutingPfctl(FakePfctl(dir))
    var file = dir + "/flags"
    var other = _flags(dir) + "--native-pf-anchor=com.apple/other\n"
    _write_flags(file, other)
    var applied = _run(dir, file, pf)
    assert_equal(String(applied), "installed com.apple/other for uids 600-699")
    assert_equal(_count(pf.asked, "/sbin/pfctl"), len(pf.asked))
    var load = "-a com.apple/other -f " + dir + "/pool.pf"
    assert_equal(_count(pf.fake.calls, load), 1)
    _write_flags(file, other + "--native-pfctl=/nonexistent/pfctl\n")
    var calls = len(pf.fake.calls)
    var asked = len(pf.asked)
    var err = _run_error(dir, file, pf)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ApplyError.PROVISION)
    assert_true(String(err.value()).find("could not run pfctl").or_else(-1) >= 0, String(err.value()))
    assert_equal(pf.asked[asked], "/nonexistent/pfctl")
    assert_equal(len(pf.fake.calls), calls)


def test_a_refused_flags_file_runs_no_pfctl() raises:
    """A flags file that is refused runs no `pfctl` and is a flags error that says why."""
    var dir = mkdtemp()
    var pf = RoutingPfctl(FakePfctl(dir))
    var file = dir + "/flags"
    _write_flags(file, "--native-network=on\n--native-network=off\n")
    var err = _run_error(dir, file, pf)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ApplyError.FLAGS)
    assert_equal(String(err.value()), file + ": --native-network: given more than once")
    assert_equal(len(pf.asked), 0)
    assert_equal(len(pf.fake.calls), 0)


def test_a_failed_step_is_a_provision_error() raises:
    """A step of the install that fails is a provision error that says what `pfctl` did."""
    var dir = mkdtemp()
    var file = dir + "/flags"
    _write_flags(file, _flags(dir))
    var fake = FakePfctl(dir)
    # Call 0 is the check's; call 1 is the install's first.
    fake.fail_at = 1
    var pf = RoutingPfctl(fake^)
    var err = _run_error(dir, file, pf)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ApplyError.PROVISION)
    assert_true(String(err.value()).find("exited with 1").or_else(-1) >= 0, String(err.value()))


def test_a_flags_file_with_no_uids_is_refused_with_the_flag_named() raises:
    """A file that turns the policy on and gives no uids is refused with `--native-pf-uid-start` named."""
    var dir = mkdtemp()
    var pf = RoutingPfctl(FakePfctl(dir))
    var file = dir + "/flags"
    _write_flags(file, "--native-network=on\n")
    var err = _run_error(dir, file, pf)
    assert_true(Bool(err))
    assert_true(
        String(err.value()).find("--native-pf-uid-start: required with --native-network on").or_else(-1) >= 0,
        String(err.value()),
    )


def main() raises:
    test_a_flags_file_loads_the_agents_anchor_and_then_reloads_nothing()
    test_a_flags_file_whose_endpoints_changed_loads_the_new_rules()
    test_a_flags_file_that_is_absent_or_not_on_runs_no_pfctl()
    test_a_flags_file_names_the_anchor_and_the_pfctl()
    test_a_refused_flags_file_runs_no_pfctl()
    test_a_failed_step_is_a_provision_error()
    test_a_flags_file_with_no_uids_is_refused_with_the_flag_named()
    print("test_apply: PASS")
