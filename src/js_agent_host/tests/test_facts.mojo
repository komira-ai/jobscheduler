# =============================================================================
# test_facts.mojo: what the agent reads from the host (js_agent_host.facts), on
# recorded program output and recorded files.
#
# Ported from crates/js-agent/tests/agent/facts.rs (the CPU, memory, GPU, swap,
# zswap, compressor, machine id and host id probes: the cases that call
# `detect`, `machine_id` and `host_id` alone), crates/js-agent/tests/agent/
# metal_gpus.rs (a Mac's Metal devices count when `system_profiler` lists no
# Apple GPU) and the figures of crates/js-agent/tests/agent/swap.rs that come
# from the host (the swap size, zswap). Not ported: the real runner and
# reader (starting programs stays with the caller), the session's swap gauge
# (not in this package) and the cases that run the whole program (`offer`'s
# own tests are in test_offer.mojo).
#
# Added: the parsers on their own (`nvidia`, `apple`, `class_of`,
# `meminfo_total`, `free_bytes`, `parse_compressor_config`,
# `parse_meminfo_swap_total_bytes`) with their texts, and the host id of a
# machine id as the digest Rust's `host_id` makes of it.
#
# Differences from the Rust tests: the standard library's CPU count is
# `std.sys.info.num_logical_cores` here and cannot fail, so the Rust branch
# "the standard library cannot count them either" does not exist.
# =============================================================================

from std.sys.info import CompilationTarget, num_logical_cores
from std.testing import assert_equal, assert_false, assert_true

from js_types import normalise_arch

from js_agent_host.fake import FakeCommands, FakeFiles
from js_agent_host.facts import (
    APPLE_GPU_CLASS,
    GIB,
    Detected,
    Gpus,
    Platform,
    accelerator,
    apple,
    class_of,
    detect,
    free_bytes,
    host_id,
    machine_id,
    meminfo_total,
    nvidia,
    parse_compressor_config,
    parse_meminfo_swap_total_bytes,
)

comptime CPU_CMD = "/usr/bin/getconf _NPROCESSORS_ONLN"
comptime NVIDIA_CMD = "/usr/bin/nvidia-smi --query-gpu=index,uuid,name,memory.total --format=csv,noheader,nounits"
comptime PROFILER_CMD = "/usr/sbin/system_profiler SPDisplaysDataType -json"
comptime MEMSIZE_CMD = "/usr/sbin/sysctl -n hw.memsize"
comptime COMPRESSOR_CMD = "/usr/sbin/sysctl -n vm.compressor.config.compressor_active vm.compressor.config.swap_active"
comptime IOREG_CMD = "/usr/sbin/ioreg -rd1 -c IOPlatformExpertDevice"
comptime ZSWAP = "/sys/module/zswap/parameters/enabled"

comptime MACHINE_ID = "3f0a6c1d9e8b4a7c92d1e5f60718293a"
comptime MACHINE_HOST_ID = "h-a0d77c993a46e6b572f0e951975e9a1c"
comptime OTHER_HOST_ID = "h-e5a329fedebcec086e2546b657c20170"
comptime PLATFORM_UUID = "6B1A0C2E-1111-4222-8333-444455556666"

comptime A100_A = "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA A100-SXM4-80GB, 81920\n"
comptime A100_B = "1, GPU-77a0c2d4-5e19-4b3f-8c66-0d9e1f2a3b02, NVIDIA A100-SXM4-80GB, 81920\n"
comptime H100_B = "1, GPU-88b1d3e5-6f2a-4c40-9d77-1e0f2a3b4c03, NVIDIA H100 80GB HBM3, 81559\n"
comptime MEMINFO = "MemTotal:       33554432 kB\nMemFree:         1048576 kB\nMemAvailable:   20971520 kB\n"
comptime NO_ADAPTER = '{"SPDisplaysDataType" : []}'
comptime APPLE_M2 = '{"SPDisplaysDataType" : [{"_name" : "Apple M2 Pro", "spdisplays_vendor" : "sppci_vendor_Apple", "sppci_cores" : "19", "sppci_device_type" : "spdisplays_gpu", "sppci_model" : "Apple M2 Pro"}]}'
comptime AMD_MAC = '{"SPDisplaysDataType" : [{"_name" : "AMD Radeon Pro 5500M", "spdisplays_vendor" : "sppci_vendor_amd", "sppci_device_type" : "spdisplays_gpu", "sppci_model" : "AMD Radeon Pro 5500M"}]}'

comptime GETCONF_GONE = "getconf: not found"
comptime GPU_FAILED = "GPU probe failed ("


def _linux() -> Platform:
    return Platform("linux", "x86_64")


def _mac() -> Platform:
    return Platform("macos", "aarch64")


def _linux_commands() -> FakeCommands:
    """A Linux host with 8 CPUs and two A100s (Rust's `linux_host`)."""
    return FakeCommands().with_output(CPU_CMD, "8\n").with_output(NVIDIA_CMD, String(A100_A) + A100_B)


def _linux_files() -> FakeFiles:
    """A Linux host with 32 GiB and a machine id."""
    return FakeFiles().with_file("/proc/meminfo", MEMINFO).with_file("/etc/machine-id", String(MACHINE_ID) + "\n")


def _ioreg() -> String:
    return (
        String("+-o Root  <class IORegistryEntry, id 0x100000100, retain 20>\n")
        + "  +-o J314sAP  <class IOPlatformExpertDevice, id 0x10000020f, registered, matched, active, busy 0 (97 ms), retain 40>\n"
        + "    {\n"
        + '      "IOPlatformSerialNumber" = "XXXXXXXXXX"\n'
        + '      "IOPlatformUUID" = "'
        + PLATFORM_UUID
        + '"\n'
        + "    }\n"
    )


