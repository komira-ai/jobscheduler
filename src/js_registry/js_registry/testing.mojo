# =============================================================================
# testing.mojo: test support for the registry (not part of the registry's use).
#
# The port of crates/js-registry/tests/support/mod.rs: the fixture the registry
# tests share, a deterministic session source, a clock a test moves, and a
# placer a test can tell to hold work on a host and that records what it was
# told. Production code does not import this module.
#
# Differences from Rust:
#   - The production placer of the fixture (`js_sched_placer::SchedPlacer`) is
#     a later step of the port. `TestPlacer` stands in for it: it holds work on
#     the hosts it is told to, and records each call the registry makes to it.
#     The tests that need the engine's picture of a host (`placed_on`) are not
#     ported with this step.
#   - A fixture's time is komira's `ManualClock`, which starts at the
#     milliseconds of Rust's `Timestamp::from_millis(1_000_000)` in
#     nanoseconds and advances in nanoseconds.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort
from std.testing import assert_equal

from clock import ManualClock
from js_types import (
    Admission as ClassAdmission,
    ClassId,
    HostId,
    ProviderId,
    ResourceClass,
    Resources,
    Shape,
    TextMap,
    Timestamp,
)
from js_types.sched.usage import NodeLoad
from js_wire import (
    DEFAULT_GRACE_MS,
    GpuDevice,
    Heartbeat,
    HeldRun,
    Hello,
    InstanceIdentity,
    Phase,
    ProtocolRange,
    SignedIdentity,
    Taint,
    Welcome,
    WireAccelerator,
    WireShape,
)

from ._eq import opt_taint_eq
from .config import ConfigError, PoolConfig
from .host_view import HostView
from .marks import Busy
from .credential import Credential
from .ordered import OrderedMap, set_insert, set_remove
from .placer import Placer
from .refusal import Refusal
from .registry import Registry
from .session import SequentialSessions

# The architecture the pool's shape names and every test host reports.
comptime ARCH: StaticString = "arm64"


def map(pairs: List[Tuple[String, String]]) -> TextMap:
    """A text map of `pairs`."""
    var out = TextMap()
    for pair in pairs:
        _ = out.insert(pair[0].copy(), pair[1].copy())
    return out^


def provider_id(text: String) -> ProviderId:
    """The provider id `text`; aborts when it is not one."""
    try:
        return ProviderId.new(text)
    except:
        abort("testing: a valid provider id")


def class_() -> ResourceClass:
    """The class of the fixture's pool: it books whole hosts."""
    try:
        return ResourceClass.new(ClassId.new("mac-host"), ClassAdmission.BookAll(), 0)
    except:
        abort("testing: a valid class id")


def resources(cpu_millis: UInt64, memory_bytes: UInt64, gpus: UInt64, gpu_class: Optional[String]) -> Resources:
    """The resources of the counts; aborts when the GPU class does not match
    the GPUs."""
    try:
        return Resources.new(cpu_millis, memory_bytes, gpus, gpu_class)
    except:
        abort("testing: resources whose GPU class matches their GPUs")


def pool_shape() -> Shape:
    """What the pool promises and books: 4 cores, 8 GiB, no GPU, macOS on
    `ARCH`."""
    var caps = TextMap()
    _ = caps.insert("os", "macos")
    _ = caps.insert("arch", String(ARCH))
    return Shape.new(resources(4000, UInt64(8) << 30, 0, Optional[String]()), caps^)


def config(max_machines: Int) -> PoolConfig:
    """The pool `builders` of up to `max_machines` hosts."""
    return PoolConfig.new(provider_id("builders"), class_(), pool_shape(), max_machines)


def cred(token: String) -> Credential:
    """The credential of a bearer token."""
    return Credential.of_token(token)


def host(name: String) -> HostId:
    """The host id `name`; aborts when it is not one."""
    try:
        return HostId.new(name)
    except:
        abort("testing: a valid host id")


