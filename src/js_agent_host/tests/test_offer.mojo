# =============================================================================
# test_offer.mojo: the hello of a Linux host (js_agent_host.host.offer): what a
# host has, lowered by the flags and never raised by them.
#
# Ported from crates/js-agent/tests/agent/flags.rs (`the_hello_offers_what_was_detected`,
# `detected_shape_capped_by_flags_never_raised`, `gpu_class_names_offered_gpus_only`,
# `detected_capabilities_and_bad_labels_are_refused`,
# `host_id_problems_are_refused_before_the_hello`, `undetectable_cpu_is_refused`,
# `a_low_water_mark_without_a_scratch_root_is_refused`), from
# crates/js-agent/tests/agent/container.rs (`flags_cap_the_container_limit_and_never_raise_it`,
# `the_hello_reports_the_lowest_memory_limit_on_the_agents_path_as_its_memory_cap`,
# `cgroup_v1_is_warned_about_and_only_then`), from
# crates/js-agent/tests/agent/facts.rs (`the_override_flag_goes_through_the_table`,
# `a_failed_probe_shows_in_the_hello_and_on_stderr`,
# `host_id_is_hashed_not_raw` as the hello carries the id) and from
# crates/js-agent/tests/agent/jobs/contract.rs
# (`the_contract_capabilities_cannot_be_set_by_flag`, `flag_cannot_claim_scratch_quota`,
# `the_free_disk_of_the_work_volume_is_reported_in_whole_gib`).
#
# Differences from the Rust tests: `offer` is called on its own, over the fake
# machine of js_agent_host.fake, and the hello it makes is looked at directly
# (the Rust tests run the whole program and read the JSON it sent). The hello of a
# Mac is refused by this release, so the Rust Mac cases are one refusal here. The
# check that the hello as a whole is acceptable to the wire is made by the program
# that sends it, so a label the wire refuses and a host id it refuses are not
# refused by `offer`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire import Phase
from js_wire.limits import MAX_DISK_BYTES

from js_agent_host.facts import GIB, Platform
from js_agent_host.fake import FakeCommands, FakeFiles
from js_agent_host.flags import AgentFlags, KeyValue, read_agent_flags
from js_agent_host.host import (
    PreparedHello,
    capabilities,
    capped,
    class_,
    offer,
    offered_disk_bytes,
)
from js_agent_host.seams import FileFacts

comptime CPU_CMD = "/usr/bin/getconf _NPROCESSORS_ONLN"
comptime NVIDIA_CMD = "/usr/bin/nvidia-smi --query-gpu=index,uuid,name,memory.total --format=csv,noheader,nounits"
comptime MACHINE_ID = "3f0a6c1d9e8b4a7c92d1e5f60718293a"
comptime MACHINE_HOST_ID = "h-a0d77c993a46e6b572f0e951975e9a1c"
comptime MEMINFO = "MemTotal:       33554432 kB\nMemFree:         1048576 kB\nMemAvailable:   20971520 kB\n"
comptime A100_A = "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA A100-SXM4-80GB, 81920\n"
comptime A100_B = "1, GPU-77a0c2d4-5e19-4b3f-8c66-0d9e1f2a3b02, NVIDIA A100-SXM4-80GB, 81920\n"
comptime H100_A = "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA H100 80GB HBM3, 81559\n"
comptime H100_B = "1, GPU-88b1d3e5-6f2a-4c40-9d77-1e0f2a3b4c03, NVIDIA H100 80GB HBM3, 81559\n"
comptime LOWERS = "; a flag only lowers what the host has"
comptime DF_HEAD = "Filesystem 1024-blocks Used Available Capacity Mounted on\n"
comptime DF_LINE = "/bin/df -P -k /scratch"
comptime CGROUP_V1 = "12:cpu,cpuacct:/docker/abc\n1:name=systemd:/docker/abc\n"
comptime TWO_A100_HELLO = '{"protocol":{"min":1,"max":1},"host_id":"build-1","pool":"p","agent_version":"V","shape":{"cpu_millis":8000,"memory_bytes":34359738368,"gpus":2,"gpu_class":"nvidia-a100-sxm4-80gb","accelerator":{"vendor":"nvidia","model":"nvidia-a100","variant_spelling":"nvidia-a100-sxm4-80gb","count":2,"memory_per_device_bytes":85899345920}},"capabilities":{"arch":"x86_64","os":"linux"},"gpu_devices":[{"index":0,"uuid":"GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01","model":"NVIDIA A100-SXM4-80GB","memory_bytes":85899345920},{"index":1,"uuid":"GPU-77a0c2d4-5e19-4b3f-8c66-0d9e1f2a3b02","model":"NVIDIA A100-SXM4-80GB","memory_bytes":85899345920}],"labels":{},"phase":"serving","held":[]}'


