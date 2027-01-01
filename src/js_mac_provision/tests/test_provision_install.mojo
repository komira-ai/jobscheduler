# =============================================================================
# test_provision_install.mojo: `Provisioner.install`: what it loads, what it takes from pf, what it keeps, and how
# each step's failure stops it.
#
# Ports these tests of crates/js-mac-provision/src/provision.rs, in its order:
# install_loads_enables_reads_back_and_checks_in_this_order,
# a_second_install_takes_no_reference_while_pf_is_on_and_a_token_is_stored,
# a_stale_token_and_record_are_replaced_when_pf_is_off,
# pf_on_with_nothing_held_takes_a_reference,
# install_refuses_when_the_main_ruleset_never_evaluates_the_anchor,
# install_refuses_an_enable_that_prints_no_token_and_leaves_pf_off,
# a_tokenless_enable_is_recorded_and_not_repeated_while_pf_stays_on,
# a_token_that_cannot_be_stored_is_released,
# the_pending_marker_stays_when_the_enable_itself_fails,
# the_next_install_finds_a_pending_marker_and_clears_it,
# every_pfctl_call_of_install_that_fails_stops_it_and_says_which,
# a_pfctl_a_signal_ended_is_a_failure_naming_the_signal,
# a_state_directory_that_cannot_be_made_is_a_state_error,
# a_state_file_that_cannot_be_replaced_is_a_state_error,
# a_temporary_file_that_cannot_be_opened_is_a_state_error,
# a_failed_load_leaves_check_unable_to_pass_for_either_policy,
# install_refuses_an_empty_or_short_readback_and_stores_none and
# a_readback_file_that_cannot_be_discarded_is_a_state_error.
#
# Differences from the Rust tests: the runner is the `FakePfctl` of the package (the program a call names is
# recorded beside its arguments); each test makes its directory with `mkdtemp()` (the test runner keeps TMPDIR
# private); the temporary file of a state file is `<name>.tmp` (no pid); the program name of the provisioner is
# `/sbin/pfctl`, and a test that does not care leaves it so.
#
# Tests with no Rust counterpart: install_creates_every_missing_directory_with_mode_0700,
# install_makes_a_state_directory_given_with_a_trailing_slash, every_call_of_install_names_the_programs_path and
# a_stored_token_with_blank_lines_around_it_counts_as_held.
# =============================================================================