def hello(name: String) -> Hello:
    """A hello a pool of `pool_shape` accepts: more than the pool promises, in
    pool `builders`, serving, on `ARCH`."""
    var caps = TextMap()
    _ = caps.insert("os", "macos")
    _ = caps.insert("arch", String(ARCH))
    var labels = TextMap()
    _ = labels.insert("rack", "r1")
    return Hello(
        ProtocolRange(1, 1),
        name.copy(),
        "builders",
        "0.1.0",
        Optional[InstanceIdentity](),
        WireShape(
            cpu_millis=8000,
            memory_bytes=UInt64(16) << 30,
            gpus=0,
            disk_bytes=0,
            gpu_class=Optional[String](),
            max_leases=Optional[UInt64](),
            accelerator=Optional[WireAccelerator](),
        ),
        caps^,
        List[GpuDevice](),
        labels^,
        Phase.Serving,
        List[HeldRun](),
        Optional[SignedIdentity](),
        Optional[String](),
        Optional[UInt64](),
        Optional[Bool](),
        Optional[Bool](),
        Optional[UInt64](),
    )


def heartbeat(name: String, epoch: UInt64) -> Heartbeat:
    """A serving heartbeat of `name` in `epoch` with no session."""
    return Heartbeat(name.copy(), epoch, String(), Phase.Serving)


struct _PlacerLog(Movable):
    """What a `TestPlacer` holds and has been told."""

    var held: List[HostId]
    var ups: List[HostId]
    var up_shapes: List[Shape]
    var reshaped: List[HostId]
    var reshaped_shapes: List[Shape]
    var heard: List[HostId]
    var readings: List[Optional[NodeLoad]]
    var jobs_hosts: List[HostId]
    var jobs: List[OrderedMap[String, UInt64]]
    var gone: List[HostId]
    var events: List[String]
    var kept: List[HostId]

    def __init__(out self):
        self.events = List[String]()
        self.kept = List[HostId]()
        self.held = List[HostId]()
        self.ups = List[HostId]()
        self.up_shapes = List[Shape]()
        self.reshaped = List[HostId]()
        self.reshaped_shapes = List[Shape]()
        self.heard = List[HostId]()
        self.readings = List[Optional[NodeLoad]]()
        self.jobs_hosts = List[HostId]()
        self.jobs = List[OrderedMap[String, UInt64]]()
        self.gone = List[HostId]()


