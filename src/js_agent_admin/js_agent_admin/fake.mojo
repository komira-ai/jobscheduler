# =============================================================================
# fake.mojo: a lease server's own-host routes in memory, a clock the test moves
# by hand, a standard output the test can read while the window runs, and the
# machine and the harness that run `js-agent cordon` on them, for the tests of
# this package.
#
# The port of crates/js-agent/tests/agent/cordon/fakes.rs and of the harness of
# crates/js-agent/tests/agent/cordon/mod.rs. The fakes' copies share one world
# (`ArcPointer`), so a test hands a copy to the code under test and reads the
# results from its own. A call that fails, or names another host, at the nth
# call of a kind is set with `FakeLease.on`; a wait of `FakePace` can change
# what the fake server knows (`at_wait`) and can be the one a stop request
# arrives in (`stopping_at`).
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock

from js_agent_core.drive import Wake
from js_agent_host.facts import Platform
from js_agent_host.fake import FakeCommands, FakeFiles
from js_agent_host.seams import FileFacts
from js_agent_host.text import rust_lines
from js_client import JobError
from js_types import CordonHolder

from .cordon import Connection, Connector, Host, run
from .cordon_hold import Pace
from .own_host import (
    CordonView,
    Cordoned,
    HeldLease,
    HostReading,
    LeaseError,
    MAX_CORDON_SECS,
    Uncordoned,
)

comptime HOST = "h-1"
"""The host the fake serves."""

comptime DEFAULT_HOLDER = "cordon-4242-1700000000000"
"""The holder name the harness makes for a run."""

comptime KIND_CORDON: Int = 0
"""A cordon call."""
comptime KIND_UNCORDON: Int = 1
"""An uncordon call."""
comptime KIND_HOST: Int = 2
"""A read of the host."""

comptime EDIT_RELEASING: Int = 0
"""The host holds no lease but has runs to finish."""
comptime EDIT_DRAINING: Int = 1
"""The host is not releasing and carries the mark `draining`."""
comptime EDIT_QUIET: Int = 2
"""The host carries no mark."""
comptime EDIT_LAPSE: Int = 3
"""The cordon lapses."""
comptime EDIT_OTHER_HOLDER: Int = 4
"""The cordon in force is `someone`'s."""
comptime EDIT_NO_HOLDER: Int = 5
"""The cordon in force names no holder."""


struct Effect(Copyable, Movable):
    """What a call does instead of answering as the fake's state says."""

    var _fails: Bool
    var _why: LeaseError
    var _id: String

    def __init__(out self, fails: Bool, var why: LeaseError, var id: String):
        """An effect of the given parts; `fail` and `name` make one."""
        self._fails = fails
        self._why = why^
        self._id = id^

    @staticmethod
    def fail(var why: LeaseError) -> Effect:
        """Fails with `why`."""
        return Effect(True, why^, String())

    @staticmethod
    def name(id: String) -> Effect:
        """Answers, naming the host `id` in the reply."""
        return Effect(False, LeaseError.unusable(""), id.copy())


struct Lines(Writer, Copyable, Movable):
    """A standard output the test reads while the window runs; its copies share
    one text."""

    var _text: ArcPointer[String]

    def __init__(out self):
        """An empty output."""
        self._text = ArcPointer[String](String())

    def write_string(mut self, string: StringSlice):
        """Appends `string`."""
        self._text[] += String(string)

    def raw(self) -> String:
        """Everything written so far, as written."""
        return self._text[].copy()

    def all(self) -> List[String]:
        """The lines written so far."""
        return rust_lines(self._text[])


struct _LeaseWorld(Movable):
    """What the fake server knows."""

    var id: String
    var cordoned: Bool
    var holder: Optional[String]
    var cordon_asks: List[String]
    var uncordon_asks: List[String]
    var lease: Optional[String]
    var leases: UInt64
    var releasing: Bool
    var mark: Optional[String]
    var lease_secs: UInt64
    var calls: List[String]
    var call_kinds: List[Int]
    var over_kinds: List[Int]
    var over_nths: List[Int]
    var over_effects: List[Effect]
    var latency_clock: Optional[ManualClock]
    var latency_ms: UInt64

    def __init__(out self):
        self.id = String(HOST)
        self.cordoned = False
        self.holder = None
        self.cordon_asks = List[String]()
        self.uncordon_asks = List[String]()
        self.lease = None
        self.leases = 0
        self.releasing = False
        self.mark = None
        self.lease_secs = 0
        self.calls = List[String]()
        self.call_kinds = List[Int]()
        self.over_kinds = List[Int]()
        self.over_nths = List[Int]()
        self.over_effects = List[Effect]()
        self.latency_clock = None
        self.latency_ms = 0


