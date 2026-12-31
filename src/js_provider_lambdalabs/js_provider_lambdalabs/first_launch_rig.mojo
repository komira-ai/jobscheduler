# =============================================================================
# first_launch_rig.mojo: the first-launch runner over a fake account, a manual
# clock and a scripted sleep, for the tests of the runner.
#
# The port of `tests/first_launch/rig.rs` of the Rust crate
# js-provider-lambdalabs. It lives in the package, as `rig.mojo` and `fake.mojo`
# do, because a Mojo test is a program of its own and cannot import another
# test. A `Rig` holds a `FakeLambda` stocked with `offers()`, a `ManualClock`
# that moves only when the runner sleeps, a scratch directory under the run's
# `test_tmpdir()` with a key file written owner-only, and the seams of a run:
# the client (`connect`), the sleep, the wall clock, the directory sync and the
# stop request. Its calls take `self` because what a run changes is held in a
# shared cell, so that a test can read it after `exec` and set it before.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock, ManualClock, MonotonicClock
from libc.at_calls import OpenFlags, at_cwd, fchmodat, fstatat, mkdirat, openat
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod
from runtime_paths import test_tmpdir

from js_elastic import HostStatus

from .api import LambdaApi
from .error import ApiError
from .fake import Call, FakeLambda
from .first_launch import Seams, run
from .first_launch_state import sync_dir
from .http_api import SetupError
from .key import ApiKey
from .model import Architecture, Instance, InstanceTypeOffer, Tag
from .rig import id, offer

comptime KEY_BYTES: StaticString = "secret-key-bytes-4d2f"
"""The bytes of the key file; a run whose output holds them fails."""

comptime BASE: StaticString = "http://127.0.0.1:1"
"""The base URL every run is given; no connection is made to it."""

comptime FIRST: StaticString = "fake0001"
"""The id of the first instance the fake account makes."""

comptime _ADDRESS: StaticString = "203.0.113.7"


def offers() -> List[InstanceTypeOffer]:
    """The account most tests use: the cheapest type with capacity is
    `gpu_1x_a10` in `region-a`."""
    var found = List[InstanceTypeOffer]()
    found.append(offer("gpu_1x_a10", 75, 1, Architecture.X86_64(), ["region-b", "region-a"]))
    found.append(offer("gpu_8x_h100_sxm5", 1200, 8, Architecture.X86_64(), ["region-a"]))
    found.append(offer("gpu_1x_h100_sxm5", 10, 1, Architecture.Arm64(), ["region-a"]))
    found.append(offer("gpu_1x_h100_pcie", 5, 1, Architecture.X86_64(), List[String]()))
    found.append(offer("cpu_4x", 1, 0, Architecture.X86_64(), ["region-a"]))
    found.append(offer("gpu_1x_a10", 75, 1, Architecture.X86_64(), ["region-a"]))
    found.append(offer("Bad-Name", 1, 1, Architecture.X86_64(), ["region-a"]))
    # A GPU type the catalog table does not know: never offered, however cheap.
    found.append(offer("gpu_1x_rtx6000", 2, 1, Architecture.X86_64(), ["region-a"]))
    return found^


# --- files -------------------------------------------------------------------------------


def exists(path: String) raises -> Bool:
    """Whether `path` names a file or a directory."""
    return Bool(fstatat(at_cwd(), path))


def mode_of(path: String) raises -> Int:
    """The permission bits of `path`."""
    return fstatat(at_cwd(), path).value().mode


def set_mode(path: String, mode: Int) raises:
    """Sets the permission bits of `path`."""
    fchmodat(at_cwd(), path, mode)


def make_dir(path: String) raises:
    """Makes the directory `path`, owner-only; one that exists is left."""
    _ = mkdirat(at_cwd(), path, 0o700)


def write_file(path: String, text: String, mode: Int) raises:
    """Writes `text` as the whole content of `path` and gives it exactly
    `mode`."""
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, mode)
    _ = write_all_fd(fd.raw(), text.as_bytes(), "rig file")
    fchmod(fd.raw(), mode)
    # The descriptor stays open until the calls above have run.
    _ = fd^


def read_file(path: String) raises -> String:
    """The text of the file `path`."""
    with open(path, "r") as file:
        return file.read()


def hash_of(output: String) raises -> String:
    """The plan hash a run printed."""
    for line in output.split("\n"):
        if line.startswith("plan hash: "):
            return String(line.removeprefix("plan hash: "))
    raise Error("no plan hash in:\n" + output)


# --- what a run does at a pause ----------------------------------------------------------


