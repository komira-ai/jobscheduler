# =============================================================================
# test_provision_check.mojo: `Provisioner.check` and `enforced`: the read-only question whether the policy is in
# force.
#
# Ports these tests of crates/js-mac-provision/src/provision.rs, in its order:
# check_passes_and_changes_nothing_however_often_it_runs,
# check_fails_when_pf_has_been_disabled,
# check_fails_when_the_main_ruleset_dropped_the_anchor_reference,
# check_reports_the_drift_when_the_anchor_no_longer_reads_back_as_installed,
# check_refuses_an_empty_stored_readback_even_when_the_anchor_reads_empty,
# check_ignores_blank_lines_and_indentation_in_what_pfctl_prints,
# a_changed_policy_is_drift_until_install_runs,
# a_missing_readback_or_rules_file_is_a_could_not_tell_error and
# enforced_is_ok_when_enabled_referenced_and_loaded_and_names_each_way_it_is_not.
#
# Differences from the Rust tests: as in test_provision_install.mojo.
#
# Tests with no Rust counterpart: check_reads_the_programs_it_was_given and
# a_check_whose_stored_rules_differ_from_the_policy_says_what_it_expected_and_what_it_found.
# =============================================================================

from std.os import remove
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import (
    AnchorName,
    Config,
    Endpoint,
    FakePfctl,
    Pfctl,
    ProvisionError,
    Provisioner,
    READBACK_FILE,
    RULES_FILE,
    TOKEN_FILE,
    UidRange,
    enforced,
    render,
)

comptime NAME = "com.apple/com.komira.js.pool"


def _anchor() raises -> AnchorName:
    return AnchorName.new(NAME)


def _uids() raises -> UidRange:
    return UidRange.new(600, 100)


def _eps() raises -> List[Endpoint]:
    var out = List[Endpoint]()
    out.append(Endpoint.parse("192.0.2.10:443"))
    return out^


def _other() raises -> List[Endpoint]:
    var out = List[Endpoint]()
    out.append(Endpoint.parse("192.0.2.11:443"))
    return out^


def _seq(items: List[String]) -> String:
    """`items` in one line, `|` between them."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += items[i]
    return out^


def _from(items: List[String], start: Int) -> List[String]:
    """The items of `items` from `start` on."""
    var out = List[String]()
    for i in range(start, len(items)):
        out.append(items[i])
    return out^


def _check_error[P: Pfctl](p: Provisioner, mut pf: P, uids: UidRange, endpoints: List[Endpoint]) -> Optional[ProvisionError]:
    """Why the check refuses, or empty when the policy is enforced."""
    try:
        p.check(pf, uids, endpoints)
    except e:
        return Optional[ProvisionError](e^)
    return None


def _enforced_error[P: Pfctl](mut pf: P, config: Config) -> Optional[ProvisionError]:
    """Why `enforced` refuses, or empty when it does not."""
    try:
        enforced(pf, config)
    except e:
        return Optional[ProvisionError](e^)
    return None


def _snapshot(dir: String) raises -> String:
    """The three files an install writes, in one text."""
    return (
        Path(dir + "/" + RULES_FILE).read_text()
        + "|"
        + Path(dir + "/" + READBACK_FILE).read_text()
        + "|"
        + Path(dir + "/" + TOKEN_FILE).read_text()
    )


def _installed(dir: String, mut pf: FakePfctl) raises:
    """Installs the policy into `dir` on `pf`."""
    Provisioner(_anchor(), dir).install(pf, _uids(), _eps())


def test_check_passes_and_changes_nothing_however_often_it_runs() raises:
    """A check on an installed policy reads pf's status, the main ruleset and the anchor, three reads each time,
    and changes no file."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    var p = Provisioner(_anchor(), dir)
    var files = _snapshot(dir)
    var before = len(pf.calls)
    p.check(pf, _uids(), _eps())
    p.check(pf, _uids(), _eps())
    var expected = List[String]()
    for _ in range(2):
        # Three reads each: pf's status, the main ruleset, the anchor.
        expected.append("-s info")
        expected.append("-sr")
        expected.append("-a " + NAME + " -sr")
    assert_equal(_seq(_from(pf.calls, before)), _seq(expected))
    assert_equal(_snapshot(dir), files)


def test_check_fails_when_pf_has_been_disabled() raises:
    """With pf off, the check fails after reading pf's status alone."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    pf.enabled = False
    var before = len(pf.calls)
    var err = _check_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.PF_DISABLED)
    assert_equal(String(err.value()), "pf is not enabled (pfctl -s info does not say Status: Enabled)")
    assert_equal(_seq(_from(pf.calls, before)), "-s info")


def test_check_fails_when_the_main_ruleset_dropped_the_anchor_reference() raises:
    """A main ruleset that no longer evaluates the anchor fails the check after the two reads."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    pf.main = "block all\n"
    var before = len(pf.calls)
    var err = _check_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.NOT_REFERENCED)
    assert_equal(_seq(_from(pf.calls, before)), "-s info|-sr")