struct FakeLease(HeldLease, Copyable):
    """The lease server's own-host routes in memory: a cordon, a host reading,
    a log of calls. Its copies share one world."""

    var _w: ArcPointer[_LeaseWorld]

    def __init__(out self):
        """A host that is idle and not cordoned."""
        self._w = ArcPointer[_LeaseWorld](_LeaseWorld())

    def calls(self) -> List[String]:
        """The calls taken so far: `cordon <lease_secs>`, `uncordon`, `host`."""
        return self._w[].calls.copy()

    def cordon_asks(self) -> List[String]:
        """The holder and take-over flag each cordon request carried, as
        `<holder> take_over=<true|false>`."""
        return self._w[].cordon_asks.copy()

    def uncordon_asks(self) -> List[String]:
        """The holder each uncordon carried."""
        return self._w[].uncordon_asks.copy()

    def holder(self) -> Optional[String]:
        """The holder of the cordon in force."""
        return self._w[].holder.copy()

    def cordoned(self) -> Bool:
        """Whether a cordon is in force."""
        return self._w[].cordoned

    def set_cordoned(self, cordoned: Bool):
        """Puts a cordon in force, or lifts it."""
        ref w = self._w[]
        w.cordoned = cordoned

    def set_holder(self, var holder: Optional[String]):
        """Names the holder of the cordon in force."""
        ref w = self._w[]
        w.holder = holder^

    def set_lease_secs(self, lease_secs: UInt64):
        """Sets the lease length the cordon in force has."""
        ref w = self._w[]
        w.lease_secs = lease_secs

    def set_id(self, id: String):
        """Sets the host the replies name."""
        ref w = self._w[]
        w.id = id.copy()

    def set_reading(self, var lease: Optional[String], leases: UInt64, releasing: Bool, var mark: Optional[String]):
        """Sets what the host reads: its lease, its lease count, whether it
        is releasing and its mark."""
        ref w = self._w[]
        w.lease = lease^
        w.leases = leases
        w.releasing = releasing
        w.mark = mark^

    def on(self, kind: Int, nth: Int, var effect: Effect):
        """Makes the `nth` call (from 0) of `kind` do `effect`."""
        ref w = self._w[]
        w.over_kinds.append(kind)
        w.over_nths.append(nth)
        w.over_effects.append(effect^)

    def slow(self, clock: ManualClock, ms: UInt64):
        """Makes every call take `ms` of `clock`, as a slow server does."""
        ref w = self._w[]
        w.latency_clock = Optional[ManualClock](clock.copy())
        w.latency_ms = ms

    def apply(self, edit: Int):
        """Changes what the server knows, as the `EDIT_*` `edit` says."""
        ref w = self._w[]
        if edit == EDIT_RELEASING:
            w.lease = None
            w.leases = 0
            w.releasing = True
        elif edit == EDIT_DRAINING:
            w.releasing = False
            w.mark = Optional[String](String("draining"))
        elif edit == EDIT_QUIET:
            w.mark = None
        elif edit == EDIT_LAPSE:
            w.cordoned = False
        elif edit == EDIT_OTHER_HOLDER:
            w.holder = Optional[String](String("someone"))
        else:
            w.holder = None

    def _enter(self, kind: Int, call: String) -> Optional[Effect]:
        """Takes the call: logs it, spends its time, and returns what it was
        told to do instead of the ordinary answer."""
        ref w = self._w[]
        if w.latency_clock:
            w.latency_clock.value().advance_ns(w.latency_ms * 1_000_000)
        var nth = 0
        for k in w.call_kinds:
            if k == kind:
                nth += 1
        w.calls.append(call.copy())
        w.call_kinds.append(kind)
        for i in range(len(w.over_kinds)):
            if w.over_kinds[i] == kind and w.over_nths[i] == nth:
                var found = w.over_effects[i].copy()
                _ = w.over_kinds.pop(i)
                _ = w.over_nths.pop(i)
                _ = w.over_effects.pop(i)
                return Optional[Effect](found^)
        return None

    def _effect(self, kind: Int, call: String) raises LeaseError -> Optional[String]:
        """The error or the name a call was told to give."""
        var told = self._enter(kind, call)
        if not told:
            return None
        if told.value()._fails:
            raise told.value()._why.copy()
        return Optional[String](told.value()._id.copy())

    def _reading(self, named: Optional[String]) -> HostReading:
        """The host as the server reads it, naming `named` when the call said
        to."""
        ref w = self._w[]
        var reading = HostReading.new(named.or_else(w.id.copy()))
        reading.session_started_ms = Optional[UInt64](UInt64(1))
        reading.leases = w.leases
        reading.lease = w.lease.copy()
        reading.releasing = w.releasing
        reading.mark = w.mark.copy()
        if w.cordoned:
            reading.cordon = Optional[CordonView](
                CordonView(
                    1_000_000 + w.lease_secs * 1000, Optional[UInt64](w.lease_secs * 1000), w.holder.copy()
                )
            )
        return reading^

    def cordon(mut self, lease_secs: UInt64) raises LeaseError -> Cordoned:
        """Cordons the host whoever asks."""
        var named = self._effect(KIND_CORDON, "cordon " + String(lease_secs))
        ref w = self._w[]
        var already = w.cordoned
        w.cordoned = True
        w.lease_secs = min(lease_secs, MAX_CORDON_SECS)
        return Cordoned(already, False, self._reading(named))

    def uncordon(mut self) raises LeaseError -> Uncordoned:
        """Lifts the cordon whoever asks."""
        var named = self._effect(KIND_UNCORDON, String("uncordon"))
        ref w = self._w[]
        var lifted = w.cordoned
        w.cordoned = False
        return Uncordoned(lifted, False, self._reading(named))

    def host(mut self) raises LeaseError -> HostReading:
        """Reads the host."""
        var named = self._effect(KIND_HOST, String("host"))
        return self._reading(named)

    def cordon_held(
        mut self, lease_secs: UInt64, holder: CordonHolder, take_over: Bool
    ) raises LeaseError -> Cordoned:
        """The rule of the server: with no cordon in force the request places
        one for its holder; the holder renews its own; another holder's is
        left as it is (`held_by_other`, and no change); a take-over makes the
        cordon in force the asker's."""
        var named = self._effect(KIND_CORDON, "cordon " + String(lease_secs))
        var name = String(holder.as_str())
        ref w = self._w[]
        var other = w.cordoned and not take_over and not (w.holder and w.holder.value() == name)
        var already = w.cordoned
        w.cordon_asks.append(name + " take_over=" + ("true" if take_over else "false"))
        if not other:
            w.cordoned = True
            w.holder = Optional[String](name^)
            w.lease_secs = min(lease_secs, MAX_CORDON_SECS)
        return Cordoned(already, other, self._reading(named))

    def uncordon_held(mut self, holder: CordonHolder) raises LeaseError -> Uncordoned:
        """Lifts the cordon when `holder` holds it."""
        var named = self._effect(KIND_UNCORDON, String("uncordon"))
        var name = String(holder.as_str())
        ref w = self._w[]
        var cordoned = w.cordoned
        var ours = w.holder and w.holder.value() == name
        w.uncordon_asks.append(name^)
        if ours:
            w.cordoned = False
            w.holder = None
        return Uncordoned(cordoned and ours, cordoned and not ours, self._reading(named))