def _mac_commands() -> FakeCommands:
    """An Apple silicon Mac with 10 CPUs, 16 GiB and one Apple GPU (Rust's
    `mac_host`)."""
    return (
        FakeCommands()
        .with_output(CPU_CMD, "10\n")
        .with_output(MEMSIZE_CMD, "17179869184\n")
        .with_output(COMPRESSOR_CMD, "1\n1\n")
        .with_output(PROFILER_CMD, APPLE_M2)
        .with_output(IOREG_CMD, _ioreg())
    )


def _no_metal() -> List[String]:
    return List[String]()


def _found(platform: Platform, var commands: FakeCommands, files: FakeFiles) raises -> Detected:
    return detect(platform, commands, files, _no_metal())


def _refused(platform: Platform, var commands: FakeCommands, files: FakeFiles) -> String:
    """The text `detect` refuses with; `detected` when it does not."""
    try:
        _ = detect(platform, commands, files, _no_metal())
    except e:
        return e.message.copy()
    return String("detected")


def _u64(value: Optional[UInt64]) -> String:
    if value:
        return String(value.value())
    return String("none")


def _flag(value: Optional[Bool]) -> String:
    if value:
        return String("true") if value.value() else String("false")
    return String("none")


def _text(value: Optional[String]) -> String:
    if value:
        return value.value().copy()
    return String("none")


def _joined(items: List[String]) -> String:
    return String("|").join(items)


def _is_none(gpus: Gpus) -> Bool:
    return gpus.count == 0 and not gpus.class_ and len(gpus.devices) == 0


def _quiet(found: Detected) raises:
    assert_equal(_joined(found.warnings), "")


def test_nvidia_csv_gives_devices_and_a_class() raises:
    """The recorded `nvidia-smi` output of a two-A100 host gives two GPUs, a
    class derived from the model, one device each with memory in bytes, and the
    CPU and memory figures of the other probes.

    Catches: a parser that reads MiB as bytes, one that loses a device, and a class that is not
    a valid class text."""
    var found = _found(_linux(), _linux_commands(), _linux_files())
    assert_equal(found.cpu_millis, UInt64(8000))
    assert_equal(found.memory_bytes, UInt64(32) * GIB)
    assert_equal(found.gpus.count, UInt64(2))
    assert_equal(_text(found.gpus.class_), "nvidia-a100-sxm4-80gb")
    assert_equal(len(found.gpus.devices), 2)
    assert_equal(Int(found.gpus.devices[1].index), 1)
    assert_equal(found.gpus.devices[1].memory_bytes, UInt64(81920) * 1024 * 1024)
    assert_equal(found.gpus.devices[0].uuid, "GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01")
    assert_equal(found.gpus.devices[0].model, "NVIDIA A100-SXM4-80GB")
    _quiet(found)


def test_the_swap_size_is_swaptotal() raises:
    """The host's swap size is `SwapTotal` of `/proc/meminfo` in bytes on Linux
    (0 for a host with no swap), none when the file has no such line, and none
    on a Mac even when the file reads; never a warning.

    Catches: kibibytes sent as bytes, and a missing line read as 0 (which would say a host has
    no swap when it did not tell)."""
    var found = _found(_linux(), _linux_commands(), _linux_files())
    assert_equal(_u64(found.swap_bytes), "none")

    var swap = String(MEMINFO) + "SwapTotal:      33554432 kB\nSwapFree:       33554432 kB\n"
    var with_swap = _linux_files().with_file("/proc/meminfo", swap)
    found = _found(_linux(), _linux_commands(), with_swap)
    assert_equal(found.swap_bytes.value(), UInt64(32) * GIB)
    _quiet(found)

    var none = _linux_files().with_file("/proc/meminfo", String(MEMINFO) + "SwapTotal:              0 kB\n")
    found = _found(_linux(), _linux_commands(), none)
    assert_equal(_u64(found.swap_bytes), "0")

    var mac = FakeFiles().with_file("/proc/meminfo", swap)
    found = _found(_mac(), _mac_commands(), mac)
    assert_equal(_u64(found.swap_bytes), "none")


def test_the_swap_total_parser_reads_the_line_and_nothing_else() raises:
    """`parse_meminfo_swap_total_bytes` reads the `SwapTotal:` line in KiB as
    bytes, saturating, and gives none for a missing line, a value that is no
    number, and a key that only ends like it (`SwapCached`).

    Catches: a prefix match on the wrong line and a wrapped product."""
    assert_equal(_u64(parse_meminfo_swap_total_bytes("SwapTotal:      33554432 kB\n")), "34359738368")
    assert_equal(_u64(parse_meminfo_swap_total_bytes("SwapTotal: 0 kB\n")), "0")
    assert_equal(_u64(parse_meminfo_swap_total_bytes("MemTotal: 1 kB\n")), "none")
    assert_equal(_u64(parse_meminfo_swap_total_bytes("SwapTotal: lots kB\n")), "none")
    assert_equal(_u64(parse_meminfo_swap_total_bytes("SwapCached: 5 kB\n")), "none")
    assert_equal(_u64(parse_meminfo_swap_total_bytes("")), "none")
    assert_equal(_u64(parse_meminfo_swap_total_bytes("SwapTotal: 18446744073709551615 kB\n")), "18446744073709551615")


