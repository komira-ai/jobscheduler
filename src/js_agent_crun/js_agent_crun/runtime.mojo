# =============================================================================
# runtime.mojo: `CrunRuntime`, the runtime that makes a job's container with
# `crun`, in a lease of its own, and implements js_agent_core's `Runtime`.
#
# The port of `CrunRuntime` (`crates/js-agent/src/crun/mod.rs`: `open_with`,
# `create_and_start`, `poll`, `stop`, `remove`, `list_labelled`, `usage`,
# `log_tail`, `supports_gpus`, `check_vm`), `stage`/`start_staged` and
# `start` (`crun/create.rs`), `remove_now` (`crun/remove.rs`) and
# `remove_leftover`, `recover` and `tear_down` (`crun/adopt.rs`), `swept` and
# `unread_leases`. `open` runs the start-up pass (`adopt.Adopter`): the runs of
# an earlier process of the agent that still stand are held in the book, the
# rest of its leases are removed. The steps of making a lease are in `make`, of
# taking it apart in `lease_teardown` and `adopt_teardown`, of telling its end in
# `run`.
#
# What is left out, and what the runtime does in its place (each is what the
# Rust does when the feature is not configured):
# - images: the image must be in the store already (`make`); nothing is
#   pulled, pinned or evicted (the image step);
# - egress, host ports and the network: a container has its loopback only, and
#   carries the label `jobscheduler.dev/network=none`;
# - logs: `log_tail` answers none, and the supervisor's files and record are
#   the supervisor's (the log step); `usage` answers none (the usage step);
# - GPUs: `supports_gpus` is false and a start that asks for one is refused;
# - host jobs, VMs, the job file system, NUMA and the swap watch;
# - what an adopted run has beyond a run made here: its live logs, its network
#   and the host ports it lost (the log and network steps);
# - the asynchronous creates and removals of the Rust (`begin_create` and
#   its pools): every call here runs on the caller's thread.
#
# Differences from the Rust:
# - Everything that reaches the host is a parameter: the `crun` process
#   (`CrunProcess`), the hand-over of a path (`Chown`), the waits (`Sleeper`),
#   the monotonic clock (`Clock`), the supervisors (`Processes`), the
#   containers `crun` keeps (`LeaseContainers`) and the wall clock
#   (`WallClock`). A test gives stand-ins and the cgroup mount of a scratch
#   directory.
# - A stop waits by counting looks, a `SUPERVISED_POLL_MS` apart, and not by a
#   clock, so a sleeper that does not move time cannot make it wait for ever.
# =============================================================================

from clock import Clock
from js_agent_core.runtime import (
    Found,
    Refusal,
    RunHandle,
    RunSpec,
    Runtime,
    RuntimeError,
    Status,
)
from js_contain import (
    Chown,
    CrunProcess,
    give_root_files,
    helpers_cgroup_name,
    make_helper_cgroup,
    debug_quoted,
)
from js_supervise import Supervised
from js_wire import JobUsage, LogTail
from retry import Sleeper

from std.os import makedirs

from .adopt import Adoption, Adopter, UnreadLease
from .adopt import unread_leases as unread_leases_of
from .hosts import LeaseContainers, Processes
from .lease_dirs import tmp_dir_beside
from .image import config_dir
from .lease_teardown import take_apart, wait_ended
from .ledger import Ledger
from .ledger_types import Entry, ReadKind, Supervisor, SweepReport
from .make import head, make_run, name_of, refuse_unsupported
from .names import container_name
from .run import Run, State, StateKind, concluded
from .seams import WallClock
from .settings import CrunOpenError, CrunSettings


def _basename(path: String) -> String:
    """The last part of `path`, trailing `/` dropped."""
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 0 and bytes[end - 1] == 47:
        end -= 1
    var at = end
    while at > 0 and bytes[at - 1] != 47:
        at -= 1
    return String(path[byte=at:end])


