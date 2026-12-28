# =============================================================================
# fake.mojo: an engine in memory, a machine in memory, and the helpers that
# open a runtime over them, for the tests of this package.
#
# The port of crates/js-agent/tests/agent/cli_runtime/{scripted,mod}.rs.
# `Scripted` is a `CommandRunner` that answers like the `docker` command line:
# it keeps containers, reads the arguments of `create`, `start`, `inspect`,
# `ps`, `stop`, `rm`, `volume` and `info` the way the real program does, and
# fails with an exit status where the real one would. It records every call
# with whether it was given an environment. No process starts. Copies of a
# `Scripted` share one world, so a test keeps one copy and the runtime
# another. `FakeHost` is a machine whose `/proc` the test writes.
#
# Differences from Rust: `calls_of(sub)` lists the calls that name `sub` as
# an argument (so a `volume inspect` is a call of `inspect` too), the
# tampering of the read-back is a set of named switches, `pid_looks` takes
# plain strings, and `start` leaves the container looking as if it was made
# at `MADE_AT_MS` and the runtime's clock `THIRTY_SECONDS_ON_MS`. The state of
# the engine is in world.mojo.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort
from std.os.path import realpath
from std.tempfile import mkdtemp

from clock import ManualClock
from hostkeeper_hook.runner import CommandRunner, RunFailed, Streams
from libc.at_calls import at_cwd, fchmodat

from js_agent_core.runtime import LABEL_LEASE, LABEL_RUN, ResolvedMount, RunHandle, RunSpec
from js_agent_host.fake import FakeFiles
from js_types import TextMap
from js_wire import Isolation

from .engine import CliError
from .host import HostView
from .runtime import CliRuntime, LABEL_AGENT, LABEL_CREATED_MS
from .settings import Settings, UidGid
from .world import WORLD_PID, StreamCall, _World, has_word
from .subid import CLAIM_DIR

comptime HOST: StaticString = "h-0123456789abcdef"
"""The host id the runtimes of these tests register under."""
comptime NAME_R1: StaticString = "js-368fcd37c22ac926-r1"
"""The name the agent `HOST` gives the container of run `r1`."""
comptime DOCKER_VERSION: StaticString = "Docker version 27.3.1, build ce12230\n"
"""The version line of Docker."""
comptime PODMAN_VERSION: StaticString = "podman version 5.2.1"
"""The version line of Podman."""
comptime DOCKER_SCRATCH: StaticString = (
    'type=volume,dst=/scratch,volume-driver=local,volume-nocopy,volume-opt=type=none,'
    'volume-opt=device=/work/scratch/r1,"volume-opt=o=bind,nosuid,nodev"'
)
"""The `--mount` value of the scratch directory `/work/scratch/r1` on Docker:
a volume of the local driver that binds the directory `nosuid,nodev`, with no
copy of the image's `/scratch` into it. The option list holds commas, so that
field is quoted."""
comptime MADE_AT_MS: Int = 1_000_000
"""The wall clock of a runtime that made its containers."""
comptime THIRTY_SECONDS_ON_MS: Int = 1_030_000
"""The wall clock of a runtime opened 30 seconds later."""
comptime ENGINE_PID: UInt32 = WORLD_PID
"""The process id the scripted engine gives a running container."""
comptime PINNED_PATH: StaticString = "/usr/sbin:/usr/bin:/sbin:/bin"
"""The `PATH` the engine is started with."""

comptime _OTHER_AGENT: StaticString = "h-other"
comptime _FIRST_ID: StaticString = "0000000000000000000000000000000000000000000000000000000000000001"