def test_zswap_is_the_enabled_parameter() raises:
    """`Y` of `/sys/module/zswap/parameters/enabled` is on and `N` is off (the
    text trimmed, either case); a missing file, an empty file and any other
    text leave it absent, and a Mac reports none even when the file reads;
    never a warning.

    Catches: `N` read as on, an unreadable file read as off (which would say zswap is off when
    the host did not tell) and a Mac reading a Linux file."""
    var found = _found(_linux(), _linux_commands(), _linux_files())
    assert_equal(_flag(found.zswap), "none")
    var texts = List[String]()
    var wants = List[String]()
    texts.append("Y\n")
    wants.append("true")
    texts.append("y")
    wants.append("true")
    texts.append("N\n")
    wants.append("false")
    texts.append("n")
    wants.append("false")
    texts.append("")
    wants.append("none")
    texts.append("maybe\n")
    wants.append("none")
    texts.append("YN")
    wants.append("none")
    for i in range(len(texts)):
        found = _found(_linux(), _linux_commands(), _linux_files().with_file(ZSWAP, texts[i]))
        assert_equal(_flag(found.zswap), wants[i], texts[i])
        _quiet(found)
    found = _found(_mac(), _mac_commands(), FakeFiles().with_file(ZSWAP, "Y\n"))
    assert_equal(_flag(found.zswap), "none")


def test_the_mac_compressor_is_the_compressor_and_swap_config() raises:
    """The two readings `sysctl -n` prints (`1\\n1\\n`) are on, either reading 0
    is off, and an empty reply, one line, three lines, a number other than 0 and
    1, and a failed run (an unknown oid) leave it absent, never with a warning;
    and a Linux host never runs the probe and reports none.

    Catches: one reading taken for both, an unknown oid read as off (which would say the
    compressor is off when the Mac did not tell) and a Linux host running a Mac's command."""
    var replies = List[String]()
    var wants = List[String]()
    replies.append("1\n1\n")
    wants.append("true")
    replies.append("1\n0\n")
    wants.append("false")
    replies.append("0\n1\n")
    wants.append("false")
    replies.append("0\n0\n")
    wants.append("false")
    replies.append("")
    wants.append("none")
    replies.append("1\n")
    wants.append("none")
    replies.append("2\n1\n")
    wants.append("none")
    replies.append("1\n1\n1\n")
    wants.append("none")
    for i in range(len(replies)):
        var commands = _mac_commands().with_output(COMPRESSOR_CMD, replies[i])
        var found = _found(_mac(), commands^, FakeFiles())
        assert_equal(_flag(found.compressor), wants[i], replies[i])
        _quiet(found)
    var failed = _mac_commands().with_failure(COMPRESSOR_CMD, "sysctl: unknown oid")
    var found = _found(_mac(), failed^, FakeFiles())
    assert_equal(_flag(found.compressor), "none")
    _quiet(found)

    var linux = _linux_commands()
    found = detect(_linux(), linux, _linux_files(), _no_metal())
    assert_equal(_flag(found.compressor), "none")
    for line in linux.ran:
        assert_false("vm.compressor" in line, line)


def test_the_compressor_parser_reads_exactly_two_readings() raises:
    """`parse_compressor_config` takes the trimmed text as exactly two lines,
    each `0` or `1`: both 1 is on, any other pair of 0 and 1 is off, anything
    else is none.

    Catches: a third line ignored and a reading of 2 accepted."""
    assert_equal(_flag(parse_compressor_config("1\n1\n")), "true")
    assert_equal(_flag(parse_compressor_config(" 1 \n 1 \n\n")), "true")
    assert_equal(_flag(parse_compressor_config("0\n1")), "false")
    assert_equal(_flag(parse_compressor_config("1\n0")), "false")
    assert_equal(_flag(parse_compressor_config("")), "none")
    assert_equal(_flag(parse_compressor_config("1")), "none")
    assert_equal(_flag(parse_compressor_config("1\n2")), "none")
    assert_equal(_flag(parse_compressor_config("1\n1\n1")), "none")


def test_the_agent_reports_the_family_the_variant_and_the_minimum_memory() raises:
    """The accelerator of two identical A100-SXM4-80GB lines of 81920 and 81000
    MiB is the alias table's family (`nvidia-a100`), the class read as the
    variant spelling, the count, and the least memory of any device as the
    memory per device; a different model on one line still refuses.

    Catches: a memory that is summed, taken from the largest device or the first, a class sent
    without its family, and a mixed host that is let through."""
    var unequal = String(A100_A) + "1, GPU-77a0c2d4-5e19-4b3f-8c66-0d9e1f2a3b02, NVIDIA A100-SXM4-80GB, 81000\n"
    var commands = _linux_commands().with_output(NVIDIA_CMD, unequal)
    var found = _found(_linux(), commands^, _linux_files())
    var reported = accelerator(found.gpus.class_.value(), found.gpus.count, found.gpus.devices.copy()).value().copy()
    assert_equal(reported.vendor, "nvidia")
    assert_equal(reported.model, "nvidia-a100")
    assert_equal(_text(reported.variant_spelling), "nvidia-a100-sxm4-80gb")
    assert_equal(Int(reported.count), 2)
    assert_equal(reported.memory_per_device_bytes.value(), UInt64(81000) * 1024 * 1024)

    var mixed = _linux_commands().with_output(NVIDIA_CMD, String(A100_A) + H100_B)
    found = _found(_linux(), mixed^, _linux_files())
    assert_true(_is_none(found.gpus))
    assert_equal(len(found.warnings), 1)
    assert_true("more than one model" in found.warnings[0], found.warnings[0])