from std.os import mkdir
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.path_calls import lstat
from js_mac_provision import (
    AnchorName,
    Endpoint,
    FakePfctl,
    NO_TOKEN_FILE,
    PENDING_FILE,
    Pfctl,
    ProvisionError,
    Provisioner,
    READBACK_FILE,
    RULES_FILE,
    TOKEN_FILE,
    UidRange,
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


def _mode(path: String) raises -> Int:
    """The permission bits of the file at `path`."""
    return lstat(path).value().mode & 0o777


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


def _count(items: List[String], what: String) -> Int:
    """How many of `items` are `what`."""
    var n = 0
    for i in range(len(items)):
        if items[i] == what:
            n += 1
    return n


def _position(items: List[String], what: String) -> Int:
    """The index of the first of `items` that is `what`, or -1."""
    for i in range(len(items)):
        if items[i] == what:
            return i
    return -1


def _install_error[P: Pfctl](p: Provisioner, mut pf: P, uids: UidRange, endpoints: List[Endpoint]) -> Optional[ProvisionError]:
    """Why the install is refused, or empty when it ran."""
    try:
        p.install(pf, uids, endpoints)
    except e:
        return Optional[ProvisionError](e^)
    return None




def _check_error[P: Pfctl](p: Provisioner, mut pf: P, uids: UidRange, endpoints: List[Endpoint]) -> Optional[ProvisionError]:
    """Why the check refuses, or empty when the policy is enforced."""
    try:
        p.check(pf, uids, endpoints)
    except e:
        return Optional[ProvisionError](e^)
    return None


def test_install_loads_enables_reads_back_and_checks_in_this_order() raises:
    """An install on a fresh host loads the rules file, reads pf's status, takes the enable reference, reads the
    anchor back, then checks (status, main ruleset, anchor): and leaves the rules and the readback (mode 0600), the
    token and no marker, in a directory of mode 0700."""
    var state = mkdtemp() + "/state"
    var pf = FakePfctl(state)
    var p = Provisioner(_anchor(), state)
    p.install(pf, _uids(), _eps())
    var rules = state + "/" + RULES_FILE
    var calls = List[String]()
    calls.append("-a " + NAME + " -f " + rules)
    calls.append("-s info")
    calls.append("-E")
    calls.append("-a " + NAME + " -sr")
    calls.append("-s info")
    calls.append("-sr")
    calls.append("-a " + NAME + " -sr")
    assert_equal(_seq(pf.calls), _seq(calls))
    var text = render(_uids(), _eps(), _anchor())
    assert_equal(Path(rules).read_text(), text)
    # The fake prints the loaded rules as the readback.
    assert_equal(Path(state + "/" + READBACK_FILE).read_text(), text)
    assert_equal(Path(state + "/" + TOKEN_FILE).read_text(), "123456\n")
    assert_false(Path(state + "/" + PENDING_FILE).exists())
    assert_equal(_mode(state), 0o700)
    assert_equal(_mode(rules), 0o600)
    assert_equal(_mode(state + "/" + READBACK_FILE), 0o600)
    assert_equal(_mode(state + "/" + TOKEN_FILE), 0o600)
    # No temporary file is left.
    assert_false(Path(rules + ".tmp").exists())


def test_a_second_install_takes_no_reference_while_pf_is_on_and_a_token_is_stored() raises:
    """A second install while pf is on and a token is stored runs no `-E` and no `-X`, and keeps the stored token."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    var p = Provisioner(_anchor(), dir)
    p.install(pf, _uids(), _eps())
    pf.token = "777"
    var before = len(pf.calls)
    p.install(pf, _uids(), _eps())
    var second = _from(pf.calls, before)
    assert_equal(_count(second, "-E"), 0)
    for i in range(len(second)):
        assert_false(second[i].startswith("-X"))
    assert_equal(Path(dir + "/" + TOKEN_FILE).read_text(), "123456\n")


def test_a_stale_token_and_record_are_replaced_when_pf_is_off() raises:
    """With pf off, a stored token and a no-token record are stale: the new reference is taken before the old one
    is given back (a refusal of that is ignored), the new token is stored and the record is gone."""
    var dir = mkdtemp()
    Path(dir + "/" + TOKEN_FILE).write_text("999\n")
    Path(dir + "/" + NO_TOKEN_FILE).write_text("x")
    var pf = FakePfctl(dir)
    pf.fail_release = True
    Provisioner(_anchor(), dir).install(pf, _uids(), _eps())
    var enable = _position(pf.calls, "-E")
    var release = _position(pf.calls, "-X 999")
    assert_true(enable >= 0)
    assert_true(release >= 0)
    # The new reference is taken before the old one is given back.
    assert_true(enable < release)
    assert_equal(Path(dir + "/" + TOKEN_FILE).read_text(), "123456\n")
    assert_false(Path(dir + "/" + NO_TOKEN_FILE).exists())


def test_pf_on_with_nothing_held_takes_a_reference() raises:
    """With pf already on but no token and no record held, the install takes a reference and stores its token."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    pf.enabled = True
    Provisioner(_anchor(), dir).install(pf, _uids(), _eps())
    assert_equal(_count(pf.calls, "-E"), 1)
    assert_true(Path(dir + "/" + TOKEN_FILE).exists())


def test_install_refuses_when_the_main_ruleset_never_evaluates_the_anchor() raises:
    """An anchor the main ruleset never evaluates is refused by the install's own check, with the message that says
    what to add; the last call is the read of the main ruleset."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    pf.main = 'anchor "com.other/*" all\n'
    var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.NOT_REFERENCED)
    assert_equal(
        String(err.value()),
        "the main ruleset has no anchor rule that reaches com.apple/com.komira.js.pool: add"
        + ' `anchor "com.apple/com.komira.js.pool"` (or a wildcard of its parent, as `anchor "com.apple/*"`)'
        + " to /etc/pf.conf and load it",
    )
    assert_equal(pf.calls[len(pf.calls) - 1], "-sr")


def test_install_refuses_an_enable_that_prints_no_token_and_leaves_pf_off() raises:
    """An enable that prints no token and leaves pf off is refused with what it printed, and no token or record is
    stored."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    pf.no_token = True
    pf.stay_off = True
    var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.NO_TOKEN)
    assert_equal(String(err.value()), "pfctl -E printed no token: pf enabled")
    assert_false(Path(dir + "/" + TOKEN_FILE).exists())
    assert_false(Path(dir + "/" + NO_TOKEN_FILE).exists())