struct Scripted(CommandRunner, Copyable, Movable):
    """The engine in memory: a runner that answers like the `docker` command
    line. Copies share one world."""

    var _w: ArcPointer[_World]

    def __init__(out self, var version: String):
        self._w = ArcPointer[_World](_World(version^))

    @staticmethod
    def new(version: String) -> Self:
        """A world with no container whose `--version` prints `version`."""
        return Self(version.copy())

    # ---- the test's side: how the engine answers ----------------------------

    def fail(self, sub: String, times: Int):
        """Makes the next `times` calls of the subcommand `sub` exit with
        status 1."""
        ref w = self._w[]
        w.failing[sub.copy()] = times

    def say(self, sub: String, text: String):
        """Makes every call of `sub` print `text` and do nothing else."""
        ref w = self._w[]
        w.says[sub.copy()] = text.copy()

    def say_once(self, sub: String, text: String):
        """Makes the next call of `sub` print `text` and do nothing else."""
        ref w = self._w[]
        w.says_once[sub.copy()] = text.copy()

    def preface(self, sub: String, text: String):
        """Makes every `sub` print `text` before what it prints (the progress
        of a pull)."""
        ref w = self._w[]
        w.prefaces[sub.copy()] = text.copy()

    def ambiguous_create_fails(self):
        """Makes the next `create` make its container and then exit with
        status 1, as a call that was killed after the daemon had made the
        container."""
        ref w = self._w[]
        w.ambiguous = True

    def pid_says(self, text: String):
        """Makes every look at a container's process (`inspect` of
        `State.Pid`) print `text`."""
        ref w = self._w[]
        w.pid_says = Optional[String](text.copy())

    def pid_looks(self, answers: List[String]):
        """Makes the next looks at a container's process print `answers` in
        order; later looks are answered as usual."""
        ref w = self._w[]
        w.pid_queue = answers.copy()
        w.pid_next = 0

    def fail_pid(self):
        """Makes the next look at a container's process exit with status 1;
        the other `inspect` calls are not touched."""
        ref w = self._w[]
        w.pid_fails = 1

    def say_streams(self, stdout_text: String, err: String, dropped: Bool):
        """Makes every read of the streams of a call (`logs`) give `stdout_text` and
        `err`, and say whether older bytes were dropped."""
        ref w = self._w[]
        w.streams_out = Optional[String](stdout_text.copy())
        w.streams_err = err.copy()
        w.streams_dropped = dropped

    def tamper_bind_source(self):
        """Makes every `create` report its first bind with another source."""
        ref w = self._w[]
        w.bind_source = True

    def tamper_bind_writable(self):
        """Makes every `create` report its first bind writable."""
        ref w = self._w[]
        w.bind_writable = True

    def tamper_bind_target(self):
        """Makes every `create` report its first bind at another
        destination."""
        ref w = self._w[]
        w.bind_target = True

    def tamper_extra_bind(self):
        """Makes every `create` report one bind more."""
        ref w = self._w[]
        w.extra_bind = True

    def tamper_drop_last_bind(self):
        """Makes every `create` report one bind less."""
        ref w = self._w[]
        w.drop_last = True

    def tamper_reverse_binds(self):
        """Makes every `create` report its binds in the reverse order."""
        ref w = self._w[]
        w.reverse = True

    def tamper_options_remove(self):
        """Makes every `create` report its first bind without `nosuid`, and
        its volume bound without it."""
        ref w = self._w[]
        w.options_remove = True

    def tamper_options_extend(self):
        """Makes every `create` report an option more: on its first bind, and
        on its volume."""
        ref w = self._w[]
        w.options_extend = True

    def tamper_volume_option(self):
        """Makes every `create` make its volume bind another directory."""
        ref w = self._w[]
        w.volume_option = True

    def tamper_volume_driver(self):
        """Makes every `create` make its volume of another driver."""
        ref w = self._w[]
        w.volume_driver = True

    def tamper_volume_read_only(self):
        """Makes every `create` make its volume read-only."""
        ref w = self._w[]
        w.volume_read_only = True

    def tamper_volume_destination(self):
        """Makes every `create` put its volume at another destination."""
        ref w = self._w[]
        w.volume_destination = True

    # ---- the test's side: what the engine holds -----------------------------

    def volumes(self) -> List[String]:
        """The names of the volumes that exist."""
        ref w = self._w[]
        var out = List[String]()
        for v in w.volumes:
            out.append(v.name.copy())
        return out^

    def calls(self) -> List[List[String]]:
        """Every call, as the argv after the program, in order."""
        ref w = self._w[]
        return w.calls.copy()

    def calls_of(self, sub: String) -> List[List[String]]:
        """The calls that name `sub` as an argument."""
        ref w = self._w[]
        var out = List[List[String]]()
        for call in w.calls:
            if has_word(call, sub):
                out.append(call.copy())
        return out^

    def calls_without_env(self) -> List[List[String]]:
        """The calls that were made with the caller's own environment."""
        ref w = self._w[]
        var out = List[List[String]]()
        for i in range(len(w.calls)):
            if not w.has_env[i]:
                out.append(w.calls[i].copy())
        return out^

    def streams_calls(self) -> List[StreamCall]:
        """Every call that read the streams, with what it asked."""
        ref w = self._w[]
        return w.streams_calls.copy()

    def ids(self) -> List[String]:
        """The ids of the containers that exist."""
        ref w = self._w[]
        var out = List[String]()
        for c in w.containers:
            out.append(c.id.copy())
        return out^

    def names(self) -> List[String]:
        """The names of the containers that exist."""
        ref w = self._w[]
        var out = List[String]()
        for c in w.containers:
            out.append(c.name.copy())
        return out^

    def id_of(self, run_id: String) -> String:
        """The id of the container whose run label is `run_id`, or an empty
        text."""
        ref w = self._w[]
        for c in w.containers:
            var held = c.labels.get(String(LABEL_RUN))
            if held and held.value() == run_id:
                return c.id.copy()
        return String()

    def create_of(self, id: String) -> List[String]:
        """The `create` argv that made the container `id`."""
        ref w = self._w[]
        return w.containers[w.resolve(id)].create.copy()

    def failed_text(self) -> String:
        """What the last failed call said: `<program>: exit status: 1`."""
        ref w = self._w[]
        return w.last_failed.copy()

    def exit(self, id: String, code: Int):
        """The container `id` exits with `code`."""
        ref w = self._w[]
        var at = w.resolve(id)
        w.containers[at].has_exit = True
        w.containers[at].code = code
        w.containers[at].oom = False

    def exit_oom(self, id: String):
        """The container `id` is killed by the memory controller."""
        self.exit(id, 137)
        ref w = self._w[]
        w.containers[w.resolve(id)].oom = True

    def vanish(self, id: String):
        """The container `id` disappears, as if removed from outside."""
        ref w = self._w[]
        _ = w.containers.pop(w.resolve(id))

    def exit_run(self, run_id: String, code: Int) -> Bool:
        """The container of `run_id` exits with `code`; whether there was
        one."""
        var id = self.id_of(run_id)
        if id == "":
            return False
        self.exit(id, code)
        return True

    def vanish_run(self, run_id: String) -> Bool:
        """The container of `run_id` disappears; whether there was one."""
        var id = self.id_of(run_id)
        if id == "":
            return False
        self.vanish(id)
        return True

    def restamp(self, id: String, made_ms: Int):
        """Sets the creation time label of the container `id`."""
        ref w = self._w[]
        _ = w.containers[w.resolve(id)].labels.insert(String(LABEL_CREATED_MS), String(made_ms))

    def _leak(self, run_id: String, agent: String, made: Optional[String], started: Bool) -> Int:
        ref w = self._w[]
        var labels = TextMap()
        _ = labels.insert(String(LABEL_RUN), run_id.copy())
        _ = labels.insert(String(LABEL_AGENT), agent.copy())
        if made:
            _ = labels.insert(String(LABEL_CREATED_MS), made.value().copy())
        return w.add(String(), labels^, started)

    def leak_created(self, run_id: String):
        """Adds this agent's container of `run_id` that was created and never
        started."""
        _ = self._leak(run_id, String(HOST), Optional[String](String(MADE_AT_MS)), False)

    def leak(self, run_id: String, labels_text: String, status: String):
        """Adds this agent's running container of `run_id` that prints
        `labels_text` as its labels and `status` as its state."""
        var at = self._leak(run_id, String(HOST), None, True)
        ref w = self._w[]
        w.containers[at].labels_text = Optional[String](labels_text.copy())
        w.containers[at].status_text = Optional[String](status.copy())

    def leak_with_created(self, run_id: String, created_ms: String):
        """Adds this agent's running container of `run_id` whose creation time
        label is `created_ms`."""
        _ = self._leak(run_id, String(HOST), Optional[String](created_ms.copy()), True)

    def leak_other_agent(self, run_id: String):
        """Adds another agent's running container of `run_id`."""
        _ = self._leak(run_id, String(_OTHER_AGENT), None, True)

    # ---- the runner ---------------------------------------------------------

    def run(mut self, program: String, args: List[String]) raises RunFailed -> String:
        """A call with the caller's own environment."""
        ref w = self._w[]
        return w.exec(program, args, False)

    def run_in(mut self, program: String, args: List[String], env: List[String]) raises RunFailed -> String:
        """A call with exactly `env` as its environment."""
        ref w = self._w[]
        return w.exec(program, args, True)

    def run_streams(
        mut self, program: String, args: List[String], env: List[String], keep: Int, limit_ms: Int
    ) raises RunFailed -> Streams:
        """A call that reads both streams: what the world prints is the
        standard output, unless the test said the streams."""
        ref w = self._w[]
        w.streams_calls.append(StreamCall(keep, limit_ms, env.copy()))
        var printed = w.exec(program, args, True)
        var out = Streams()
        if w.streams_out:
            out.stdout = _bytes(w.streams_out.value())
            out.stderr = _bytes(w.streams_err)
            out.dropped = w.streams_dropped
        else:
            out.stdout = _bytes(printed)
        return out^