def _linux() -> Platform:
    return Platform("linux", "x86_64")


def _commands() -> FakeCommands:
    """A Linux host with 8 CPUs and two A100s (Rust's `linux_host`)."""
    return (
        FakeCommands()
        .with_output(CPU_CMD, "8\n")
        .with_output(NVIDIA_CMD, String(A100_A) + A100_B)
    )


def _files() -> FakeFiles:
    """A Linux host with 32 GiB and a machine id."""
    return (
        FakeFiles()
        .with_file("/proc/meminfo", MEMINFO)
        .with_file("/etc/machine-id", String(MACHINE_ID) + "\n")
    )


def _flags(*words: String) raises -> AgentFlags:
    """The flags of `--server s --pool p` and `words`, read as the agent reads
    a command line."""
    var args = List[String]()
    args.append("js-agent")
    args.append("--server")
    args.append("s")
    args.append("--pool")
    args.append("p")
    for k in range(len(words)):
        args.append(words[k])
    return read_agent_flags(args, UInt32(0), FakeFiles(), String("0.1.0"))


def _offer(
    flags: AgentFlags, var commands: FakeCommands, files: FakeFiles
) raises -> PreparedHello:
    return offer(flags, _linux(), commands, files, String("V"), UInt32(0))


def _refused(
    flags: AgentFlags, var commands: FakeCommands, files: FakeFiles
) -> String:
    """The text `offer` refuses with; `offered` when it does not."""
    try:
        _ = offer(flags, _linux(), commands, files, String("V"), UInt32(0))
    except e:
        return e.message.copy()
    return String("offered")


def _cap(prepared: PreparedHello, key: String) -> String:
    """The capability `key` of the hello; `absent` when it is not there."""
    var value = prepared.hello.capabilities.get(key)
    if value:
        return value.value().copy()
    return String("absent")


def _in_cgroup(path: String, *named: String) -> FakeFiles:
    """The Linux host whose process is in the cgroup `path`, with the files
    named in pairs (a name relative to `/sys/fs/cgroup`, then its text)."""
    var files = _files().with_file("/proc/self/cgroup", "0::" + path + "\n")
    var k = 0
    while k + 1 < len(named):
        files = files^.with_file("/sys/fs/cgroup" + named[k], named[k + 1])
        k += 2
    return files^


def _warnings(prepared: PreparedHello) -> String:
    return String("|").join(prepared.warnings)


def test_the_hello_offers_what_was_detected() raises:
    """The hello of a Linux host with two A100s is exactly the Rust hello: the
    protocol, the host id, the pool, the agent version, the detected shape, the
    accelerator (family, variant spelling, count, least memory), the devices, the
    capabilities `os` and `arch` only, no label, serving and nothing held.

    Catches: a figure lost between the facts and the hello, and a member out of its order."""
    var prepared = _offer(_flags("--host-id", "build-1"), _commands(), _files())
    assert_equal(prepared.hello.encode(), TWO_A100_HELLO)
    assert_equal(len(prepared.warnings), 0)
    var hello = prepared.hello.copy()
    assert_equal(hello.host_id, "build-1")
    assert_equal(hello.pool, "p")
    assert_equal(hello.agent_version, "V")
    assert_true(hello.phase == Phase.Serving)
    assert_equal(Int(hello.protocol.min), 1)
    assert_equal(Int(hello.protocol.max), 1)
    assert_equal(hello.shape.cpu_millis, UInt64(8000))
    assert_equal(hello.shape.memory_bytes, UInt64(32) * GIB)
    assert_equal(hello.shape.gpus, UInt64(2))
    assert_equal(hello.shape.disk_bytes, UInt64(0))
    assert_equal(len(hello.gpu_devices), 2)
    assert_equal(len(hello.labels), 0)


