# =============================================================================
# facts.mojo: what the host is: its CPUs, memory, GPUs and machine identity,
# read through two seams.
#
# The port of crates/js-agent/src/facts.rs (`detect` and its parsers),
# crates/js-agent/src/facts/apple.rs (the `system_profiler` parse) and the host
# figures of crates/js-agent/src/usage/host.rs (`host_swap_bytes`, `host_zswap`,
# `host_compressor`, `parse_compressor_config`,
# `parse_meminfo_swap_total_bytes`).
#
# The seams are komira's `hostkeeper_hook.CommandRunner` (the only place a
# program is started) and this package's `FileReader` (the only place a file is
# read), so a test feeds recorded output instead of touching the machine. The
# Rust `SystemCommands` (starting programs, with its bounds) is not ported:
# starting programs stays with the caller, as `js_supervise` leaves the start
# of a supervisor to its caller. A Mac's Metal devices are given by the caller
# as a list of names (`metal`).
#
# Nothing here is invented: a probe that fails or prints something unreadable
# is an error, and for the GPU probe (which is allowed to fail) the host
# offers no GPU and says why, in a warning.
#
# Differences from Rust: when `getconf` fails the standard library's logical
# core count stands in; the Rust branch where the standard library cannot
# count either ("the standard library cannot count them either") does not
# exist in Mojo, whose count is not fallible. A member named twice in the
# `system_profiler` JSON reads as its LAST value, as serde's map does.
# =============================================================================

from std.sys.info import CompilationTarget, num_logical_cores

from crypto import hex_lower, sha256
from hostkeeper_hook import CommandRunner, RunFailed
from json import JsonValue, parse_json_value

from js_caps import APPLE_M
from js_wire import GpuDevice, Hello, HeldRun, Phase, ProtocolRange, ValidationError, WireAccelerator, WireShape
from js_types import TextMap

from .cgroup import cpu_millis as cgroup_cpu_millis
from .cgroup import memory_bytes as cgroup_memory_bytes
from .cgroup import warning as cgroup_warning
from .seams import FileReader, ReadFailed
from .text import rust_lines, rust_trim

# The helper programs, each by the absolute path it has on a stock system,
# never by a bare name looked up on a `PATH` the agent inherited.
comptime GETCONF: StaticString = "/usr/bin/getconf"
"""`getconf`, which counts the online CPUs."""
comptime NVIDIA_SMI: StaticString = "/usr/bin/nvidia-smi"
"""`nvidia-smi`, which lists the NVIDIA GPUs."""
comptime SYSCTL: StaticString = "/usr/sbin/sysctl"
"""`sysctl`, which sizes a Mac's memory and reads its compressor."""
comptime SYSTEM_PROFILER: StaticString = "/usr/sbin/system_profiler"
"""`system_profiler`, which lists a Mac's display adapters."""
comptime IOREG: StaticString = "/usr/sbin/ioreg"
"""`ioreg`, which prints a Mac's platform UUID."""
comptime DF: StaticString = "/bin/df"
"""`df`, which sizes the free space of a volume."""

comptime PROC_MEMINFO: StaticString = "/proc/meminfo"
"""The kernel's memory accounting of the host."""
comptime ZSWAP_ENABLED: StaticString = "/sys/module/zswap/parameters/enabled"
"""The kernel's switch for zswap: `Y` when the compressed swap cache is on."""
comptime MACHINE_ID: StaticString = "/etc/machine-id"
"""The id a Linux installation was given."""

comptime GIB: UInt64 = 1 << 30
"""The bytes of one GiB."""
comptime APPLE_GPU_CLASS: StaticString = APPLE_M
"""The GPU class an Apple GPU is reported under: the alias table's Apple
family."""

comptime _U64_MAX: UInt64 = 0xFFFF_FFFF_FFFF_FFFF
comptime _U32_MAX: UInt64 = 0xFFFF_FFFF
comptime _HOST_ID_SALT: StaticString = "js-agent host id v1"