def test_a_tokenless_enable_is_recorded_and_not_repeated_while_pf_stays_on() raises:
    """An enable that prints no token while pf comes on is recorded, takes no marker with it, and is not repeated
    by the next installs."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    pf.no_token = True
    var p = Provisioner(_anchor(), dir)
    p.install(pf, _uids(), _eps())
    assert_false(Path(dir + "/" + TOKEN_FILE).exists())
    assert_true(Path(dir + "/" + NO_TOKEN_FILE).exists())
    assert_false(Path(dir + "/" + PENDING_FILE).exists())
    for _ in range(3):
        p.install(pf, _uids(), _eps())
    assert_equal(_count(pf.calls, "-E"), 1)


def test_a_token_that_cannot_be_stored_is_released() raises:
    """A token that cannot be stored (a directory is in its place) is given back at once, the marker is removed
    and the install fails with a state error."""
    var dir = mkdtemp()
    mkdir(dir + "/" + TOKEN_FILE)
    var pf = FakePfctl(dir)
    var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_true(_position(pf.calls, "-X 123456") >= 0)
    assert_false(Path(dir + "/" + PENDING_FILE).exists())


def test_the_pending_marker_stays_when_the_enable_itself_fails() raises:
    """When `pfctl -E` itself fails the marker stays, so the next install can say a reference may be held."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    pf.fail_at = 2
    var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_true(String(err.value()).find("-E").or_else(-1) >= 0)
    assert_true(Path(dir + "/" + PENDING_FILE).exists())


def test_the_next_install_finds_a_pending_marker_and_clears_it() raises:
    """An install that finds the marker of a run that died removes it and goes on."""
    var dir = mkdtemp()
    Path(dir + "/" + PENDING_FILE).write_text("enabling\n")
    var pf = FakePfctl(dir)
    Provisioner(_anchor(), dir).install(pf, _uids(), _eps())
    assert_false(Path(dir + "/" + PENDING_FILE).exists())


def test_every_pfctl_call_of_install_that_fails_stops_it_and_says_which() raises:
    """Each of the seven calls of a healthy install, failing to start or exiting 1, stops the install there and
    names its arguments."""
    # The calls of a healthy install, by index: load, info, enable, readback, info, main ruleset, anchor.
    var want: List[String] = ["-f", "info", "-E", "-sr", "info", "-sr", "-sr"]
    for n in range(len(want)):
        for not_started in range(2):
            var dir = mkdtemp()
            var pf = FakePfctl(dir)
            pf.fail_at = n
            pf.fail_not_started = not_started == 1
            var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
            assert_true(Bool(err), want[n])
            assert_equal(len(pf.calls), n + 1)
            var shown = String(err.value())
            assert_true(shown.find(want[n]).or_else(-1) >= 0, shown)
            if not_started == 1:
                assert_equal(err.value().kind, ProvisionError.RUN)
                assert_true(shown.find("no pfctl").or_else(-1) >= 0, shown)
            else:
                assert_equal(err.value().kind, ProvisionError.FAILED)
                assert_true(shown.find("exited with 1: pfctl: nope").or_else(-1) >= 0, shown)


