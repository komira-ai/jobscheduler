# =============================================================================
# cgroup.mojo: the cgroup of a lease: made with its weight, ended with
# `cgroup.kill`, read for how the kernel's OOM killer ended it, removed.
#
# The port of the lease part of `crates/js-contain/src/cgroup.rs` (`LeaseCgroup`
# with the `TrackedMemory` policy, `oom_outcome`, `classify`, `remove` with its
# `retry_busy`), of `make_helper_cgroup`, `owned` and `hand_over_no_follow` of
# `crates/js-agent/src/crun/dirs.rs` (the lease's files given to the job user),
# and of the cgroup files the agent's runtime names (`JOB_OWNED_FILES`,
# `ROOT_OWNED_FILES`). A lease is a directory of komira's `cgroup` package
# (`Cgroup`), a leaf below the agent's `actions/` cgroup.
#
# Rule B14: a lease has no memory limit of any kind. `create` writes
# `cgroup.subtree_control` (`+cpu +memory +pids`), `memory.oom.group` (`1`)
# and `cpu.weight`, and nothing else; `hold_cpu` writes `cpu.max` for an
# operator's ceiling. No call of this module writes `memory.max`,
# `memory.high`, `memory.swap.max` or `memory.zswap.max`.
#
# Not ported, by the step's scope: `LeasePolicy::BuildHost` (`memory.max`, a
# limit: B14), `LeasePolicy::Vm` and its `vmm` child, the NUMA `pin`
# (`cpuset.cpus`, `cpuset.mems`), `SwapKill` and `SwapWatch` (nothing in the
# agent calls them), and the daemon's own `delegate` set-up.
#
# Differences from the Rust:
# - Every mount and cgroup path is a parameter (the mount of a test is a
#   scratch directory).
# - Errors are komira's `CgroupError` (`<kind> <path>: <detail>`), not
#   `io::Error`: `write cgroup.kill: <os error>` is `write <dir>/cgroup.kill:
#   <detail>`, `remove cgroup <dir>: <os error>` is `remove <dir>: <errno
#   name> (errno N)`, and a read names its whole path. A test tells the answers
#   apart by `CgroupErrorKind`, as the Rust tests do by `io::ErrorKind`.
# - `memory.events` is read by this module, not komira's `memory_events`, which
#   requires the `low` and `high` counters: the Rust rule (only `max`, `oom`
#   and `oom_kill`, each by its whole key) is kept.
# - The pause of `remove` is a komira `Sleeper` the caller passes, and the
#   number of tries and the pause are arguments of `retry_busy`.
# - `LeaseCgroup.at` refuses a leaf komira's `Cgroup.child` refuses (empty,
#   `.`, `..`, a `/` or a NUL) with `REFUSED`, and gives a parent with no
#   leading `/` one.
# - `hand_over_no_follow` opens the path with `openat(.., NO_FOLLOW)` and
#   `fchown`s the descriptor, as the Rust does; its failure is a `CgroupError`
#   of kind `WRITE` with the call's text.
# =============================================================================

from std.os.path import isdir

from cgroup import Cgroup, CgroupError, CgroupErrorKind, Controller, CpuMax
from libc.at_calls import OpenFlags, at_cwd, openat, unlinkat
from libc.dir_walk import DirEntry, list_dir
from libc.file_calls import fchown
from libc.path_calls import FileKind
from libc.sys_error import Errno
from retry import Sleeper

from .cpu_ceiling import CPU_PERIOD, cpu_quota_us
from .words import debug_quoted, text_lines

# How many passes `remove` makes over a busy lease before it gives up.
comptime REMOVE_TRIES: Int = 100
# The pause between two passes, in milliseconds (about five seconds in all).
comptime REMOVE_PAUSE_MS: Int64 = 50

# The kernel's `EBUSY` and `ENOTEMPTY` on Linux, the platform this package runs
# containers on; `libc` names neither.
comptime _EBUSY: Int32 = 16
comptime _ENOTEMPTY: Int32 = 39


def job_owned_files() -> List[String]:
    """The files of a lease cgroup the job user owns, in the order they are
    given: the directory itself (the empty name), `cgroup.procs`,
    `cgroup.threads` and `cgroup.subtree_control`. `cgroup.kill` is not one:
    only the agent may end a lease."""
    return ["", "cgroup.procs", "cgroup.threads", "cgroup.subtree_control"]