struct TestPlacer(Placer):
    """A placer for tests: it holds work on the hosts it is told to (`hold`,
    `release`) and records each call the registry makes to it. A copy is the
    same placer."""

    var _log: ArcPointer[_PlacerLog]

    def __init__(out self):
        self._log = ArcPointer[_PlacerLog](_PlacerLog())

    def hold(self, host: HostId):
        """Holds work on `host` from now on."""
        ref log = self._log[]
        for h in log.held:
            if h == host:
                return
        log.held.append(host.copy())

    def release(self, host: HostId):
        """Holds no work on `host` any more."""
        ref log = self._log[]
        var kept = List[HostId]()
        for h in log.held:
            if h != host:
                kept.append(h.copy())
        log.held = kept^

    def host_up(self, host: HostId, shape: Shape):
        ref log = self._log[]
        log.ups.append(host.copy())
        log.up_shapes.append(shape.copy())
        log.events.append("up " + host.as_str() + " " + String(shape.resources().cpu_millis()))
        _ = set_insert(log.kept, host.copy())

    def host_reshaped(self, host: HostId, shape: Shape):
        ref log = self._log[]
        log.reshaped.append(host.copy())
        log.reshaped_shapes.append(shape.copy())
        var caps = shape.capabilities()
        var swap = caps.get("swap-bytes")
        var zswap = caps.get("zswap")
        log.events.append(
            "reshaped "
            + host.as_str()
            + " "
            + swap.or_else("-")
            + " "
            + zswap.or_else("-")
            + " "
            + String(shape.resources().memory_bytes() >> 30)
            + "GiB"
        )

    def heard(self, host: HostId, load: Optional[NodeLoad]):
        ref log = self._log[]
        log.heard.append(host.copy())
        log.readings.append(load.copy())
        var seq = String("-")
        if load:
            seq = String(load.value().seq)
        log.events.append("heard " + host.as_str() + " " + seq)

    def jobs_memory(self, host: HostId, memory: OrderedMap[String, UInt64]):
        ref log = self._log[]
        log.jobs_hosts.append(host.copy())
        log.jobs.append(memory.copy())

    def host_gone(self, host: HostId):
        ref log = self._log[]
        log.gone.append(host.copy())
        log.events.append("gone " + host.as_str())
        _ = set_remove(log.kept, host)

    def holds_work_on(self, host: HostId) -> Bool:
        ref log = self._log[]
        for h in log.held:
            if h == host:
                return True
        return False

    def ups(self) -> List[HostId]:
        """The hosts told as listed, in order."""
        ref log = self._log[]
        return log.ups.copy()

    def up_shapes(self) -> List[Shape]:
        """The shapes the hosts were told as listed with, in order."""
        ref log = self._log[]
        return log.up_shapes.copy()

    def reshaped(self) -> List[HostId]:
        """The hosts told as reshaped, in order."""
        ref log = self._log[]
        return log.reshaped.copy()

    def reshaped_shapes(self) -> List[Shape]:
        """The shapes of the reshaped calls, in order."""
        ref log = self._log[]
        return log.reshaped_shapes.copy()

    def heard_hosts(self) -> List[HostId]:
        """The hosts whose heartbeats were told, in order."""
        ref log = self._log[]
        return log.heard.copy()

    def readings(self) -> List[Optional[NodeLoad]]:
        """The load reading of each heartbeat told, in order."""
        ref log = self._log[]
        return log.readings.copy()

    def jobs_told(self) -> List[OrderedMap[String, UInt64]]:
        """The jobs' memory told, in order."""
        ref log = self._log[]
        return log.jobs.copy()

    def said(self) -> List[String]:
        """What the registry told, as one line each (`up <host> <cpu>`,
        `reshaped <host> <swap-bytes> <zswap> <memory>GiB`, `heard <host>
        <seq>`, `gone <host>`), in the order it told it; reading it empties
        the list."""
        ref log = self._log[]
        var out = log.events.copy()
        log.events = List[String]()
        return out^

    def hosts_kept(self) -> Int:
        """How many hosts the placer was told of and not told gone."""
        ref log = self._log[]
        return len(log.kept)

    def gone_hosts(self) -> List[HostId]:
        """The hosts told as gone, in order."""
        ref log = self._log[]
        return log.gone.copy()


struct _Issued(Movable):
    var hosts: List[String]
    var secrets: List[String]

    def __init__(out self):
        self.hosts = List[String]()
        self.secrets = List[String]()