struct SleepAction(Copyable, Movable):
    """What the rig does after a pause of the runner, as the Rust tests' hook
    does: `Activate` makes the first instance active, `Observe` records the
    number of directory syncs and the state file's text, `ClearTags` takes the
    marks off the first instance, `FailNextList` makes the next list fail,
    `Preempt` marks the first instance preempted, `Stop` requests a stop and
    `StopFromRead(n)` makes the stop request count from the runner's n-th read
    of it."""

    var kind: Int
    var nth: Int

    def __init__(out self, kind: Int, nth: Int = 0):
        self.kind = kind
        self.nth = nth

    @staticmethod
    def Activate() -> Self:
        """Makes the first instance active, with a public address."""
        return Self(0)

    @staticmethod
    def Observe() -> Self:
        """Records the directory syncs so far and the state file's text."""
        return Self(1)

    @staticmethod
    def ClearTags() -> Self:
        """Takes the tags off the first instance."""
        return Self(2)

    @staticmethod
    def FailNextList() -> Self:
        """Makes the next list of instances fail."""
        return Self(3)

    @staticmethod
    def Preempt() -> Self:
        """Marks the first instance preempted."""
        return Self(4)

    @staticmethod
    def Stop() -> Self:
        """Requests a stop."""
        return Self(5)

    @staticmethod
    def StopFromRead(nth: Int) -> Self:
        """Makes the stop request count from the `read`-th time the runner
        reads it."""
        return Self(6, nth)


struct _Hook(Copyable, Movable):
    var after: Int
    var action: SleepAction

    def __init__(out self, after: Int, var action: SleepAction):
        self.after = after
        self.action = action^


@fieldwise_init
struct Outcome(Copyable, Movable):
    """What a run returned and printed."""

    var status: Int
    var out: String


struct _Cells(Movable):
    """What the runs of a rig change and its tests read."""

    var sleeps: List[UInt64]
    var connected: List[String]
    var bundles: List[Optional[String]]
    var connect_error: Optional[SetupError]
    var stop: Bool
    var stop_reads: Int
    var stop_from_read: Int
    var synced: List[String]
    var sync_fails_at: Int
    var hooks: List[_Hook]
    var sleep_count: Int
    var seen_synced: List[Int]
    var seen_state: List[String]
    var lines: List[String]

    def __init__(out self):
        self.sleeps = List[UInt64]()
        self.connected = List[String]()
        self.bundles = List[Optional[String]]()
        self.connect_error = None
        self.stop = False
        self.stop_reads = 0
        self.stop_from_read = 0
        self.synced = List[String]()
        self.sync_fails_at = 0
        self.hooks = List[_Hook]()
        self.sleep_count = 0
        self.seen_synced = List[Int]()
        self.seen_state = List[String]()
        self.lines = List[String]()


struct _RigSeams(Seams):
    """The seams of a run of a rig."""

    comptime Api = FakeLambda

    var cells: ArcPointer[_Cells]
    var fake: FakeLambda
    var clock: ManualClock
    var state: String

    def __init__(out self, cells: ArcPointer[_Cells], fake: FakeLambda, clock: ManualClock, state: String):
        self.cells = cells
        self.fake = fake.copy()
        self.clock = clock.copy()
        self.state = state

    def sleep_ms(self, ms: UInt64):
        """Records the pause, moves the clock by it and does what the hooks
        due after this pause say."""
        ref cells = self.cells[]
        cells.sleeps.append(ms)
        self.clock.advance_ns(ms * 1_000_000)
        cells.sleep_count += 1
        for i in range(len(cells.hooks)):
            if cells.hooks[i].after == 0 or cells.hooks[i].after == cells.sleep_count:
                self._apply(cells.hooks[i].action.kind, cells.hooks[i].action.nth)

    def _apply(self, kind: Int, nth: Int):
        ref cells = self.cells[]
        try:
            if kind == 0:
                self.fake.update_instance(id(FIRST), Optional[HostStatus](HostStatus.Active()), Optional[String](_ADDRESS))
            elif kind == 1:
                cells.seen_synced.append(len(cells.synced))
                cells.seen_state.append(read_file(self.state))
            elif kind == 2:
                var first = id(FIRST)
                for each in self.fake.instances():
                    if each.id == first:
                        var cleared = each.copy()
                        cleared.tags = List[Tag]()
                        self.fake.replace_instance(first, cleared^)
            elif kind == 3:
                self.fake.fail_next(Call.ListInstances, ApiError.Transport("list refused"))
            elif kind == 4:
                self.fake.set_status(id(FIRST), HostStatus.Preempted())
            elif kind == 5:
                cells.stop = True
            else:
                cells.stop_from_read = nth
        except:
            cells.lines.append("rig: an action of the pause failed")

    def wall_unix(self) -> UInt64:
        """A fixed wall-clock time."""
        return 1000

    def stop_requested(self) -> Bool:
        """Counts the read and answers whether a stop is requested."""
        ref cells = self.cells[]
        cells.stop_reads += 1
        return cells.stop or (cells.stop_from_read != 0 and cells.stop_reads >= cells.stop_from_read)

    def write_line(self, text: String):
        """Keeps the line."""
        self.cells[].lines.append(text)

    def sync_dir(self, dir: String) raises:
        """Records the directory; fails at the sync the rig is told to, and
        syncs the real directory otherwise."""
        ref cells = self.cells[]
        cells.synced.append(dir)
        if cells.sync_fails_at == len(cells.synced):
            raise Error("sync refused")
        sync_dir(dir)

    def connect(self, base_url: String, key: ApiKey, ca_bundle: Optional[String]) raises SetupError -> FakeLambda:
        """Records the request; answers the fake account, or the error the rig
        is told to give."""
        ref cells = self.cells[]
        cells.connected.append(base_url)
        cells.bundles.append(ca_bundle.copy())
        if cells.connect_error:
            raise cells.connect_error.value().copy()
        return self.fake.copy()