struct ProbeFailed(Copyable, Movable, Writable):
    """Why a probe of the host failed: the text the operator reads."""

    var message: String
    """The reason, in words."""

    def __init__(out self, var message: String):
        """The failure `message`."""
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct Platform(Copyable, Equatable, Movable):
    """The operating system and CPU architecture the agent runs on, as the
    capability values `os` and `arch` report them."""

    var os: String
    """`macos`, `linux`, ..."""
    var arch: String
    """`arm64`, `x86_64`, ...: the architecture in the one spelling."""

    def __init__(out self, var os: String, var arch: String):
        """The platform `os` and `arch`."""
        self.os = os^
        self.arch = arch^

    @staticmethod
    def current() -> Self:
        """The platform this binary was built for: `macos` or `linux`, and
        `x86_64` or `arm64`."""
        var os = String("linux")
        comptime if CompilationTarget.is_macos():
            os = String("macos")
        var arch = String("arm64")
        comptime if CompilationTarget.is_x86():
            arch = String("x86_64")
        return Self(os^, arch^)

    def is_macos(self) -> Bool:
        """Whether this is a Mac."""
        return self.os == "macos"

    def __eq__(self, other: Self) -> Bool:
        return self.os == other.os and self.arch == other.arch


@fieldwise_init
struct Gpus(Copyable, Movable):
    """The GPUs a probe found."""

    var count: UInt64
    """How many whole GPUs the host has."""
    var class_: Optional[String]
    """Their class, present exactly when `count` is above zero."""
    var devices: List[GpuDevice]
    """One entry per GPU when the probe can tell them apart (an NVIDIA host);
    empty for an Apple GPU, which has no identity the probe reads."""

    @staticmethod
    def none() -> Self:
        """No GPU."""
        return Self(0, None, List[GpuDevice]())

    def accelerator(self) -> Optional[WireAccelerator]:
        """The accelerator these GPUs make, as `accelerator` reports it for
        the detected class."""
        return accelerator(self.class_.copy(), self.count, self.devices)


@fieldwise_init
struct Detected(Copyable, Movable):
    """What a host has, before the operator's flags lower any of it."""

    var cpu_millis: UInt64
    """Thousandths of a CPU core."""
    var memory_bytes: UInt64
    """Bytes of memory."""
    var gpus: Gpus
    """The GPUs, none when the probe failed."""
    var swap_bytes: Optional[UInt64]
    """Bytes of swap, never room: `host_swap_bytes`."""
    var zswap: Optional[Bool]
    """Whether zswap is on: `host_zswap`."""
    var compressor: Optional[Bool]
    """Whether a Mac's compressor and swap are active: `host_compressor`."""
    var warnings: List[String]
    """Things worth the operator's attention, such as a failed GPU probe."""


# ----------------------------------------------------------------------------
# Small text rules of Rust the parsers lean on.
# ----------------------------------------------------------------------------


def _parse_u64(text: String) -> Optional[UInt64]:
    """Rust `str::parse::<u64>`: an optional leading `+`, then at least one
    ASCII digit and nothing else; None on overflow."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var at = 0
    if n > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at == n:
        return None
    var value = UInt64(0)
    while at < n:
        var b = bytes[at]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        var digit = UInt64(b - UInt8(ord("0")))
        if value > (_U64_MAX - digit) // 10:
            return None
        value = value * 10 + digit
        at += 1
    return Optional[UInt64](value)


def _saturating_mul(a: UInt64, b: UInt64) -> UInt64:
    """`u64::saturating_mul`."""
    if a != 0 and b > _U64_MAX // a:
        return _U64_MAX
    return a * b


def _trim_end_matches(text: String, suffix: String) -> String:
    """`str::trim_end_matches(suffix)`: the text without every repeat of
    `suffix` at its end."""
    var out = text.copy()
    var n = suffix.byte_length()
    if n == 0:
        return out^
    while out.endswith(suffix):
        out = String(out[byte = 0 : out.byte_length() - n])
    return out^


def _is_space(code: UInt32) -> Bool:
    """`char::is_whitespace`: the Unicode `White_Space` property."""
    return (
        (code >= 0x09 and code <= 0x0D)
        or code == 0x20
        or code == 0x85
        or code == 0xA0
        or code == 0x1680
        or (code >= 0x2000 and code <= 0x200A)
        or code == 0x2028
        or code == 0x2029
        or code == 0x202F
        or code == 0x205F
        or code == 0x3000
    )


def _words(text: String) -> List[String]:
    """`str::split_whitespace`: the runs of text between whitespace."""
    var out = List[String]()
    var word = String()
    var inside = False
    for c in text.codepoints():
        var code = c.to_u32()
        if _is_space(code):
            if inside:
                out.append(word.copy())
                word = String()
                inside = False
        else:
            word += chr(Int(code))
            inside = True
    if inside:
        out.append(word^)
    return out^


def _split_on(text: String, sep: UInt8) -> List[String]:
    """`str::split(char)` for an ASCII separator: every piece, empty ones
    included (the empty text is one empty piece)."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == sep:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte = start :]))
    return out^


