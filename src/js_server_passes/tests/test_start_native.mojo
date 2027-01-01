# =============================================================================
# test_start_native.mojo: how a start follows from the capabilities
# `unix-sockets` and `local-mounts` of a native job: the level of its run's
# network and whether its run may mount.
#
# The port of the tests of crates/js-lease-server/src/job_start_native_tests.rs:
# `a_native_job_with_unix_sockets_and_no_network_runs_at_loopback_unix`,
# `a_native_job_with_a_network_keeps_its_level_beside_unix_sockets`,
# `a_native_job_with_local_mounts_has_a_run_that_may_mount` and
# `a_container_job_holding_the_capabilities_has_no_run`.
#
# Differences from the Rust tests: the cases of a loop are built in the body of
# a loop over indices.
# Catches: the capability left out of the run's level, which would leave the
# job without its sockets, and a level raised for a job that did not ask; a job
# that asked for more network narrowed to the loopback; the capability left out
# of the run, which would deny the job its mounts, and a run that may mount for
# a job that did not ask; a container start that carries a run for a capability
# it holds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import LOCAL_MOUNTS, UNIX_SOCKETS
from js_jobs import NetworkPolicy
from js_types import ExecMode, JobNetwork
from js_wire import NetworkLevel

from js_server_passes.testing_start import holding, start_open


def _keys(local_mounts: Bool, unix_sockets: Bool) -> List[String]:
    """The capabilities a native job holds."""
    var keys = List[String]()
    if local_mounts:
        keys.append(String(LOCAL_MOUNTS))
    if unix_sockets:
        keys.append(String(UNIX_SOCKETS))
    return keys^


def test_a_native_job_with_unix_sockets_and_no_network_runs_at_loopback_unix() raises:
    var made = holding(_keys(False, True), NetworkPolicy.Nothing)
    var start = start_open(made[0], made[1])
    var run = start.run.value().copy()
    assert_true(run.network == NetworkLevel.LoopbackUnix)
    assert_false(run.local_mounts)
    assert_true(start.network == JobNetwork.None_)

    for mounts in range(2):
        var other = holding(_keys(mounts == 1, False), NetworkPolicy.Nothing)
        var plain = start_open(other[0], other[1])
        assert_true(plain.run.value().network == NetworkLevel.Off, msg=String(mounts))


def test_a_native_job_with_a_network_keeps_its_level_beside_unix_sockets() raises:
    var allow = holding(_keys(False, True), NetworkPolicy.AllowList)
    assert_true(start_open(allow[0], allow[1]).run.value().network == NetworkLevel.On)
    var opened = holding(_keys(False, True), NetworkPolicy.Open)
    assert_true(start_open(opened[0], opened[1]).run.value().network == NetworkLevel.Open)


def _check(local_mounts: Bool, unix_sockets: Bool, mounts: Bool, level: NetworkLevel) raises:
    """Asserts that a job holding the given capabilities, with no network, has
    a run that may mount when `mounts` and runs at `level`."""
    var made = holding(_keys(local_mounts, unix_sockets), NetworkPolicy.Nothing)
    var run = start_open(made[0], made[1]).run.value().copy()
    assert_equal(run.local_mounts, mounts)
    assert_true(run.network == level)


def test_a_native_job_with_local_mounts_has_a_run_that_may_mount() raises:
    _check(True, False, True, NetworkLevel.Off)
    _check(False, True, False, NetworkLevel.LoopbackUnix)
    _check(False, False, False, NetworkLevel.Off)
    _check(True, True, True, NetworkLevel.LoopbackUnix)


def test_a_container_job_holding_the_capabilities_has_no_run() raises:
    var made = holding(_keys(True, True), NetworkPolicy.Nothing)
    var job = made[0].copy()
    job.spec.constraints.exec = Optional[ExecMode](ExecMode.Container)
    var start = start_open(job, made[1])
    assert_false(Bool(start.run))


def main() raises:
    test_a_native_job_with_unix_sockets_and_no_network_runs_at_loopback_unix()
    test_a_native_job_with_a_network_keeps_its_level_beside_unix_sockets()
    test_a_native_job_with_local_mounts_has_a_run_that_may_mount()
    test_a_container_job_holding_the_capabilities_has_no_run()
    print("test_start_native: PASS")