def test_no_nvidia_output_is_no_gpu_without_a_warning() raises:
    """`nvidia-smi` printing nothing (a driver and no device) offers no GPU and
    no warning: nothing failed.

    Catches: an empty `nvidia-smi` reply treated as a failed probe with a warning, or as an
    error that ends the detection."""
    var commands = _linux_commands().with_output(NVIDIA_CMD, "\n")
    var found = _found(_linux(), commands^, _linux_files())
    assert_true(_is_none(found.gpus))
    _quiet(found)


def test_gpu_probe_failure_reports_zero_and_warns() raises:
    """A GPU probe that fails (the program is absent, exits non-zero, or prints
    what the parser cannot read) reports no GPU, no class and no device, and
    one warning that says the probe failed.

    Catches: a probe failure that aborts the agent, one that keeps a half-read GPU, and one that
    fails silently."""
    var outputs = List[String]()
    var wants = List[String]()
    outputs.append("0, GPU-1, NVIDIA A100\n")
    wants.append("GPU probe failed (nvidia-smi printed a line of 3 fields, not 4); offering no GPU")
    outputs.append("x, GPU-1, NVIDIA A100-SXM4-80GB, 81920\n")
    wants.append("GPU probe failed (nvidia-smi printed an index or memory size that is no number); offering no GPU")
    outputs.append("0, GPU-1, NVIDIA A100-SXM4-80GB, lots\n")
    wants.append("GPU probe failed (nvidia-smi printed an index or memory size that is no number); offering no GPU")
    outputs.append(String(A100_A) + H100_B)
    wants.append("GPU probe failed (the GPUs are of more than one model); offering no GPU")
    outputs.append("0, GPU-1, ---, 81920\n")
    wants.append("GPU probe failed (a GPU model name holds no letter or digit); offering no GPU")
    for i in range(len(outputs)):
        var commands = _linux_commands().with_output(NVIDIA_CMD, outputs[i])
        var found = _found(_linux(), commands^, _linux_files())
        assert_true(_is_none(found.gpus), outputs[i])
        assert_equal(_joined(found.warnings), wants[i])

    var absent = _linux_commands().with_failure(NVIDIA_CMD, "nvidia-smi: not found")
    var found = _found(_linux(), absent^, _linux_files())
    assert_true(_is_none(found.gpus))
    assert_equal(_joined(found.warnings), "GPU probe failed (nvidia-smi: not found); offering no GPU")

    var profiles = List[String]()
    profiles.append("Graphics/Displays:\n")
    profiles.append('{"SPHardwareDataType": []}')
    for i in range(len(profiles)):
        var commands = _mac_commands().with_output(PROFILER_CMD, profiles[i])
        found = _found(_mac(), commands^, FakeFiles())
        assert_true(_is_none(found.gpus), profiles[i])
        assert_equal(len(found.warnings), 1)
        assert_true(found.warnings[0].startswith(GPU_FAILED), found.warnings[0])
    var gone = _mac_commands().with_failure(PROFILER_CMD, "system_profiler: not found")
    found = _found(_mac(), gone^, FakeFiles())
    assert_true(_is_none(found.gpus))
    assert_equal(len(found.warnings), 1)


def test_an_apple_gpu_is_one_gpu_of_class_apple_m() raises:
    """An Apple silicon Mac reports one GPU of class `apple-m` with no device
    list (the probe reads no identity), the accelerator `apple` / `apple-m`,
    and `nvidia-smi` is never started on a Mac.

    Catches: a Mac host offered as GPU-less, and the wrong probe running."""
    var commands = _mac_commands()
    var found = detect(_mac(), commands, FakeFiles(), _no_metal())
    assert_equal(found.cpu_millis, UInt64(10000))
    assert_equal(found.memory_bytes, UInt64(16) * GIB)
    assert_equal(found.gpus.count, UInt64(1))
    assert_equal(_text(found.gpus.class_), APPLE_GPU_CLASS)
    assert_equal(len(found.gpus.devices), 0)
    var apple_gpu = accelerator(found.gpus.class_.value(), found.gpus.count, found.gpus.devices.copy()).value().copy()
    assert_equal(apple_gpu.vendor, "apple")
    assert_equal(apple_gpu.model, "apple-m")
    assert_equal(Int(apple_gpu.count), 1)
    assert_equal(_text(apple_gpu.variant_spelling), "none")
    assert_equal(_u64(apple_gpu.memory_per_device_bytes), "none")
    _quiet(found)
    for line in commands.ran:
        assert_false("nvidia-smi" in line, line)


def test_helpers_are_started_by_absolute_path() raises:
    """Every helper program the agent starts is named by an absolute path in a
    system directory, on both platforms, for the facts and for the machine id:
    none is looked up on the `PATH` the agent inherited, where a directory the
    operator does not control could put a program of the same name first.

    Catches: a bare program name."""
    var linux = _linux_commands()
    _ = detect(_linux(), linux, _linux_files(), _no_metal())
    _ = machine_id(_linux(), linux, _linux_files())
    var mac = _mac_commands()
    _ = detect(_mac(), mac, FakeFiles(), _no_metal())
    _ = machine_id(_mac(), mac, FakeFiles())
    assert_true(len(linux.ran) > 0)
    assert_true(len(mac.ran) > 0)
    for line in linux.ran:
        assert_true(line.startswith("/usr/bin/") or line.startswith("/usr/sbin/"), line)
    for line in mac.ran:
        assert_true(line.startswith("/usr/bin/") or line.startswith("/usr/sbin/"), line)


