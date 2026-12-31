# =============================================================================
# test_restart_files.mojo: a host the registry refuses to remove, across a restart
# of the scaler: the host is written to the file of hosts the registry would not
# remove, and the first tick of the next scaler tries again. The registry's answer,
# the provider and the disk of the records are the fake world's; the file of
# unremoved hosts is the real one.
#
# The port of crates/js-lease-server/tests/scaler/restart_registry.rs (two tests).
# The Rust test wraps the fake in an `Effects` of its own that saves the hosts
# through a real `UnremovedFile`; here the fake world has one more field,
# `world.unremoved_path`, and when it is set the fake's `save_unremoved` writes the
# hosts through a real `UnremovedFile` at that path, which is under the test's own
# directory (`runtime_paths.test_tmpdir`). `restart` builds a second scaler over the
# same world and clock, as a restarted server does.
#
# Catches: a refusal that a restart forgets (which leaves the host and its slot
# until the registry's own loss timer runs out), an entry that stays in the file
# after the removal, a file that anyone but the owner can read, and (the control) a
# restart that would remove the host without the file, which would make the file's
# test prove nothing.
# =============================================================================

from std.os import mkdir
from std.testing import assert_equal, assert_true

from libc.path_calls import lstat
from runtime_paths import test_tmpdir

from js_scaler import Phase, Records
from js_scaler_shell.testing import (
    StdRig,
    live,
    record,
    records_of,
    restart,
    rig,
    texts,
    view,
)
from js_scaler_shell.unremoved import UnremovedFile
from js_types import HostState

comptime HOST = "js-real"


def _dir(name: String) raises -> String:
    var path = test_tmpdir() + "/" + name
    mkdir(path)
    return path^


def _mode(path: String) raises -> Int:
    var entry = lstat(path)
    assert_true(Bool(entry))
    return Int(entry.value().mode & 0o777)


def _machine() raises -> Records:
    """The record of the machine of `HOST`, registered and gone from the provider."""
    var made = record(HOST, Phase.Registered)
    made.cloud_id = Optional[String]("i-gone")
    made.registered = True
    return records_of(made^)


def _held(r: StdRig) -> List[String]:
    """The hosts the registry holds."""
    var out = List[String]()
    for each in r.world[].hosts:
        out.append(each.id.as_str())
    return out^


def _first_run(path: String) raises -> StdRig:
    """The first scaler: its machine is gone and the registry refuses to remove the
    host, which is written to the file. Returns the rig, whose world holds what a
    stopped server leaves: the host, the records the first scaler wrote and the
    file."""
    var r = rig(_machine(), live())
    var lost = view(HOST)
    lost.state = HostState.Lost
    r.world[].gone = texts("i-gone")
    r.world[].hosts = [lost^]
    r.world[].remove_ok = False
    r.world[].unremoved_path = Optional[String](path.copy())
    r.tick()
    r.tick()
    var held = _held(r)
    assert_equal(len(held), 1, "the registry refused the removal")
    assert_equal(held[0], HOST)
    assert_equal(_mode(path), 0o600)
    var loaded = UnremovedFile(path).load()
    assert_equal(len(loaded), 1)
    assert_equal(loaded[0], HOST)
    return r^


def test_a_removal_the_registry_refused_is_retried_after_a_restart() raises:
    """(ported) A removal the registry refused is retried after a restart: the first
    scaler asks for the removal of the host of a gone machine and the registry
    refuses, and the file lists the host. A second scaler, started on the machine's
    record (already past the point where the step asks for a removal) and on the
    hosts the file lists, retries at its first tick and is refused again (the file
    still lists the host); when the registry accepts, the next tick removes the host
    and the file lists none."""
    var path = _dir("unremoved_restart_retry") + "/state.scaler.unremoved"
    var r = _first_run(path)
    var written = r.world[].saved.value().copy()
    var queued = UnremovedFile(path).load()

    var second = restart(r, written^)
    second.retry_removals(queued)
    second.tick()
    var held = _held(r)
    assert_equal(len(held), 1)
    assert_equal(held[0], HOST)
    var loaded = UnremovedFile(path).load()
    assert_equal(len(loaded), 1)
    assert_equal(loaded[0], HOST)

    r.world[].remove_ok = True
    second.tick()
    assert_equal(len(_held(r)), 0)
    assert_equal(len(UnremovedFile(path).load()), 0)


def test_without_the_file_a_restart_leaves_the_host() raises:
    """(ported) What the test above would show without the file: a second scaler
    started on the same records and not told of the host never asks the registry
    again, and the host is still there after the registry would accept the removal
    and ticks have passed. It keeps the test above honest: that the host leaves there
    is the file's doing and not the step's."""
    var path = _dir("unremoved_restart_control") + "/state.scaler.unremoved"
    var r = _first_run(path)
    var written = r.world[].saved.value().copy()

    var second = restart(r, written^)
    r.world[].remove_ok = True
    for _ in range(3):
        second.tick()
    var held = _held(r)
    assert_equal(len(held), 1)
    assert_equal(held[0], HOST)


def main() raises:
    test_a_removal_the_registry_refused_is_retried_after_a_restart()
    print("test_a_removal_the_registry_refused_is_retried_after_a_restart: PASS")
    test_without_the_file_a_restart_leaves_the_host()
    print("test_without_the_file_a_restart_leaves_the_host: PASS")