def root_owned_files() -> List[String]:
    """The files of the agent's own delegated cgroup that the job user owns:
    `cgroup.procs`, so that `crun`, running as the job user, may move its first
    process from the agent's cgroup into the container's."""
    return ["cgroup.procs"]


def owned_path(dir: String, file: String) -> String:
    """The path of `file` in `dir`, or `dir` itself for the empty name (without
    a trailing `/`, which a no-follow open would not treat as the link it is)."""
    if file.byte_length() == 0:
        return dir.copy()
    return dir + "/" + file


def helpers_cgroup_name(actions: String) -> String:
    """The cgroup of the helper containers, `helpers` below the `actions`
    cgroup named `actions` (a trailing `/` is dropped)."""
    return _without_trailing_slashes(actions) + "/helpers"


def cpu_weight(cpu_millis: UInt64) -> Optional[UInt64]:
    """The `cpu.weight` of a lease that booked `cpu_millis` thousandths of a
    core: a hundred for each core, within 1 to 10000. Nothing for 0."""
    if cpu_millis == 0:
        return None
    var weight = cpu_millis // 10
    if weight < 1:
        weight = 1
    if weight > 10_000:
        weight = 10_000
    return Optional[UInt64](weight)


def _without_trailing_slashes(text: String) -> String:
    var end = text.byte_length()
    var bytes = text.as_bytes()
    while end > 0 and bytes[end - 1] == 47:
        end -= 1
    return String(text[byte=0:end])


def _leaf_of(name: String) -> String:
    """What follows the last `/` of `name`."""
    var bytes = name.as_bytes()
    var at = len(bytes)
    while at > 0 and bytes[at - 1] != 47:
        at -= 1
    var end = len(bytes)
    return String(name[byte=at:end])


def _parse_u64(text: String) -> Optional[UInt64]:
    """`text.trim().parse::<u64>()`: decimal digits with an optional `+`."""
    var trimmed = String(text.strip())
    var bytes = trimmed.as_bytes()
    var n = len(bytes)
    var i = 0
    if n > 0 and bytes[0] == 43:
        i = 1
    if i >= n:
        return None
    var value = UInt64(0)
    while i < n:
        var c = Int(bytes[i])
        if c < 48 or c > 57:
            return None
        var digit = UInt64(c - 48)
        if value > (UInt64.MAX - digit) // 10:
            return None
        value = value * 10 + digit
        i += 1
    return Optional[UInt64](value)


def _read(path: String) raises CgroupError -> String:
    try:
        with open(path, "r") as f:
            return f.read()
    except e:
        raise CgroupError(CgroupErrorKind.READ, path.copy(), String(e))


def count_of(text: String, key: String) -> Optional[UInt64]:
    """The value of `key` in a flat-keyed cgroup file (`<key> <n>` per line):
    that of the first line that starts with the whole key and a space, and
    nothing when that value is not a number (`oom` never reads an `oom_kill`
    line)."""
    var lines = text_lines(text)
    var prefix = key + " "
    for i in range(len(lines)):
        if lines[i].startswith(prefix):
            var from_at = prefix.byte_length()
            var to_at = lines[i].byte_length()
            var rest = String(lines[i][byte=from_at:to_at])
            return _parse_u64(rest)
    return None


