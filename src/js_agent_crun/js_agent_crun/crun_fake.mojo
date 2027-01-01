# =============================================================================
# crun_fake.mojo: the stand-ins the tests of the crun runtime run over: a
# `crun` that records the argument lists it is given and answers as the test
# says, a hand-over of paths that records them, a sleeper that moves a manual
# clock, and a wall clock that reads what the test sets. The supervisors are
# `fake.FakeProcesses`, the containers are `hosts.SystemContainers` over the
# `crun` of the world.
#
# The four conformers of a `CrunWorld` (`FakeCrun`, `FakeChown`, `FakeSleeper`,
# `FakeWall`, each made of a copy of the world) share its state, so a test keeps
# the world, gives the runtime the conformers, and reads afterwards what the
# runtime asked of them. Nothing here starts a process, signals one or reads
# the machine: the supervisor a start gives is the id the test gives the world,
# and ending one only notes the call.
# =============================================================================

from std.memory import ArcPointer
from std.os import listdir, makedirs, remove, rmdir
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp

from cgroup import CgroupError, CgroupErrorKind
from clock import ManualClock
from js_agent_core.runtime import (
    LABEL_DISK_BYTES,
    LABEL_LEASE,
    LABEL_RUN,
    LABEL_WALL_MS,
    ResolvedMount,
    RunSpec,
)
from js_contain import (
    Chown,
    CrunCommand,
    CrunDriver,
    CrunProcess,
    CrunRun,
    DaemonIds,
)
from js_types import TextMap
from js_wire import Isolation
from js_supervise import (
    ExitRecord,
    LogTail,
    RunEnd,
    SupervisorId,
    write_record,
)
from oci_runtime import CrunExit
from retry import Sleeper

from .fake import FakeProcesses
from .hosts import SystemContainers
from .names import container_name
from .paths import join_path, parent_of
from .runtime import CrunRuntime
from .seams import WallClock
from .settings import CrunOpenError, CrunSettings


def end_run(lease: String, code: Int32) raises:
    """Writes the exit record of the run in `lease`: it ended with `code`."""
    write_record(lease, ExitRecord(RunEnd.Exited(code), LogTail(), 0))


struct _World(Movable):
    """What the stand-ins share."""

    var crun_calls: List[String]
    var kill_fails: Bool
    var delete_fails: Bool
    var clear_on_delete: List[String]
    var end_on_kill: String
    var end_on_kill_code: Int32
    var chowns: List[String]
    var refuse_chown: String
    var block_bundle: Bool
    var sleeps: List[Int64]
    var end_on_sleep: List[String]
    var end_on_sleep_cgroup: List[String]
    var wall_ms: UInt64
    var clock: ManualClock
    var supervisor: SupervisorId

    def __init__(out self, supervisor: SupervisorId):
        self.crun_calls = List[String]()
        self.kill_fails = False
        self.delete_fails = False
        self.clear_on_delete = List[String]()
        self.end_on_kill = String()
        self.end_on_kill_code = 143
        self.chowns = List[String]()
        self.refuse_chown = String()
        self.block_bundle = False
        self.sleeps = List[Int64]()
        self.end_on_sleep = List[String]()
        self.end_on_sleep_cgroup = List[String]()
        self.wall_ms = 5000
        self.clock = ManualClock()
        self.supervisor = supervisor


def _joined(args: List[String]) -> String:
    var out = String()
    for i in range(len(args)):
        if i > 0:
            out += " "
        out += args[i]
    return out^


def _keep_state(args: List[String], keep: Bool):
    """The state directory of the container a `crun delete` names: left in
    place when the delete fails (as crun leaves what it could not delete),
    removed when it succeeds."""
    var root = String()
    for i in range(len(args) - 1):
        if args[i] == "--root":
            root = args[i + 1].copy()
    if root.byte_length() == 0 or len(args) == 0:
        return
    var state = root + "/" + args[len(args) - 1]
    try:
        if keep:
            makedirs(state, exist_ok=True)
        elif isdir(state):
            rmdir(state)
    except:
        pass  # A state directory that cannot be made or removed is seen by the caller's wait.


def _has(args: List[String], word: String) -> Bool:
    for i in range(len(args)):
        if args[i] == word:
            return True
    return False


