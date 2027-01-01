# =============================================================================
# lease_teardown.mojo: taking apart the lease of a run the runtime holds: ending
# its supervisor, deleting the container, removing its cgroup, directories and
# temporary directory, and forgetting its sidecar.
#
# The port of `take_apart` (`crates/js-agent/src/crun/remove.rs`) with `wait` of
# `crun/mod.rs`. The removal of a lease the runtime does not hold is
# `adopt_teardown`.
#
# Differences from the Rust:
# - Waits are counts of looks at the supervisor's record, a `SUPERVISED_POLL_MS`
#   apart, paused by the caller's `Sleeper`: a test moves no time.
# - There is no image pin to release and no file system to unmount: those are
#   the image step's and the job file system's.
# - A removal that fails is raised as a `RuntimeError` with the text
#   `<step>: <why>`.
# =============================================================================

from js_agent_core.runtime import RuntimeError
from js_supervise import SUPERVISED_POLL_MS, Supervised
from retry import Sleeper

from .hosts import LeaseContainers, Processes
from .lease_dirs import remove_tmp_beside
from .ledger import Ledger
from .paths import removed
from .run import Run, StateKind
from .settings import CrunSettings


def wait_ended[S: Sleeper](supervised: Supervised, ms: Int, mut sleeper: S) -> Bool:
    """Whether the run ended, looking every `SUPERVISED_POLL_MS` for at most
    `ms` milliseconds (a look at the start and one at the end, so `ms` of 0 is
    one look)."""
    var looks = ms // Int(SUPERVISED_POLL_MS)
    var done = 0
    while True:
        if supervised.try_end():
            return True
        if done >= looks:
            return False
        done += 1
        try:
            sleeper.sleep_ms(SUPERVISED_POLL_MS)
        except:
            pass  # A pause that fails is no pause: the next look is the wait.


def take_apart[
    Pr: Processes, Co: LeaseContainers, S: Sleeper
](
    settings: CrunSettings,
    ledger: Ledger,
    run: Run,
    mut processes: Pr,
    mut containers: Co,
    mut sleeper: S,
) raises RuntimeError:
    """Takes the held container `run` apart, each step after the one before
    it: a run that still runs has its cgroup killed and, if it does not end,
    its supervisor ended by force; the container is deleted, its cgroup and
    directories and its temporary directory removed, and last its sidecar
    forgotten (so a crash earlier leaves the sidecar, and the next start
    removes the lease).

    Raises:
        `RuntimeError`: `<step>: <why>` of the first step that failed.
    """
    if run.state.kind == StateKind.RUNNING:
        var supervised = run.state.supervised.value().copy()
        if not supervised.try_end():
            try:
                run.cgroup.kill()
            except:
                pass  # The cgroup may be gone: the supervisor's end is what is waited for.
            if not wait_ended(supervised, settings.kill_wait_ms, sleeper):
                processes.end(supervised.id(), supervised.lease())
                if not wait_ended(supervised, settings.force_wait_ms, sleeper):
                    raise RuntimeError(
                        "end the supervisor: process "
                        + String(supervised.id().pid)
                        + " is still there"
                    )
    var not_deleted = containers.remove(run.spec.name, run.lease.dir)
    if not_deleted:
        raise RuntimeError("delete the container: " + not_deleted.value())
    try:
        run.cgroup.remove(sleeper)
    except e:
        raise RuntimeError("remove the lease's cgroup: " + String(e))
    var failed = removed(run.lease.dir)
    if failed:
        raise RuntimeError("remove the lease directory: " + failed.value())
    try:
        remove_tmp_beside(run.lease.dir, run.spec.name)
    except e:
        raise RuntimeError("remove the job's temporary directory: " + e.message)
    try:
        ledger.forget(run.spec.name)
    except e:
        raise RuntimeError("remove the lease's sidecar: " + e.message)