struct _PaceWorld(Movable):
    """The clock, the waits and what a wait does."""

    var clock: ManualClock
    var waits: List[UInt64]
    var stop_at: Int
    var watched: Optional[Lines]
    var snapshots: List[String]
    var edit_leases: List[FakeLease]
    var edit_nths: List[Int]
    var edits: List[Int]

    def __init__(out self, stop_at: Int):
        self.clock = ManualClock()
        self.waits = List[UInt64]()
        self.stop_at = stop_at
        self.watched = None
        self.snapshots = List[String]()
        self.edit_leases = List[FakeLease]()
        self.edit_nths = List[Int]()
        self.edits = List[Int]()


struct FakePace(Pace, Copyable):
    """A clock moved by hand, and the stop request. Its copies share one
    world."""

    var _w: ArcPointer[_PaceWorld]

    def __init__(out self):
        """A clock at zero, no stop request, nothing done at a wait."""
        self._w = ArcPointer[_PaceWorld](_PaceWorld(-1))

    @staticmethod
    def stopping_at(nth: Int) -> FakePace:
        """A pace whose `nth` wait (from 0) ends at once saying `Stop`, with
        no time passing."""
        var pace = FakePace()
        pace._w[].stop_at = nth
        return pace^

    def clock(self) -> ManualClock:
        """The clock, for a fake that spends time of its own."""
        return self._w[].clock.copy()

    def waits(self) -> List[UInt64]:
        """The span of every wait, in milliseconds, in order."""
        return self._w[].waits.copy()

    def elapsed_ms(self) -> UInt64:
        """The time passed, in milliseconds."""
        return self._w[].clock.now_ns() // 1_000_000

    def watch(self, lines: Lines):
        """Takes a snapshot of `lines` at the end of each wait that passes."""
        ref w = self._w[]
        w.watched = Optional[Lines](lines.copy())

    def seen(self) -> List[String]:
        """The snapshots of the watched lines, one per wait that passed."""
        return self._w[].snapshots.copy()

    def at_wait(self, lease: FakeLease, nth: Int, edit: Int):
        """Applies `edit` to `lease` at the end of wait number `nth` (counted
        from 1), before the window goes on."""
        ref w = self._w[]
        w.edit_leases.append(lease.copy())
        w.edit_nths.append(nth)
        w.edits.append(edit)

    def now_ms(self) -> UInt64:
        """The clock, in milliseconds."""
        return self._w[].clock.now_ns() // 1_000_000

    def wait(mut self, ms: UInt64) -> Wake:
        """Passes `ms` on the clock and returns `Elapsed`, or, in the wait a
        stop request arrives in, records the span and returns `Stop`."""
        ref w = self._w[]
        var nth = len(w.waits)
        w.waits.append(ms)
        if w.stop_at == nth:
            return Wake.Stop
        w.clock.advance_ns(ms * 1_000_000)
        if w.watched:
            w.snapshots.append(w.watched.value().raw())
        var count = len(w.waits)
        for i in range(len(w.edits)):
            if w.edit_nths[i] == count:
                w.edit_leases[i].apply(w.edits[i])
        return Wake.Elapsed