def test_a_probe_the_runner_gave_up_on_offers_no_gpu() raises:
    """A probe the runner gave up on (it never answered, or printed more than
    the cap) is a failed GPU probe like any other: no GPU, one warning that
    carries the runner's words, and the detection goes on with the CPUs and
    memory.

    Catches: a probe that timed out or printed too much aborting the detection, or a warning
    that drops the runner's words."""
    var whys = List[String]()
    whys.append("/usr/bin/nvidia-smi: timed out after 10s")
    whys.append("/usr/bin/nvidia-smi: printed more than 16384 bytes")
    for why in whys:
        var commands = _linux_commands().with_failure(NVIDIA_CMD, why)
        var found = _found(_linux(), commands^, _linux_files())
        assert_true(_is_none(found.gpus), why)
        assert_equal(len(found.warnings), 1, why)
        assert_true(why in found.warnings[0], why)
        assert_equal(found.cpu_millis, UInt64(8000))


def test_gpu_text_the_wire_refuses_drops_the_gpus_with_a_warning() raises:
    """GPU text the wire would refuse (a model or uuid over the cap, a control
    character) drops the GPUs with one warning instead of failing the detection:
    no GPU, no device and no class, the CPU and memory kept, and the warning
    says the GPU facts were not acceptable and carries neither the long text nor
    the control character.

    Catches: a host that cannot register because its driver printed a long or odd name."""
    var long = String("x") * 129
    var outputs = List[String]()
    outputs.append("0, GPU-1, NVIDIA " + long + ", 81920\n")
    outputs.append("0, GPU-" + long + ", NVIDIA A100-SXM4-80GB, 81920\n")
    outputs.append("0, GPU-" + chr(27) + "[2J, NVIDIA A100-SXM4-80GB, 81920\n")
    for output in outputs:
        var commands = _linux_commands().with_output(NVIDIA_CMD, output)
        var found = _found(_linux(), commands^, _linux_files())
        assert_true(_is_none(found.gpus))
        assert_equal(len(found.warnings), 1)
        var warning = found.warnings[0].copy()
        assert_true(warning.startswith("GPU probe failed (the wire refuses the GPU facts: "), warning)
        assert_true(warning.endswith("); offering no GPU"), warning)
        assert_false(long in warning, "the long text is in the warning")
        assert_false(chr(27) in warning, "the control character is in the warning")
        assert_equal(found.cpu_millis, UInt64(8000))
        assert_equal(found.memory_bytes, UInt64(32) * GIB)


def test_a_mac_with_an_amd_gpu_offers_none() raises:
    """A Mac whose only GPU is another vendor's offers none, without a warning:
    the probe worked, the Mac has no Apple GPU.

    Catches: a Mac whose only GPU is AMD's offered as `apple-m`, or warned about when the probe
    worked."""
    var commands = _mac_commands().with_output(PROFILER_CMD, AMD_MAC)
    var found = _found(_mac(), commands^, FakeFiles())
    assert_equal(found.gpus.count, UInt64(0))
    assert_equal(_text(found.gpus.class_), "none")
    _quiet(found)


def test_missing_cpu_or_memory_facts_are_errors() raises:
    """The figures the agent cannot guess fail the detection naming what
    failed: the CPU count (a `getconf` that prints no number), and memory on
    both platforms (no file, no `MemTotal`, a `MemTotal` that is no number, a
    `sysctl` that fails). The CPU is read before memory, so a host failing both
    names the CPU.

    Catches: an unreadable memory figure replaced by a guess, and a host failing both probes
    that names memory instead of the CPU."""
    var many = _linux_commands().with_output(CPU_CMD, "many\n")
    assert_equal(_refused(_linux(), many^, _linux_files()), "cannot count the CPUs: getconf did not print a number")
    assert_equal(
        _refused(_linux(), _linux_commands(), FakeFiles()),
        "cannot size memory: /proc/meminfo: No such file or directory",
    )
    assert_equal(
        _refused(_linux(), _linux_commands(), FakeFiles().with_file("/proc/meminfo", "MemFree: 1 kB\n")),
        "cannot size memory: /proc/meminfo has no MemTotal",
    )
    assert_equal(
        _refused(_linux(), _linux_commands(), FakeFiles().with_file("/proc/meminfo", "MemTotal: lots kB\n")),
        "cannot size memory: MemTotal did not print a number",
    )
    var down = _mac_commands().with_failure(MEMSIZE_CMD, "sysctl: not found")
    assert_equal(_refused(_mac(), down^, FakeFiles()), "cannot size memory: sysctl: not found")
    var both = _linux_commands().with_output(CPU_CMD, "many\n")
    assert_equal(_refused(_linux(), both^, FakeFiles()), "cannot count the CPUs: getconf did not print a number")


def test_a_missing_getconf_falls_back_to_the_standard_count_with_a_warning() raises:
    """A host without `getconf` is still counted, by the standard library, with
    a warning that names the failure and the stand-in, on both platforms (a
    `getconf` that prints no number stays an error, see
    `missing_cpu_or_memory_facts_are_errors`).

    Catches: a start that fails on a minimal image, and a fallback that is silent."""
    var counted = UInt64(num_logical_cores())
    var note = "getconf: not found; counted the CPUs with the standard library instead"
    var linux = _linux_commands().with_failure(CPU_CMD, GETCONF_GONE)
    var found = _found(_linux(), linux^, _linux_files())
    assert_equal(found.cpu_millis, counted * 1000)
    assert_equal(_joined(found.warnings), note)
    var mac = _mac_commands().with_failure(CPU_CMD, GETCONF_GONE)
    found = _found(_mac(), mac^, FakeFiles())
    assert_equal(found.cpu_millis, counted * 1000)
    assert_equal(_joined(found.warnings), note)


