# =============================================================================
# hosts.mojo: what the runtime asks of the live host, as two seams: the
# supervisors (start one, is one alive, whom does it run as, which lease does
# it supervise, end it) and the containers `crun` keeps (the user `crun` runs
# as for a lease, the pid of a lease's init, the removal of a lease's
# container). Each has the system's implementation and is replaced by a fake
# in the tests, which need no root and no live process.
#
# The port of the calls `crates/js-agent/src/crun/adopt.rs` makes of
# `SupervisorId` (`alive`, `runs_as`, `supervises`), of `end_supervisor`, and
# of `Oci` (`lease_user`, `container_pid`, `remove`), and of the start of a
# lease's supervisor (`start_supervised` of js_contain); the bodies are those of
# js_supervise's `SupervisorId`, js_contain's `CrunDriver.container_pid` and
# `CrunDriver.delete_blocking`, and the choice of the user `crun` runs as for
# a lease is `runs_as` and `owner_of` of `crates/js-contain/src/oci/mod.rs`.
#
# A supervisor is ended with `js_supervise.end_supervisor`, which sends
# `SIGKILL` to a process group, so a test never gives it one that is alive.
#
# Differences from Rust: `supervises` answers false for a process whose
# command line cannot be read, and for every process on macOS (js_supervise
# raises there); the answer of `crun state` is a `PidAnswer` (the Rust
# `Result<u32, String>`).
# =============================================================================

from clock import Clock
from js_contain import CrunDriver, CrunProcess, SuperviseError, SupervisorStart, start_supervised
from js_supervise import Supervised, SupervisorId, end_supervisor
from libc.path_calls import FileKind, lstat
from libc.process_calls import geteuid
from retry import Sleeper

from .paths import join_path

comptime HOST_LEASE_MARKER: StaticString = "host-lease"
"""The file of a host lease's directory that says the daemon made the lease."""


struct PidAnswer(Copyable, Movable):
    """What asking `crun state` for a container's first process gave: its pid,
    or why there is none."""

    var pid: Optional[UInt32]
    """The host pid of the container's first process."""
    var why: String
    """What the ask failed with, when `pid` is none."""

    def __init__(out self, pid: Optional[UInt32], var why: String):
        self.pid = pid
        self.why = why^

    @staticmethod
    def named(pid: UInt32) -> Self:
        """The answer that names `pid`."""
        return Self(Optional[UInt32](pid), String())

    @staticmethod
    def failed(var why: String) -> Self:
        """The answer that failed with `why`."""
        return Self(None, why^)


trait Processes(Deinitable, Movable):
    """The supervisors of the leases: starting one and reading the host's
    process table."""

    def start(mut self, lease: String, name: String) raises SuperviseError -> Supervised:
        """Starts the supervisor of the container `name` whose lease
        directory is `lease` and returns its handle once it is ready."""
        ...

    def alive(mut self, id: SupervisorId) -> Bool:
        """Whether the process `id` names still runs (same start time, not a
        zombie)."""
        ...

    def runs_as(mut self, id: SupervisorId, uid: UInt32) -> Bool:
        """Whether the process runs as the user `uid`."""
        ...

    def supervises(mut self, id: SupervisorId, lease: String) -> Bool:
        """Whether the process is the supervisor of the lease directory
        `lease`, by its command line."""
        ...

    def end(mut self, id: SupervisorId, lease: String):
        """Ends the supervisor by force, unless its lease holds its exit
        record (`end_supervisor`)."""
        ...