def test_a_pfctl_a_signal_ended_is_a_failure_naming_the_signal() raises:
    """A `pfctl` that a signal ended is a failure whose message says `exited with a signal`."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    pf.fail_release = True
    var p = Provisioner(_anchor(), dir)
    var args = List[String]()
    args.append("-X")
    args.append("1")
    var message = String()
    try:
        _ = p._pfctl(pf, args)
    except e:
        message = String(e)
    assert_equal(message, "pfctl -X 1 exited with a signal: no such token")


def test_a_state_directory_that_cannot_be_made_is_a_state_error() raises:
    """A state directory below a file cannot be made: a state error that names the first state file `install`
    touches (the readback it discards), before any `pfctl` ran."""
    var dir = mkdtemp()
    var blocker = dir + "/file"
    Path(blocker).write_text("x")
    var state = blocker + "/state"
    var pf = FakePfctl(state)
    var err = _install_error(Provisioner(_anchor(), state), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_true(String(err.value()).startswith(state + "/" + READBACK_FILE + ": "), String(err.value()))
    assert_equal(len(pf.calls), 0)


def test_a_state_file_that_cannot_be_replaced_is_a_state_error() raises:
    """A directory where the rules file belongs makes a state error, before any `pfctl` ran."""
    var dir = mkdtemp()
    mkdir(dir + "/" + RULES_FILE)
    var pf = FakePfctl(dir)
    var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_equal(len(pf.calls), 0)


def test_a_temporary_file_that_cannot_be_opened_is_a_state_error() raises:
    """A directory in the place of the temporary file makes a state error."""
    var dir = mkdtemp()
    mkdir(dir + "/" + RULES_FILE + ".tmp")
    var pf = FakePfctl(dir)
    var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_equal(len(pf.calls), 0)


def test_a_failed_load_leaves_check_unable_to_pass_for_either_policy() raises:
    """After a load that failed, the new rules file is there and the old readback is not: `check` of the new
    policy cannot tell (a state error) and `check` of the old one sees drift."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    var p = Provisioner(_anchor(), dir)
    p.install(pf, _uids(), _eps())
    # The calls of the first install are 0..7; the next load is call 7.
    pf.fail_at = 7
    var failed = _install_error(p, pf, _uids(), _other())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, ProvisionError.FAILED)
    # The new rules file is there, the old readback is not: nothing says what is loaded.
    var for_new = _check_error(p, pf, _uids(), _other())
    assert_true(Bool(for_new))
    assert_equal(for_new.value().kind, ProvisionError.STATE)
    var for_old = _check_error(p, pf, _uids(), _eps())
    assert_true(Bool(for_old))
    assert_equal(for_old.value().kind, ProvisionError.DRIFT)


def test_install_refuses_an_empty_or_short_readback_and_stores_none() raises:
    """A readback with no rule, only blanks, only a comment or one rule is refused as too short, naming the five
    the policy renders, and none is stored."""
    var texts: List[String] = ["", "\n  \n", "# only a comment\n", "pass out quick all\n"]
    for i in range(len(texts)):
        var dir = mkdtemp()
        var pf = FakePfctl(dir)
        pf.loaded = Optional[String](texts[i])
        var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
        assert_true(Bool(err), texts[i])
        assert_equal(err.value().kind, ProvisionError.BAD_READBACK)
        assert_true(String(err.value()).find("fewer than the 5").or_else(-1) >= 0, String(err.value()))
        assert_false(Path(dir + "/" + READBACK_FILE).exists())


def test_a_readback_file_that_cannot_be_discarded_is_a_state_error() raises:
    """A readback that is a non-empty directory cannot be discarded: a state error, before any `pfctl` ran."""
    var dir = mkdtemp()
    var stuck = dir + "/" + READBACK_FILE
    mkdir(stuck)
    Path(stuck + "/inner").write_text("x")
    var pf = FakePfctl(dir)
    var err = _install_error(Provisioner(_anchor(), dir), pf, _uids(), _eps())
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_true(String(err.value()).startswith(stuck + ": "))
    assert_equal(len(pf.calls), 0)