def test_the_operators_labels_and_capabilities_reach_the_hello() raises:
    """The operator's labels and capabilities are in the hello beside the
    detected `os` and `arch`; a key given twice takes its last value; and the
    architecture is in the one spelling: a host whose platform says `aarch64`, as
    Rust names it, reports `arm64`.

    Catches: an agent that sends `aarch64` and one that keeps the first of two values."""
    var flags = _flags(
        "--host-id",
        "build-1",
        "--label",
        "rack=r1",
        "--label",
        "rack=r2",
        "--label",
        "zone=a",
        "--capability",
        "toolchain=xcode16",
        "--capability",
        "toolchain=xcode17",
    )
    var prepared = _offer(flags, _commands(), _files())
    assert_equal(String(",").join(prepared.hello.capabilities.keys()), "arch,os,toolchain")
    assert_equal(_cap(prepared, "toolchain"), "xcode17")
    assert_equal(_cap(prepared, "os"), "linux")
    assert_equal(_cap(prepared, "arch"), "x86_64")
    assert_equal(String(",").join(prepared.hello.labels.keys()), "rack,zone")
    assert_equal(prepared.hello.labels.get("rack").value(), "r2")
    assert_equal(prepared.hello.labels.get("zone").value(), "a")

    var arm_commands = _commands()
    var arm = offer(_flags("--host-id", "build-1"), Platform("linux", "aarch64"), arm_commands, _files(), String("V"), UInt32(0))
    assert_equal(_cap(arm, "arch"), "arm64")


def test_the_hello_of_a_mac_is_not_served_by_this_release() raises:
    """A macOS platform is refused whole, with the text that says the Rust
    release serves it, before any probe runs.

    Catches: a Mac offered a hello this release cannot make."""
    var commands = _commands()
    var flags = _flags("--host-id", "mac-1")
    var files = _files()
    var said = String("offered")
    try:
        _ = offer(flags, Platform("macos", "aarch64"), commands, files, String("V"), UInt32(0))
    except e:
        said = e.message.copy()
    assert_equal(
        said,
        "the hello of a Mac is not served by this release yet; the Rust release of js-agent serves it",
    )
    assert_equal(len(commands.ran), 0)


def test_detected_shape_capped_by_flags_never_raised() raises:
    """Every flag lowers what was detected and none raises it: lowered values
    reach the hello (and the GPU devices listed shrink to the count), a flag
    equal to the detection is accepted, `--gpus 0` offers none, and a flag above
    the detection is refused naming the flag and the figure detected.

    Catches: an agent that lets an operator advertise more than the machine has."""
    var low = _offer(
        _flags("--host-id", "h", "--cpu-millis", "2000", "--memory-bytes", "1073741824", "--gpus", "1"),
        _commands(),
        _files(),
    )
    assert_equal(low.hello.shape.cpu_millis, UInt64(2000))
    assert_equal(low.hello.shape.memory_bytes, UInt64(1073741824))
    assert_equal(low.hello.shape.gpus, UInt64(1))
    assert_equal(len(low.hello.gpu_devices), 1)
    assert_equal(Int(low.hello.gpu_devices[0].index), 0)
    assert_equal(Int(low.hello.shape.accelerator.value().count), 1)

    var equal = _offer(_flags("--host-id", "h", "--cpu-millis", "8000", "--gpus", "2"), _commands(), _files())
    assert_equal(equal.hello.shape.cpu_millis, UInt64(8000))
    assert_equal(equal.hello.shape.gpus, UInt64(2))
    assert_equal(len(equal.hello.gpu_devices), 2)

    var none = _offer(_flags("--host-id", "h", "--gpus", "0"), _commands(), _files())
    assert_equal(none.hello.shape.gpus, UInt64(0))
    assert_false(Bool(none.hello.shape.gpu_class))
    assert_false(Bool(none.hello.shape.accelerator))
    assert_equal(len(none.hello.gpu_devices), 0)

    assert_equal(
        _refused(_flags("--host-id", "h", "--cpu-millis", "8001"), _commands(), _files()),
        String("--cpu-millis: 8001 is above the 8000 detected") + LOWERS,
    )
    assert_equal(
        _refused(_flags("--host-id", "h", "--memory-bytes", "34359738369"), _commands(), _files()),
        String("--memory-bytes: 34359738369 is above the 34359738368 detected") + LOWERS,
    )
    assert_equal(
        _refused(_flags("--host-id", "h", "--gpus", "3"), _commands(), _files()),
        String("--gpus: 3 is above the 2 detected") + LOWERS,
    )