struct CrunWorld(Copyable, Movable):
    """The state the stand-ins share, and the test's hand on it. Copies are
    the same world."""

    var _w: ArcPointer[_World]
    """The shared state: `ArcPointer` is the standard library's safe,
    reference-counted shared ownership, so every copy of the world reads and
    writes the one `_World`."""

    def __init__(out self, supervisor: SupervisorId):
        """A world whose supervisors are `supervisor`, the handle a start
        gives."""
        self._w = ArcPointer[_World](_World(supervisor))

    def supervisor(self) -> SupervisorId:
        """The supervisor a start gives a handle on."""
        ref w = self._w[]
        return w.supervisor

    def clock(self) -> ManualClock:
        """The monotonic clock of this world (a copy shares its time)."""
        ref w = self._w[]
        return w.clock.copy()

    # ---- what the test sets -----------------------------------------------

    def fail_kill(self):
        """Makes every `crun kill` exit with status 1."""
        ref w = self._w[]
        w.kill_fails = True

    def fail_delete(self):
        """Makes every `crun delete` exit with status 1."""
        ref w = self._w[]
        w.delete_fails = True

    def heal_delete(self):
        """Makes `crun delete` succeed again."""
        ref w = self._w[]
        w.delete_fails = False

    def delete_clears(self, cgroup_dir: String):
        """Makes a `crun delete` remove the plain files of the cgroup
        directory `cgroup_dir` (and of each earlier one given), as the
        kernel's cgroup file system has none left once a cgroup is empty."""
        ref w = self._w[]
        w.clear_on_delete.append(cgroup_dir.copy())

    def kill_ends(self, lease: String, code: Int32):
        """Makes a `crun kill` end the run of the lease `lease` with `code`,
        as a job that handles `SIGTERM` does."""
        ref w = self._w[]
        w.end_on_kill = lease.copy()
        w.end_on_kill_code = code

    def sleep_ends(self, lease: String, cgroup_dir: String):
        """Makes the first pause after the kill of the cgroup `cgroup_dir` (its
        file `cgroup.kill` is there) end the run of the lease `lease` with 137,
        as the kernel's kill does."""
        ref w = self._w[]
        w.end_on_sleep.append(lease.copy())
        w.end_on_sleep_cgroup.append(cgroup_dir.copy())

    def refuse_chown_of(self, part: String):
        """Makes the hand-over of a path that holds `part` fail."""
        ref w = self._w[]
        w.refuse_chown = part.copy()

    def block_the_bundle(self):
        """Makes the hand-over of a lease's `work` directory plant a file
        where the lease's `bundle` directory is to be made."""
        ref w = self._w[]
        w.block_bundle = True

    def set_wall_ms(self, ms: UInt64):
        """Sets the wall clock."""
        ref w = self._w[]
        w.wall_ms = ms

    # ---- what the test reads ----------------------------------------------

    def crun_calls(self) -> List[String]:
        """Every `crun` call, its arguments joined by spaces."""
        ref w = self._w[]
        return w.crun_calls.copy()

    def chowns(self) -> List[String]:
        """Every hand-over, as `<path> <uid>:<gid>`."""
        ref w = self._w[]
        return w.chowns.copy()

    def sleeps(self) -> List[Int64]:
        """Every pause, in milliseconds."""
        ref w = self._w[]
        return w.sleeps.copy()



struct FakeCrun(CrunProcess, Movable):
    """A `crun` that records the argument list of each call and answers as the
    world says."""

    var _world: CrunWorld

    def __init__(out self, var world: CrunWorld):
        self._world = world^

    def capture(mut self, command: CrunCommand, limit_ms: Int) -> CrunRun:
        """Notes the call, does the effects the test asked for and answers
        with exit status 0, or 1 for a call the test made fail."""
        ref w = self._world._w[]
        w.crun_calls.append(_joined(command.args))
        var fails = False
        if _has(command.args, "kill"):
            fails = w.kill_fails
            if not fails and w.end_on_kill.byte_length() > 0:
                try:
                    end_run(w.end_on_kill, w.end_on_kill_code)
                except:
                    pass  # A lease that is not there cannot end.
        elif _has(command.args, "delete"):
            fails = w.delete_fails
            _keep_state(command.args, fails)
            for i in range(len(w.clear_on_delete)):
                var dir = w.clear_on_delete[i].copy()
                if not isdir(dir):
                    continue
                try:
                    for name in listdir(dir):
                        var path = dir + "/" + name
                        if not isdir(path):
                            remove(path)
                except:
                    pass  # What cannot be removed stays for the removal to report.
        if fails:
            return CrunRun.Ended(CrunExit(Optional[Int32](1), None), String(), String("boom"))
        return CrunRun.Ended(CrunExit(Optional[Int32](0), None), String(), String())