def test_the_warnings_come_in_the_order_cpu_cgroup_gpu() raises:
    """When the CPU note, the cgroup v1 warning and the GPU warning all apply,
    they are in that order.

    Catches: a reordering that moves the failed probe ahead of what explains the CPU count."""
    var commands = _linux_commands().with_failure(CPU_CMD, GETCONF_GONE).with_failure(NVIDIA_CMD, "nvidia-smi: not found")
    var files = _linux_files().with_file("/proc/self/cgroup", "12:cpu,cpuacct:/docker/abc\n")
    var found = _found(_linux(), commands^, files)
    assert_equal(len(found.warnings), 3)
    assert_true("counted the CPUs with the standard library" in found.warnings[0])
    assert_equal(
        found.warnings[1],
        "/proc/self/cgroup is cgroup v1, whose limits are not read; offering the machine's totals",
    )
    assert_true(found.warnings[2].startswith(GPU_FAILED))


def _machine_id_said(
    platform: Platform, var commands: FakeCommands, files: FakeFiles
) -> String:
    """The machine id, or the text `machine_id` refuses with."""
    try:
        return machine_id(platform, commands, files)
    except e:
        return e.message.copy()


def test_the_machine_id_is_read_per_platform() raises:
    """The machine id comes from `/etc/machine-id` on Linux and from the
    platform UUID that `ioreg` prints on a Mac, and an empty file, a missing
    file and output without the UUID are errors.

    Catches: a Mac that reads `/etc/machine-id`, and an empty id or output with no UUID accepted
    as the host's identity."""
    assert_equal(
        _machine_id_said(_linux(), _linux_commands(), _linux_files()),
        MACHINE_ID,
    )
    assert_equal(
        _machine_id_said(_mac(), _mac_commands(), FakeFiles()), PLATFORM_UUID
    )
    var empty = _linux_files().with_file("/etc/machine-id", "\n")
    assert_equal(
        _machine_id_said(_linux(), _linux_commands(), empty),
        "/etc/machine-id is empty",
    )
    assert_equal(
        _machine_id_said(_linux(), _linux_commands(), FakeFiles()),
        "/etc/machine-id: No such file or directory",
    )
    var silent = _mac_commands().with_output(IOREG_CMD, "+-o Root\n")
    assert_equal(
        _machine_id_said(_mac(), silent^, FakeFiles()),
        "ioreg printed no IOPlatformUUID",
    )
    var down = _mac_commands().with_failure(IOREG_CMD, "ioreg: not found")
    assert_equal(
        _machine_id_said(_mac(), down^, FakeFiles()), "ioreg: not found"
    )


def test_the_host_id_is_hashed_not_raw() raises:
    """The default host id is a salted hash of the machine id and never the
    machine id: `h-` and 32 lower case hex digits, equal to the first 16 bytes
    of the SHA-256 of `js-agent host id v1`, a NUL byte and the machine id; the
    same machine gives the same id and another machine another.

    Catches: an id that leaks the machine id, one that is not a valid host id, one that changes
    from run to run, and a changed salt."""
    var id = host_id(MACHINE_ID)
    assert_equal(id, MACHINE_HOST_ID)
    assert_equal(id.byte_length(), 34)
    assert_true(id.startswith("h-"))
    for byte in id.as_bytes()[2:]:
        var hex = (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)
        assert_true(hex, id)
    assert_false(MACHINE_ID in id)
    assert_equal(id, host_id(MACHINE_ID))
    assert_equal(host_id("another-machine"), OTHER_HOST_ID)


def test_metal_counts_when_the_profiler_lists_no_apple_adapter() raises:
    """A Mac whose `system_profiler` lists no display adapter and whose Metal
    lists the `Apple Paravirtual device` (a macOS virtual machine) reports one
    GPU of class `apple-m` (accelerator `apple` / `apple-m`, no device list, no
    warning).

    Catches: a macOS virtual machine offered as GPU-less while its jobs can use Metal."""
    var metal = List[String]()
    metal.append("Apple Paravirtual device")
    var commands = _mac_commands().with_output(PROFILER_CMD, NO_ADAPTER)
    var found = detect(_mac(), commands, FakeFiles(), metal)
    assert_equal(found.gpus.count, UInt64(1))
    assert_equal(_text(found.gpus.class_), APPLE_GPU_CLASS)
    assert_equal(len(found.gpus.devices), 0)
    var apple_gpu = accelerator(found.gpus.class_.value(), found.gpus.count, found.gpus.devices.copy()).value().copy()
    assert_equal(apple_gpu.vendor, "apple")
    assert_equal(apple_gpu.model, "apple-m")
    assert_equal(Int(apple_gpu.count), 1)
    _quiet(found)


def _metal_count(profile: String, metal: List[String]) raises -> Gpus:
    var commands = _mac_commands().with_output(PROFILER_CMD, profile)
    var found = detect(_mac(), commands, FakeFiles(), metal)
    _quiet(found)
    return found.gpus.copy()