def test_the_lowering_functions_alone() raises:
    """`capped` gives the detected figure for no flag, the flag's when it is not
    above the detection, and refuses a flag above it; `class_` gives the
    operator's name, else the detected one, none when no GPU is offered, and
    refuses a name then.

    Catches: a `capped` that lets a flag raise a figure above the detection, or a `class_` that
    names a GPU when none is offered."""
    assert_equal(capped("--gpus", None, UInt64(5)), UInt64(5))
    assert_equal(capped("--gpus", Optional[UInt64](UInt64(0)), UInt64(5)), UInt64(0))
    assert_equal(capped("--gpus", Optional[UInt64](UInt64(5)), UInt64(5)), UInt64(5))
    var said = String("capped")
    try:
        _ = capped("--gpus", Optional[UInt64](UInt64(6)), UInt64(5))
    except e:
        said = e.message.copy()
    assert_equal(said, String("--gpus: 6 is above the 5 detected") + LOWERS)

    var named = Optional[String]("nvidia-a100")
    var seen = Optional[String]("nvidia-h100")
    assert_equal(class_(named, UInt64(1), seen).value(), "nvidia-a100")
    assert_equal(class_(None, UInt64(1), seen).value(), "nvidia-h100")
    assert_false(Bool(class_(None, UInt64(0), seen)))
    assert_false(Bool(class_(None, UInt64(1), None)))
    said = String("class")
    try:
        _ = class_(named, UInt64(0), seen)
    except e:
        said = e.message.copy()
    assert_equal(said, "--gpu-class: the host offers no GPU to name")


def test_gpu_class_names_offered_gpus_only() raises:
    """`--gpu-class` renames the offered GPUs' class, and is refused when no GPU
    is offered (none detected, or `--gpus 0`).

    Catches: a `--gpu-class` accepted on a host that offers no GPU, so the class names nothing."""
    var hello = _offer(_flags("--host-id", "h", "--gpu-class", "nvidia-a100"), _commands(), _files()).hello.copy()
    assert_equal(hello.shape.gpu_class.value(), "nvidia-a100")
    assert_equal(
        _refused(_flags("--host-id", "h", "--gpus", "0", "--gpu-class", "nvidia-a100"), _commands(), _files()),
        "--gpu-class: the host offers no GPU to name",
    )
    var gone = _commands().with_failure(NVIDIA_CMD, "nvidia-smi: not found")
    assert_equal(
        _refused(_flags("--host-id", "h", "--gpu-class", "nvidia-a100"), gone^, _files()),
        "--gpu-class: the host offers no GPU to name",
    )


def test_the_override_flag_goes_through_the_table() raises:
    """`--gpu-class nvidia-a100-sxm4-80gb` goes through the alias table like a
    name read from the driver: on a host whose devices print as H100s, the hello
    reports the A100 family with the override text as the variant spelling, and
    the memory is still the least the devices measured.

    Catches: an override that is sent as a bare class with no family, or one that keeps the
    detected model."""
    var h100s = _commands().with_output(NVIDIA_CMD, String(H100_A) + H100_B)
    var hello = _offer(_flags("--host-id", "h", "--gpu-class", "nvidia-a100-sxm4-80gb"), h100s^, _files()).hello.copy()
    assert_equal(hello.shape.gpu_class.value(), "nvidia-a100-sxm4-80gb")
    var accelerator = hello.shape.accelerator.value().copy()
    assert_equal(accelerator.vendor, "nvidia")
    assert_equal(accelerator.model, "nvidia-a100")
    assert_equal(accelerator.variant_spelling.value(), "nvidia-a100-sxm4-80gb")
    assert_equal(Int(accelerator.count), 2)
    assert_equal(accelerator.memory_per_device_bytes.value(), UInt64(81559) << 20)


def test_a_failed_probe_shows_in_the_hello_and_in_the_warnings() raises:
    """A GPU probe that fails offers no GPU and one warning that carries the
    probe's words: the hello says `gpus` 0 with no class and no device, and keeps
    the CPUs and memory.

    Catches: a probe failure that ends the offer."""
    var gone = _commands().with_failure(NVIDIA_CMD, "nvidia-smi: not found")
    var prepared = _offer(_flags("--host-id", "gpu-less"), gone^, _files())
    assert_equal(prepared.hello.shape.gpus, UInt64(0))
    assert_equal(len(prepared.hello.gpu_devices), 0)
    assert_false(Bool(prepared.hello.shape.gpu_class))
    assert_equal(prepared.hello.shape.cpu_millis, UInt64(8000))
    assert_equal(_warnings(prepared), "GPU probe failed (nvidia-smi: not found); offering no GPU")