struct LeaseEvents(Copyable, Equatable, Movable, Writable):
    """The counters of a lease's `memory.events` that say whether, and why, the
    kernel's OOM killer ended it. They count the lease's cgroup and every
    cgroup below it."""

    var max: UInt64
    """Times usage reached a `memory.max`: the lease's own cap."""
    var oom: UInt64
    """Times the OOM killer was invoked because a limit at or below this cgroup
    could not be met."""
    var oom_kill: UInt64
    """Processes in this cgroup or below that any OOM killer killed."""

    def __init__(out self, max: UInt64, oom: UInt64, oom_kill: UInt64):
        self.max = max
        self.oom = oom
        self.oom_kill = oom_kill

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max == other.max
            and self.oom == other.oom
            and self.oom_kill == other.oom_kill
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `max <n>, oom <n>, oom_kill <n>`."""
        writer.write(
            "max ", self.max, ", oom ", self.oom, ", oom_kill ", self.oom_kill
        )


def _need(text: String, key: String, path: String) raises CgroupError -> UInt64:
    var value = count_of(text, key)
    if not value:
        raise CgroupError(
            CgroupErrorKind.PARSE,
            path.copy(),
            "memory.events has no " + key + " count: " + debug_quoted(text),
        )
    return value.value()


def parse_lease_events(
    text: String, path: String
) raises CgroupError -> LeaseEvents:
    """The `max`, `oom` and `oom_kill` counters of the `memory.events` text
    `text` of the file `path`, each by its whole key, checked in that order.

    Raises:
        `CgroupError` (`PARSE`): `memory.events has no <key> count: <text>`
        for a key that is missing or whose value is not a number.
    """
    var mx = _need(text, "max", path)
    var oom = _need(text, "oom", path)
    var oom_kill = _need(text, "oom_kill", path)
    return LeaseEvents(mx, oom, oom_kill)


struct OomKind(Equatable, ImplicitlyCopyable, Movable):
    """How the kernel's OOM killer ended a lease (`classify`): `OWN_CAP`, the
    lease reached its own cap and the killer ran for that cap; `BUSY_NODE`,
    processes of the lease were killed although its own cap never ran the
    killer (a limit above it, or the host, ran short)."""

    var _v: Int32

    comptime OWN_CAP = OomKind(0)
    comptime BUSY_NODE = OomKind(1)

    def __init__(out self, v: Int32):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


def classify(events: LeaseEvents) -> Optional[OomKind]:
    """How the OOM killer ended the lease whose `memory.events` read `events`;
    nothing when it killed nothing there. The exit code plays no part."""
    if events.oom_kill == 0:
        return None
    if events.oom > 0 and events.max > 0:
        return Optional[OomKind](OomKind.OWN_CAP)
    return Optional[OomKind](OomKind.BUSY_NODE)


struct OomOutcome(Copyable, Equatable, Movable, Writable):
    """How the kernel's OOM killer ended a lease, as `LeaseCgroup.oom_outcome`
    reports it: `OwnLimit(used, limit)`, the lease's processes used more memory
    than it allows and were killed at its own cap; `BusyNode(text)`, the kernel
    ended the lease although it stayed within its own limit, and the text says
    which counters showed it."""

    comptime OWN_LIMIT: UInt8 = 0
    comptime BUSY_NODE: UInt8 = 1

    var kind: UInt8
    var used: UInt64
    var limit: UInt64
    var text: String

    def __init__(
        out self, kind: UInt8, used: UInt64, limit: UInt64, var text: String
    ):
        """Internal: build a value from its raw parts. Use `OwnLimit` or
        `BusyNode`."""
        self.kind = kind
        self.used = used
        self.limit = limit
        self.text = text^

    @staticmethod
    def OwnLimit(used: UInt64, limit: UInt64) -> Self:
        """Killed at the lease's own cap: `used` bytes in use when it died,
        `limit` the cap."""
        return Self(Self.OWN_LIMIT, used, limit, String())

    @staticmethod
    def BusyNode(var text: String) -> Self:
        """Killed by the node's memory running short, for the reason `text`."""
        return Self(Self.BUSY_NODE, UInt64(0), UInt64(0), text^)

    def is_own_limit(self) -> Bool:
        """Whether this is `OwnLimit`."""
        return self.kind == Self.OWN_LIMIT

    def is_busy_node(self) -> Bool:
        """Whether this is `BusyNode`."""
        return self.kind == Self.BUSY_NODE

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.used == other.used
            and self.limit == other.limit
            and self.text == other.text
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `OwnLimit(used, limit)` or `BusyNode(text)`."""
        if self.kind == Self.OWN_LIMIT:
            writer.write("OwnLimit(", self.used, ", ", self.limit, ")")
        else:
            writer.write("BusyNode(", self.text, ")")


struct RemoveFailure(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why one pass of `remove_pass` failed: `BUSY` (`EBUSY`: a process is
    still in a cgroup, or one was made after the listing), `NOT_EMPTY` (a
    directory that still holds a file), `NOT_A_DIRECTORY`, or `OTHER`."""

    var _v: Int32

    comptime BUSY = RemoveFailure(0)
    comptime NOT_EMPTY = RemoveFailure(1)
    comptime NOT_A_DIRECTORY = RemoveFailure(2)
    comptime OTHER = RemoveFailure(3)

    def __init__(out self, v: Int32):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the failure."""
        if self._v == 0:
            writer.write("BUSY")
        elif self._v == 1:
            writer.write("NOT_EMPTY")
        elif self._v == 2:
            writer.write("NOT_A_DIRECTORY")
        else:
            writer.write("OTHER")


struct RemoveOnceError(Copyable, Movable, Writable):
    """A pass of `remove_pass` that failed: what kind of failure it was
    (`kind`) and the text of the call that failed (`detail`). It writes its
    detail."""

    var kind: RemoveFailure
    var detail: String

    def __init__(out self, kind: RemoveFailure, var detail: String):
        self.kind = kind
        self.detail = detail^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the detail."""
        writer.write(self.detail)


