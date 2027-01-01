# =============================================================================
# runtime.mojo: a `Runtime` of js_agent_core over the `docker` or `podman`
# command line.
#
# The port of crates/js-agent/src/cli_runtime/{mod,runtime_impl,stop_all}.rs
# and `read_logs` of logs.rs. `CliRuntime` starts the program of
# `--container-bin` through a `CommandRunner` (so a test feeds recorded
# answers), by its absolute path: no `PATH` lookup, no shell, every value one
# argv entry, with an environment of its own (the pinned `PATH`, and
# `DOCKER_HOST` and `CONTAINER_HOST` when `--container-host` is given).
#
# A start makes these calls: `create` (the name, the labels, the limits, the
# hardening, `--`, the image and the command line), `inspect` of the mounts
# (read back and compared with the resolved ones; Docker also `volume
# inspect` of the scratch volume), `start`, and `inspect` of the process the
# engine reports, which must be in the agent's `/proc` and be the
# container's. A failure after the engine may have made the container removes
# it again. A `create` whose outcome is not known is cleaned up by name, both
# labels and the id found. A call that fails is read as "the container is
# gone" only when `ps` no longer lists it.
#
# Every job runs in a user namespace mapped onto the subordinate range of
# `--container-subuid` (Podman is given the map in every `create`, Docker's
# daemon must remap onto the range, which `open` and every `create` check),
# and the range is claimed host-wide for as long as the runtime lives.
#
# Differences from Rust: the clock is a `Clock` whose readings are Unix
# nanoseconds (the label `jobscheduler.dev/created-ms` is its milliseconds),
# the machine's `/proc` and `chown` are a `HostView`, a start that failed
# blind sets `blind()` where Rust marks the `RuntimeError`, the warning about
# a Docker without swap accounting is `warnings()`, and when `ps` fails after
# a failed `inspect`, `stop` or `rm` the failure of `ps` is the error, as in
# Rust's `gone_or`. Not ported: the job's environment and run files, the
# native body, the crun runtime, `system_runner`, and non-UTF-8 paths.
# =============================================================================

from clock import Clock
from hostkeeper_hook.runner import CommandRunner
from js_types import CpuCeiling

from js_agent_core.runtime import Found, LABEL_RUN, Refusal, RunHandle, RunSpec, Runtime, RuntimeError, Status
from js_agent_host.seams import FileReader
from js_agent_host.text import parse_u64, rust_lines, rust_trim
from js_wire import Isolation, JobUsage, LogTail
from js_wire.limits import MAX_LOG_STREAM_LEN

from .engine import CliError, CliErrorKind, Engine
from .engine_args import (
    SCRATCH_TARGET,
    Bind,
    binds_of,
    check_submounts,
    hardening_args,
    label_args,
    limits_to_args,
    scratch_volume_options,
    user_args,
)
from .host import HostView
from .logs import LOGS_LIMIT_MS, tail_of
from .mounts import canonical_options, names_userns, read_labels, read_mounts
from .names import check_id, container_name, is_id
from .parse import major_of, parse_pid, parse_status, remap_of, unified_path, created_id
from .seccomp import install_profile
from .settings import CGROUP_ROOT, Settings
from .subid import Mapping, RangeClaim

comptime LABEL_AGENT: StaticString = "jobscheduler.dev/agent"
"""The label that names the agent whose container this is."""
comptime LABEL_CREATED_MS: StaticString = "jobscheduler.dev/created-ms"
"""The label that holds the wall-clock milliseconds the container was made."""

comptime _ENGINE_PATH: StaticString = "/usr/sbin:/usr/bin:/sbin:/bin"
comptime _RECURSIVE_RO_DOCKER: UInt32 = 25
comptime _PID_FORMAT: StaticString = "{{.State.Pid}} {{.State.Status}}"
comptime _NO_SWAP_LIMIT: StaticString = (
    "the engine reports no swap limit support: --memory-swap is ignored, so a job can use swap beyond its memory"
    " limit"
)

comptime _SEEN = 0
comptime _ENDED = 1
comptime _GONE = 2
comptime _MISSING = 3


@fieldwise_init
struct _Look(Copyable, Movable):
    """What one look at a started container showed: its process is seen, it
    is over, the engine no longer has it, or it runs and `pid` is not in the
    agent's `/proc` or not the container's."""

    var kind: Int
    var pid: UInt32