struct FakeChown(Chown, Movable):
    """A hand-over of paths that records each and gives nothing."""

    var _world: CrunWorld

    def __init__(out self, var world: CrunWorld):
        self._world = world^

    def chown(mut self, path: String, uid: UInt32, gid: UInt32) raises CgroupError:
        """Notes the hand-over, or refuses a path the test named."""
        ref w = self._world._w[]
        if w.refuse_chown.byte_length() > 0 and w.refuse_chown in path:
            raise CgroupError(CgroupErrorKind.WRITE, path.copy(), "Operation not permitted")
        w.chowns.append(path + " " + String(uid) + ":" + String(gid))
        if w.block_bundle and path.endswith("/work"):
            try:
                var above = parent_of(path)
                with open(join_path(above.value(), "bundle"), "w") as f:
                    f.write("in the way")
            except:
                pass  # The bundle is then made, and the test sees it.


struct FakeSleeper(Sleeper, Movable):
    """A sleeper that moves the world's clock by what it is asked to sleep,
    notes the pause, and ends the runs the test chose."""

    var _world: CrunWorld

    def __init__(out self, var world: CrunWorld):
        self._world = world^

    def sleep_ms(mut self, ms: Int64) raises:
        """Moves the clock, notes the pause and ends the runs to end."""
        ref w = self._world._w[]
        w.sleeps.append(ms)
        w.clock.advance_ns(UInt64(ms) * 1_000_000)
        var kept = List[String]()
        var kept_cgroups = List[String]()
        for i in range(len(w.end_on_sleep)):
            if exists(w.end_on_sleep_cgroup[i] + "/cgroup.kill"):
                end_run(w.end_on_sleep[i], 137)
            else:
                kept.append(w.end_on_sleep[i].copy())
                kept_cgroups.append(w.end_on_sleep_cgroup[i].copy())
        w.end_on_sleep = kept^
        w.end_on_sleep_cgroup = kept_cgroups^


struct FakeWall(Movable, WallClock):
    """A wall clock that reads what the test set."""

    var _world: CrunWorld

    def __init__(out self, var world: CrunWorld):
        self._world = world^

    def now_ms(self) -> UInt64:
        """The time the test set."""
        ref w = self._world._w[]
        return w.wall_ms


comptime TestContainers = SystemContainers[FakeCrun, ManualClock, FakeSleeper]
"""The containers of a runtime of the tests: the system's, over the `crun` of
the world."""
comptime TestRuntime = CrunRuntime[
    FakeCrun, FakeChown, FakeSleeper, ManualClock, FakeProcesses, TestContainers, FakeWall
]
"""The runtime over the stand-ins of a `CrunWorld`."""
comptime HOST_ID: StaticString = "node-1"
"""The id the runtimes of the tests register under."""


def image_digest() -> String:
    """The digest of the image of a `Node`: `sha256:` and 64 `a`."""
    var out = String("sha256:")
    for _ in range(64):
        out += "a"
    return out^