def remove_pass(dir: String) raises RemoveOnceError:
    """One deepest-first pass of `rmdir` over `dir` and the directories below
    it. A cgroup already gone (the listing, or the last `rmdir`, finds no such
    directory) is fine.

    Raises:
        `RemoveOnceError`: `NOT_A_DIRECTORY` when `dir` is not a directory,
        `BUSY` for a cgroup the kernel will not remove yet, `NOT_EMPTY` for a
        directory that holds a file, `OTHER` for the rest; the first failure of
        the pass.
    """
    var entries: List[DirEntry]
    try:
        entries = list_dir(dir)
    except e:
        var text = String(e)
        if "ENOENT" in text:
            return
        var kind = RemoveFailure.OTHER
        if "ENOTDIR" in text:
            kind = RemoveFailure.NOT_A_DIRECTORY
        raise RemoveOnceError(kind, "list " + dir + ": " + text)
    for i in range(len(entries)):
        if entries[i].stat.kind == FileKind.DIRECTORY:
            remove_pass(dir + "/" + entries[i].path)
    try:
        unlinkat(at_cwd(), dir, True)
    except e:
        if e.errno == Errno.ENOENT:
            return
        var kind = RemoveFailure.OTHER
        if e.code == _EBUSY:
            kind = RemoveFailure.BUSY
        elif e.code == _ENOTEMPTY:
            kind = RemoveFailure.NOT_EMPTY
        elif e.errno == Errno.ENOTDIR:
            kind = RemoveFailure.NOT_A_DIRECTORY
        raise RemoveOnceError(kind, String(e))


trait RemoveOnce(Deinitable, Movable):
    """One pass of removing a cgroup tree: what `retry_busy` runs, so that a
    test gives it a pass that fails as it likes."""

    def remove_once(mut self, dir: String) raises RemoveOnceError:
        """Removes `dir` and what is below it once."""
        ...


struct SystemRemover(Deinitable, Movable, RemoveOnce):
    """The pass that removes the directories with `rmdir` (`remove_pass`)."""

    def __init__(out self):
        pass

    def remove_once(mut self, dir: String) raises RemoveOnceError:
        """Removes `dir` and what is below it once, deepest first."""
        remove_pass(dir)


def _write_kill(dir: String):
    """Writes `1` to `cgroup.kill` of `dir`; a write that fails changes
    nothing (the removal that follows reports what stays)."""
    try:
        with open(dir + "/cgroup.kill", "w") as f:
            f.write("1")
    except:
        pass


def retry_busy[
    R: RemoveOnce, S: Sleeper
](
    dir: String,
    tries: Int,
    pause_ms: Int64,
    mut remover: R,
    mut sleeper: S,
) raises CgroupError:
    """Runs `remover` on `dir` until it succeeds, fails with anything but
    `BUSY`, or has failed busy `tries` times. Before each retry it writes
    `cgroup.kill` in `dir` (the lease is over: the whole tree is killed) and
    pauses `pause_ms` through `sleeper`.

    Raises:
        `CgroupError` (`REMOVE`): `remove <dir>: <the failure's text>`, the
        first failure that is not busy, or the last busy one.
    """
    var busy = 0
    while True:
        try:
            remover.remove_once(dir)
            return
        except e:
            if busy + 1 < tries and e.kind == RemoveFailure.BUSY:
                busy += 1
                _write_kill(dir)
                try:
                    sleeper.sleep_ms(pause_ms)
                except:
                    pass  # A pause that fails is no pause: the next pass looks again.
            else:
                raise CgroupError(CgroupErrorKind.REMOVE, dir.copy(), String(e))


