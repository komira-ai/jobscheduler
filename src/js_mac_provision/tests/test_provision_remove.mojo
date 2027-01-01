# =============================================================================
# test_provision_remove.mojo: `Provisioner.remove`: flush only this anchor, give the token back, delete the state.
#
# Ports these tests of crates/js-mac-provision/src/provision.rs, in its order:
# remove_flushes_only_this_anchor_gives_the_token_back_and_deletes_the_state,
# remove_twice_is_fine_and_gives_back_no_token_it_does_not_hold,
# remove_ignores_a_failed_flush_of_a_leftover_child,
# remove_ignores_a_stale_token_and_an_empty_token_file,
# remove_stops_when_the_flush_fails_and_keeps_the_state and
# remove_reports_a_state_file_it_cannot_delete.
#
# Differences from the Rust tests: as in test_provision_install.mojo.
#
# Test with no Rust counterpart: remove_names_the_program_it_was_given.
# =============================================================================

from std.os import mkdir
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import (
    AnchorName,
    Endpoint,
    FakePfctl,
    NO_TOKEN_FILE,
    Pfctl,
    PENDING_FILE,
    ProvisionError,
    Provisioner,
    READBACK_FILE,
    RULES_FILE,
    TOKEN_FILE,
    UidRange,
)

comptime NAME = "com.apple/com.komira.js.pool"


def _anchor() raises -> AnchorName:
    return AnchorName.new(NAME)


def _eps() raises -> List[Endpoint]:
    var out = List[Endpoint]()
    out.append(Endpoint.parse("192.0.2.10:443"))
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


def _remove_error[P: Pfctl](p: Provisioner, mut pf: P) -> Optional[ProvisionError]:
    """Why the removal fails, or empty when it ran."""
    try:
        p.remove(pf)
    except e:
        return Optional[ProvisionError](e^)
    return None


def test_remove_flushes_only_this_anchor_gives_the_token_back_and_deletes_the_state() raises:
    """A removal flushes the rules of the anchor and of its leftover `/check` child, gives back the stored token,
    deletes all five state files, and never asks for `-F all` or `-F state`."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    var p = Provisioner(_anchor(), dir)
    p.install(pf, UidRange.new(600, 100), _eps())
    Path(dir + "/" + PENDING_FILE).write_text("x")
    Path(dir + "/" + NO_TOKEN_FILE).write_text("x")
    var before = len(pf.calls)
    p.remove(pf)
    var expected = List[String]()
    expected.append("-a " + NAME + " -F rules")
    expected.append("-a " + NAME + "/check -F rules")
    expected.append("-X 123456")
    assert_equal(_seq(_from(pf.calls, before)), _seq(expected))
    var files: List[String] = [RULES_FILE, READBACK_FILE, TOKEN_FILE, PENDING_FILE, NO_TOKEN_FILE]
    for i in range(len(files)):
        assert_false(Path(dir + "/" + files[i]).exists(), files[i])
    for i in range(len(pf.calls)):
        assert_equal(pf.calls[i].find("-F all").or_else(-1), -1)
        assert_equal(pf.calls[i].find("-F state").or_else(-1), -1)


def test_remove_twice_is_fine_and_gives_back_no_token_it_does_not_hold() raises:
    """Removing what is not installed, twice, flushes twice and gives back no token."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    var p = Provisioner(_anchor(), dir)
    p.remove(pf)
    p.remove(pf)
    assert_equal(len(pf.calls), 4)
    for i in range(len(pf.calls)):
        assert_false(pf.calls[i].startswith("-X"))


def test_remove_ignores_a_failed_flush_of_a_leftover_child() raises:
    """A flush of the `/check` child that fails is ignored."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    pf.fail_at = 1
    Provisioner(_anchor(), dir).remove(pf)
    assert_equal(len(pf.calls), 2)


def test_remove_ignores_a_stale_token_and_an_empty_token_file() raises:
    """A token pf no longer knows is given back and its refusal ignored; an empty token file gives back nothing."""
    var dir = mkdtemp()
    Path(dir + "/" + TOKEN_FILE).write_text("55\n")
    var pf = FakePfctl(dir)
    pf.fail_release = True
    var p = Provisioner(_anchor(), dir)
    p.remove(pf)
    var released = False
    for i in range(len(pf.calls)):
        if pf.calls[i] == "-X 55":
            released = True
    assert_true(released)
    Path(dir + "/" + TOKEN_FILE).write_text("\n")
    var before = len(pf.calls)
    p.remove(pf)
    assert_equal(len(pf.calls), before + 2)


def test_remove_stops_when_the_flush_fails_and_keeps_the_state() raises:
    """When the flush of the anchor fails the removal stops there and keeps the state."""
    var dir = mkdtemp()
    Path(dir + "/" + TOKEN_FILE).write_text("55\n")
    var pf = FakePfctl(dir)
    pf.fail_at = 0
    var err = _remove_error(Provisioner(_anchor(), dir), pf)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.FAILED)
    assert_true(Path(dir + "/" + TOKEN_FILE).exists())
    assert_equal(len(pf.calls), 1)


def test_remove_reports_a_state_file_it_cannot_delete() raises:
    """A state file that cannot be deleted (a non-empty directory) is a state error that starts with its path."""
    var dir = mkdtemp()
    var stuck = dir + "/" + RULES_FILE
    mkdir(stuck)
    Path(stuck + "/inner").write_text("x")
    var pf = FakePfctl(dir)
    var err = _remove_error(Provisioner(_anchor(), dir), pf)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ProvisionError.STATE)
    assert_true(String(err.value()).startswith(stuck + ": "))


def test_remove_names_the_program_it_was_given() raises:
    """Every call of a removal names the program the provisioner was given."""
    var dir = mkdtemp()
    var pf = FakePfctl(dir)
    Provisioner(_anchor(), dir, "/opt/pfctl").remove(pf)
    assert_equal(len(pf.programs), 2)
    assert_equal(pf.programs[0], "/opt/pfctl")
    assert_equal(pf.programs[1], "/opt/pfctl")


def main() raises:
    test_remove_flushes_only_this_anchor_gives_the_token_back_and_deletes_the_state()
    test_remove_twice_is_fine_and_gives_back_no_token_it_does_not_hold()
    test_remove_ignores_a_failed_flush_of_a_leftover_child()
    test_remove_ignores_a_stale_token_and_an_empty_token_file()
    test_remove_stops_when_the_flush_fails_and_keeps_the_state()
    test_remove_reports_a_state_file_it_cannot_delete()
    test_remove_names_the_program_it_was_given()
    print("test_provision_remove: PASS")