def _engine_env(settings: Settings) -> List[String]:
    """The environment the engine is started with: the pinned `PATH`, and the
    engine host under both names the two engines read when one is given."""
    var env = List[String]()
    env.append("PATH=" + String(_ENGINE_PATH))
    var host = settings.host()
    if host:
        env.append("DOCKER_HOST=" + host.value())
        env.append("CONTAINER_HOST=" + host.value())
    return env^


def _same_binds(seen: List[Bind], asked: List[Bind]) -> Bool:
    """Whether the two lists hold the same binds, in any order."""
    if len(seen) != len(asked):
        return False
    var used = List[Bool]()
    for _ in range(len(asked)):
        used.append(False)
    for bind in seen:
        var found = False
        for i in range(len(asked)):
            if not used[i] and asked[i] == bind:
                used[i] = True
                found = True
                break
        if not found:
            return False
    return True


struct CliRuntime[R: CommandRunner, H: HostView, C: Clock](Runtime, Movable):
    """The container runtime of the lifecycle, over the `docker` or `podman`
    command line."""

    var clock: Self.C
    """The wall clock the containers are stamped with and aged by."""
    var _settings: Settings
    var _engine: Engine
    var _recursive_ro: Bool
    var _host_mounts: Bool
    var _host_id: String
    var _gpus: Bool
    var _runner: Self.R
    var _host: Self.H
    var _profile_dir: Optional[String]
    var _logs_limit_ms: Int
    var _warnings: List[String]
    var _mapping: Optional[Mapping]
    var _user: String
    var _claim: Optional[RangeClaim]
    var _blind: Bool

    def __init__(
        out self,
        var settings: Settings,
        engine: Engine,
        recursive_ro: Bool,
        is_mac: Bool,
        var host_id: String,
        var clock: Self.C,
        var runner: Self.R,
        var host: Self.H,
    ):
        self.clock = clock^
        self._settings = settings^
        self._engine = engine
        self._recursive_ro = recursive_ro
        self._host_mounts = not is_mac
        self._host_id = host_id^
        self._gpus = not is_mac
        self._runner = runner^
        self._host = host^
        self._profile_dir = None
        self._logs_limit_ms = LOGS_LIMIT_MS
        self._warnings = List[String]()
        self._mapping = None
        self._user = String()
        self._claim = None
        self._blind = False

    @staticmethod
    def open[
        F: FileReader
    ](
        var settings: Settings,
        var host_id: String,
        os: String,
        var clock: Self.C,
        var runner: Self.R,
        var host: Self.H,
        files: F,
        claims: String,
    ) raises CliError -> Self:
        """Finds out which engine `settings.bin()` is (by `--version`) and
        returns the runtime. `host_id` is the id the agent registered under,
        `os` the operating system (`macos` has no GPUs and no host mounts to
        check), `clock` a clock of Unix nanoseconds. Settings that map the
        jobs onto a subordinate range read it with `files` and claim it in
        `claims`; with Docker the daemon must remap onto that very range.
        Raises `CliError` when the program cannot be run or is neither Docker
        nor Podman, the jobs are mapped and the agent is not root, the range
        is not acceptable or is claimed, or Docker's daemon does not remap
        onto it."""
        var printed: String
        try:
            printed = runner.run_in(settings.bin(), ["--version"], _engine_env(settings))
        except e:
            raise CliError.call("--version", e.message)
        var found = Engine.of_version(printed)
        if not found:
            raise CliError.not_an_engine()
        var engine = found.value()
        var recursive = False
        var major = major_of(printed)
        if engine == Engine.DOCKER and major:
            recursive = major.value() >= _RECURSIVE_RO_DOCKER
        var rt = Self(settings^, engine, recursive, os == "macos", host_id^, clock^, runner^, host^)
        rt._swap_warning()
        var user = rt._settings.subuid()
        if user:
            rt._user = user.value().copy()
            if not rt._settings.chown_scratch():
                raise CliError.agent_not_root()
            var mapping: Mapping
            try:
                if engine == Engine.DOCKER:
                    mapping = Mapping.read_exact(rt._user, files)
                else:
                    mapping = Mapping.read(rt._user, files)
            except e:
                raise CliError(CliErrorKind.SUBID, e.message.copy())
            if engine == Engine.DOCKER:
                rt._require_userns(rt._user.copy(), mapping)
            try:
                rt._claim = Optional[RangeClaim](RangeClaim.take(claims, mapping))
            except e:
                raise CliError(CliErrorKind.SUBID, e.message.copy())
            rt._settings.resolve(mapping)
            rt._mapping = Optional[Mapping](mapping)
        return rt^

    def with_profile_dir(var self, dir: String) -> Self:
        """The same runtime keeping the seccomp profile in `dir` instead of
        the scratch root (the directory above each run's scratch directory)."""
        self._profile_dir = Optional[String](dir.copy())
        return self^

    def with_logs_limit_ms(var self, limit_ms: Int) -> Self:
        """The same runtime giving the `logs` call `limit_ms` instead of
        `LOGS_LIMIT_MS`."""
        self._logs_limit_ms = limit_ms
        return self^

    def profile_dir(self) -> Optional[String]:
        """Where the seccomp profile is kept when it is not the scratch
        root."""
        return self._profile_dir.copy()

    def engine(self) -> Engine:
        """The engine found."""
        return self._engine

    def warnings(self) -> List[String]:
        """What the operator should know about the engine, found when the
        runtime was opened."""
        return self._warnings.copy()

    def blind(self) -> Bool:
        """Whether a start failed because the agent does not see the host its
        jobs run on: the lifecycle taints the host as unchecked."""
        return self._blind

    # ---- the calls ----------------------------------------------------------

    def _call(mut self, call: String, args: List[String]) raises CliError -> String:
        try:
            return self._runner.run_in(self._settings.bin(), args, _engine_env(self._settings))
        except e:
            raise CliError.call(call, e.message)

    def _swap_warning(mut self):
        """Asks Docker (one `info`) whether it limits swap, and keeps a
        warning when it says it does not. An answer that is not one is no
        warning."""
        if self._engine != Engine.DOCKER:
            return
        try:
            var printed = self._call("info", ["info", "--format", "{{.SwapLimit}}"])
            if rust_trim(printed) == "false":
                self._warnings.append(String(_NO_SWAP_LIMIT))
        except:
            pass

    def _require_userns(mut self, user: String, mapping: Mapping) raises CliError:
        """Requires that Docker's daemon runs with `userns-remap` and that its
        remap range is `mapping`. The engine tells both in one call: its
        security options name `userns` when the daemon remaps, and its data
        root is then `<root>/<uid>.<gid>`, the first ids of the range."""
        var printed = rust_trim(self._call("info", ["info", "--format", "{{json .SecurityOptions}} {{.DockerRootDir}}"]))
        var at = printed.find(" ").or_else(-1)
        if at < 0:
            raise CliError.unreadable("info")
        var remaps = names_userns(String(printed[byte=0:at]))
        if not remaps:
            raise CliError.unreadable("info")
        if not remaps.value():
            raise CliError.no_userns(user)
        var root = String(printed[byte = at + 1 :])
        var want_uid = mapping.uid().start()
        var want_gid = mapping.gid().start()
        var found = remap_of(root)
        if found and found.value().uid == want_uid and found.value().gid == want_gid:
            return
        raise CliError.remap_differs(user, String(want_uid) + "." + String(want_gid), root)

    def _still_remapped(mut self) raises CliError:
        """For Docker, asks the daemon again whether it still remaps onto the
        range, before a container is created: a daemon restarted with another
        `userns-remap` would run the job outside the range the scratch
        directory was given to and the checks watch."""
        if self._engine == Engine.DOCKER and self._mapping:
            self._require_userns(self._user.copy(), self._mapping.value().copy())

    # ---- a start ------------------------------------------------------------

    def _profile_file(self, spec: RunSpec) raises CliError -> String:
        """The path of the pinned seccomp profile, written first: in the
        directory above the run's scratch directory (the scratch root,
        private to the agent) unless the runtime was given one."""
        var dir: String
        if self._profile_dir:
            dir = self._profile_dir.value().copy()
        else:
            var at = spec.scratch.rfind("/").or_else(-1)
            if at < 0 or spec.scratch == "/":
                raise CliError.scratch("seccomp profile: the scratch directory has no parent")
            dir = String(spec.scratch[byte=0:at])
        try:
            return install_profile(dir)
        except e:
            raise CliError.scratch("seccomp profile: " + e.message)

    def _create_args(mut self, spec: RunSpec, name: String, created_ms: UInt64) raises CliError -> List[String]:
        """The argv of `create` for `spec`, named `name` and made at
        `created_ms`."""
        var labels = spec.labels.copy()
        _ = labels.insert(String(LABEL_AGENT), self._host_id.copy())
        _ = labels.insert(String(LABEL_CREATED_MS), String(created_ms))
        var args = List[String]()
        args.append("create")
        args.append("--name")
        args.append(name.copy())
        try:
            args.extend(label_args(labels))
            if not self._recursive_ro and self._host_mounts:
                check_submounts(spec, self._host.read_proc("/proc/self/mountinfo"))
            args.extend(limits_to_args(self._engine, spec, self._recursive_ro, Optional[CpuCeiling]()))
        except e:
            raise CliError(CliErrorKind.ARGS, e.message.copy())
        args.extend(hardening_args(self._settings, self._engine, self._profile_file(spec)))
        args.extend(user_args(self._settings, spec.slot))
        if self._mapping and self._engine == Engine.PODMAN:
            args.extend(self._mapping.value().podman_args())
        args.append("--")
        args.append(spec.image.copy())
        args.extend(spec.args.copy())
        return args^

    def _hand_over_scratch(self, spec: RunSpec) raises CliError:
        """Gives the run's scratch directory to the container's user, when the
        agent is root: to the host ids the user's ids are mapped onto, when
        the jobs are mapped."""
        if not self._settings.chown_scratch():
            return
        var uid_base = UInt32(0)
        var gid_base = UInt32(0)
        if self._mapping:
            uid_base = self._mapping.value().uid().start()
            gid_base = self._mapping.value().gid().start()
        var slot = self._settings.slot_ids(spec.slot)
        var why = self._host.hand_over(spec.scratch, uid_base + slot.uid, gid_base + slot.gid)
        if why:
            raise CliError.scratch(why.value())

    def _launch(mut self, spec: RunSpec) raises CliError -> RunHandle:
        if spec.isolation != Isolation.Contained:
            raise CliError.not_contained()
        if len(spec.gpu_indices) > 0 and not self._gpus:
            raise CliError.gpu_unsupported()
        var name = container_name(self._host_id, spec.run_id)
        var args = self._create_args(spec, name, self.clock.now_ns() // 1_000_000)
        self._still_remapped()
        self._hand_over_scratch(spec)
        var id: RunHandle
        try:
            id = created_id(self._call("create", args))
        except why:
            raise CliError.abandoned(why, self._delete_named(name, spec.run_id))
        try:
            self._verify_mounts(id, spec)
            _ = self._call("start", ["start", "--", id.id.copy()])
            self._verify_seen(id)
        except why:
            raise CliError.abandoned(why, self._delete_checked(id))
        return id^

    def _delete_checked(mut self, id: RunHandle) -> Optional[CliError]:
        """Removes `id`; why it could not be, when it could not."""
        try:
            self._delete(id)
        except e:
            return Optional[CliError](e.copy())
        return None

    def _verify_seen(mut self, id: RunHandle) raises CliError:
        """Requires that the process the engine reports for the started
        container (`State.Pid`) is in the agent's own `/proc` and is the
        container's. An agent in a container or a pid namespace of its own has
        a `/proc` without the host's processes, and every post-job check would
        read a host that is not the one the job ran on. A container that is
        over has no process to look for and is let through. A job that is
        quick can end and be reaped between the engine's answer and the look,
        so a miss is looked at once more: only a container that still runs
        with its process still missing is blind."""
        var look = self._look(id)
        if look.kind == _SEEN or look.kind == _ENDED:
            return
        if look.kind == _GONE:
            raise CliError.unreadable("inspect")
        var again = self._look(id)
        if again.kind == _MISSING:
            raise CliError.blind(again.pid)

    def _look(mut self, id: RunHandle) raises CliError -> _Look:
        """One `inspect` of the process and state of a started container, and
        what `/proc` shows of that process."""
        var text = self._inspect(id, String(_PID_FORMAT))
        if not text:
            return _Look(_GONE, 0)
        var state = parse_pid(text.value())
        if not state:
            raise CliError.unreadable("inspect")
        if state.value().ended:
            return _Look(_ENDED, 0)
        var pid = state.value().pid
        if pid == 0:
            raise CliError.unreadable("inspect")
        if self._is_its_process(pid, id):
            return _Look(_SEEN, pid)
        return _Look(_MISSING, pid)

    def _is_its_process(self, pid: UInt32, id: RunHandle) -> Bool:
        """Whether `pid` is in the agent's `/proc` and is a process of the
        container `id`: its control group holds the id, or its pid namespace
        is another than the agent's (both links must be readable)."""
        if not self._host.pid_seen(pid):
            return False
        var cgroup = self._host.read_proc("/proc/" + String(pid) + "/cgroup")
        if cgroup and id.id in cgroup.value():
            return True
        var theirs = self._host.read_proc_link("/proc/" + String(pid) + "/ns/pid")
        var own = self._host.read_proc_link("/proc/self/ns/pid")
        return Bool(theirs) and Bool(own) and theirs.value() != own.value()

    def _verify_mounts(mut self, id: RunHandle, spec: RunSpec) raises CliError:
        """Reads the binds of the container back and compares them with what
        `spec` asked for. On Docker the scratch directory is a volume, not a
        bind: it must be the one volume at `SCRATCH_TARGET`, of the local
        driver and writable, and `volume inspect` must print exactly the
        options that bind the directory `nosuid,nodev`."""
        var text = self._inspect(id, "{{json .Mounts}}")
        if not text:
            raise CliError.unreadable("inspect")
        var entries = read_mounts(text.value())
        if not entries:
            raise CliError.unreadable("inspect")
        var seen = List[Bind]()
        var volumes = List[Int]()
        var unprivileged = True
        for i in range(len(entries.value())):
            ref entry = entries.value()[i]
            if entry.is_bind:
                seen.append(Bind(entry.source.copy(), entry.destination.copy(), entry.writable))
                unprivileged = unprivileged and entry.unprivileged
            elif entry.destination == SCRATCH_TARGET:
                volumes.append(i)
        var asked = binds_of(spec)
        if self._engine == Engine.DOCKER:
            _ = asked.pop(0)
        if not _same_binds(seen, asked):
            raise CliError.mounts_differ()
        if self._engine == Engine.PODMAN:
            if not unprivileged:
                raise CliError.mounts_differ()
            return
        if len(volumes) != 1:
            raise CliError.mounts_differ()
        ref volume = entries.value()[volumes[0]]
        if volume.driver != "local" or not volume.writable:
            raise CliError.mounts_differ()
        var options = self._call(
            "volume", ["volume", "inspect", "--format", "{{json .Options}}", "--", volume.name.copy()]
        )
        var written = canonical_options(options)
        if not written:
            raise CliError.unreadable("volume")
        if written.value() != scratch_volume_options(spec.scratch):
            raise CliError.mounts_differ()

    # ---- the calls that find a container gone -------------------------------

    def _exists(mut self, id: RunHandle) raises CliError -> Bool:
        """Whether the runtime still has the container."""
        var printed = self._call("ps", ["ps", "-a", "-q", "--no-trunc", "--filter", "id=" + id.id])
        for line in rust_lines(printed):
            if rust_trim(line) == id.id:
                return True
        return False

    def _named(mut self, name: String, run_id: String) raises CliError -> List[RunHandle]:
        """The ids of the containers that are called exactly `name` and carry
        both this agent's label and the run label of `run_id`. The name filter
        is a regular expression: anchored at both ends, with the dots of the
        name escaped."""
        var args = List[String]()
        for word in ["ps", "-a", "-q", "--no-trunc", "--filter"]:
            args.append(String(word))
        args.append("name=^" + name.replace(".", "\\.") + "$")
        args.append("--filter")
        args.append("label=" + String(LABEL_RUN) + "=" + run_id)
        args.append("--filter")
        args.append("label=" + String(LABEL_AGENT) + "=" + self._host_id)
        var out = List[RunHandle]()
        for line in rust_lines(self._call("ps", args)):
            var id = rust_trim(line)
            if is_id(id):
                out.append(RunHandle(id^))
        return out^

    def _gone_or(mut self, id: RunHandle, failed: CliError) raises CliError:
        """Returns for a failed call whose container is gone anyway, else
        raises the failure. When `ps` fails too its failure is the error."""
        if self._exists(id):
            raise failed.copy()

    def _inspect(mut self, id: RunHandle, format: String) raises CliError -> Optional[String]:
        """The `inspect` of one container with `format`, none when it is
        gone."""
        check_id(id)
        var args = List[String]()
        for word in ["inspect", "--type", "container", "--format"]:
            args.append(String(word))
        args.append(format.copy())
        args.append("--")
        args.append(id.id.copy())
        try:
            return Optional[String](self._call("inspect", args))
        except failed:
            self._gone_or(id, failed)
            return None

    def _status(mut self, id: RunHandle) raises CliError -> Status:
        var text = self._inspect(id, "{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}")
        if not text:
            return Status.gone()
        var status = parse_status(text.value())
        if not status:
            raise CliError.unreadable("inspect")
        return status.value()

    def _halt(mut self, id: RunHandle, grace_ms: UInt64) raises CliError:
        check_id(id)
        var secs = String((grace_ms + 999) // 1000)
        try:
            _ = self._call("stop", ["stop", "--time", secs, "--", id.id.copy()])
        except failed:
            self._gone_or(id, failed)

    def _delete(mut self, id: RunHandle) raises CliError:
        check_id(id)
        try:
            _ = self._call("rm", ["rm", "--force", "--volumes", "--", id.id.copy()])
        except failed:
            self._gone_or(id, failed)

    def _delete_named(mut self, name: String, run_id: String) -> Optional[CliError]:
        """Removes the container called `name`, made by this agent for
        `run_id`, when there is one. The name alone is never enough (an
        operator, or another agent, can have a container of that name): it is
        looked up with its name and both labels and removed by the id found."""
        try:
            for id in self._named(name, run_id):
                self._delete(id)
        except e:
            return Optional[CliError](e.copy())
        return None

    # ---- the listing --------------------------------------------------------

    def _found(mut self, id_text: String) raises CliError -> Optional[Found]:
        var id = RunHandle(id_text.copy())
        var text = self._inspect(id, "{{.State.Status}} {{json .Config.Labels}}")
        if not text:
            return None
        var printed = rust_trim(text.value())
        var at = printed.find(" ").or_else(-1)
        if at < 0:
            raise CliError.unreadable("inspect")
        var labels = read_labels(String(printed[byte = at + 1 :]))
        if not labels:
            raise CliError.unreadable("inspect")
        var state = String(printed[byte=0:at])
        var now_ms = self.clock.now_ns() // 1_000_000
        # A container with no creation time is as old as it can be: its job is over time.
        var running_ms = UInt64.MAX
        var made = labels.value().get(String(LABEL_CREATED_MS))
        if made:
            var stamp = parse_u64(made.value())
            if stamp:
                running_ms = now_ms - stamp.value() if now_ms > stamp.value() else UInt64(0)
        return Optional[Found](
            Found(id^, labels.value().copy(), running_ms, state == "created" or state == "configured")
        )

    def _listed(mut self) raises CliError -> List[String]:
        """The ids `ps` prints for the containers that carry the run label and
        this agent's."""
        var args = List[String]()
        for word in ["ps", "-a", "-q", "--no-trunc", "--filter"]:
            args.append(String(word))
        args.append("label=" + String(LABEL_RUN))
        args.append("--filter")
        args.append("label=" + String(LABEL_AGENT) + "=" + self._host_id)
        var out = List[String]()
        for line in rust_lines(self._call("ps", args)):
            var id = rust_trim(line)
            if id != "":
                out.append(id^)
        return out^

    def list_ids(mut self) raises RuntimeError -> List[RunHandle]:
        """The ids of the containers that carry the run label and this
        agent's."""
        var out = List[RunHandle]()
        try:
            for id in self._listed():
                out.append(RunHandle(id.copy()))
        except e:
            raise e.as_runtime_error()
        return out^

    # ---- the Runtime --------------------------------------------------------

    def create_and_start(mut self, spec: RunSpec) raises RuntimeError -> RunHandle:
        """Creates and starts the run's container; a start that fails because
        the agent does not see its jobs' host sets `blind()`."""
        try:
            return self._launch(spec)
        except e:
            if e.is_blind():
                self._blind = True
            raise e.as_runtime_error()

    def poll(mut self, id: RunHandle) raises RuntimeError -> Status:
        """Whether the container runs, exited, or is gone."""
        try:
            return self._status(id)
        except e:
            raise e.as_runtime_error()

    def stop(mut self, id: RunHandle, grace_ms: UInt64) raises RuntimeError:
        """Stops the container with `grace_ms` rounded up to whole seconds.
        A container that is gone is not an error."""
        try:
            self._halt(id, grace_ms)
        except e:
            raise e.as_runtime_error()

    def stop_all(mut self, ids: List[RunHandle], grace_ms: UInt64) -> List[Optional[RuntimeError]]:
        """Stops every container of `ids` with one `stop` call, so they share
        the one grace, and answers for each id, in order. An id that is not a
        container id is refused and left out of the call. When the call fails
        (a container of the list is gone, or the engine refused), each other
        container is then stopped alone with no grace, the grace having been
        spent on the call: one already stopped or gone is no failure, one that
        cannot be stopped is."""
        var answers = List[Optional[RuntimeError]]()
        var args = List[String]()
        args.append("stop")
        args.append("--time")
        args.append(String((grace_ms + 999) // 1000))
        args.append("--")
        for id in ids:
            try:
                check_id(id)
                answers.append(None)
                args.append(id.id.copy())
            except e:
                answers.append(Optional[RuntimeError](e.as_runtime_error()))
        if len(args) == 4:
            return answers^
        try:
            _ = self._call("stop", args)
        except:
            for i in range(len(ids)):
                if not answers[i]:
                    try:
                        self._halt(ids[i], 0)
                    except e:
                        answers[i] = Optional[RuntimeError](e.as_runtime_error())
        return answers^

    def remove(mut self, id: RunHandle) raises RuntimeError:
        """Removes the container, with its volumes. A container that is gone
        is not an error."""
        try:
            self._delete(id)
        except e:
            raise e.as_runtime_error()

    def list_labelled(mut self) raises RuntimeError -> List[Found]:
        """Every container that carries the run label and this agent's, with
        its labels and age; a container that cannot be inspected because it
        is gone is left out."""
        var out = List[Found]()
        try:
            for id in self._listed():
                var found = self._found(id)
                if found:
                    out.append(found.value().copy())
        except e:
            raise e.as_runtime_error()
        return out^

    def usage(mut self, id: RunHandle) -> Optional[JobUsage]:
        """What the container's job used: nothing, the engine reports none."""
        return None

    def log_tail(mut self, id: RunHandle) raises RuntimeError -> Optional[LogTail]:
        """The tail of the log of the container `id`, which has exited and is
        not removed yet: one `logs` call, both streams kept apart."""
        try:
            check_id(id)
            return Optional[LogTail](self._read_logs(id))
        except e:
            raise e.as_runtime_error()

    def _read_logs(mut self, id: RunHandle) raises CliError -> LogTail:
        try:
            var streams = self._runner.run_streams(
                self._settings.bin(),
                ["logs", "--", id.id.copy()],
                _engine_env(self._settings),
                MAX_LOG_STREAM_LEN,
                self._logs_limit_ms,
            )
            return tail_of(streams)
        except e:
            raise CliError.call("logs", e.message)

    def supports_gpus(self) -> Bool:
        """Whether a container on this host can use a GPU: not on macOS, where
        the engine runs in a virtual machine."""
        return self._gpus

    def check_vm(self, image: String) -> Optional[Refusal]:
        """A VM start is refused: this agent runs no VMs."""
        return Optional[Refusal](Refusal("vm-unavailable", "this agent runs no VMs"))

    def cgroup(mut self, id: RunHandle) -> Optional[String]:
        """The control group directory of the started container `id`, below
        the cgroup root: the unified (`0::`) line of its process's
        `/proc/<pid>/cgroup`. None without `--actions-cgroup`, when the
        container is over, when its process or control group cannot be read,
        and when the control group is not strictly below `--actions-cgroup`
        (the engine ignored the parent, so the node's counter would not hold
        the lease)."""
        var actions = self._settings.actions_cgroup()
        if not actions:
            return None
        var text: Optional[String]
        try:
            text = self._inspect(id, String(_PID_FORMAT))
        except:
            return None
        if not text:
            return None
        var state = parse_pid(text.value())
        if not state or state.value().pid == 0 or state.value().ended:
            return None
        var table = self._host.read_proc("/proc/" + String(state.value().pid) + "/cgroup")
        if not table:
            return None
        var path = unified_path(table.value())
        if not path:
            return None
        var above = String(actions.value()[byte = CGROUP_ROOT.byte_length() + 1 :])
        if path.value().startswith(above + "/"):
            return path
        return None