def test_metal_is_asked_only_when_the_profiler_counts_no_apple_gpu_and_counts_only_apple_devices() raises:
    """The boundaries of the Metal count on a Mac, each with no warning: Metal
    is asked only when `system_profiler` counts no Apple GPU, so a Mac whose
    `system_profiler` lists its Apple M2 Pro and whose Metal lists it too has
    one GPU, not two; only names beginning with `Apple` count, so a Mac whose
    only GPUs are AMD's and Intel's has none; each Apple device counts, so two
    have two; and a Mac where neither lists a GPU has none.

    Catches: a GPU counted twice, another vendor's GPU offered as `apple-m`, and a count that
    stops at one."""
    var m2 = List[String]()
    m2.append("Apple M2 Pro")
    var gpus = _metal_count(APPLE_M2, m2^)
    assert_equal(gpus.count, UInt64(1))
    assert_equal(_text(gpus.class_), APPLE_GPU_CLASS)

    var other = List[String]()
    other.append("AMD Radeon Pro 5500M")
    other.append("Intel(R) UHD Graphics 630")
    gpus = _metal_count(AMD_MAC, other^)
    assert_true(_is_none(gpus))

    var two = List[String]()
    two.append("Apple Paravirtual device")
    two.append("Apple M2 Pro")
    gpus = _metal_count(NO_ADAPTER, two^)
    assert_equal(gpus.count, UInt64(2))
    assert_equal(_text(gpus.class_), APPLE_GPU_CLASS)
    assert_equal(len(gpus.devices), 0)

    gpus = _metal_count(NO_ADAPTER, List[String]())
    assert_true(_is_none(gpus))


def test_a_failed_profiler_offers_no_gpu_whatever_metal_lists() raises:
    """A `system_profiler` that fails stays a failed GPU probe, whatever Metal
    lists: no GPU and the one warning, for a program that is absent and for
    output that is no JSON.

    Catches: a probe failure hidden behind Metal's answer, which would offer a GPU the operator
    is told nothing about."""
    var metal = List[String]()
    metal.append("Apple Paravirtual device")
    var absent = _mac_commands().with_failure(PROFILER_CMD, "system_profiler: not found")
    var found = detect(_mac(), absent, FakeFiles(), metal)
    assert_true(_is_none(found.gpus))
    assert_equal(_joined(found.warnings), "GPU probe failed (system_profiler: not found); offering no GPU")
    var text = _mac_commands().with_output(PROFILER_CMD, "Graphics/Displays:\n")
    found = detect(_mac(), text, FakeFiles(), metal)
    assert_true(_is_none(found.gpus))
    assert_equal(len(found.warnings), 1)
    assert_true(found.warnings[0].startswith(GPU_FAILED), found.warnings[0])


def test_a_linux_host_never_counts_metal_devices() raises:
    """A Linux host never counts Metal devices: with two A100s it reports the
    two NVIDIA GPUs, and with `nvidia-smi` absent it reports none and the
    probe's warning, though its Metal seam lists an Apple device.

    Catches: the Metal count reaching a host that is no Mac."""
    var metal = List[String]()
    metal.append("Apple Paravirtual device")
    var commands = _linux_commands()
    var found = detect(_linux(), commands, _linux_files(), metal)
    assert_equal(found.gpus.count, UInt64(2))
    assert_equal(_text(found.gpus.class_), "nvidia-a100-sxm4-80gb")

    var absent = _linux_commands().with_failure(NVIDIA_CMD, "nvidia-smi: not found")
    found = detect(_linux(), absent, _linux_files(), metal)
    assert_true(_is_none(found.gpus))
    assert_equal(len(found.warnings), 1)


def test_the_nvidia_parser_reads_the_lines_and_names_what_it_refuses() raises:
    """`nvidia` reads one device a line (fields trimmed, memory in MiB), skips
    blank lines, gives no GPU for empty output and refuses a line of the wrong
    shape by name.

    Catches: a split that keeps the padding of a field and a refusal worded differently from the
    Rust one."""
    var gpus = nvidia(String(A100_A) + "\n   \n" + A100_B)
    assert_equal(gpus.count, UInt64(2))
    assert_equal(gpus.devices[0].memory_bytes, UInt64(81920) << 20)
    assert_equal(_text(gpus.class_), "nvidia-a100-sxm4-80gb")
    assert_true(_is_none(nvidia("")))
    var said = String("accepted")
    try:
        _ = nvidia("0, GPU-1, NVIDIA A100, 81920, extra\n")
    except e:
        said = e.message.copy()
    assert_equal(said, "nvidia-smi printed a line of 5 fields, not 4")


def test_a_class_is_the_lower_case_words_of_a_model() raises:
    """`class_of` lower-cases a model and joins its alphanumeric words with `-`:
    `NVIDIA A100-SXM4-80GB` is `nvidia-a100-sxm4-80gb`; a model with no letter or
    digit has none.

    Catches: a class that keeps upper case or punctuation, or one made from a model with no
    letter or digit."""
    assert_equal(_text(class_of("NVIDIA A100-SXM4-80GB")), "nvidia-a100-sxm4-80gb")
    assert_equal(_text(class_of("  Tesla  T4 ")), "tesla-t4")
    assert_equal(_text(class_of("---")), "none")
    assert_equal(_text(class_of("")), "none")


def test_the_apple_parser_counts_apple_adapters_then_metal() raises:
    """`apple` counts the adapters whose vendor holds `Apple`, asks Metal only
    when it counted none, and refuses text that is no JSON or has no
    `SPDisplaysDataType` list, by the Rust words.

    Catches: a Metal count added to adapters the profiler listed, and text that is no JSON read
    as a Mac with no GPU."""
    var none = List[String]()
    assert_equal(apple(APPLE_M2, none).count, UInt64(1))
    assert_equal(apple(AMD_MAC, none).count, UInt64(0))
    var said = String("accepted")
    try:
        _ = apple("not json", none)
    except e:
        said = e.message.copy()
    assert_equal(said, "system_profiler printed no JSON")
    said = String("accepted")
    try:
        _ = apple('{"SPHardwareDataType": []}', none)
    except e:
        said = e.message.copy()
    assert_equal(said, "system_profiler printed no SPDisplaysDataType list")


