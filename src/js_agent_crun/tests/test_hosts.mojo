# =============================================================================
# test_hosts.mojo: the user `crun` runs as for a lease (`SystemContainers.lease_user`),
# over lease directories made for the test and a `crun` that records the commands it
# is given.
#
# Ports the rule of `Oci::lease_user` and `runs_as` (crates/js-contain/src/oci/mod.rs):
# with a job drop, a lease whose directory and whose host-lease marker are both owned
# by the daemon runs `crun` as the daemon, and every other lease as the job user; with
# no drop, every lease runs as the daemon.
#
# Differences from the Rust: the daemon is the user running the test (its effective
# uid), whoever that is, and the job user is the next uid after it; no test needs root.
# A file owned by another user cannot be made without root, so the cases of one of the
# two owners failing are a marker that is missing, one that is not a regular file, a
# lease that is not there, and a lease that is a link to a directory.
#
# Catches: see the line before each test.
# =============================================================================

from std.os import makedirs, symlink
from std.tempfile import mkdtemp
from std.os.path import realpath
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_agent_crun.hosts import HOST_LEASE_MARKER, SystemContainers
from js_agent_crun.paths import join_path, removed
from js_contain import CrunCommand, CrunDriver, CrunProcess, CrunRun, JobDrop
from libc.process_calls import geteuid
from oci_runtime import CrunExit
from retry import RecordingSleeper

comptime CONTAINER: StaticString = "js-0123456789abcdef-r1"


struct RecordingCrun(CrunProcess, Movable):
    """A `crun` that answers `crun state` with a pid and records each command."""

    var commands: List[CrunCommand]

    def __init__(out self):
        self.commands = List[CrunCommand]()

    def capture(mut self, command: CrunCommand, limit_ms: Int) -> CrunRun:
        self.commands.append(command.copy())
        return CrunRun.Ended(CrunExit(Optional[Int32](0), None), '{"pid": 4242}', "")


comptime Containers = SystemContainers[RecordingCrun, ManualClock, RecordingSleeper]


def _job_drop() -> JobDrop:
    """The job user: another uid than the daemon's."""
    return JobDrop(geteuid() + 1, geteuid() + 2, "/usr/bin")


def _containers(with_drop: Bool) -> Containers:
    var job = Optional[JobDrop]()
    if with_drop:
        job = Optional[JobDrop](_job_drop())
    return Containers(CrunDriver("/usr/bin/crun", None, job^), RecordingCrun(), ManualClock(), RecordingSleeper())


def _lease(root: String, name: String, marker: Bool) raises -> String:
    """A lease directory of the test's user, with the host-lease marker when `marker`."""
    var dir = join_path(root, name)
    makedirs(dir)
    if marker:
        with open(join_path(dir, String(HOST_LEASE_MARKER)), "w") as f:
            f.write("")
    return dir


def _asked_as_daemon(mut containers: Containers, lease: String) raises -> Bool:
    """Whether `crun state` for `lease` ran with no drop; asserts it ran once and was read."""
    var before = len(containers.process.commands)
    var answer = containers.pid(String(CONTAINER), lease)
    assert_equal(Int(answer.pid.value()), 4242)
    assert_equal(len(containers.process.commands), before + 1)
    var command = containers.process.commands[before].copy()
    if not command.drop:
        return True
    assert_true(command.drop.value() == _job_drop(), "a drop is the job user's")
    var env = command.env.value().copy()
    assert_equal(len(env), 2)
    assert_equal(env[0], "PATH=/usr/bin")
    assert_equal(env[1], "HOME=/")
    return False


# Catches: a host lease (directory and marker both the daemon's) driven as the job user, and the
# daemon's own crun given the job's environment.
def test_a_host_lease_runs_crun_as_the_daemon() raises:
    var root = realpath(mkdtemp())
    var containers = _containers(True)
    var lease = _lease(root, "host", True)
    assert_equal(containers.lease_user(lease), geteuid())
    assert_true(_asked_as_daemon(containers, lease))
    assert_false(Bool(containers.process.commands[0].drop))
    assert_false(Bool(containers.process.commands[0].env), "the daemon's own environment")
    _ = removed(root)


# Catches: an ordinary lease (no marker) driven as the daemon, and a crun that drops to the job user without the
# job's environment.
def test_an_ordinary_lease_runs_crun_as_the_job_user() raises:
    var root = realpath(mkdtemp())
    var containers = _containers(True)
    var lease = _lease(root, "job", False)
    assert_equal(containers.lease_user(lease), _job_drop().uid)
    assert_false(_asked_as_daemon(containers, lease))
    _ = removed(root)


# Catches: a lease counted as the daemon's when only one of the two owners is: the marker missing, the marker a
# directory or a link, the lease not there, or the lease a link to a directory.
def test_a_lease_is_the_daemons_only_when_its_directory_and_its_marker_both_are() raises:
    var root = realpath(mkdtemp())
    var containers = _containers(True)
    var job = _job_drop().uid

    var no_marker = _lease(root, "no-marker", False)
    assert_equal(containers.lease_user(no_marker), job)

    var dir_marker = _lease(root, "dir-marker", False)
    makedirs(join_path(dir_marker, String(HOST_LEASE_MARKER)))
    assert_equal(containers.lease_user(dir_marker), job)

    var link_marker = _lease(root, "link-marker", False)
    var target = _lease(root, "target", True)
    symlink(join_path(target, String(HOST_LEASE_MARKER)), join_path(link_marker, String(HOST_LEASE_MARKER)))
    assert_equal(containers.lease_user(link_marker), job)

    assert_equal(containers.lease_user(join_path(root, "gone")), job)

    var linked = join_path(root, "linked")
    symlink(target, linked)
    assert_equal(containers.lease_user(linked), job)

    assert_equal(containers.lease_user(target), geteuid())
    _ = removed(root)


# Catches: a runtime with no job drop that drops anyway, or that treats a lease without a marker as another user's.
def test_without_a_job_drop_every_lease_runs_crun_as_the_daemon() raises:
    var root = realpath(mkdtemp())
    var containers = _containers(False)
    var plain = _lease(root, "plain", False)
    var host = _lease(root, "host", True)
    assert_equal(containers.lease_user(plain), geteuid())
    assert_equal(containers.lease_user(host), geteuid())
    assert_equal(containers.lease_user(join_path(root, "gone")), geteuid())
    assert_true(_asked_as_daemon(containers, plain))
    assert_true(_asked_as_daemon(containers, host))
    _ = removed(root)


def main() raises:
    test_a_host_lease_runs_crun_as_the_daemon()
    test_an_ordinary_lease_runs_crun_as_the_job_user()
    test_a_lease_is_the_daemons_only_when_its_directory_and_its_marker_both_are()
    test_without_a_job_drop_every_lease_runs_crun_as_the_daemon()
    print("test_hosts: PASS")