struct FakeHost(HostView, Copyable, Movable):
    """The agent's own machine in memory: the processes its `/proc` shows, the
    files it reads and the pid namespaces of its links."""

    var _pids: List[UInt32]
    var _paths: List[String]
    var _texts: List[String]
    var _self_link: String
    var _other_link: String
    var _names_id: Bool

    def __init__(out self):
        """A machine that shows the engine's process only, with no file, and
        the engine's process in another pid namespace than the agent's."""
        self._pids = List[UInt32]()
        self._pids.append(ENGINE_PID)
        self._paths = List[String]()
        self._texts = List[String]()
        self._self_link = "pid:[1]"
        self._other_link = "pid:[2]"
        self._names_id = False

    def with_pids(var self, pids: List[UInt32]) -> Self:
        """This machine whose `/proc` shows exactly the processes `pids`."""
        self._pids = pids.copy()
        return self^

    def with_file(var self, path: String, text: String) -> Self:
        """This machine with the file `path` holding `text`."""
        self._paths.append(path.copy())
        self._texts.append(text.copy())
        return self^

    def with_no_files(var self) -> Self:
        """This machine with no readable file."""
        self._paths = List[String]()
        self._texts = List[String]()
        return self^

    def with_links(var self, own: String, other: String) -> Self:
        """This machine where the agent's pid namespace link reads `own` and
        every other process's reads `other`."""
        self._self_link = own.copy()
        self._other_link = other.copy()
        return self^

    def with_cgroup_naming_id(var self) -> Self:
        """This machine where the control group file of every process names
        the first container a fresh scripted engine makes."""
        self._names_id = True
        return self^

    def pid_seen(self, pid: UInt32) -> Bool:
        """Whether `pid` is one of the processes."""
        for seen in self._pids:
            if seen == pid:
                return True
        return False

    def read_proc(self, path: String) -> Optional[String]:
        """The text of the file `path`, or its control group naming the first
        container."""
        var i = len(self._paths)
        while i > 0:
            i -= 1
            if self._paths[i] == path:
                return Optional[String](self._texts[i].copy())
        if self._names_id and path.endswith("/cgroup"):
            return Optional[String]("0::/system.slice/docker-" + String(_FIRST_ID) + ".scope\n")
        return None

    def read_proc_link(self, path: String) -> Optional[String]:
        """The namespace the link `path` names."""
        if path == "/proc/self/ns/pid":
            return Optional[String](self._self_link.copy())
        return Optional[String](self._other_link.copy())

    def hand_over(self, path: String, uid: UInt32, gid: UInt32) -> Optional[String]:
        """Gives the directory away: always allowed."""
        return None


