# =============================================================================
# adopt_teardown.mojo: the removal of everything a lease made, for a lease the
# start-up pass does not adopt, finds with no sidecar, or the runtime removes
# with no run of it in its book.
#
# The port of `tear_down`, `tear_down_named` and `step` of
# `crates/js-agent/src/crun/adopt.rs`, with the cgroup the sidecar records for
# a lease of an earlier layout of the unit. It takes the seams of `hosts`,
# which a test replaces. (`lease_teardown.take_apart` is the removal of a run
# the runtime holds.)
#
# Out of scope (J18): the unmount of the lease's file system and the removal of
# the image's pin, which Rust makes between and after the steps here. A lease of
# this port has neither.
#
# Differences from Rust: what the steps ask of the host (the process table,
# `crun delete`, the wait of a cgroup's removal) comes through the seams of
# `hosts` and a `Sleeper`. The write of `cgroup.kill` is made only into a
# directory that has the file, as every cgroup of a kernel that has it does: the
# Rust write into a directory without it fails and is ignored, and here would
# make a file in it that the removal of the directory cannot pass.
# =============================================================================

from js_contain import LeaseCgroup
from js_supervise import SupervisorId, recorded_supervisor
from retry import Sleeper
from std.os.path import exists

from .adopt_checks import lease_cgroup
from .hosts import LeaseContainers, Processes
from .lease_dirs import legacy_lease, tmp_dir_beside
from .layout import Layout
from .ledger_types import Entry
from .paths import join_path, removed


def _step(what: String, why: Optional[String]) -> Optional[String]:
    """The failure `why` of the step `what`, if it failed, with the step
    named."""
    if why:
        return Optional[String](what + ": " + why.value())
    return None


def tear_down_lease[
    P: Processes, C: LeaseContainers, S: Sleeper
](
    layout: Layout,
    mut processes: P,
    mut containers: C,
    mut sleeper: S,
    name: String,
    var recorded: Optional[LeaseCgroup],
) -> Optional[String]:
    """Removes everything the lease `name` made: its supervisor, what still
    runs in its cgroup (`recorded`, the cgroup of an earlier layout the
    sidecar records, else the one this layout names), the container's state,
    the cgroup and the directories. What is not there is skipped. Returns what
    went wrong, naming the step, and stops at the first failure; none when all
    is removed."""
    var cgroup = recorded^
    if not cgroup:
        cgroup = layout.derived_cgroup(name)
    var lease = layout.lease_dirs(name)
    # The supervisor the lease's directory names, for a lease whose sidecar is
    # gone: ended first, or it would write the container's end into the
    # directory being removed. The directory is the job user's, so the file is
    # trusted only as far as it can be checked: the process must run as the
    # user `crun` runs as for the lease and be this lease's supervisor by its
    # command line, or it is left alone.
    var runs_as = containers.lease_user(lease.dir)
    var named = recorded_supervisor(lease.dir)
    if named:
        if processes.runs_as(named.value(), runs_as) and processes.supervises(named.value(), lease.dir):
            processes.end(named.value(), lease.dir)
    var legacy = Optional[String]()
    if layout.leases_beside():
        legacy = legacy_lease(layout.scratch, name)
    var has_cgroup = Bool(cgroup) and exists(cgroup.value().dir())
    var has_dir = exists(lease.dir) or (Bool(legacy) and exists(legacy.value()))
    if has_cgroup and exists(join_path(cgroup.value().dir(), "cgroup.kill")):
        # A process the supervisor's end did not reach; the removal retries.
        try:
            cgroup.value().kill()
        except:
            pass
    if has_dir:
        var failed = _step("delete the container", containers.remove(name, lease.dir))
        if failed:
            return failed
    if has_cgroup:
        try:
            cgroup.value().remove(sleeper)
        except e:
            return Optional[String]("remove the lease's cgroup: " + String(e))
    if has_dir:
        if exists(lease.dir):
            var failed = _step("remove the lease directory", removed(lease.dir))
            if failed:
                return failed
        if legacy and exists(legacy.value()):
            var failed = _step("remove the lease directory", removed(legacy.value()))
            if failed:
                return failed
    return _step("remove the job's temporary directory", removed(tmp_dir_beside(lease.dir, name)))


def tear_down_entry[
    P: Processes, C: LeaseContainers, S: Sleeper
](
    layout: Layout,
    mut processes: P,
    mut containers: C,
    mut sleeper: S,
    entry: Entry,
) -> Optional[String]:
    """Removes everything the lease of `entry` made, the supervisor it names
    first (by force, unless it has written its exit record) and then
    everything the lease made. The cgroup that is ended and removed is the
    one the sidecar records when that is a lease cgroup of an earlier layout
    of the unit, else the one this layout names. The sidecar stays."""
    if entry.supervisor:
        var named = entry.supervisor.value()
        processes.end(SupervisorId(named.pid, named.start), layout.lease_dirs(entry.name).dir)
    var recorded = Optional[LeaseCgroup]()
    if entry.cgroup:
        recorded = lease_cgroup(layout, entry.name, entry.cgroup.value())
    return tear_down_lease(layout, processes, containers, sleeper, entry.name, recorded^)