struct Fixture(Movable):
    """A pool of up to `max_machines` hosts on a clock that moves only when a
    test says, with secrets from a deterministic source."""

    var registry: Registry[TestPlacer, SequentialSessions, ManualClock]
    var clock: ManualClock
    var placer: TestPlacer
    var _issued: ArcPointer[_Issued]

    def __init__(out self, var config: PoolConfig):
        """A fixture over `config`, set up as the server sets a registry up:
        it books each host's whole memory."""
        self.clock = ManualClock(UInt64(1_000_000) * 1_000_000)
        self.placer = TestPlacer()
        var booked = config^.booking_whole_memory()
        self.registry = Registry[TestPlacer, SequentialSessions, ManualClock](
            booked^, self.clock.copy(), SequentialSessions(), self.placer.copy()
        )
        self._issued = ArcPointer[_Issued](_Issued())

    def hello(self, hello: Hello, credential: Credential) raises Refusal -> Welcome:
        """Says hello through the registry and remembers the session secret
        issued, so `heartbeat` and `beat` can carry it."""
        var welcome = self.registry.hello(hello, credential)
        ref issued = self._issued[]
        issued.hosts.append(hello.host_id.copy())
        issued.secrets.append(welcome.session.copy())
        return welcome^

    def refused_hello(self, hello: Hello, credential: Credential) raises -> Refusal:
        """The refusal the registry gives `hello`; raises when it is admitted."""
        try:
            _ = self.registry.hello(hello, credential)
        except e:
            return e^
        raise Error("the hello was admitted")

    def refused_beat(self, heartbeat: Heartbeat, credential: Credential) raises -> Refusal:
        """The refusal the registry gives `heartbeat`; raises when it is
        taken."""
        try:
            _ = self.registry.heartbeat(heartbeat, credential)
        except e:
            return e^
        raise Error("the heartbeat was taken")

    def session(self, host: String) -> String:
        """The session secret last issued to `host` through this fixture."""
        ref issued = self._issued[]
        var at = len(issued.hosts)
        while at > 0:
            at -= 1
            if issued.hosts[at] == host:
                return issued.secrets[at].copy()
        return String()

    def heartbeat(self, host: String, epoch: UInt64) -> Heartbeat:
        """A heartbeat for `host` in `epoch` carrying the session last issued
        to it."""
        return Heartbeat(host.copy(), epoch, self.session(host), Phase.Serving)

    def over_pools(mut self, var first: PoolConfig, var more: List[PoolConfig]) raises ConfigError:
        """Replaces the registry by one over `first` and the pools `more`,
        with the same clock and placer and a fresh session source, each pool
        as the caller gives it."""
        self.registry = registry_of(self, first^, more^)

    def pass_grace(self):
        """Moves the clock past the grace period, so every host not heard from
        since is lost."""
        self.clock.advance_ns((DEFAULT_GRACE_MS + 1) * 1_000_000)

    def advance_ms(self, ms: UInt64):
        """Moves the clock on by `ms` milliseconds."""
        self.clock.advance_ns(ms * 1_000_000)

    def join(self, host: String, token: String) raises Refusal -> UInt64:
        """Admits `host` with `token`, answering its epoch."""
        return self.hello(hello(host), cred(token)).epoch

    def beat(self, host: String, epoch: UInt64) raises Refusal:
        """Sends a heartbeat of `host` in `epoch` with token `t`."""
        _ = self.registry.heartbeat(self.heartbeat(host, epoch), cred("t"))


def fixture_of(var config: PoolConfig) -> Fixture:
    """A fixture over `config`."""
    return Fixture(config^)


def fixture(max_machines: Int) -> Fixture:
    """A fixture of the pool `builders` of up to `max_machines` hosts."""
    return Fixture(config(max_machines))


def registry_of(
    fx: Fixture, var first: PoolConfig, var more: List[PoolConfig]
) raises ConfigError -> Registry[TestPlacer, SequentialSessions, ManualClock]:
    """A registry over the pools `first` and `more`, on the clock and with the
    placer of `fx` and a fresh session source."""
    return Registry[TestPlacer, SequentialSessions, ManualClock].with_pools(
        first^, more^, fx.clock.copy(), SequentialSessions(), fx.placer.copy()
    )


def host_view(fx: Fixture, name: String) raises -> HostView:
    """The listing's view of the host `name`; raises when the registry lists
    no such host."""
    var hosts = fx.registry.hosts()
    for view in hosts:
        if view.id == host(name):
            return view.copy()
    raise Error("the registry lists no host " + name)


def taint_of(reason: String) -> Taint:
    """A taint of `reason` that names no run and no check."""
    return Taint(reason.copy(), Optional[String](), Optional[String]())


def taint_with(reason: String, run: Optional[String], check: Optional[String]) -> Taint:
    """A taint of `reason` naming the run and the check given."""
    return Taint(reason.copy(), run.copy(), check.copy())


def same_taint(a: Optional[Taint], b: Optional[Taint]) -> Bool:
    """Whether both are empty, or both hold taints that agree field for
    field."""
    return opt_taint_eq(a, b)


def stamp(at: Optional[Timestamp]) -> String:
    """A time as its milliseconds, or `none`: the form the tests compare."""
    if at:
        return String(at.value().millis())
    return String("none")


def try_drain(fx: Fixture, name: String) -> Optional[Busy]:
    """What `drain` of the host `name` refused with; none when it took."""
    try:
        fx.registry.drain(host(name))
    except e:
        return Optional[Busy](e)
    return Optional[Busy]()