def test_detected_capabilities_cannot_be_set_by_flag() raises:
    """An operator cannot give a capability the host reports itself: `os`,
    `arch`, `os_version`, `xcode`, `vm.image`, `vm-mounts`, the contract keys,
    the disk and quota keys, the fuse keys, the six job keys, `host-jobs`,
    `egress` and `egress-ports`, a `sim.` key and a `mount-provider.` key are
    each refused naming the key, and the first one given is the one named. A key
    of another name is passed on.

    Catches: a pool's contract satisfied by a flag instead of by what the host has."""
    var keys = List[String]()
    for key in [
        "os",
        "arch",
        "os_version",
        "xcode",
        "vm.image",
        "vm-mounts",
        "runtime",
        "exec",
        "gpu-toolkit",
        "gpu-passthrough",
        "disk-gib",
        "memory-cap-bytes",
        "swap-bytes",
        "run-files",
        "scratch-quota",
        "scratch-default-gib",
        "layered-rootfs",
        "fuse-device",
        "fuse-jobs",
        "fuse-uring",
        "per-job",
        "start-fence",
        "silence-bound",
        "dispatch-poll",
        "load-admission",
        "host-jobs",
        "egress",
        "egress-ports",
        "sim.speed",
        "mount-provider.tierstore",
        "vm.slots",
    ]:
        keys.append(String(key))
    for key in keys:
        var flags = _flags("--host-id", "h", "--capability", key + "=container")
        assert_equal(
            _refused(flags, _commands(), _files()),
            "--capability: " + key + " is detected and cannot be set",
            key,
        )
    var first = _flags("--host-id", "h", "--capability", "ok=1", "--capability", "runtime=x", "--capability", "os=y")
    assert_equal(
        _refused(first, _commands(), _files()),
        "--capability: runtime is detected and cannot be set",
    )
    var given = List[KeyValue]()
    given.append(KeyValue("toolchain", "xcode16"))
    given.append(KeyValue("toolchain", "xcode17"))
    var table = capabilities(_linux(), given)
    assert_equal(table.get("toolchain").value(), "xcode17")
    assert_equal(table.get("os").value(), "linux")
    assert_equal(table.get("arch").value(), "x86_64")
    assert_equal(len(table), 3)


def test_host_id_problems_are_refused() raises:
    """The default host id is the salted hash of the machine id, never the
    machine id; `--host-id` wins and reads no machine id; a machine id that
    cannot be read points at `--host-id`; and a facts file is read as the agent's
    user or root only.

    Catches: an id that leaks the machine id and a host that starts with no id."""
    var prepared = _offer(_flags(), _commands(), _files())
    assert_equal(prepared.hello.host_id, MACHINE_HOST_ID)
    assert_false(MACHINE_ID in prepared.hello.encode())
    for warning in prepared.warnings:
        assert_false(MACHINE_ID in warning)

    var given = _offer(_flags("--host-id", "mine"), _commands(), FakeFiles().with_file("/proc/meminfo", MEMINFO))
    assert_equal(given.hello.host_id, "mine")

    var no_file = FakeFiles().with_file("/proc/meminfo", MEMINFO)
    assert_equal(
        _refused(_flags(), _commands(), no_file),
        "cannot read the machine id (/etc/machine-id: No such file or directory); pass --host-id",
    )
    var empty = _files().with_file("/etc/machine-id", "\n")
    assert_equal(
        _refused(_flags(), _commands(), empty),
        "cannot read the machine id (/etc/machine-id is empty); pass --host-id",
    )

    var text = '{"schema":1,"host_id":"from-facts-1"}'
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    var facts = _files().with_facts("/var/lib/hostkeeper/facts.json", FileFacts(True, 0o644, UInt32(0), bytes.copy()))
    var from_facts = _offer(_flags("--host-id-from-facts", "/var/lib/hostkeeper/facts.json"), _commands(), facts)
    assert_equal(from_facts.hello.host_id, "from-facts-1")
    var foreign = _files().with_facts("/var/lib/hostkeeper/facts.json", FileFacts(True, 0o644, UInt32(4242), bytes.copy()))
    assert_equal(
        _refused(_flags("--host-id-from-facts", "/var/lib/hostkeeper/facts.json"), _commands(), foreign),
        "--host-id-from-facts /var/lib/hostkeeper/facts.json: owned by uid 4242, not root or the agent's user",
    )


