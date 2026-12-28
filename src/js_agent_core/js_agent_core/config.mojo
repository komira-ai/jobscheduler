# =============================================================================
# config.mojo: what the lifecycle is told at its start: the shape it offers,
# whether it runs host jobs, the directories it may mount, its scratch root and
# its state root, and how long a stop waits.
#
# The port of `Config` and `Capacity` (crates/js-agent/src/lifecycle/mod.rs),
# `MountRoots` (lifecycle/mounts.rs) and `ScratchRoot` (lifecycle/scratch.rs).
#
# Differences from Rust: no FUSE, run-file, bundle or quota settings (their
# paths are ported with the steps of J17 to J20, and a start that asks for one
# of them is refused by the wire's or the admission's rules as before); the
# roots are checked to be directories, and their ownership checks come with
# the trusted files of step J16. A mount resolves by joining the root and the
# mount's path, which the wire's check has already held to plain names (no
# `..`, no leading `/`), and canonicalising the result, which must stay under
# the root's canonical path.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir
from std.os.path import exists, isdir, islink, realpath

from js_wire import Mount

from .runtime import ResolvedMount
from .state_root import StateRoot


@fieldwise_init
struct Capacity(Copyable, Movable):
    """The shape the agent offers."""

    # Thousandths of a CPU core.
    var cpu_millis: UInt64
    # Memory, in bytes.
    var memory_bytes: UInt64
    # Scratch disk, in bytes.
    var disk_bytes: UInt64
    # The GPU indices the host offers.
    var gpus: List[UInt32]

    def offers_gpu(self, index: UInt32) -> Bool:
        """Whether the host offers GPU `index`."""
        for gpu in self.gpus:
            if gpu == index:
                return True
        return False


@fieldwise_init
struct MountError(Copyable, Movable, Writable):
    """Why a mount does not resolve."""

    # What is wrong, naming the root.
    var message: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct MountRoots(Copyable, Movable):
    """The directories jobs may mount, each by a name the operator gave it."""

    var _names: List[String]
    var _paths: List[String]

    def __init__(out self):
        """No root: every mount is refused."""
        self._names = List[String]()
        self._paths = List[String]()

    def add(mut self, var name: String, path: String) raises MountError:
        """Serves the directory at `path` under `name`; raises when it is not a
        directory or the name is taken."""
        for known in self._names:
            if known == name:
                raise MountError("the mount root " + name + " is given twice")
        if not isdir(path):
            raise MountError("the mount root " + name + " is not a directory")
        var canonical: String
        try:
            canonical = realpath(path)
        except e:
            raise MountError("the mount root " + name + " cannot be resolved: " + String(e))
        self._names.append(name^)
        self._paths.append(canonical^)

    def resolve(self, mount: Mount) raises MountError -> ResolvedMount:
        """The host path of `mount`: its root, joined with its path,
        canonical, and still under the root."""
        for i in range(len(self._names)):
            if self._names[i] != mount.root_name:
                continue
            var root = self._paths[i].copy()
            var joined = root + "/" + mount.rel
            if not exists(joined):
                raise MountError("the mount " + mount.root_name + "/" + mount.rel + " does not exist")
            var host: String
            try:
                host = realpath(joined)
            except e:
                raise MountError("the mount " + mount.root_name + "/" + mount.rel + " cannot be resolved: " + String(e))
            if host != root and not host.startswith(root + "/"):
                raise MountError("the mount " + mount.root_name + "/" + mount.rel + " leaves its root")
            return ResolvedMount(host^, mount.rel.copy(), mount.ro)
        raise MountError("the mount names no root of this agent: " + mount.root_name)


def remove_tree(path: String) raises:
    """Removes `path` and everything under it; a link is removed, never
    followed. Raises on the first entry that cannot be removed."""
    if islink(path) or not isdir(path):
        remove(path)
        return
    for name in listdir(path):
        remove_tree(path + "/" + name)
    rmdir(path)


struct ScratchRoot(Copyable, Movable):
    """The directory under which each run gets a scratch directory of its own,
    named by its run id."""

    # The directory.
    var path: String

    def __init__(out self, var path: String):
        """The scratch root at `path`, unchecked (see `open`)."""
        self.path = path^

    @staticmethod
    def open(var path: String) raises MountError -> Self:
        """The scratch root at `path`, which must be a directory."""
        if not isdir(path):
            raise MountError("--scratch-root " + path + " is not a directory")
        return Self(path^)

    def of(self, run_id: String) -> String:
        """The scratch directory of `run_id`."""
        return self.path + "/" + run_id

    def create(self, run_id: String) raises -> String:
        """Makes the scratch directory of `run_id` (private to the agent) and
        returns it; one that is there already is kept."""
        var dir = self.of(run_id)
        if not isdir(dir):
            mkdir(dir, 0o700)
        return dir^

    def remove(self, run_id: String) raises:
        """Removes the scratch directory of `run_id` and what is in it; one
        that is not there is removed."""
        var dir = self.of(run_id)
        if exists(dir) or islink(dir):
            remove_tree(dir)

    def sweep(self, keep: List[String]) -> List[String]:
        """Removes every scratch directory whose name is not in `keep` (the
        runs a restarted lifecycle holds), and returns the names it could not
        remove."""
        var failed = List[String]()
        var names: List[String]
        try:
            names = listdir(self.path)
        except:
            return failed^
        for name in names:
            var kept = False
            for k in keep:
                if k == name:
                    kept = True
            if kept:
                continue
            try:
                remove_tree(self.path + "/" + name)
            except:
                failed.append(name.copy())
        return failed^


struct Config(Copyable, Movable):
    """What the lifecycle is told at its start."""

    # The shape the agent offers.
    var capacity: Capacity
    # Whether the operator consents to jobs that may change the host.
    var allow_host_jobs: Bool
    # The directories jobs may mount.
    var mounts: MountRoots
    # Where each run's scratch directory goes.
    var scratch: ScratchRoot
    # The files the agent keeps across a restart.
    var state: StateRoot
    # How long a stop waits before it kills, in milliseconds.
    var stop_grace_ms: UInt64

    def __init__(
        out self,
        var capacity: Capacity,
        allow_host_jobs: Bool,
        var mounts: MountRoots,
        var scratch: ScratchRoot,
        var state: StateRoot,
        stop_grace_ms: UInt64,
    ):
        """A configuration of the given parts."""
        self.capacity = capacity^
        self.allow_host_jobs = allow_host_jobs
        self.mounts = mounts^
        self.scratch = scratch^
        self.state = state^
        self.stop_grace_ms = stop_grace_ms