trait Chown(Deinitable, Movable):
    """Gives a path to a user: what the lease's files are handed over with, so
    that a test records the calls instead of needing the privilege."""

    def chown(
        mut self, path: String, uid: UInt32, gid: UInt32
    ) raises CgroupError:
        """Gives `path` to `uid` and `gid`."""
        ...


def hand_over_no_follow(
    path: String, uid: UInt32, gid: UInt32
) raises CgroupError:
    """Gives `path` to `uid` and `gid` without following a link: the path is
    opened with no-follow and the descriptor given, so what is given is what
    was opened and a path replaced by a link is refused.

    Raises:
        `CgroupError` (`WRITE`): the open or the `fchown` failed.
    """
    try:
        var fd = openat(
            at_cwd(),
            path,
            OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK,
        )
        fchown(fd.raw(), uid, gid)
        _ = fd^
    except e:
        raise CgroupError(CgroupErrorKind.WRITE, path.copy(), String(e))


struct SystemChown(Chown, Deinitable, Movable):
    """The hand-over of `hand_over_no_follow`."""

    def __init__(out self):
        pass

    def chown(
        mut self, path: String, uid: UInt32, gid: UInt32
    ) raises CgroupError:
        """Gives `path` to `uid` and `gid` (`hand_over_no_follow`)."""
        hand_over_no_follow(path, uid, gid)


def _without_mount_slash(mount: String) -> String:
    return _without_trailing_slashes(mount)


def _subtree() -> List[Controller]:
    """The controllers a lease (or the helpers cgroup) hands to its children."""
    return [Controller.CPU, Controller.MEMORY, Controller.PIDS]


def make_helper_cgroup[
    C: Chown
](
    mount: String, name: String, uid: UInt32, gid: UInt32, mut chown: C
) raises CgroupError:
    """Makes the cgroup `name` (the helper containers', `helpers_cgroup_name`)
    under the cgroup `mount`, keeping one that is there, gives it the
    controllers `cpu memory pids` (rewritten each time), and gives the job user
    (`uid`, `gid`) its `job_owned_files`, in order, stopping at the first
    failure. The cgroup above it must exist.

    Raises:
        `CgroupError`: `MAKE` or `WRITE` for the directory or its controllers,
        `WRITE` for a hand-over that failed.
    """
    var helpers = Cgroup(_without_mount_slash(mount), name.copy())
    if not isdir(helpers.dir()):
        var up = helpers.parent()
        if not up:
            raise CgroupError(
                CgroupErrorKind.REFUSED,
                helpers.dir(),
                "the cgroup of the helpers has no parent",
            )
        _ = up.value().make_child(_leaf_of(name))
    helpers.enable_controllers(_subtree())
    var files = job_owned_files()
    for i in range(len(files)):
        chown.chown(owned_path(helpers.dir(), files[i]), uid, gid)


def give_root_files[
    C: Chown
](
    mount: String, root: String, uid: UInt32, gid: UInt32, mut chown: C
) raises CgroupError:
    """Gives the job user (`uid`, `gid`) the `root_owned_files` of the agent's
    own delegated cgroup `root` under the cgroup `mount`.

    Raises:
        `CgroupError` (`WRITE`): a hand-over that failed.
    """
    var cgroup = Cgroup(_without_mount_slash(mount), root.copy())
    var files = root_owned_files()
    for i in range(len(files)):
        chown.chown(owned_path(cgroup.dir(), files[i]), uid, gid)