struct Rig(Movable):
    """The runner over a fake account, a manual clock and a scripted sleep."""

    var fake: FakeLambda
    var clock: ManualClock
    var dir: String
    var key: String
    var state: String
    var _cells: ArcPointer[_Cells]

    def __init__(out self) raises:
        self.dir = test_tmpdir() + "/first-launch-" + String(MonotonicClock().now_ns())
        make_dir(self.dir)
        self.key = self.dir + "/key"
        write_file(self.key, String(KEY_BYTES) + "\n", 0o600)
        self.state = self.dir + "/state"
        self.fake = FakeLambda()
        self.fake.set_offers(offers())
        self.clock = ManualClock()
        self._cells = ArcPointer[_Cells](_Cells())

    def args(self, extra: List[String]) -> List[String]:
        """The flags every run has, then `extra`."""
        var all: List[String] = [
            "--base-url",
            String(BASE),
            "--key-file",
            self.key,
            "--key-name",
            "my-key",
            "--state-file",
            self.state,
        ]
        all.extend(extra.copy())
        return all^

    def args_without_plan(self, extra: List[String]) -> List[String]:
        """The base URL and key file only, then `extra`."""
        var all: List[String] = ["--base-url", String(BASE), "--key-file", self.key]
        all.extend(extra.copy())
        return all^

    def exec(self, args: List[String]) raises -> Outcome:
        """Runs the program with `args`. Fails when the key's bytes are in the
        output."""
        ref cells = self._cells[]
        cells.sleep_count = 0
        cells.lines = List[String]()
        var status = run(args, _RigSeams(self._cells, self.fake, self.clock, self.state), self.clock.copy())
        var text = String()
        for line in cells.lines:
            text += line + "\n"
        if String(KEY_BYTES) in text:
            raise Error("the key is in the output:\n" + text)
        return Outcome(status, text^)

    def exec_active(self, args: List[String], after: Int) raises -> Outcome:
        """A run whose instance becomes active after `after` pauses."""
        self.on_sleep(after, SleepAction.Activate())
        var outcome = self.exec(args)
        _ = self._cells[].hooks.pop()
        return outcome^

    def hash(self, extra: List[String]) raises -> String:
        """The plan hash a dry run prints for the flags `extra`."""
        var outcome = self.exec(self.args(extra))
        if outcome.status != 0:
            raise Error("the dry run failed:\n" + outcome.out)
        return hash_of(outcome.out)

    def go_args(self, extra: List[String]) raises -> List[String]:
        """A launch with the right plan hash."""
        var all = self.args(extra)
        all.append("--go")
        all.append("--plan-hash")
        all.append(self.hash(extra))
        return all^

    def state_text(self) raises -> String:
        """The text of the state file."""
        return read_file(self.state)

    def status_of(self, id_text: String) raises -> HostStatus:
        """The status of the instance `id_text` of the account."""
        var wanted = id(id_text)
        for each in self.fake.instances():
            if each.id == wanted:
                return each.status.copy()
        raise Error("no instance " + id_text)

    def clock_secs(self) -> UInt64:
        """The seconds the manual clock has moved."""
        return self.clock.now_ns() // 1_000_000_000

    def on_sleep(self, after: Int, var action: SleepAction):
        """Does `action` after the `after`-th pause of a run (from 1; 0 for
        every pause)."""
        self._cells[].hooks.append(_Hook(after, action^))

    def sleeps_ms(self) -> List[UInt64]:
        """The pauses the runs asked for, in milliseconds."""
        return self._cells[].sleeps.copy()

    def connected(self) -> List[String]:
        """The base URLs the runs built a client for."""
        return self._cells[].connected.copy()

    def bundles(self) -> List[Optional[String]]:
        """The CA bundles the runs asked the client to trust."""
        return self._cells[].bundles.copy()

    def fail_connect(self, var error: SetupError):
        """Makes the next clients fail to build with `error`."""
        self._cells[].connect_error = Optional[SetupError](error^)

    def set_stop(self, stop: Bool):
        """Sets the stop request."""
        self._cells[].stop = stop

    def set_stop_from_read(self, nth: Int):
        """Makes the stop request count from the runner's `read`-th read of it
        (0 for never)."""
        self._cells[].stop_from_read = nth

    def stop_reads(self) -> Int:
        """How many times the runs have read the stop request."""
        return self._cells[].stop_reads

    def synced(self) -> List[String]:
        """The directories the runs asked to have synced, in order."""
        return self._cells[].synced.copy()

    def fail_sync_at(self, n: Int):
        """Makes the `n`-th directory sync (from 1) fail; 0 for none."""
        self._cells[].sync_fails_at = n

    def seen_synced(self) -> List[Int]:
        """The number of directory syncs at each `Observe` action."""
        return self._cells[].seen_synced.copy()

    def seen_state(self) -> List[String]:
        """The state file's text at each `Observe` action."""
        return self._cells[].seen_state.copy()