struct Node(Movable):
    """A node of plain directories: a scratch directory holding the image
    store (an unpacked root and a config for the image of `image()`), a
    directory standing in for the cgroup file system (`root` and `actions`
    cgroups), the runs' directories and the directory the leases are made in
    beside them. Nothing here needs a privilege."""

    var root: String
    """The directory that holds the node."""
    var scratch: String
    """The store directory."""
    var mount: String
    """The stand-in cgroup mount."""
    var runs: String
    """The directory of the runs' own directories."""
    var leases: String
    """The directory the leases are made in beside the runs'."""

    def __init__(out self, with_image: Bool = True) raises:
        """Makes the node; its image is in the store unless `with_image` is
        false."""
        self.root = realpath(mkdtemp())
        self.scratch = self.root + "/oci"
        self.mount = self.root + "/cg"
        self.runs = self.root + "/runs"
        self.leases = self.root + "/leases"
        makedirs(self.scratch)
        makedirs(self.mount + "/root")
        makedirs(self.mount + "/actions")
        makedirs(self.runs)
        makedirs(self.leases)
        if with_image:
            var digest = image_digest()
            var hex = String(digest[byte=7:])
            makedirs(self.scratch + "/oci-images/" + hex + "/rootfs")
            makedirs(self.scratch + "/oci-configs")
            with open(self.scratch + "/oci-configs/" + hex + ".json", "w") as f:
                f.write(
                    '{"config":{"Entrypoint":["/bin/tool"],"Env":["A=1"]},"rootfs":{"diff_ids":[]}}'
                )

    def image(self) -> String:
        """The image of every run of the node, pinned and tagged."""
        return "registry.example/job:1@" + image_digest()

    def name(self, run_id: String) raises -> String:
        """The name of the lease of the run `run_id`."""
        return container_name(HOST_ID, run_id)

    def cgroup_dir(self, run_id: String) raises -> String:
        """The directory of the lease's cgroup of the run `run_id`."""
        return self.mount + "/actions/" + self.name(run_id)

    def lease_dir(self, run_id: String, beside: Bool = False) raises -> String:
        """The lease directory of the run `run_id`."""
        if beside:
            return self.leases + "/.lease-" + self.name(run_id)
        return self.scratch + "/" + self.name(run_id)

    def settings(self, beside: Bool = False) -> CrunSettings:
        """The settings of a runtime on this node: the job user is 900:901,
        its subordinate ranges start at 100000 and 200000; the leases are in
        the store, or beside the runs' when `beside`."""
        var leases_in = Optional[String]()
        if beside:
            leases_in = Optional[String](self.leases.copy())
        return CrunSettings(
            self.scratch.copy(),
            String(HOST_ID),
            self.mount.copy(),
            String("/root"),
            String("/actions"),
            DaemonIds(900, 901, 100000, 200000),
            CrunDriver(String("/opt/crun")),
            String("amd64"),
            String("/opt/init"),
            leases_in^,
        )

    def spec(self, run_id: String) raises -> RunSpec:
        """A start of the run `run_id`: the image of the node, the argument
        `--go`, 1500 millicores and 1 GiB, and the labels a job start gives."""
        var labels = TextMap()
        _ = labels.insert(String(LABEL_RUN), run_id.copy())
        _ = labels.insert(String(LABEL_LEASE), "lease-" + run_id)
        _ = labels.insert(String(LABEL_WALL_MS), String("60000"))
        _ = labels.insert(String(LABEL_DISK_BYTES), String("2048"))
        var args = List[String]()
        args.append("--go")
        return RunSpec(
            run_id.copy(),
            self.image(),
            args^,
            1500,
            1073741824,
            None,
            List[UInt32](),
            List[ResolvedMount](),
            self.runs + "/" + run_id,
            0,
            Isolation.Contained,
            labels^,
        )

    def runtime(
        self, world: CrunWorld, beside: Bool = False
    ) raises CrunOpenError -> TestRuntime:
        """Opens a runtime on this node over the stand-ins of `world`."""
        return self.open_on(self.settings(beside), world)

    def open_on(
        self, var settings: CrunSettings, world: CrunWorld
    ) raises CrunOpenError -> TestRuntime:
        """Opens a runtime with `settings` over the stand-ins of `world`."""
        var processes = FakeProcesses()
        processes.supervisor = world.supervisor()
        return self.open_with(settings^, world, processes^)

    def open_with(
        self, var settings: CrunSettings, world: CrunWorld, var processes: FakeProcesses
    ) raises CrunOpenError -> TestRuntime:
        """Opens a runtime with `settings` and the supervisors `processes`
        over the other stand-ins of `world`."""
        var containers = TestContainers(
            settings.driver.copy(), world_crun(world), world.clock(), world_sleeper(world)
        )
        return TestRuntime.open(
            settings^,
            world_crun(world),
            world_chown(world),
            world_sleeper(world),
            world.clock(),
            processes^,
            containers^,
            world_wall(world),
        )

    def finish(self):
        """Removes the node; what cannot be removed is left."""
        _remove_all(self.root)


def world_crun(world: CrunWorld) -> FakeCrun:
    """The `crun` of `world`."""
    return FakeCrun(world.copy())


def world_chown(world: CrunWorld) -> FakeChown:
    """The hand-over of `world`."""
    return FakeChown(world.copy())


def world_sleeper(world: CrunWorld) -> FakeSleeper:
    """The sleeper of `world`."""
    return FakeSleeper(world.copy())


def world_wall(world: CrunWorld) -> FakeWall:
    """The wall clock of `world`."""
    return FakeWall(world.copy())


def _remove_all(path: String):
    """Removes `path` and everything under it, links not followed."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_all(path + "/" + names[i])
        rmdir(path)
    except:
        pass