def test_undetectable_cpu_or_memory_is_refused() raises:
    """A probe whose figure the agent cannot guess refuses the offer, with the
    detection's text: a `getconf` that prints no number (an absent one is counted
    by the standard library), and a missing memory figure.

    Catches: an offer made with a guessed CPU count or memory when the probe printed no usable
    figure."""
    var many = _commands().with_output(CPU_CMD, "many\n")
    assert_equal(
        _refused(_flags("--host-id", "h"), many^, _files()),
        "cannot count the CPUs: getconf did not print a number",
    )
    assert_equal(
        _refused(_flags("--host-id", "h"), _commands(), FakeFiles()),
        "cannot size memory: /proc/meminfo: No such file or directory",
    )


def test_a_low_water_mark_without_a_scratch_root_is_refused() raises:
    """`--scratch-low-water-gib` without `--scratch-root` is refused naming the
    flag, since there is no volume to take the mark from, before anything is
    offered.

    Catches: a mark that is silently ignored."""
    assert_equal(
        _refused(_flags("--host-id", "h", "--scratch-low-water-gib", "1"), _commands(), _files()),
        "--scratch-low-water-gib: needs --scratch-root",
    )


def _disk(row: String, low_water: String) raises -> PreparedHello:
    var commands = _commands().with_output(DF_LINE, String(DF_HEAD) + row + "\n")
    if low_water == "":
        return _offer(_flags("--host-id", "h", "--scratch-root", "/scratch"), commands^, _files())
    return _offer(
        _flags("--host-id", "h", "--scratch-root", "/scratch", "--scratch-low-water-gib", low_water),
        commands^,
        _files(),
    )


def test_the_free_disk_of_the_work_volume_is_reported_in_whole_gib() raises:
    """The hello reports `disk-gib` as the free space of the scratch root's
    volume in whole GiB rounded down (an exact GiB is that many, one KiB less is
    one fewer, under a GiB is 0), offers those bytes as the shape's disk, and a
    file system or mount point with spaces in its name does not shift the column
    read; the low-water mark is kept back, and never makes the offer negative.

    Catches: a disk read in the wrong unit, rounded up, or taken from the wrong column, and a
    mark that is not taken off."""
    var rows = List[String]()
    var gibs = List[String]()
    rows.append("/dev/sda1 900 100 10485760 11% /")
    gibs.append("10")
    rows.append("/dev/sda1 900 100 10485759 11% /")
    gibs.append("9")
    rows.append("/dev/sda1 900 100 1048575 11% /")
    gibs.append("0")
    rows.append("/dev/disk3 s1 900 100 3145728 11% /Volumes/My Disk 100%")
    gibs.append("3")
    for i in range(len(rows)):
        var prepared = _disk(rows[i], "")
        assert_equal(_cap(prepared, "disk-gib"), gibs[i], rows[i])
        assert_equal(len(prepared.warnings), 0)

    var exact = _disk("/dev/sda1 900 100 10485760 11% /", "")
    assert_equal(exact.hello.shape.disk_bytes, UInt64(10) * GIB)
    var kept = _disk("/dev/sda1 900 100 10485760 11% /", "3")
    assert_equal(kept.hello.shape.disk_bytes, UInt64(7) * GIB)
    assert_equal(_cap(kept, "disk-gib"), "7")
    var over = _disk("/dev/sda1 900 100 1048576 11% /", "5")
    assert_equal(over.hello.shape.disk_bytes, UInt64(0))