def try_retire(fx: Fixture, name: String) -> Optional[Busy]:
    """What `retire` of the host `name` refused with; none when it took."""
    try:
        fx.registry.retire(host(name))
    except e:
        return Optional[Busy](e)
    return Optional[Busy]()


def try_undrain(fx: Fixture, name: String) -> Optional[Busy]:
    """What `undrain` of the host `name` refused with; none when it took."""
    try:
        fx.registry.undrain(host(name))
    except e:
        return Optional[Busy](e)
    return Optional[Busy]()


def try_release(fx: Fixture, name: String) -> Optional[Busy]:
    """What `release_host` of the host `name` refused with; none when it
    took."""
    try:
        fx.registry.release_host(host(name))
    except e:
        return Optional[Busy](e)
    return Optional[Busy]()


def try_remove(fx: Fixture, name: String) -> Optional[Busy]:
    """What `remove` of the host `name` refused with; none when it took."""
    try:
        fx.registry.remove(host(name))
    except e:
        return Optional[Busy](e)
    return Optional[Busy]()


def busy_is(got: Optional[Busy], want: Busy) -> Bool:
    """Whether `got` is the refusal `want`."""
    return Bool(got) and got.value() == want


def mark_text(fx: Fixture, name: String) raises -> String:
    """The mark the listing shows for the host `name`, or `none`."""
    var mark = host_view(fx, name).mark
    if mark:
        return String(mark.value())
    return String("none")


def bound_taint(fx: Fixture, name: String) raises -> Optional[Taint]:
    """The taint the bindings a caller persists carry for the host `name`;
    raises when the bindings hold no such host."""
    var bound = fx.registry.bindings().get(host(name))
    if not bound:
        raise Error("the bindings hold no host " + name)
    return bound.value().taint()


def check_is(fx: Fixture, beat: Heartbeat, taint: Optional[Taint], cleared: Bool) raises -> Bool:
    """Whether `check_heartbeat` of `beat` names exactly `taint` and
    `cleared`."""
    var check = fx.registry.check_heartbeat(beat, cred("t"))
    return same_taint(check.taint, taint) and check.cleared == cleared


def caps_line(shape: Shape) -> String:
    """The capabilities of `shape` as `key=value` joined by commas, in key
    order."""
    var caps = shape.capabilities()
    var out = String()
    var first = True
    for key in caps.keys():
        if not first:
            out += ","
        first = False
        out += key + "=" + caps.get(key).value()
    return out^


def up_line(host: HostId, shape: Shape) -> String:
    """The line `Told` writes for a host told as listed: `up <host> <cpu>
    <capabilities>`."""
    return "up " + host.as_str() + " " + String(shape.resources().cpu_millis()) + " " + caps_line(shape)


struct Told(Movable):
    """What a `TestPlacer` was told as listed since this was last read, as the
    lines `up_line` writes."""

    var _placer: TestPlacer
    var _read: Int

    def __init__(out self, placer: TestPlacer):
        """A reader of `placer`'s listings from now on."""
        self._placer = placer.copy()
        self._read = len(placer.ups())

    def said(mut self) -> List[String]:
        """The hosts told as listed since the last call, one line each."""
        var ups = self._placer.ups()
        var shapes = self._placer.up_shapes()
        var out = List[String]()
        for i in range(self._read, len(ups)):
            out.append(up_line(ups[i], shapes[i]))
        self._read = len(ups)
        return out^


def kv(a: String, av: String, b: String = "", bv: String = "", c: String = "", cv: String = "") -> TextMap:
    """A text map of the pairs given; a pair with an empty key is left out."""
    var out = TextMap()
    _ = out.insert(a, av)
    if b != "":
        _ = out.insert(b, bv)
    if c != "":
        _ = out.insert(c, cv)
    return out^


def check_lines(got: List[String], want: List[String]) raises:
    """Asserts that `got` is exactly `want`."""
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def lines(one: String) -> List[String]:
    """A list of the one line."""
    var out = List[String]()
    out.append(one)
    return out^