def number(text: String, what: String) raises ProbeFailed -> UInt64:
    """A number printed alone on a line: `text` trimmed, read as a `u64`.

    Raises:
        `ProbeFailed` `<what> did not print a number`.
    """
    var parsed = _parse_u64(rust_trim(text))
    if not parsed:
        raise ProbeFailed(what + " did not print a number")
    return parsed.value()


# ----------------------------------------------------------------------------
# The accelerator and the GPU probes.
# ----------------------------------------------------------------------------


def accelerator(
    class_: Optional[String], count: UInt64, devices: List[GpuDevice]
) -> Optional[WireAccelerator]:
    """The accelerator a host reports for `count` GPUs of `class_` with these
    `devices`: the class resolved through the alias table (the canonical
    family, and the class as the variant spelling when it is not the family
    itself), the count, and the least memory of any device as the measured
    memory per device (never the sum, never the largest). None when there is
    no class, or the class is not a model name."""
    var shape = WireShape(0, 0, count, 0, class_.copy(), None, None)
    return shape.wire_accelerator(devices)


def class_of(model: String) -> Optional[String]:
    """A GPU class from a model name: lower case words joined by `-`, so
    `NVIDIA A100-SXM4-80GB` is `nvidia-a100-sxm4-80gb`. None when the name
    holds no ASCII letter or digit."""
    var words = List[String]()
    var word = List[UInt8]()
    var bytes = model.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
            word.append(b + UInt8(32))
        elif (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (b >= UInt8(ord("0")) and b <= UInt8(ord("9"))):
            word.append(b)
        elif len(word) > 0:
            words.append(String(unsafe_from_utf8=Span(word)))
            word = List[UInt8]()
    if len(word) > 0:
        words.append(String(unsafe_from_utf8=Span(word)))
    if len(words) == 0:
        return None
    var joined = String()
    for i in range(len(words)):
        if i > 0:
            joined += "-"
        joined += words[i]
    return Optional[String](joined^)


def _device(line: String) raises ProbeFailed -> GpuDevice:
    """One `nvidia-smi` line: `index, uuid, name, memory.total` (MiB)."""
    var fields = _split_on(line, UInt8(ord(",")))
    for i in range(len(fields)):
        fields[i] = rust_trim(fields[i])
    if len(fields) != 4:
        raise ProbeFailed("nvidia-smi printed a line of " + String(len(fields)) + " fields, not 4")
    var index = _parse_u64(fields[0])
    var mib = _parse_u64(fields[3])
    if not index or not mib or index.value() > _U32_MAX:
        raise ProbeFailed("nvidia-smi printed an index or memory size that is no number")
    return GpuDevice(
        UInt32(index.value()),
        fields[1].copy(),
        fields[2].copy(),
        _saturating_mul(mib.value(), 1024 * 1024),
    )


def one_model(var devices: List[GpuDevice]) raises ProbeFailed -> Gpus:
    """The GPUs of `devices`, which must all be of one model: the wire states
    one class for the host. No device is no GPU.

    Raises:
        `ProbeFailed` `a GPU model name holds no letter or digit` or `the GPUs
        are of more than one model`.
    """
    var named = List[String]()
    var unnamed = False
    for i in range(len(devices)):
        var class_ = class_of(devices[i].model)
        if not class_:
            unnamed = True
            continue
        var seen = False
        for j in range(len(named)):
            if named[j] == class_.value():
                seen = True
        if not seen:
            named.append(class_.value().copy())
    var kinds = len(named)
    if unnamed:
        kinds += 1
    if kinds == 0:
        return Gpus.none()
    if kinds == 1:
        if unnamed:
            raise ProbeFailed("a GPU model name holds no letter or digit")
        var count = UInt64(len(devices))
        return Gpus(count, Optional[String](named[0].copy()), devices^)
    raise ProbeFailed("the GPUs are of more than one model")


def nvidia(text: String) raises ProbeFailed -> Gpus:
    """The GPUs in `nvidia-smi --query-gpu=index,uuid,name,memory.total
    --format=csv,noheader,nounits` (memory in MiB). Every GPU must be of one
    model.

    Raises:
        `ProbeFailed` for a line of other than four fields, an index or
        memory that is no number, a model with no letter or digit, or more
        than one model.
    """
    var devices = List[GpuDevice]()
    for line in rust_lines(text):
        if rust_trim(line).byte_length() == 0:
            continue
        devices.append(_device(line))
    return one_model(devices^)


def _member(value: JsonValue, key: String) -> Optional[JsonValue]:
    """The LAST member of the JSON object `value` named `key` (serde's map
    keeps the last of a repeated name); None for a value that is no object."""
    var found = Optional[JsonValue]()
    if not value.is_object():
        return found^
    try:
        for i in range(value.num_members()):
            if value.key_at(i) == key:
                found = Optional[JsonValue](value.value_at(i))
    except:
        pass
    return found^


def _is_apple(adapter: JsonValue) -> Bool:
    """Whether a display adapter's `spdisplays_vendor` names Apple."""
    var vendor = _member(adapter, "spdisplays_vendor")
    if not vendor or not vendor.value().is_string():
        return False
    try:
        return vendor.value().as_string().find("Apple") >= 0
    except:
        return False


def apple(text: String, metal: List[String]) raises ProbeFailed -> Gpus:
    """The Apple GPUs in `system_profiler SPDisplaysDataType -json`: one for
    each display adapter whose vendor is Apple; when there is none, one for
    each name in `metal` (the Metal devices of the machine) that begins with
    `Apple`. A Mac with another vendor's GPU offers none.

    Raises:
        `ProbeFailed` `system_profiler printed no JSON` or `system_profiler
        printed no SPDisplaysDataType list`.
    """
    var json = JsonValue.null()
    try:
        json = parse_json_value(text)
    except:
        raise ProbeFailed("system_profiler printed no JSON")
    var adapters = _member(json, "SPDisplaysDataType")
    if not adapters or not adapters.value().is_array():
        raise ProbeFailed("system_profiler printed no SPDisplaysDataType list")
    var count = UInt64(0)
    try:
        for i in range(adapters.value().array_len()):
            if _is_apple(adapters.value().element_at(i)):
                count += 1
    except:
        pass
    if count == 0:
        for i in range(len(metal)):
            if metal[i].startswith("Apple"):
                count += 1
    var class_ = Optional[String]()
    if count > 0:
        class_ = Optional[String](String(APPLE_GPU_CLASS))
    return Gpus(count, class_^, List[GpuDevice]())


def accepted(var gpus: Gpus) raises ProbeFailed -> Gpus:
    """The GPUs, when the wire accepts them: the texts a driver printed (a
    UUID, a model) are held to the wire's rules here, so a long or odd name
    costs the host its GPUs and a warning and not its registration. The check
    is a hello that is valid but for the GPU facts, so no rule is copied here.

    Raises:
        `ProbeFailed` `the wire refuses the GPU facts: <why>`.
    """
    var probe = Hello(
        ProtocolRange.this(),
        String("gpu-check"),
        String("gpu-check"),
        String("0"),
        None,
        WireShape(0, 0, gpus.count, 0, gpus.class_.copy(), None, None),
        TextMap(),
        gpus.devices.copy(),
        TextMap(),
        Phase.Serving,
        List[HeldRun](),
        None,
        None,
        None,
        None,
        None,
        None,
    )
    try:
        probe.validate()
    except e:
        raise ProbeFailed("the wire refuses the GPU facts: " + String(e))
    return gpus^


def _probe_gpus[R: CommandRunner](platform: Platform, mut runner: R, metal: List[String]) raises ProbeFailed -> Gpus:
    """The GPUs of the host: Apple's through `system_profiler` on a Mac (or the
    Metal devices `metal` lists, when it counts none), NVIDIA's through
    `nvidia-smi` anywhere else; held to the wire by `accepted`."""
    var text = String()
    var args = List[String]()
    if platform.is_macos():
        args.append("SPDisplaysDataType")
        args.append("-json")
        try:
            text = runner.run(String(SYSTEM_PROFILER), args)
        except e:
            raise ProbeFailed(String(e))
        return accepted(apple(text, metal))
    args.append("--query-gpu=index,uuid,name,memory.total")
    args.append("--format=csv,noheader,nounits")
    try:
        text = runner.run(String(NVIDIA_SMI), args)
    except e:
        raise ProbeFailed(String(e))
    return accepted(nvidia(text))


# ----------------------------------------------------------------------------
# CPUs and memory.
# ----------------------------------------------------------------------------


@fieldwise_init
struct _Counted(Copyable, Movable):
    """The CPUs counted, in thousandths, and a note when the count is not
    `getconf`'s."""

    var millis: UInt64
    var note: Optional[String]


def _cpu_millis[R: CommandRunner](mut runner: R) raises ProbeFailed -> _Counted:
    """Online CPUs, as `getconf` counts them on Linux and macOS alike, in
    thousandths. When `getconf` cannot be run or fails, the standard library's
    count stands in and the note says so; `getconf` printing no number is
    still an error."""
    var args = List[String]()
    args.append("_NPROCESSORS_ONLN")
    var text = String()
    try:
        text = runner.run(String(GETCONF), args)
    except e:
        var why = String(e)
        var counted = UInt64(num_logical_cores()) * 1000
        return _Counted(counted, Optional[String](why + "; counted the CPUs with the standard library instead"))
    return _Counted(_saturating_mul(number(text, "getconf"), 1000), None)


def meminfo_total(text: String) raises ProbeFailed -> UInt64:
    """`MemTotal` of `/proc/meminfo`, in bytes (the file has kibibytes).

    Raises:
        `ProbeFailed` `/proc/meminfo has no MemTotal`, or `MemTotal did not
        print a number`.
    """
    for line in rust_lines(text):
        if line.startswith("MemTotal:"):
            var rest = String(line[byte = "MemTotal:".byte_length() :])
            var kib = number(_trim_end_matches(rust_trim(rest), "kB"), "MemTotal")
            return _saturating_mul(kib, 1024)
    raise ProbeFailed("/proc/meminfo has no MemTotal")


def _memory_bytes[R: CommandRunner, F: FileReader](
    platform: Platform, mut runner: R, files: F
) raises ProbeFailed -> UInt64:
    """The machine's memory: `sysctl -n hw.memsize` on a Mac, `MemTotal` of
    `/proc/meminfo` elsewhere."""
    if platform.is_macos():
        var args = List[String]()
        args.append("-n")
        args.append("hw.memsize")
        var text = String()
        try:
            text = runner.run(String(SYSCTL), args)
        except e:
            raise ProbeFailed(String(e))
        return number(text, "sysctl")
    var meminfo = String()
    try:
        meminfo = files.read(String(PROC_MEMINFO))
    except e:
        raise ProbeFailed(e.message.copy())
    return meminfo_total(meminfo)


def _lowered(total: UInt64, limit: Optional[UInt64]) -> UInt64:
    """`total`, lowered to `limit` when that is less; a limit above the total
    changes nothing."""
    if limit and limit.value() < total:
        return limit.value()
    return total


def free_bytes[R: CommandRunner](mut runner: R, path: String) raises ProbeFailed -> UInt64:
    """The free space, in bytes (a whole number of KiB, as `df -k` prints
    it), of the volume that holds `path`, as POSIX `df -P -k` prints it: the
    `Available` column of the one row. The row is read from the `Capacity`
    column (`NN%`) back, so a file system or mount point name with spaces does
    not shift it.

    Raises:
        `ProbeFailed` when `df` cannot be run (its reason), or printed no row
        of numbers followed by a capacity: `df printed no free space for the
        volume`.
    """
    var args = List[String]()
    args.append("-P")
    args.append("-k")
    args.append(path.copy())
    var text = String()
    try:
        text = runner.run(String(DF), args)
    except e:
        raise ProbeFailed(String(e))
    var lines = rust_lines(text)
    var row = String()
    if len(lines) > 1:
        row = lines[1].copy()
    var words = _words(row)
    for at in range(3, len(words)):
        if words[at].endswith("%"):
            var kib = _parse_u64(words[at - 1])
            if kib:
                return _saturating_mul(kib.value(), 1024)
            break
    raise ProbeFailed("df printed no free space for the volume")


# ----------------------------------------------------------------------------
# Swap, zswap and the compressor.
# ----------------------------------------------------------------------------


def _meminfo_kib(text: String, key: String) -> Optional[UInt64]:
    """The number of kibibytes on the line of `/proc/meminfo`'s text that
    starts with `key` (the key with its colon, so `Cached:` is not
    `SwapCached:`), or None when there is no such line or its value is not a
    number."""
    for line in rust_lines(text):
        if line.startswith(key):
            var rest = String(line[byte = key.byte_length() :])
            return _parse_u64(rust_trim(_trim_end_matches(rust_trim(rest), "kB")))
    return None


def parse_meminfo_swap_total_bytes(text: String) -> Optional[UInt64]:
    """The host's swap size from the text of `/proc/meminfo`, in bytes: its
    `SwapTotal`, in kibibytes; 0 on a host with no swap. None when the line is
    missing or not a number."""
    var kib = _meminfo_kib(text, "SwapTotal:")
    if not kib:
        return None
    return Optional[UInt64](_saturating_mul(kib.value(), 1024))


def parse_compressor_config(text: String) -> Optional[Bool]:
    """Whether a Mac's memory compressor and its swap are active, from the text
    `sysctl -n` prints for `vm.compressor.config.compressor_active` and
    `vm.compressor.config.swap_active`: exactly two lines (the text trimmed),
    each `0` or `1`. Both `1` is True; both read with either `0` is False;
    None for anything else, such as fewer or more lines or another number."""
    var lines = rust_lines(rust_trim(text))
    if len(lines) != 2:
        return None
    var compressor = rust_trim(lines[0])
    var swap = rust_trim(lines[1])
    var ok = (compressor == "0" or compressor == "1") and (swap == "0" or swap == "1")
    if not ok:
        return None
    return Optional[Bool](compressor == "1" and swap == "1")


def host_swap_bytes[F: FileReader](platform: Platform, files: F) -> Optional[UInt64]:
    """The host's swap size, in bytes, 0 for a host with none: `SwapTotal` of
    `/proc/meminfo`, the host's and not lowered by a container's limit. None
    when the file cannot be read or has no such line, and on a Mac, whose swap
    grows and shrinks as it runs. Never an error: a host without the figure
    still joins."""
    if platform.is_macos():
        return None
    try:
        return parse_meminfo_swap_total_bytes(files.read(String(PROC_MEMINFO)))
    except:
        return None


def host_zswap[F: FileReader](platform: Platform, files: F) -> Optional[Bool]:
    """Whether zswap is on: `/sys/module/zswap/parameters/enabled` reading `Y`
    or `y` is True, `N` or `n` is False (the text trimmed). None when the file
    cannot be read, when it holds anything else, and on a Mac. Never an
    error."""
    if platform.is_macos():
        return None
    var text = String()
    try:
        text = files.read(String(ZSWAP_ENABLED))
    except:
        return None
    var word = rust_trim(text)
    if word == "Y" or word == "y":
        return Optional[Bool](True)
    if word == "N" or word == "n":
        return Optional[Bool](False)
    return None


def host_compressor[R: CommandRunner](platform: Platform, mut runner: R) -> Optional[Bool]:
    """Whether a Mac's memory compressor and its swap are active: `sysctl -n`
    of `vm.compressor.config.compressor_active` and
    `vm.compressor.config.swap_active`, read by `parse_compressor_config`.
    None on Linux, which runs nothing, when the command fails, and when its
    output is not two readings. Never an error."""
    if not platform.is_macos():
        return None
    var args = List[String]()
    args.append("-n")
    args.append("vm.compressor.config.compressor_active")
    args.append("vm.compressor.config.swap_active")
    try:
        return parse_compressor_config(runner.run(String(SYSCTL), args))
    except:
        return None


# ----------------------------------------------------------------------------
# Detection.
# ----------------------------------------------------------------------------


def detect[R: CommandRunner, F: FileReader](
    platform: Platform, mut runner: R, files: F, metal: List[String]
) raises ProbeFailed -> Detected:
    """Detects the CPUs, memory, GPUs and swap. `metal` lists a Mac's Metal
    devices, which count as its GPUs when `system_profiler` lists no Apple
    one. The calls are made in Rust's order: the CPU count and its cgroup
    limit, the memory and its cgroup limit, the GPU probe, the cgroup warning,
    then swap, zswap and the compressor. On Linux the figures are the lowest
    of the machine's totals and what the process may use (its cgroup's limits
    and its allowed CPUs); a Mac's totals are the offer.

    Raises:
        `ProbeFailed` `cannot count the CPUs: <why>` or `cannot size memory:
        <why>` (the CPUs first): the host would have to guess. A GPU probe
        that fails is not an error; it offers no GPU and a warning.
    """
    var cpu = UInt64(0)
    var cpu_note = Optional[String]()
    var cpu_error = Optional[String]()
    try:
        var counted = _cpu_millis(runner)
        cpu = counted.millis
        cpu_note = counted.note.copy()
        if not platform.is_macos():
            cpu = _lowered(cpu, cgroup_cpu_millis(files))
    except e:
        cpu_error = Optional[String]("cannot count the CPUs: " + e.message)
    var memory = UInt64(0)
    var memory_error = Optional[String]()
    try:
        memory = _memory_bytes(platform, runner, files)
        if not platform.is_macos():
            memory = _lowered(memory, cgroup_memory_bytes(files))
    except e:
        memory_error = Optional[String]("cannot size memory: " + e.message)
    var gpus = Gpus.none()
    var gpu_warning = Optional[String]()
    try:
        gpus = _probe_gpus(platform, runner, metal)
    except e:
        gpu_warning = Optional[String]("GPU probe failed (" + e.message + "); offering no GPU")
    var cgroup_note = Optional[String]()
    if not platform.is_macos():
        cgroup_note = cgroup_warning(files)
    if cpu_error:
        raise ProbeFailed(cpu_error.value().copy())
    if memory_error:
        raise ProbeFailed(memory_error.value().copy())
    var swap_bytes = host_swap_bytes(platform, files)
    var zswap = host_zswap(platform, files)
    var compressor = host_compressor(platform, runner)
    var warnings = List[String]()
    if cpu_note:
        warnings.append(cpu_note.value().copy())
    if cgroup_note:
        warnings.append(cgroup_note.value().copy())
    if gpu_warning:
        warnings.append(gpu_warning.value().copy())
    return Detected(cpu, memory, gpus^, swap_bytes, zswap, compressor, warnings^)


# ----------------------------------------------------------------------------
# The machine's identity.
# ----------------------------------------------------------------------------


def _platform_uuid(text: String) raises ProbeFailed -> String:
    """The value of the `IOPlatformUUID` line of `ioreg`: the second to last
    piece of the line split on `"`."""
    for line in rust_lines(text):
        if line.find("IOPlatformUUID") >= 0:
            var pieces = _split_on(line, UInt8(ord('"')))
            if len(pieces) >= 2 and pieces[len(pieces) - 2].byte_length() > 0:
                return pieces[len(pieces) - 2].copy()
            break
    raise ProbeFailed("ioreg printed no IOPlatformUUID")


def machine_id[R: CommandRunner, F: FileReader](
    platform: Platform, mut runner: R, files: F
) raises ProbeFailed -> String:
    """The id the operating system gave this installation: `/etc/machine-id`
    on Linux, the platform UUID `ioreg` prints on a Mac.

    Raises:
        `ProbeFailed` with the reason the file or program failed,
        `/etc/machine-id is empty` or `ioreg printed no IOPlatformUUID`.
    """
    if platform.is_macos():
        var args = List[String]()
        args.append("-rd1")
        args.append("-c")
        args.append("IOPlatformExpertDevice")
        var text = String()
        try:
            text = runner.run(String(IOREG), args)
        except e:
            raise ProbeFailed(String(e))
        return _platform_uuid(text)
    var text = String()
    try:
        text = files.read(String(MACHINE_ID))
    except e:
        raise ProbeFailed(e.message.copy())
    var id = rust_trim(text)
    if id.byte_length() == 0:
        raise ProbeFailed("/etc/machine-id is empty")
    return id^


def host_id(machine_id: String) -> String:
    """The host id derived from a machine id: a salted SHA-256, so the raw id
    (which names the installation to anything that reads the listing) never
    leaves the host. The result is `h-` and 32 lower case hex digits, a valid
    host id."""
    var bytes = List[UInt8]()
    var salt_text = String(_HOST_ID_SALT)
    var salt = salt_text.as_bytes()
    for i in range(len(salt)):
        bytes.append(salt[i])
    bytes.append(0)
    var id = machine_id.as_bytes()
    for i in range(len(id)):
        bytes.append(id[i])
    var digest = sha256(Span(bytes))
    var head = List[UInt8]()
    for i in range(16):
        head.append(digest[i])
    return "h-" + hex_lower(Span(head))