def test_a_disk_that_cannot_be_read_is_a_warning_and_no_disk() raises:
    """A `df` that fails or prints no row is the warning `--scratch-root: cannot
    read the free disk (<why>); disk-gib is not reported`: no disk is offered and
    no `disk-gib` is reported, and the hello is still made; it comes after the
    detection's own warnings.

    Catches: a start that fails on a volume it cannot measure and a disk reported as 0 when it
    was not read."""
    var down = _commands().with_failure(DF_LINE, "/bin/df: not found")
    var prepared = _offer(_flags("--host-id", "h", "--scratch-root", "/scratch"), down^, _files())
    assert_equal(prepared.hello.shape.disk_bytes, UInt64(0))
    assert_equal(_cap(prepared, "disk-gib"), "absent")
    assert_equal(
        _warnings(prepared),
        "--scratch-root: cannot read the free disk (/bin/df: not found); disk-gib is not reported",
    )

    var silent = _commands().with_output(DF_LINE, DF_HEAD)
    var no_row = _offer(_flags("--host-id", "h", "--scratch-root", "/scratch"), silent^, _files())
    assert_equal(
        _warnings(no_row),
        "--scratch-root: cannot read the free disk (df printed no free space for the volume); disk-gib is not reported",
    )

    var both = _commands().with_failure(NVIDIA_CMD, "nvidia-smi: not found").with_failure(DF_LINE, "/bin/df: not found")
    var ordered = _offer(_flags("--host-id", "h", "--scratch-root", "/scratch"), both^, _files())
    assert_equal(len(ordered.warnings), 2)
    assert_true(ordered.warnings[0].startswith("GPU probe failed ("))
    assert_true(ordered.warnings[1].startswith("--scratch-root: cannot read the free disk ("))


def test_the_offered_disk_is_the_free_space_less_the_low_water_mark() raises:
    """`offered_disk_bytes` is the free bytes less the mark in GiB, never below
    0 (a mark above the free space, or a mark so large that its bytes would
    overflow, offers none), and never above what the wire takes.

    Catches: a mark that is not taken off, a wrapped offer when the mark exceeds the free space,
    or a disk above what the wire takes."""
    assert_equal(offered_disk_bytes(UInt64(10) * GIB, None), UInt64(10) * GIB)
    assert_equal(offered_disk_bytes(UInt64(10) * GIB, Optional[UInt64](UInt64(3))), UInt64(7) * GIB)
    assert_equal(offered_disk_bytes(UInt64(10) * GIB, Optional[UInt64](UInt64(10))), UInt64(0))
    assert_equal(offered_disk_bytes(UInt64(1) * GIB, Optional[UInt64](UInt64(2))), UInt64(0))
    assert_equal(offered_disk_bytes(UInt64(0), None), UInt64(0))
    assert_equal(offered_disk_bytes(UInt64.MAX, Optional[UInt64](UInt64.MAX)), UInt64(0))
    assert_equal(offered_disk_bytes(UInt64.MAX, None), MAX_DISK_BYTES)
    assert_equal(offered_disk_bytes(MAX_DISK_BYTES, None), MAX_DISK_BYTES)


def test_a_cgroup_limit_lowers_the_offer_and_the_flags_lower_it_further() raises:
    """With a two-CPU quota and a 4 GiB memory limit in force the hello offers
    2000 millis and 4 GiB; `--cpu-millis 1000` lowers it to 1000; and
    `--cpu-millis 4000`, which the host could give but the container cannot, is
    refused naming the flag and the figure detected inside the container.

    Catches: an agent in a container that offers the whole node and a flag that raises the
    container's limit."""
    var limited = _in_cgroup("/", "/cpu.max", "200000 100000\n", "/memory.max", "4294967296\n")
    var plain = _offer(_flags("--host-id", "boxed"), _commands(), limited)
    assert_equal(plain.hello.shape.cpu_millis, UInt64(2000))
    assert_equal(plain.hello.shape.memory_bytes, UInt64(4) * GIB)
    var lowered = _offer(_flags("--host-id", "boxed", "--cpu-millis", "1000"), _commands(), limited)
    assert_equal(lowered.hello.shape.cpu_millis, UInt64(1000))
    assert_equal(
        _refused(_flags("--host-id", "boxed", "--cpu-millis", "4000"), _commands(), limited),
        String("--cpu-millis: 4000 is above the 2000 detected") + LOWERS,
    )
    assert_equal(
        _refused(_flags("--host-id", "boxed", "--memory-bytes", "8589934592"), _commands(), limited),
        String("--memory-bytes: 8589934592 is above the 4294967296 detected") + LOWERS,
    )


