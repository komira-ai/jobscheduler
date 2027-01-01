# =============================================================================
# test_cold.mojo: `server.cold_cpu_millis` and `server.cold_memory_bytes` read
# from a configuration file and reaching the placement engine: the agent side
# assembled from the file as the server assembles it, one host of 88 cores and
# 251 GiB registered, and a pass over a queued job that names no CPU or memory.
# And `--cold-memory-bytes-on` and `--cold-cpu-millis-on`, the cold memory and
# CPU of the jobs of an operating system, over one Mac of 28 cores and 96 GiB.
# No listener is bound and no connection is made.
#
# The port of crates/js-lease-server/src/sched/cold_tests.rs: the eight tests
# the_file_s_cold_size_is_what_the_server_books_a_class_with_no_runs,
# the_flags_cold_size_is_what_the_server_books_a_class_with_no_runs,
# the_cold_flags_are_refused_out_of_range_and_without_a_pool,
# the_cold_memory_of_an_os_is_what_the_server_books_its_class_with_no_runs,
# the_cold_memory_of_an_os_is_refused_out_of_range_twice_and_without_a_pool,
# the_cold_cpu_of_an_os_is_what_the_server_books_its_class_with_no_runs,
# the_cold_cpu_of_an_os_is_refused_out_of_range_twice_and_without_a_pool and
# the_file_s_cold_cpu_and_memory_of_an_os_reach_the_agent_side.
#
# Differences from the Rust tests: the files are in memory (`_Files`: the
# client token and the configuration file), so no test writes a scratch file;
# a flag the parser refuses is read with `read_flags` beside the flags that must
# be given (`_base`), which does not change which refusal is first; the
# configuration the file gives is `load_config_file`; the agent side is the
# `testing_engine.Rig` over that configuration, which says its hello to the
# registry alone; `ColdOn` is the lists `AgentSetup.cold_memory_on` and
# `cold_cpu_on`, each sorted by operating system.
#
# Catches: keys read and then dropped on the way from the file to the engine,
# and a default taken from the host's size; flags read and then dropped, and a
# flag default other than the file's (a server started from its flags, as a
# farm's is, would book a quarter of the host); a cold size of no CPU, one under
# the estimator's least memory, and a flag accepted where nothing reads it (a
# flag given at its default is still given); the flag read and then dropped on
# the way to the engine, and an entry applied to the jobs of every system; Mac
# entries that change what the Linux hosts book; one entry silently taking the
# place of another; the file's per-system CPU read and then dropped.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobState, Needs, NewJob
from js_config.config import ServerConfig
from js_config.config_file import load_config_file
from js_config.flags import read_flags
from js_config.from_flags import config_from_flags, refuse_before_config
from js_config.refusal import BadValue
from js_config.secret import SecretFiles
from js_registry.testing import hello as said_hello
from js_types import Labels, ProviderId, Resources, TextMap
from js_wire import Hello, Phase

from js_server_passes.place import place_jobs
from js_server_passes.testing import spec
from js_server_passes.testing_engine import GIB, config_booted, config_of, rig_of

comptime MEMORY: UInt64 = 251 * GIB
comptime _TOKEN = "/p/client-token"
comptime _CONFIG = "/p/js.toml"
comptime VERSION = "0.1.0"


struct _Files(SecretFiles, Copyable, Movable):
    """The files of a start: the client token and the configuration file."""

    var config: String

    def __init__(out self, config: String):
        self.config = config.copy()

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        if path != _TOKEN and path != "/p/token":
            raise BadValue(path + ": No such file or directory (os error 2)")
        var out = List[UInt8]()
        for b in (String("t") * 40).as_bytes():
            out.append(b)
        return out^

    def read_plain(self, path: String) raises BadValue -> String:
        if path == _CONFIG:
            return self.config.copy()
        raise BadValue(String("No such file or directory (os error 2)"))


def _file_text(extra: String) -> String:
    """A configuration file of a joined pool `farm` of hosts of 88 cores and
    251 GiB, its `[server]` table ending with `extra`."""
    return (
        String('[server]\nstate_file = "/p/leases.toml"\nboot = "initialise"\nclient_token_file = "')
        + _TOKEN
        + '"\nagent_listen = "127.0.0.2:0"\n'
        + extra
        + '\n\n[[pool]]\nkind = "joined"\nname = "farm"\nclass = "farm-host"\nexec = "none"\nmax_machines = 1\n'
        + "shape = { cpu_millis = 88000, memory_bytes = "
        + String(MEMORY)
        + ' }\ncapabilities = { arch = "x86_64" }\n'
    )


def _file_config(extra: String) raises -> ServerConfig:
    """The configuration of the file whose `[server]` table ends with `extra`."""
    return load_config_file(String(_CONFIG), _Files(_file_text(extra)))