struct Machine(Movable):
    """A fake machine: its platform, its programs and its files."""

    var platform: Platform
    """The operating system and architecture."""
    var commands: FakeCommands
    """The programs, and what they print."""
    var files: FakeFiles
    """The files."""

    def __init__(out self, var platform: Platform, var commands: FakeCommands, var files: FakeFiles):
        """A machine of the given parts."""
        self.platform = platform^
        self.commands = commands^
        self.files = files^

    def host_for[
        C: Connector
    ](deinit self, var connector: C, var pace: FakePace, var default_holder: String) -> Host[C, FakePace, FakeCommands, FakeFiles]:
        """The verb's host on this machine, as user 1000."""
        return Host[C, FakePace, FakeCommands, FakeFiles](
            self.platform^, self.commands^, self.files^, connector^, pace^, default_holder^, UInt32(1000)
        )

    def with_facts(var self, path: String, var facts: FileFacts) -> Machine:
        """This machine with the facts `facts` for the file `path`."""
        self.files = self.files^.with_facts(path, facts^)
        return self^

    def with_file(var self, path: String, text: String) -> Machine:
        """This machine with the file `path` holding `text`."""
        self.files = self.files^.with_file(path, text)
        return self^


comptime _MACHINE_ID = "3f0a6c1d9e8b4a7c92d1e5f60718293a"
comptime _PLATFORM_UUID = "7C9E1D52-3B4A-4F60-8A21-5D6E7F809AB1"
comptime _IOREG = "/usr/sbin/ioreg -rd1 -c IOPlatformExpertDevice"


def linux_machine() -> Machine:
    """A Linux host with a machine id."""
    return Machine(
        Platform(String("linux"), String("x86_64")),
        FakeCommands(),
        FakeFiles().with_file("/etc/machine-id", String(_MACHINE_ID) + "\n"),
    )


def mac_machine() -> Machine:
    """A Mac whose platform UUID `ioreg` prints."""
    var printed = (
        String("+-o Root  <class IORegistryEntry, id 0x100000100, retain 20>\n")
        + "  +-o J314sAP  <class IOPlatformExpertDevice, id 0x10000020f, registered, matched, active, busy 0 (97 ms),"
        " retain 40>\n"
        + "    {\n"
        + '      "IOPlatformUUID" = "'
        + String(_PLATFORM_UUID)
        + '"\n'
        + "    }\n"
    )
    return Machine(
        Platform(String("macos"), String("arm64")),
        FakeCommands().with_output(String(_IOREG), printed),
        FakeFiles(),
    )