struct LeaseCgroup(Copyable, Movable, Writable):
    """The cgroup of one lease: a leaf below the agent's `actions/` cgroup,
    under a cgroup mount. Nothing is touched when one is made with `at`; it
    writes as its directory."""

    var _parent: Cgroup
    var _leaf: String
    var _cgroup: Cgroup

    def __init__(
        out self, var parent: Cgroup, var leaf: String, var cgroup: Cgroup
    ):
        """Internal: a lease cgroup from its parts. Use `at`."""
        self._parent = parent^
        self._leaf = leaf^
        self._cgroup = cgroup^

    @staticmethod
    def at(
        mount: String, parent: String, leaf: String
    ) raises CgroupError -> LeaseCgroup:
        """The lease cgroup `leaf` below the cgroup `parent` (such as
        `/actions/` or `/system.slice/agent.service/actions`) under the cgroup
        mount `mount`. A trailing `/` of `parent` is dropped; a `parent` of `/`
        is the mount's root. Touches nothing.

        Raises:
            `CgroupError` (`REFUSED`): `leaf` is empty, `.` or `..`, or holds a
            `/` or a NUL byte.
        """
        var base = _without_trailing_slashes(parent)
        if base.byte_length() == 0:
            base = String("/")
        elif not base.startswith("/"):
            var prefixed = String("/")
            prefixed.write(base)
            base = prefixed^
        var up = Cgroup(_without_mount_slash(mount), base^)
        var made = up.child(leaf)
        return LeaseCgroup(up^, leaf.copy(), made^)

    def name(self) -> String:
        """The lease's cgroup relative to the mount, always starting with `/`:
        what the OCI bundle's `cgroupsPath` is made from."""
        return self._cgroup.name()

    def dir(self) -> String:
        """The lease's directory under the cgroup mount."""
        return self._cgroup.dir()

    def parent_dir(self) -> String:
        """The directory of the cgroup the lease is in (`actions/`)."""
        return self._parent.dir()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the lease's directory."""
        writer.write(self._cgroup.dir())

    def create(self, cpu_millis: UInt64) raises CgroupError:
        """Makes the lease's cgroup, in this order: the directory (its parent
        must exist, the lease must not), `cgroup.subtree_control` =
        `+cpu +memory +pids`, `memory.oom.group` = `1` (before the container
        exists, so nothing in the lease ever runs without it), and
        `cpu.weight` from the booked `cpu_millis` (nothing for 0). Nothing
        else is written: the lease has no memory limit. A failure returns at
        once; a half-made cgroup is removed by `remove` like a whole one.

        Raises:
            `CgroupError`: `MAKE` for the directory, `WRITE` for a file.
        """
        _ = self._parent.make_child(self._leaf)
        self._cgroup.enable_controllers(_subtree())
        self._cgroup.write_memory_oom_group(True)
        var weight = cpu_weight(cpu_millis)
        if weight:
            self._cgroup.write_cpu_weight(weight.value())

    def hold_cpu(self, cpu_millis: UInt64) raises CgroupError:
        """Holds the lease to `cpu_millis` thousandths of a core: writes its
        `cpu.max` (`cpu_max`), for an operator's optional ceiling
        (`ceiling_millis`). Nothing is written for 0.

        Raises:
            `CgroupError` (`WRITE`): the file cannot be written.
        """
        var quota = cpu_quota_us(cpu_millis)
        if quota:
            self._cgroup.write_cpu_max(
                CpuMax(Optional[UInt64](quota.value()), CPU_PERIOD)
            )

    def hand_over[
        C: Chown
    ](self, uid: UInt32, gid: UInt32, mut chown: C) raises CgroupError:
        """Gives the job user (`uid`, `gid`) the lease's `job_owned_files`
        (the directory, `cgroup.procs`, `cgroup.threads`,
        `cgroup.subtree_control`), in that order, stopping at the first
        failure.

        Raises:
            `CgroupError` (`WRITE`): the first hand-over that failed.
        """
        var files = job_owned_files()
        for i in range(len(files)):
            chown.chown(owned_path(self._cgroup.dir(), files[i]), uid, gid)

    def kill(self) raises CgroupError:
        """Kills every process in the cgroup: writes `1` to `cgroup.kill`.

        Raises:
            `CgroupError` (`WRITE`): the cgroup is gone or the write failed.
        """
        self._cgroup.kill()

    def events(self) raises CgroupError -> LeaseEvents:
        """The counters of this cgroup's `memory.events`.

        Raises:
            `CgroupError`: `READ` when the file cannot be read, `PARSE` when a
            counter is missing (`parse_lease_events`).
        """
        var path = self._cgroup.dir() + "/memory.events"
        return parse_lease_events(_read(path), path)

    def peak(self) raises CgroupError -> UInt64:
        """The most memory the cgroup has held at once (`memory.peak`).

        Raises:
            `CgroupError`: `READ` when the file cannot be read, `PARSE`
            (`memory.peak <text>`) when it is not a number.
        """
        var path = self._cgroup.dir() + "/memory.peak"
        var text = _read(path)
        var value = _parse_u64(text)
        if not value:
            raise CgroupError(
                CgroupErrorKind.PARSE,
                path^,
                "memory.peak " + debug_quoted(text),
            )
        return value.value()

    def parent_ooms(self) raises CgroupError -> UInt64:
        """How many times the OOM killer has run for the parent's (`actions/`)
        own limit: `oom` in its `memory.events.local`, which counts no child's
        limit.

        Raises:
            `CgroupError`: `READ` when the file cannot be read, `PARSE`
            (`no oom count: <text>`) when it has no `oom` count.
        """
        var path = self._parent.dir() + "/memory.events.local"
        var text = _read(path)
        var value = count_of(text, "oom")
        if not value:
            raise CgroupError(
                CgroupErrorKind.PARSE,
                path^,
                "no oom count: " + debug_quoted(text),
            )
        return value.value()

    def oom_outcome(
        self, cap: Optional[UInt64], backstop_before: Optional[UInt64]
    ) raises CgroupError -> Optional[OomOutcome]:
        """How the kernel's OOM killer ended this lease, for the daemon to
        report; nothing when it killed nothing here. `cap` is the lease's
        `memory.max` (the agent sets none: always `None`), and
        `backstop_before` is the parent's `parent_ooms` when the lease
        started, for the busy-node message.

        Raises:
            `CgroupError`: the lease's `memory.events` cannot be read or
            parsed: an unreadable file is an error, not "no kill".
        """
        var events = self.events()
        var kind = classify(events)
        if not kind:
            return None
        if kind.value() == OomKind.OWN_CAP:
            var limit = UInt64(0)
            if cap:
                limit = cap.value()
            var used = limit
            try:
                used = self.peak()
            except:
                pass  # An unreadable peak: the cap is the least it used.
            return Optional[OomOutcome](OomOutcome.OwnLimit(used, limit))
        var now = Optional[UInt64]()
        try:
            now = Optional[UInt64](self.parent_ooms())
        except:
            pass  # Not readable: the backstop text says so.
        var backstop = String(
            "the actions/ cgroup's memory.events.local could not be read"
        )
        if backstop_before and now:
            if now.value() > backstop_before.value():
                backstop = (
                    "the OOM killer ran "
                    + String(now.value() - backstop_before.value())
                    + " time(s) for the actions/ cgroup's own limit during the lease"
                )
            else:
                backstop = String(
                    "the OOM killer did not run for the actions/ cgroup's own limit"
                    + " during the lease: a limit above it, or the host, ran short"
                )
        var text = (
            "the kernel OOM killer killed "
            + String(events.oom_kill)
            + " process(es) in the lease cgroup, whose own limit did not run it"
            + " (memory.events: oom "
            + String(events.oom)
            + ", max "
            + String(events.max)
            + "); "
            + backstop
        )
        return Optional[OomOutcome](OomOutcome.BusyNode(text^))

    def remove[S: Sleeper](self, mut sleeper: S) raises CgroupError:
        """Removes the cgroup and any cgroups left below it, deepest first. A
        cgroup still emptying is killed (`cgroup.kill`) and retried, up to
        `REMOVE_TRIES` passes with `REMOVE_PAUSE_MS` between them, the pause
        being `sleeper`'s. One that is already gone is fine.

        Raises:
            `CgroupError` (`REMOVE`): `remove <dir>: <why>`.
        """
        var remover = SystemRemover()
        retry_busy(
            self._cgroup.dir(), REMOVE_TRIES, REMOVE_PAUSE_MS, remover, sleeper
        )