def test_check_reports_the_drift_when_the_anchor_no_longer_reads_back_as_installed() raises:
    """An anchor that reads back other rules than the install stored is drift, and the message shows both texts."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    pf.loaded = Optional[String]("pass out quick all\n")
    var err = _check_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.DRIFT)
    var shown = String(err.value())
    assert_true(shown.find("\nloaded:\npass out quick all").or_else(-1) >= 0, shown)
    assert_true(shown.find("\nexpected:\n# js-mac-provision").or_else(-1) >= 0, shown)
    assert_true(shown.find("block return out quick").or_else(-1) >= 0, shown)
    assert_true(shown.startswith("the loaded rules differ from the rendered ones\nexpected:\n"))


def test_check_refuses_an_empty_stored_readback_even_when_the_anchor_reads_empty() raises:
    """A stored readback with no rule is refused even when the live anchor reads as empty as it does, so two
    empty texts do not pass for an enforced anchor."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    Path(dir + "/" + READBACK_FILE).write_text("\n")
    pf.loaded = Optional[String]("")
    var err = _check_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.BAD_READBACK)
    assert_equal(err.value().got, 0)
    assert_equal(err.value().want, 5)
    assert_equal(String(err.value()), "the anchor reads back 0 rules, fewer than the 5 the policy renders")


def test_check_ignores_blank_lines_and_indentation_in_what_pfctl_prints() raises:
    """The anchor as pf prints it, with blank lines and indentation added, still equals what the install stored."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    var text = render(_uids(), _eps(), _anchor())
    pf.loaded = Optional[String]("\n  " + text.replace("\n", "\n\n  ") + "\n\n")
    Provisioner(_anchor(), dir).check(pf, _uids(), _eps())


def test_a_changed_policy_is_drift_until_install_runs() raises:
    """A policy that changed since the install is drift (the anchor is not even read) until an install runs, and
    then the old policy is the one that is drift."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    var p = Provisioner(_anchor(), dir)
    var err = _check_error(p, pf, _uids(), _other())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.DRIFT)
    assert_true(String(err.value()).find("192.0.2.11").or_else(-1) >= 0)
    # The anchor was not even read: the stored rules already differ.
    assert_equal(pf.calls[len(pf.calls) - 1], "-sr")
    p.install(pf, _uids(), _other())
    p.check(pf, _uids(), _other())
    assert_true(Bool(_check_error(p, pf, _uids(), _eps())))


def test_a_missing_readback_or_rules_file_is_a_could_not_tell_error() raises:
    """A readback or rules file that is gone makes a state error that names the file."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    var p = Provisioner(_anchor(), dir)
    remove(dir + "/" + READBACK_FILE)
    var err = _check_error(p, pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_true(String(err.value()).find(READBACK_FILE).or_else(-1) >= 0)
    remove(dir + "/" + RULES_FILE)
    err = _check_error(p, pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_true(String(err.value()).find(RULES_FILE).or_else(-1) >= 0)


def test_enforced_is_ok_when_enabled_referenced_and_loaded_and_names_each_way_it_is_not() raises:
    """`enforced` passes on an installed policy and names each way it is not: no anchor reference, a drifted
    anchor, pf off, and a `pfctl` that cannot run."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    var cfg = Config(_anchor(), dir, _uids(), _eps())
    assert_false(Bool(_enforced_error(pf, cfg)))
    var kept = pf.main
    pf.main = ""
    assert_equal(_enforced_error(pf, cfg).value().kind, ProvisionError.NOT_REFERENCED)
    pf.main = kept
    pf.loaded = Optional[String]("")
    assert_equal(_enforced_error(pf, cfg).value().kind, ProvisionError.DRIFT)
    pf.loaded = None
    pf.enabled = False
    assert_equal(_enforced_error(pf, cfg).value().kind, ProvisionError.PF_DISABLED)
    var broken = FakePfctl(dir)
    broken.enabled = True
    broken.fail_at = 0
    broken.fail_not_started = True
    assert_equal(_enforced_error(broken, cfg).value().kind, ProvisionError.RUN)


def test_check_reads_the_programs_it_was_given() raises:
    """The three reads of a check name the program of the config, and `enforced` hands it on."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    Provisioner(_anchor(), dir, "/opt/pfctl").install(pf, _uids(), _eps())
    var before = len(pf.programs)
    var cfg = Config(_anchor(), dir, _uids(), _eps(), "/opt/pfctl")
    enforced(pf, cfg)
    assert_equal(len(pf.programs) - before, 3)
    for i in range(before, len(pf.programs)):
        assert_equal(pf.programs[i], "/opt/pfctl")


def test_a_check_whose_stored_rules_differ_from_the_policy_says_what_it_expected_and_what_it_found() raises:
    """The drift message of a changed policy holds the rendered rules as the check expected them, with the stored
    ones as it found them."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    _installed(dir, pf)
    var err = _check_error(Provisioner(_anchor(), dir), pf, _uids(), _other())
    var text = render(_uids(), _other(), _anchor())
    var expected = String(text[byte=0 : text.byte_length() - 1])
    assert_equal(err.value().expected, expected)
    assert_true(err.value().loaded.find("192.0.2.10").or_else(-1) >= 0)
    assert_equal(err.value().loaded.find("192.0.2.11").or_else(-1), -1)


def main() raises:
    test_check_passes_and_changes_nothing_however_often_it_runs()
    test_check_fails_when_pf_has_been_disabled()
    test_check_fails_when_the_main_ruleset_dropped_the_anchor_reference()
    test_check_reports_the_drift_when_the_anchor_no_longer_reads_back_as_installed()
    test_check_refuses_an_empty_stored_readback_even_when_the_anchor_reads_empty()
    test_check_ignores_blank_lines_and_indentation_in_what_pfctl_prints()
    test_a_changed_policy_is_drift_until_install_runs()
    test_a_missing_readback_or_rules_file_is_a_could_not_tell_error()
    test_enforced_is_ok_when_enabled_referenced_and_loaded_and_names_each_way_it_is_not()
    test_check_reads_the_programs_it_was_given()
    test_a_check_whose_stored_rules_differ_from_the_policy_says_what_it_expected_and_what_it_found()
    print("test_provision_check: PASS")