def test_memory_is_memtotal_in_bytes() raises:
    """`meminfo_total` reads the `MemTotal:` line in KiB as bytes, saturating,
    and refuses a file with none.

    Catches: kibibytes sent as bytes, a product that wraps, and a file with no `MemTotal` read
    as 0 bytes."""
    assert_equal(meminfo_total(MEMINFO), UInt64(32) * GIB)
    assert_equal(meminfo_total("MemTotal: 18446744073709551615 kB\n"), UInt64.MAX)
    var said = String("accepted")
    try:
        _ = meminfo_total("MemFree: 1 kB\n")
    except e:
        said = e.message.copy()
    assert_equal(said, "/proc/meminfo has no MemTotal")


def test_the_free_disk_is_read_from_the_capacity_column_back() raises:
    """`free_bytes` reads the `Available` column of the one row of `df -P -k`
    in bytes, from the `Capacity` column (`NN%`) back, so a file system or mount
    point with spaces in its name does not shift the column: an exact GiB is
    that many bytes, and one KiB less is one KiB less.

    Catches: a disk read in the wrong unit or from the wrong column, and `df` output with no
    row."""
    var head = "Filesystem 1024-blocks Used Available Capacity Mounted on\n"
    var rows = List[String]()
    var wants = List[UInt64]()
    rows.append("/dev/sda1 900 100 10485760 11% /")
    wants.append(UInt64(10) * GIB)
    rows.append("/dev/sda1 900 100 10485759 11% /")
    wants.append(UInt64(10) * GIB - 1024)
    rows.append("/dev/disk3 s1 900 100 3145728 11% /Volumes/My Disk 100%")
    wants.append(UInt64(3) * GIB)
    for i in range(len(rows)):
        var commands = FakeCommands().with_output("/bin/df -P -k /scratch", head + rows[i] + "\n")
        assert_equal(free_bytes(commands, "/scratch"), wants[i], rows[i])
        assert_equal(commands.ran[0], "/bin/df -P -k /scratch")

    var said = String("accepted")
    try:
        var empty = FakeCommands().with_output("/bin/df -P -k /scratch", head)
        _ = free_bytes(empty, "/scratch")
    except e:
        said = e.message.copy()
    assert_equal(said, "df printed no free space for the volume")
    said = String("accepted")
    try:
        var no_percent = FakeCommands().with_output("/bin/df -P -k /scratch", head + "/dev/sda1 900 100 5 /\n")
        _ = free_bytes(no_percent, "/scratch")
    except e:
        said = e.message.copy()
    assert_equal(said, "df printed no free space for the volume")
    said = String("accepted")
    try:
        var down = FakeCommands().with_failure("/bin/df -P -k /scratch", "/bin/df: not found")
        _ = free_bytes(down, "/scratch")
    except e:
        said = e.message.copy()
    assert_equal(said, "/bin/df: not found")


def test_the_current_platform_is_the_build_target_in_the_one_spelling() raises:
    """`Platform.current()` is `linux` on a Linux build and `macos` on a Mac,
    and its architecture is `x86_64` on x86 and `arm64` elsewhere, in the one
    spelling `normalise_arch` keeps (never `aarch64`).

    Catches: a platform that names the wrong OS for the build, or reports
    `aarch64`, which the capability `arch` never holds."""
    var here = Platform.current()
    comptime if CompilationTarget.is_macos():
        assert_equal(here.os, "macos")
        assert_true(here.is_macos())
    else:
        assert_equal(here.os, "linux")
        assert_false(here.is_macos())
    comptime if CompilationTarget.is_x86():
        assert_equal(here.arch, "x86_64")
    else:
        assert_equal(here.arch, "arm64")
    assert_equal(normalise_arch(here.arch), here.arch)
    assert_true(Platform.current() == here)


def main() raises:
    test_the_current_platform_is_the_build_target_in_the_one_spelling()
    test_nvidia_csv_gives_devices_and_a_class()
    test_the_swap_size_is_swaptotal()
    test_the_swap_total_parser_reads_the_line_and_nothing_else()
    test_zswap_is_the_enabled_parameter()
    test_the_mac_compressor_is_the_compressor_and_swap_config()
    test_the_compressor_parser_reads_exactly_two_readings()
    test_the_agent_reports_the_family_the_variant_and_the_minimum_memory()
    test_no_nvidia_output_is_no_gpu_without_a_warning()
    test_gpu_probe_failure_reports_zero_and_warns()
    test_an_apple_gpu_is_one_gpu_of_class_apple_m()
    test_helpers_are_started_by_absolute_path()
    test_a_probe_the_runner_gave_up_on_offers_no_gpu()
    test_gpu_text_the_wire_refuses_drops_the_gpus_with_a_warning()
    test_a_mac_with_an_amd_gpu_offers_none()
    test_missing_cpu_or_memory_facts_are_errors()
    test_a_missing_getconf_falls_back_to_the_standard_count_with_a_warning()
    test_the_warnings_come_in_the_order_cpu_cgroup_gpu()
    test_the_machine_id_is_read_per_platform()
    test_the_host_id_is_hashed_not_raw()
    test_metal_counts_when_the_profiler_lists_no_apple_adapter()
    test_metal_is_asked_only_when_the_profiler_counts_no_apple_gpu_and_counts_only_apple_devices()
    test_a_failed_profiler_offers_no_gpu_whatever_metal_lists()
    test_a_linux_host_never_counts_metal_devices()
    test_the_nvidia_parser_reads_the_lines_and_names_what_it_refuses()
    test_a_class_is_the_lower_case_words_of_a_model()
    test_the_apple_parser_counts_apple_adapters_then_metal()
    test_memory_is_memtotal_in_bytes()
    test_the_free_disk_is_read_from_the_capacity_column_back()
    print("test_facts: PASS")