def test_install_creates_every_missing_directory_with_mode_0700() raises:
    """A state directory several levels below an existing one is made with each level at mode 0700."""
    var root = mkdtemp()
    var state = root + "/a/b/state"
    var pf = FakePfctl(state)
    Provisioner(_anchor(), state).install(pf, _uids(), _eps())
    assert_equal(_mode(root + "/a"), 0o700)
    assert_equal(_mode(root + "/a/b"), 0o700)
    assert_equal(_mode(state), 0o700)
    assert_true(Path(state + "/" + RULES_FILE).exists())


def test_install_makes_a_state_directory_given_with_a_trailing_slash() raises:
    """A state directory written with a trailing slash is made all the same."""
    var root = mkdtemp()
    var state = root + "/state/"
    var pf = FakePfctl(state)
    Provisioner(_anchor(), state).install(pf, _uids(), _eps())
    assert_true(Path(root + "/state/" + RULES_FILE).exists())


def test_every_call_of_install_names_the_programs_path() raises:
    """Every call of an install names the program the provisioner was given, `/sbin/pfctl` by default."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    Provisioner(_anchor(), dir).install(pf, _uids(), _eps())
    assert_equal(len(pf.programs), 7)
    assert_equal(_count(pf.programs, "/sbin/pfctl"), 7)
    var other = mkdtemp()
    var pf2 = FakePfctl(other)
    Provisioner(_anchor(), other, "/opt/pfctl").install(pf2, _uids(), _eps())
    assert_equal(_count(pf2.programs, "/opt/pfctl"), 7)


def test_a_stored_token_with_blank_lines_around_it_counts_as_held() raises:
    """A token file with blanks around the token is held: with pf on, an install takes no new reference."""
    var dir = mkdtemp()
    Path(dir + "/" + TOKEN_FILE).write_text("\n 55 \n\n")
    var pf = FakePfctl(dir)
    pf.enabled = True
    Provisioner(_anchor(), dir).install(pf, _uids(), _eps())
    assert_equal(_count(pf.calls, "-E"), 0)
    assert_equal(Path(dir + "/" + TOKEN_FILE).read_text(), "\n 55 \n\n")


def main() raises:
    test_install_loads_enables_reads_back_and_checks_in_this_order()
    test_a_second_install_takes_no_reference_while_pf_is_on_and_a_token_is_stored()
    test_a_stale_token_and_record_are_replaced_when_pf_is_off()
    test_pf_on_with_nothing_held_takes_a_reference()
    test_install_refuses_when_the_main_ruleset_never_evaluates_the_anchor()
    test_install_refuses_an_enable_that_prints_no_token_and_leaves_pf_off()
    test_a_tokenless_enable_is_recorded_and_not_repeated_while_pf_stays_on()
    test_a_token_that_cannot_be_stored_is_released()
    test_the_pending_marker_stays_when_the_enable_itself_fails()
    test_the_next_install_finds_a_pending_marker_and_clears_it()
    test_every_pfctl_call_of_install_that_fails_stops_it_and_says_which()
    test_a_pfctl_a_signal_ended_is_a_failure_naming_the_signal()
    test_a_state_directory_that_cannot_be_made_is_a_state_error()
    test_a_state_file_that_cannot_be_replaced_is_a_state_error()
    test_a_temporary_file_that_cannot_be_opened_is_a_state_error()
    test_a_failed_load_leaves_check_unable_to_pass_for_either_policy()
    test_install_refuses_an_empty_or_short_readback_and_stores_none()
    test_a_readback_file_that_cannot_be_discarded_is_a_state_error()
    test_install_creates_every_missing_directory_with_mode_0700()
    test_install_makes_a_state_directory_given_with_a_trailing_slash()
    test_every_call_of_install_names_the_programs_path()
    test_a_stored_token_with_blank_lines_around_it_counts_as_held()
    print("test_provision_install: PASS")