def _farm_pool() -> String:
    """The agent pool `farm` of `--agent-pool-config`: hosts of 88 cores and
    251 GiB."""
    return (
        '\nname = "farm"\nclass = "farm-host"\nmax_machines = 1\n\n[shape]\ncpu_millis = 88000\n'
        + 'memory_bytes = 269509197824\n\n[capabilities]\narch = "x86_64"\n'
    )


def _mac_pool() -> String:
    """The agent pool `macs` of `--agent-pool-config`: Macs of 28 cores and
    96 GiB."""
    return (
        '\nname = "macs"\nclass = "farm-host"\nmax_machines = 1\n\n[shape]\ncpu_millis = 28000\n'
        + 'memory_bytes = 103079215104\n\n[capabilities]\narch = "arm64"\nos = "macos"\n'
    )


struct _Platform(Copyable, Movable):
    """The host a test registers and what its job names: its pool, its CPU and
    memory, its capabilities, and the `os` the job's constraints give."""

    var pool: String
    var cpu_millis: UInt64
    var memory_bytes: UInt64
    var arch: String
    var os: Optional[String]

    def __init__(
        out self, pool: String, cpu_millis: UInt64, memory_bytes: UInt64, arch: String, os: Optional[String]
    ):
        self.pool = pool.copy()
        self.cpu_millis = cpu_millis
        self.memory_bytes = memory_bytes
        self.arch = arch.copy()
        self.os = os.copy()


def _farm() -> _Platform:
    """A farm host of the pool `farm`, whose job names no `os`."""
    return _Platform("farm", 88_000, MEMORY, "x86_64", None)


def _mac() -> _Platform:
    """A Mac of the pool `macs`, whose job names `os` `macos`."""
    return _Platform("macs", 28_000, 96 * GIB, "arm64", Optional[String]("macos"))


def _hello(on: _Platform) -> Hello:
    """The hello of `h1` on the platform `on`."""
    var said = said_hello("h1")
    said.pool = on.pool.copy()
    said.agent_version = String("0.1.0")
    said.shape.cpu_millis = on.cpu_millis
    said.shape.memory_bytes = on.memory_bytes
    said.shape.gpus = 0
    var caps = TextMap()
    _ = caps.insert("arch", on.arch)
    if on.os:
        _ = caps.insert("os", on.os.value())
    said.capabilities = caps^
    said.labels = TextMap()
    said.phase = Phase.Serving
    return said^


def _share(cpu_millis: UInt64, memory_bytes: UInt64) -> Booked:
    """A share booking of `cpu_millis` and `memory_bytes`."""
    return Booked.shape(cpu_millis, memory_bytes, 0, 0, 0)


def _booking_of(config: ServerConfig, on: _Platform) raises -> Booked:
    """What the agent side assembled from `config` books for a queued job that
    names no CPU or memory (and the `os` of `on`) and whose class has no runs,
    on its one registered host, of `on`."""
    var r = rig_of(config, Optional[List[ProviderId]]())
    r.hello(_hello(on))
    var job = spec(None)
    job.needs = Needs.shape(Resources.new(0, 0, 0, Optional[String]()))
    var labels = TextMap()
    _ = labels.insert("size-class", "kbf.cargo-test.a")
    job.labels = Labels.from_caller(labels)
    job.constraints.os = on.os.copy()
    var id = JobId.parse("job-a")
    _ = r.jobs[].insert_queued(NewJob(id=Optional[JobId](id.copy()), spec=job^, priority=0, client=None))
    _ = place_jobs(r.agents)
    assert_true(r.jobs[].get_job(id).value().state == JobState.Placed)
    return r.jobs[].get_allocation(id).value().booked.copy()


def _cold_booking(extra: String) raises -> Booked:
    """What the server whose file ends its `[server]` table with `extra` books
    for a queued job that names no CPU or memory and whose class has no runs, on
    its one registered host."""
    return _booking_of(_file_config(extra), _farm())


def _flag_booking(extra: List[String]) raises -> Booked:
    """What the server started with the flags of `config_of` over `FARM_POOL`
    and `extra` books, as `_cold_booking`."""
    return _booking_of(config_of(_farm_pool(), extra), _farm())


def _mac_flag_booking(extra: List[String]) raises -> Booked:
    """What the server started with the flags of `config_of` over `MAC_POOL`
    and `extra` books for a `macos` job, as `_flag_booking`."""
    return _booking_of(config_of(_mac_pool(), extra), _mac())


def _same(got: Booked, want: Booked) raises:
    assert_true(got == want, "the booking is not the one wanted")