def bare_machine() -> Machine:
    """A Linux host with no machine id."""
    return Machine(Platform(String("linux"), String("x86_64")), FakeCommands(), FakeFiles())


struct Seen(Copyable, Movable):
    """What the verb asked the connector for."""

    var server: String
    """The lease server."""
    var host_cert: String
    """The host's certificate file."""
    var host_key: String
    """The host's key file."""
    var ca_cert: Optional[String]
    """The certificate to trust, when one was named."""
    var host: String
    """The host asked for."""

    def __init__(
        out self,
        var server: String,
        var host_cert: String,
        var host_key: String,
        var ca_cert: Optional[String],
        var host: String,
    ):
        """What a connection asked for."""
        self.server = server^
        self.host_cert = host_cert^
        self.host_key = host_key^
        self.ca_cert = ca_cert^
        self.host = host^


struct Ran(Movable):
    """How a run of the verb ended."""

    var status: Int
    """The exit status."""
    var out: String
    """Standard output."""
    var err: String
    """Standard error."""
    var seen: List[Seen]
    """What the connector was asked for, in order."""

    def __init__(out self, status: Int, var out: String, var err: String, var seen: List[Seen]):
        """A run that ended as given."""
        self.status = status
        self.out = out^
        self.err = err^
        self.seen = seen^


struct _Fixed(Connector, Movable):
    """A connector that hands out the fake lease, or refuses."""

    comptime Wire = FakeLease

    var _lease: FakeLease
    var _refusal: Optional[JobError]

    def __init__(out self, lease: FakeLease, var refusal: Optional[JobError]):
        self._lease = lease.copy()
        self._refusal = refusal^

    def connect(mut self, at: Connection) raises JobError -> FakeLease:
        if self._refusal:
            raise self._refusal.value().copy()
        return self._lease.copy()


struct _Spy[C: Connector](Connector, Movable):
    """A connector that records what it is asked for and then asks `C`."""

    comptime Wire = Self.C.Wire

    var _inner: Self.C
    var _seen: ArcPointer[List[Seen]]

    def __init__(out self, var inner: Self.C, seen: ArcPointer[List[Seen]]):
        self._inner = inner^
        self._seen = seen

    def connect(mut self, at: Connection) raises JobError -> Self.C.Wire:
        self._seen[].append(
            Seen(at.server.copy(), at.host_cert.copy(), at.host_key.copy(), at.ca_cert.copy(), at.host.copy())
        )
        return self._inner.connect(at)


def drive_with[
    C: Connector
](flags: List[String], var machine: Machine, var connector: C, pace: FakePace, default_holder: String = String(DEFAULT_HOLDER)) -> Ran:
    """Runs `js-agent cordon` with `flags` (those after the verb) on `machine`
    through `connector` and `pace`, as user 1000."""
    var seen = ArcPointer[List[Seen]](List[Seen]())
    var host = machine^.host_for(_Spy[C](connector^, seen), pace.copy(), default_holder.copy())
    var args = List[String]()
    args.append(String("js-agent"))
    args.append(String("cordon"))
    for flag in flags:
        args.append(flag.copy())
    var out = String()
    var err = String()
    var status = run(args, out, err, host)
    return Ran(status, out^, err^, seen[].copy())


def drive_named(
    flags: List[String], var machine: Machine, lease: FakeLease, pace: FakePace, default_holder: String
) -> Ran:
    """`drive` with the holder name the entry point made given."""
    return drive_with(flags, machine^, _Fixed(lease, None), pace, default_holder)


def drive(flags: List[String], var machine: Machine, lease: FakeLease, pace: FakePace) -> Ran:
    """Runs `js-agent cordon` with `flags` on `machine` against `lease`."""
    return drive_with(flags, machine^, _Fixed(lease, None), pace)


def drive_refusing(flags: List[String], var machine: Machine, refusal: JobError, pace: FakePace) -> Ran:
    """Runs `js-agent cordon` with `flags` on `machine` with a connector that
    refuses with `refusal`."""
    return drive_with(flags, machine^, _Fixed(FakeLease(), Optional[JobError](refusal.copy())), pace)