struct SystemProcesses[K: Clock](Movable, Processes):
    """The supervisors of this host: started as the command `start` names,
    read through `/proc`, ended with `SIGKILL` to their process group."""

    var _start: SupervisorStart
    var _clock: Self.K

    def __init__(out self, var start: SupervisorStart, var clock: Self.K):
        self._start = start^
        self._clock = clock^

    def start(mut self, lease: String, name: String) raises SuperviseError -> Supervised:
        """Starts the supervisor (`js_contain.start_supervised`)."""
        return start_supervised(self._start, lease, name, self._clock)

    def alive(mut self, id: SupervisorId) -> Bool:
        """Whether the process is there and is not a zombie."""
        return id.alive()

    def runs_as(mut self, id: SupervisorId, uid: UInt32) -> Bool:
        """Whether the owner of its `/proc` entry is `uid`."""
        return id.runs_as(uid)

    def supervises(mut self, id: SupervisorId, lease: String) -> Bool:
        """Whether its command line names `lease`; false when it cannot be
        read."""
        try:
            return id.supervises(lease)
        except:
            return False

    def end(mut self, id: SupervisorId, lease: String):
        """Kills its process group, unless `lease` holds its exit record."""
        end_supervisor(id, lease)


trait LeaseContainers(Deinitable, Movable):
    """The containers `crun` keeps for the leases."""

    def lease_user(mut self, lease: String) -> UInt32:
        """The user `crun` runs as for the lease directory `lease`."""
        ...

    def pid(mut self, name: String, lease: String) -> PidAnswer:
        """The host pid of the first process of the container `name` of the
        lease directory `lease`."""
        ...

    def remove(mut self, name: String, lease: String) -> Optional[String]:
        """Deletes the container `name` of the lease directory `lease`, by
        force; none when it is gone, else what went wrong."""
        ...


struct SystemContainers[P: CrunProcess, C: Clock, S: Sleeper](LeaseContainers, Movable):
    """The containers of this host, asked through a `CrunDriver`. A lease the
    job user owns is driven as the job user, a host lease (its directory and
    its marker owned by the daemon) as the daemon."""

    var driver: CrunDriver
    """The `crun` runtime."""
    var process: Self.P
    """The process seam the driver's commands run through."""
    var clock: Self.C
    """The clock the waits of a removal count on."""
    var sleeper: Self.S
    """The sleeper the waits of a removal pause with."""

    def __init__(out self, var driver: CrunDriver, var process: Self.P, var clock: Self.C, var sleeper: Self.S):
        self.driver = driver^
        self.process = process^
        self.clock = clock^
        self.sleeper = sleeper^

    def _owner(self, path: String, directory: Bool) -> Optional[UInt32]:
        """The owner of `path` when it is a directory (or a regular file)."""
        try:
            var found = lstat(path)
            if not found:
                return None
            var kind = FileKind.DIRECTORY if directory else FileKind.REGULAR
            if found.value().kind != kind:
                return None
            return Optional[UInt32](found.value().uid)
        except:
            return None

    def lease_user(mut self, lease: String) -> UInt32:
        """The job user's uid for a lease, when the driver drops to one, unless
        the lease is a host lease (its directory and its marker are both the
        daemon's own); the daemon's own uid otherwise."""
        var own = geteuid()
        if not self.driver.job:
            return own
        var lease_owner = self._owner(lease, True)
        var marker_owner = self._owner(join_path(lease, String(HOST_LEASE_MARKER)), False)
        if lease_owner and marker_owner and lease_owner.value() == own and marker_owner.value() == own:
            return own
        return self.driver.job.value().uid

    def _driver_for(mut self, lease: String) -> CrunDriver:
        """The driver whose commands run as `lease_user` of `lease`."""
        if self.lease_user(lease) == geteuid():
            return self.driver.as_daemon()
        return self.driver.copy()

    def pid(mut self, name: String, lease: String) -> PidAnswer:
        """Asks `crun state`."""
        var driver = self._driver_for(lease)
        try:
            return PidAnswer.named(driver.container_pid(lease, name, self.process))
        except e:
            return PidAnswer.failed(String(e))

    def remove(mut self, name: String, lease: String) -> Optional[String]:
        """Runs `crun delete --force`."""
        var driver = self._driver_for(lease)
        try:
            driver.delete_blocking(lease, name, self.process, self.clock, self.sleeper)
            return None
        except e:
            return Optional[String](String(e))