comptime EngineRuntime = CliRuntime[Scripted, FakeHost, ManualClock]
"""A runtime over the scripted engine and the machine in memory."""


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _tmp_dir() -> String:
    """A new directory of its own."""
    var dir = String()
    try:
        dir = realpath(mkdtemp())
    except e:
        abort(String(e))
    return dir^


def fake_settings() -> Settings:
    """Valid settings over an executable file of a directory of its own, with
    no subordinate range and no agent."""
    var path = _tmp_dir() + "/engine"
    try:
        with open(path, "w") as f:
            f.write("#!/bin/sh\n")
    except e:
        abort(String(e))
    try:
        fchmodat(at_cwd(), path, 0o755)
    except e:
        abort(String(e))
    var made = Settings(path.copy(), UidGid(1000, 1000))
    try:
        made = Settings.new(path, None)
    except e:
        abort(String(e))
    return made^


def docker() -> Scripted:
    """A new world that prints Docker's version."""
    return Scripted.new(String(DOCKER_VERSION))


def _open(
    world: Scripted, os: String, var settings: Settings, var clock: ManualClock, var host: FakeHost, profile: Bool
) raises CliError -> EngineRuntime:
    var rt = EngineRuntime.open(
        settings^, String(HOST), os, clock^, world.copy(), host^, FakeFiles(), String(CLAIM_DIR)
    )
    if profile:
        rt._profile_dir = Optional[String](_tmp_dir())
    return rt^