def _run_of(adoption: Adoption) -> Run:
    """The held run of a run the start-up pass took over: its container, labels,
    directories and cgroup as its sidecar records them, and its state: ended,
    as its exit record says, or running under the handle of its supervisor."""
    var run = Run(
        adoption.spec.copy(),
        adoption.entry.labels.copy(),
        adoption.lease.copy(),
        adoption.cgroup.copy(),
        adoption.entry.copy(),
    )
    run.backstop = adoption.backstop
    if adoption.ended:
        run.state = State.ended(adoption.ended.value().exit, adoption.ended.value().host_memory)
    elif adoption.running:
        run.state = State.running(adoption.running.value().copy(), adoption.since_ms)
    return run^


struct CrunRuntime[
    P: CrunProcess,
    C: Chown,
    S: Sleeper,
    K: Clock,
    Pr: Processes,
    Co: LeaseContainers,
    W: WallClock,
](Movable, Runtime):
    """The runtime of the containers of one agent: a book of the containers it
    holds, each with its lease, cgroup and sidecar."""

    var settings: CrunSettings
    var ledger: Ledger
    var proc: Self.P
    var chown: Self.C
    var clock: Self.K
    var wall: Self.W
    var host: Adopter[Self.Pr, Self.Co, Self.S]
    """The layout of the leases and the host the runtime reaches: the
    supervisors, the containers `crun` keeps and the sleeper. The start-up
    pass and every removal go through it."""
    var runs: List[Run]
    """The held containers, by name."""
    var report: SweepReport
    """What the start-up pass did."""

    def __init__(
        out self,
        var settings: CrunSettings,
        var ledger: Ledger,
        var proc: Self.P,
        var chown: Self.C,
        var clock: Self.K,
        var host: Adopter[Self.Pr, Self.Co, Self.S],
        var wall: Self.W,
        var report: SweepReport,
    ):
        self.settings = settings^
        self.ledger = ledger^
        self.proc = proc^
        self.chown = chown^
        self.clock = clock^
        self.host = host^
        self.wall = wall^
        self.runs = List[Run]()
        self.report = report^

    @staticmethod
    def open(
        var settings: CrunSettings,
        var proc: Self.P,
        var chown: Self.C,
        var sleeper: Self.S,
        var clock: Self.K,
        var processes: Self.Pr,
        var containers: Self.Co,
        var wall: Self.W,
    ) raises CrunOpenError -> Self:
        """Opens the runtime: checks that the leases' cgroup is named
        `actions`, gives the job user the cgroup file `crun` moves processes
        with and the helper containers' cgroup, makes the directory of the
        image configs and the ledger, and then runs the start-up pass: the runs
        of an earlier process of this agent that still stand are held, and the
        rest of its leases are removed (`swept` says what was done).

        Raises:
            `CrunOpenError` with the words of the step that failed.
        """
        if _basename(settings.actions) != "actions":
            raise CrunOpenError(
                "the cgroup of the leases must be named `actions`, not " + settings.actions
            )
        try:
            give_root_files(settings.mount, settings.root, settings.ids.uid, settings.ids.gid, chown)
        except e:
            raise CrunOpenError("give " + e.path + " to the job user: " + e.detail)
        var helpers = helpers_cgroup_name(settings.actions)
        try:
            make_helper_cgroup(settings.mount, helpers, settings.ids.uid, settings.ids.gid, chown)
        except e:
            raise CrunOpenError(
                "the cgroup of the helper containers " + e.path + ": " + e.detail
            )
        var configs = config_dir(settings.scratch)
        try:
            makedirs(configs, exist_ok=True)
        except e:
            raise CrunOpenError("the directory of the image configs " + configs + ": " + String(e))
        var ledger: Ledger
        try:
            ledger = Ledger.open(settings.scratch, settings.host_id)
        except e:
            raise CrunOpenError("the directory of the leases' labels " + String(e))
        var host = Adopter[Self.Pr, Self.Co, Self.S](
            settings.layout(), settings.host_id.copy(), processes^, containers^, sleeper^
        )
        var report: SweepReport
        try:
            report = host.recover(ledger)
        except e:
            raise CrunOpenError("the directory of the leases' labels " + String(e))
        var taken = host.adopted.copy()
        host.adopted = List[Adoption]()
        var runtime = Self(settings^, ledger^, proc^, chown^, clock^, host^, wall^, report^)
        for i in range(len(taken)):
            runtime.hold(_run_of(taken[i]))
        return runtime^

    # ---- the book ----------------------------------------------------------

    def _find(self, name: String) -> Int:
        """The place of the container `name` in the book; -1 for none."""
        for i in range(len(self.runs)):
            if self.runs[i].spec.name == name:
                return i
        return -1

    def _insert(mut self, var run: Run):
        """Puts `run` in the book at its place by name."""
        var at = len(self.runs)
        for i in range(len(self.runs)):
            if self.runs[i].spec.name > run.spec.name:
                at = i
                break
        self.runs.insert(at, run^)

    def hold(mut self, var run: Run):
        """Puts a run an earlier agent started, which the adoption took over,
        in the book."""
        self._insert(run^)

    def swept(self) -> SweepReport:
        """What the start-up pass did when the runtime opened: the runs it took
        over, the leases it removed or could not, and the files of the ledger
        it left alone."""
        return self.report.copy()

    def unread_leases(self) -> List[UnreadLease]:
        """The leases of this agent whose sidecar the start-up pass could not
        read, and left alone."""
        return unread_leases_of(self.report.left, self.settings.host_id)

    def held(self) -> Int:
        """How many containers the runtime holds."""
        return len(self.runs)

    def host_memory_kill(self, id: RunHandle) -> Bool:
        """Whether the container ended because the node's own memory ran
        short."""
        var i = self._find(id.id)
        if i < 0:
            return False
        return self.runs[i].state.kind == StateKind.ENDED and self.runs[i].state.host_memory

    def lease_dir(self, run_id: String) -> Optional[String]:
        """The directory the lease of the run `run_id` is made in, when the
        leases are made beside the runs' own directories, which the lifecycle
        makes first; none for a run id that names no lease."""
        if not self.host.layout.leases_beside():
            return None
        try:
            var name = container_name(self.settings.host_id, run_id)
            return Optional[String](self.host.layout.lease_dirs(name).dir)
        except:
            return None

    def tmp_dir(self, run_id: String) -> Optional[String]:
        """The job's temporary directory of the run `run_id`, when the leases
        are beside the runs' own directories; none otherwise."""
        var dir = self.lease_dir(run_id)
        if not dir:
            return None
        try:
            var name = container_name(self.settings.host_id, run_id)
            return Optional[String](tmp_dir_beside(dir.value(), name))
        except:
            return None

    # ---- making ------------------------------------------------------------

    def tear_down(mut self, entry: Entry) -> Optional[String]:
        """Removes the lease of `entry` (its supervisor, container, cgroup and
        directories); the text of the step that failed, or none. The sidecar
        stays."""
        return self.host.tear_down(entry)

    def _discard(mut self, entry: Entry) -> Optional[String]:
        """Removes the lease of `entry` and then its sidecar; the sidecar
        stays when the lease could not be removed."""
        var why = self.tear_down(entry)
        if why:
            return why
        try:
            self.ledger.forget(entry.name)
        except e:
            return Optional[String]("remove the sidecar: " + e.message)
        return None

    def stage(mut self, spec: RunSpec) raises RuntimeError -> String:
        """Makes the lease and container of `spec` and holds it, not started.
        Nothing is left of a start that fails: what was made is removed with
        its sidecar (a sidecar of that name another runtime wrote stays).

        Raises:
            `RuntimeError`: the start is refused or a step of the make failed.
        """
        refuse_unsupported(spec)
        var name = name_of(self.settings.host_id, spec)
        if self._find(name) >= 0:
            raise RuntimeError("a container of run " + spec.run_id + " exists")
        var prepared = head(self.settings, spec, name, self.wall.now_ms())
        var settings = self.settings.copy()
        var ledger = self.ledger.copy()
        var run: Run
        try:
            run = make_run(settings, ledger, spec, prepared, self.chown)
        except e:
            if e.recorded:
                _ = self._discard(prepared.entry)
            raise RuntimeError(e.message.copy())
        self._insert(run^)
        return name

    def start_staged(mut self, id: RunHandle) raises RuntimeError:
        """Starts the container `stage` made: its supervisor is started, and
        the sidecar rewritten (once) in the state `running`.

        Raises:
            `RuntimeError`: `start: the container is gone`, `start: the
            container was started`, `start crun: <why>` (the container stays
            as it was), or `record the running lease: <why>` (it is running;
            its removal ends it).
        """
        var i = self._find(id.id)
        if i < 0:
            raise RuntimeError("start: the container is gone")
        if self.runs[i].state.kind != StateKind.CREATED:
            raise RuntimeError("start: the container was started")
        var now = self.wall.now_ms()
        var dir = self.runs[i].lease.dir.copy()
        var name = self.runs[i].spec.name.copy()
        var started: Supervised
        try:
            started = self.host.processes.start(dir, name)
        except e:
            raise RuntimeError("start crun: " + e.message)
        var backstop = Optional[UInt64]()
        try:
            backstop = Optional[UInt64](self.runs[i].cgroup.parent_ooms())
        except:
            pass  # Not readable: the backstop is then reported as unknown.
        self.runs[i].backstop = backstop
        var supervisor = Supervisor(started.id().pid, started.id().start)
        self.runs[i].entry = self.runs[i].entry.running(now, supervisor)
        var recorded = Optional[String]()
        try:
            self.ledger.rewrite(self.runs[i].entry)
        except e:
            recorded = Optional[String](e.message.copy())
        self.runs[i].state = State.running(started^, now)
        if recorded:
            raise RuntimeError("record the running lease: " + recorded.value())

    def create_and_start(mut self, spec: RunSpec) raises RuntimeError -> RunHandle:
        """Makes and starts the container of `spec`. A start that fails has
        the container removed, so nothing is left behind.

        Raises:
            `RuntimeError`: as `stage` and `start_staged`.
        """
        var name = self.stage(spec)
        var id = RunHandle(name.copy())
        try:
            self.start_staged(id)
        except e:
            try:
                self.remove(id)
            except:
                pass  # The removal's failure is not the start's: the run stays held for a later remove.
            raise e^
        return id^

    # ---- reading -----------------------------------------------------------

    def poll(mut self, id: RunHandle) raises RuntimeError -> Status:
        """Whether the container runs, exited or is gone. Its end is read
        once and kept: a second poll answers the same."""
        var i = self._find(id.id)
        if i < 0:
            return Status.gone()
        var kind = self.runs[i].state.kind
        if kind == StateKind.CREATED:
            return Status.running()
        if kind == StateKind.ENDED:
            return Status.exited(self.runs[i].state.exit)
        var supervised = self.runs[i].state.supervised.value().copy()
        var end = supervised.try_end()
        if not end:
            return Status.running()
        var state = concluded(
            self.runs[i].lease.dir, self.runs[i].cgroup, self.runs[i].backstop, end.value()
        )
        var exit = state.exit
        self.runs[i].state = state^
        return Status.exited(exit)

    def list_labelled(mut self) raises RuntimeError -> List[Found]:
        """Every container held, by name: its labels, how long it has run and
        whether it was made and never started."""
        var now = self.wall.now_ms()
        var out = List[Found]()
        for i in range(len(self.runs)):
            var running_ms = UInt64(0)
            if self.runs[i].state.kind == StateKind.RUNNING and now > self.runs[i].state.since_ms:
                running_ms = now - self.runs[i].state.since_ms
            out.append(
                Found(
                    RunHandle(self.runs[i].spec.name.copy()),
                    self.runs[i].labels.copy(),
                    running_ms,
                    self.runs[i].state.kind == StateKind.CREATED,
                )
            )
        return out^

    def usage(mut self, id: RunHandle) -> Optional[JobUsage]:
        """What the job used: none in this step (the usage step reads it)."""
        return None

    def log_tail(mut self, id: RunHandle) raises RuntimeError -> Optional[LogTail]:
        """The end of what the job printed: none in this step (the log step
        gives it)."""
        return None

    def supports_gpus(self) -> Bool:
        """Whether a container can use a GPU: not on this runtime."""
        return False

    def check_vm(self, image: String) -> Optional[Refusal]:
        """Why a VM start is refused: this agent runs no VMs."""
        return Optional[Refusal](Refusal(String("vm-unavailable"), String("this agent runs no VMs")))

    # ---- ending ------------------------------------------------------------

    def stop(mut self, id: RunHandle, grace_ms: UInt64) raises RuntimeError:
        """Asks the container to stop: `crun kill` with `SIGTERM` (a failure of
        it is not the stop's), then after `grace_ms` the kill of its cgroup. A
        container that is gone, was never started or has ended is not an error;
        one that still runs after the kill is.

        Raises:
            `RuntimeError`: `kill the lease's cgroup: <why>`, or `<name> still
            runs after its kill`.
        """
        var i = self._find(id.id)
        if i < 0 or self.runs[i].state.kind != StateKind.RUNNING:
            return
        var supervised = self.runs[i].state.supervised.value().copy()
        if supervised.try_end():
            return
        var name = self.runs[i].spec.name.copy()
        var dir = self.runs[i].lease.dir.copy()
        var driver = self.settings.driver.copy()
        try:
            driver.kill(dir, name, 15, self.proc, self.clock, self.host.sleeper)
        except:
            pass  # A `crun kill` that failed is what the kill of the cgroup is for.
        if wait_ended(supervised, Int(grace_ms), self.host.sleeper):
            return
        try:
            self.runs[i].cgroup.kill()
        except e:
            raise RuntimeError("kill the lease's cgroup: " + String(e))
        if wait_ended(supervised, self.settings.kill_wait_ms, self.host.sleeper):
            return
        raise RuntimeError(name + " still runs after its kill")

    def _remove_leftover(mut self, name: String) -> Optional[String]:
        """Removes what is left of the lease `name` that the book does not
        hold: the lease and its sidecar when the ledger has one of this agent's
        (or a torn one). The text of what failed, or none."""
        var found = self.ledger.read(name)
        if not found:
            return None
        var read = found.take()
        if read.kind == ReadKind.MINE or read.kind == ReadKind.TORN:
            return self._discard(read.entry.value())
        if read.kind == ReadKind.FOREIGN:
            return Optional[String]("it belongs to agent " + debug_quoted(read.entry.value().agent))
        return Optional[String]("its sidecar is not well formed: " + read.why)

    def remove(mut self, id: RunHandle) raises RuntimeError:
        """Removes the container: a container that runs is ended, and its
        container, cgroup, directories and sidecar are removed. One that is
        gone is not an error; one that fails to be removed stays held, so a
        later remove tries again from the start.

        Raises:
            `RuntimeError`: `<step>: <why>`, or for a container not held
            `remove the leftovers of <id>: <why>`.
        """
        var i = self._find(id.id)
        if i < 0:
            var why = self._remove_leftover(id.id)
            if why:
                raise RuntimeError("remove the leftovers of " + id.id + ": " + why.value())
            return
        var run = self.runs.pop(i)
        var settings = self.settings.copy()
        var ledger = self.ledger.copy()
        try:
            take_apart(
                settings,
                ledger,
                run,
                self.host.processes,
                self.host.containers,
                self.host.sleeper,
            )
        except e:
            self._insert(run^)
            raise e^