def _flags(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _joined(*parts: List[String]) -> List[String]:
    var out = List[String]()
    for part in parts:
        for item in part:
            out.append(item.copy())
    return out^


def _slice(items: List[String], begin: Int, end: Int) -> List[String]:
    var out = List[String]()
    for i in range(begin, end):
        out.append(items[i].copy())
    return out^


def _base() -> List[String]:
    """The flags that must be given when `--config` is not."""
    return _flags("--state-file=a", "--boot=initialise", "--token-file=c")


def _refusal(extra: List[String]) -> String:
    """The text of the refusal of the required flags and `extra`; `accepted`
    when read."""
    try:
        _ = read_flags(_joined(_base(), extra), String(VERSION))
    except e:
        return e.text.copy()
    return String("accepted")


def _no_pool(flag: String, value: String) raises -> String:
    """What a start with `flag` set to `value` and no `--agent-pool-config` is
    refused with."""
    var args = _flags(
        "--state-file=/p/leases.toml", "--boot=initialise", "--token-file=/p/token", flag + "=" + value
    )
    var flags = read_flags(args, String(VERSION))
    try:
        refuse_before_config(flags)
        _ = config_from_flags(flags, _Files(String()))
    except e:
        return String(e)
    return String("accepted")


def test_the_file_s_cold_size_is_what_the_server_books_a_class_with_no_runs() raises:
    var farm = "cold_cpu_millis = 2000\ncold_memory_bytes = 8589934592"
    _same(_cold_booking(farm), _share(2000, 8 * GIB))
    _same(_cold_booking(""), _share(22_000, 4 * GIB))
    var memory = "cold_memory_bytes = 8589934592"
    _same(_cold_booking(memory), _share(22_000, 8 * GIB))


def test_the_flags_cold_size_is_what_the_server_books_a_class_with_no_runs() raises:
    var both = _flags("--cold-cpu-millis", "2000", "--cold-memory-bytes", "8589934592")
    _same(_flag_booking(both), _share(2000, 8 * GIB))
    var cpu = _flags("--cold-cpu-millis", "2000")
    _same(_flag_booking(cpu), _share(2000, 4 * GIB))
    _same(_flag_booking(List[String]()), _share(22_000, 4 * GIB))


def test_the_cold_flags_are_refused_out_of_range_and_without_a_pool() raises:
    var refused = List[Tuple[String, String]]()
    refused.append(("--cold-cpu-millis", "249"))
    refused.append(("--cold-cpu-millis", "4294967296"))
    refused.append(("--cold-cpu-millis", "-1"))
    refused.append(("--cold-cpu-millis", "2k"))
    refused.append(("--cold-memory-bytes", "1073741823"))
    refused.append(("--cold-memory-bytes", "8GiB"))
    for pair in refused:
        var given = pair[0] + "=" + pair[1]
        var said = _refusal(_flags(given))
        assert_true(("'" + pair[0] + " <") in said, given + ": " + said)
    var needing = List[Tuple[String, String]]()
    needing.append(("--cold-cpu-millis", "2000"))
    needing.append(("--cold-memory-bytes", "8589934592"))
    needing.append(("--cold-cpu-millis", "22000"))
    needing.append(("--cold-memory-bytes", "4294967296"))
    for pair in needing:
        assert_equal(_no_pool(pair[0], pair[1]), pair[0] + ": requires --agent-pool-config")


def test_the_cold_memory_of_an_os_is_what_the_server_books_its_class_with_no_runs() raises:
    var shared = _flags("--cold-cpu-millis", "4000", "--cold-memory-bytes", "17179869184")
    var on_macs = _joined(shared, _flags("--cold-memory-bytes-on", "macos=4294967296"))
    _same(_mac_flag_booking(on_macs), _share(4000, 4 * GIB))
    _same(_mac_flag_booking(shared), _share(4000, 16 * GIB))
    var on_linux = _joined(shared, _flags("--cold-memory-bytes-on", "linux=4294967296"))
    _same(_mac_flag_booking(on_linux), _share(4000, 16 * GIB))


def test_the_cold_memory_of_an_os_is_refused_out_of_range_twice_and_without_a_pool() raises:
    var bad = List[Tuple[String, String]]()
    bad.append(("macos", "must be OS=BYTES, such as macos=4294967296"))
    bad.append(("=4294967296", "the operating system is empty"))
    bad.append(("macos=1073741823", "macos: 1073741823 is below the least, 1073741824 (1 GiB)"))
    bad.append(("macos=4GiB", '"4GiB" is not a whole number of bytes'))
    for pair in bad:
        var said = _refusal(_flags("--cold-memory-bytes-on=" + pair[0]))
        assert_true("'--cold-memory-bytes-on <OS=BYTES>'" in said, pair[0] + ": " + said)
        assert_true(pair[1] in said, pair[0] + ": " + said)
    var twice = _flags(
        "--cold-memory-bytes-on", "macos=4294967296", "--cold-memory-bytes-on", "macos=8589934592"
    )
    var said = String()
    try:
        _ = config_booted(_mac_pool(), twice, "initialise")
    except e:
        said = String(e)
    assert_equal(said, "--cold-memory-bytes-on: macos is given twice")
    assert_equal(
        _no_pool("--cold-memory-bytes-on", "macos=4294967296"),
        "--cold-memory-bytes-on: requires --agent-pool-config",
    )


def test_the_cold_cpu_of_an_os_is_what_the_server_books_its_class_with_no_runs() raises:
    # The Mac's cold size this server sets beside a server-wide 4 cores and 16
    # GiB: one core and 4 GiB for `macos`.
    var mac_cold = _flags(
        "--cold-cpu-millis",
        "4000",
        "--cold-memory-bytes",
        "17179869184",
        "--cold-memory-bytes-on",
        "macos=4294967296",
        "--cold-cpu-millis-on",
        "macos=1000",
    )
    _same(_mac_flag_booking(mac_cold), _share(1000, 4 * GIB))
    var cpu_only = _joined(_slice(mac_cold, 0, 4), _slice(mac_cold, 6, 8))
    _same(_mac_flag_booking(cpu_only), _share(1000, 16 * GIB))
    var on_linux = _joined(_slice(mac_cold, 0, 4), _flags("--cold-cpu-millis-on", "linux=1000"))
    _same(_mac_flag_booking(on_linux), _share(4000, 16 * GIB))
    _same(_flag_booking(_slice(mac_cold, 0, 4)), _share(4000, 16 * GIB))
    _same(_flag_booking(mac_cold), _share(4000, 16 * GIB))


def test_the_cold_cpu_of_an_os_is_refused_out_of_range_twice_and_without_a_pool() raises:
    var range_text = "is not from 250 (a quarter core) to 4294967295"
    var bad = List[Tuple[String, String]]()
    bad.append(("macos", "must be OS=MILLIS, such as macos=1000"))
    bad.append(("=1000", "the operating system is empty"))
    bad.append(("macos=249", "macos: 249 " + range_text))
    bad.append(("macos=4294967296", "macos: 4294967296 " + range_text))
    bad.append(("macos=1000m", '"1000m" is not a whole number of millicores'))
    for pair in bad:
        var said = _refusal(_flags("--cold-cpu-millis-on=" + pair[0]))
        assert_true("'--cold-cpu-millis-on <OS=MILLIS>'" in said, pair[0] + ": " + said)
        assert_true(pair[1] in said, pair[0] + ": " + said)
    var twice = _flags("--cold-cpu-millis-on", "macos=1000", "--cold-cpu-millis-on", "macos=2000")
    var said = String()
    try:
        _ = config_booted(_mac_pool(), twice, "initialise")
    except e:
        said = String(e)
    assert_equal(said, "--cold-cpu-millis-on: macos is given twice")
    assert_equal(
        _no_pool("--cold-cpu-millis-on", "macos=1000"),
        "--cold-cpu-millis-on: requires --agent-pool-config",
    )


def test_the_file_s_cold_cpu_and_memory_of_an_os_reach_the_agent_side() raises:
    var extra = "cold_cpu_millis_on = { macos = 1000 }\ncold_memory_bytes_on = { macos = 4294967296 }"
    var config = _file_config(extra)
    assert_equal(len(config.agents.cold_cpu_on), 1)
    assert_equal(config.agents.cold_cpu_on[0].os, "macos")
    assert_equal(config.agents.cold_cpu_on[0].value, UInt64(1000))
    assert_equal(len(config.agents.cold_memory_on), 1)
    assert_equal(config.agents.cold_memory_on[0].os, "macos")
    assert_equal(config.agents.cold_memory_on[0].value, 4 * GIB)
    var none = _file_config("")
    assert_equal(len(none.agents.cold_cpu_on), 0)
    assert_equal(len(none.agents.cold_memory_on), 0)


def main() raises:
    test_the_file_s_cold_size_is_what_the_server_books_a_class_with_no_runs()
    test_the_flags_cold_size_is_what_the_server_books_a_class_with_no_runs()
    test_the_cold_flags_are_refused_out_of_range_and_without_a_pool()
    test_the_cold_memory_of_an_os_is_what_the_server_books_its_class_with_no_runs()
    test_the_cold_memory_of_an_os_is_refused_out_of_range_twice_and_without_a_pool()
    test_the_cold_cpu_of_an_os_is_what_the_server_books_its_class_with_no_runs()
    test_the_cold_cpu_of_an_os_is_refused_out_of_range_twice_and_without_a_pool()
    test_the_file_s_cold_cpu_and_memory_of_an_os_reach_the_agent_side()
    print("test_cold: PASS")