def test_the_hello_reports_the_lowest_memory_limit_on_the_agents_path_as_its_memory_cap() raises:
    """An agent in `jobscheduler.slice` capped at 234 GiB (its own unit uncapped)
    reports `memory-cap-bytes` as those bytes, and the lowest limit on its path
    when two cgroups have one; with no limit (`max`), a limit that is no number,
    an empty file, no cgroup files, or cgroup v1 it reports none.

    Catches: a host whose jobs the kernel holds to a cap the placer never hears of, and one
    whose jobs nothing holds that reports a cap."""
    var unit = "/jobscheduler.slice/js-agent-crun.service"
    var slice_cap = String(234 * Int(GIB))
    var slice = _in_cgroup(
        unit,
        "/jobscheduler.slice/memory.max",
        slice_cap + "\n",
        "/jobscheduler.slice/js-agent-crun.service/memory.max",
        "max\n",
    )
    assert_equal(_cap(_offer(_flags("--host-id", "boxed"), _commands(), slice), "memory-cap-bytes"), slice_cap)
    var lower = _in_cgroup(unit, "/jobscheduler.slice/memory.max", "2147483648\n", "/memory.max", "1073741824\n")
    assert_equal(_cap(_offer(_flags("--host-id", "boxed"), _commands(), lower), "memory-cap-bytes"), String(Int(GIB)))
    var texts: List[String] = ["max\n", "lots\n", ""]
    for text in texts:
        var open = _in_cgroup(unit, "/jobscheduler.slice/memory.max", text)
        assert_equal(_cap(_offer(_flags("--host-id", "boxed"), _commands(), open), "memory-cap-bytes"), "absent", text)
    assert_equal(_cap(_offer(_flags("--host-id", "boxed"), _commands(), _files()), "memory-cap-bytes"), "absent")
    var v1 = _files().with_file("/proc/self/cgroup", "12:memory:/docker/abc\n").with_file("/sys/fs/cgroup/memory.max", "1073741824\n")
    assert_equal(_cap(_offer(_flags("--host-id", "boxed"), _commands(), v1), "memory-cap-bytes"), "absent")


def test_cgroup_v1_is_warned_about_and_only_then() raises:
    """A process in cgroup v1 (version 1 lines and no `0::` line) gets a warning
    that its limits are not read, in the warnings of the offer, and the host's
    totals; a hybrid file with a `0::` line, a pure version 2 file, an absent file
    and an empty one say nothing.

    Catches: a missing warning for a v1 file, and a warning given for a hybrid, v2, empty or
    absent file."""
    var expected = "/proc/self/cgroup is cgroup v1, whose limits are not read; offering the machine's totals"
    var v1 = _files().with_file("/proc/self/cgroup", CGROUP_V1)
    var prepared = _offer(_flags("--host-id", "boxed"), _commands(), v1)
    assert_equal(_warnings(prepared), expected)
    assert_equal(prepared.hello.shape.cpu_millis, UInt64(8000))
    assert_equal(prepared.hello.shape.memory_bytes, UInt64(32) * GIB)
    var quiet_texts: List[String] = [String(CGROUP_V1) + "0::/\n", "0::/\n", "\n"]
    for text in quiet_texts:
        var quiet = _files().with_file("/proc/self/cgroup", text)
        assert_equal(_warnings(_offer(_flags("--host-id", "boxed"), _commands(), quiet)), "", text)
    assert_equal(_warnings(_offer(_flags("--host-id", "boxed"), _commands(), _files())), "")


def main() raises:
    test_the_hello_offers_what_was_detected()
    test_the_operators_labels_and_capabilities_reach_the_hello()
    test_the_hello_of_a_mac_is_not_served_by_this_release()
    test_detected_shape_capped_by_flags_never_raised()
    test_the_lowering_functions_alone()
    test_gpu_class_names_offered_gpus_only()
    test_the_override_flag_goes_through_the_table()
    test_a_failed_probe_shows_in_the_hello_and_in_the_warnings()
    test_detected_capabilities_cannot_be_set_by_flag()
    test_host_id_problems_are_refused()
    test_undetectable_cpu_or_memory_is_refused()
    test_a_low_water_mark_without_a_scratch_root_is_refused()
    test_the_free_disk_of_the_work_volume_is_reported_in_whole_gib()
    test_a_disk_that_cannot_be_read_is_a_warning_and_no_disk()
    test_the_offered_disk_is_the_free_space_less_the_low_water_mark()
    test_a_cgroup_limit_lowers_the_offer_and_the_flags_lower_it_further()
    test_the_hello_reports_the_lowest_memory_limit_on_the_agents_path_as_its_memory_cap()
    test_cgroup_v1_is_warned_about_and_only_then()
    print("test_offer: PASS")