def _made_at() -> ManualClock:
    return ManualClock(start_ns=UInt64(MADE_AT_MS) * 1_000_000)


def open_with(
    world: Scripted, os: String, var settings: Settings, made_at_ms: Int, var host: FakeHost
) raises CliError -> EngineRuntime:
    """A runtime over `world` on `os` with `settings`, whose clock reads
    `made_at_ms`, over `host`, keeping the seccomp profile in a directory of
    its own."""
    return _open(world, os, settings^, ManualClock(start_ns=UInt64(made_at_ms) * 1_000_000), host^, True)


def open_on(world: Scripted, os: String) raises CliError -> EngineRuntime:
    """A runtime over `world` on `os`."""
    return _open(world, os, fake_settings(), _made_at(), FakeHost(), True)


def open_as_agent(world: Scripted, host_id: String) raises CliError -> EngineRuntime:
    """A runtime over `world` on Linux for the agent registered as `host_id`."""
    var rt = EngineRuntime.open(
        fake_settings(), host_id.copy(), "linux", _made_at(), world.copy(), FakeHost(), FakeFiles(), String(CLAIM_DIR)
    )
    rt._profile_dir = Optional[String](_tmp_dir())
    return rt^


def open_docker(world: Scripted) raises CliError -> EngineRuntime:
    """A runtime over `world` on Linux."""
    return open_on(world, "linux")


def open_set(world: Scripted, var settings: Settings) raises CliError -> EngineRuntime:
    """A runtime over `world` on Linux with `settings`."""
    return _open(world, "linux", settings^, _made_at(), FakeHost(), True)


def open_bare(world: Scripted) raises CliError -> EngineRuntime:
    """A runtime over `world` on Linux that keeps the seccomp profile in the
    directory above each run's scratch directory."""
    return _open(world, "linux", fake_settings(), _made_at(), FakeHost(), False)


def open_clocked(
    world: Scripted, os: String, clock: ManualClock, var host: FakeHost
) raises CliError -> EngineRuntime:
    """A runtime over `world` on `os` whose clock is a copy of `clock`, which
    the test moves."""
    return _open(world, os, fake_settings(), clock.copy(), host^, True)


def spec(run_id: String) -> RunSpec:
    """A contained job of run `run_id`: 1.5 CPUs, 1 GiB, 100 processes, no
    GPU, no mount."""
    var labels = TextMap()
    _ = labels.insert(String(LABEL_RUN), run_id.copy())
    _ = labels.insert(String(LABEL_LEASE), "lease-1")
    _ = labels.insert("team", "ml")
    var args: List[String] = ["--go", "x y"]
    return RunSpec(
        run_id.copy(),
        "registry.example/job:1",
        args^,
        1500,
        UInt64(1) << 30,
        Optional[UInt64](100),
        List[UInt32](),
        List[ResolvedMount](),
        "/work/scratch/" + run_id,
        0,
        Isolation.Contained,
        labels^,
    )


def mount(host: String, target: String, ro: Bool) -> ResolvedMount:
    """A mount of `host` at `target` for a job."""
    return ResolvedMount(host.copy(), target.copy(), ro)


def created(world: Scripted, run_id: String) -> List[String]:
    """The arguments of the `create` that made the container of `run_id`."""
    return world.create_of(world.id_of(run_id))


def create_error(mut rt: EngineRuntime, spec: RunSpec) -> Optional[String]:
    """The text a start of `spec` fails with, none when it starts."""
    try:
        _ = rt.create_and_start(spec)
    except e:
        return Optional[String](e.message.copy())
    return None


def start(mut rt: EngineRuntime, world: Scripted, run_id: String) raises -> RunHandle:
    """Starts `run_id` in `world` and returns its container. The container
    looks as if it was made at `MADE_AT_MS`, and the runtime's clock is then
    `THIRTY_SECONDS_ON_MS`."""
    var id = rt.create_and_start(spec(run_id))
    world.restamp(id.id, MADE_AT_MS)
    var now_ms = rt.clock.now_ns() // 1_000_000
    if now_ms < UInt64(THIRTY_SECONDS_ON_MS):
        rt.clock.advance_ns((UInt64(THIRTY_SECONDS_ON_MS) - now_ms) * 1_000_000)
    return id^


def subs(world: Scripted) -> List[String]:
    """The first word of every call, in order."""
    var out = List[String]()
    for call in world.calls():
        out.append(call[0].copy())
    return out^
