# js_agent_host

What the host agent says of its host, in Mojo: the port of the host facts, the host contract, the hello of a Linux
host, the trusted and flags files and the command line of `crates/js-agent` (step J16 of
`docs/design/mojo-jobscheduler.md`). The examples below are built and run as tests with the package.

The package detects the host (CPUs, memory, GPUs, swap, the cgroup limits of its process), reads the flags of
`js-agent` (a `--flags-file` expanded in place, the host id from a facts file), and builds the hello a Linux host
sends, lowering what was detected by the operator's flags. It starts no program and reads no file of its own accord:
programs go through komira's `CommandRunner` and files through the `FileReader` seam, so a test gives it a fake machine
(`js_agent_host.fake`).

It refuses by name what this release does not serve yet (the design's section 5.2). The flags of the hello (`--server`,
`--pool`, `--host-id`, `--host-id-from-facts`, `--label`, `--capability`, `--cpu-millis`, `--memory-bytes`, `--gpus`,
`--gpu-class`, `--scratch-root`, `--scratch-low-water-gib`, `--no-jobs`) and the two the agent ignores
(`--token-file`, `--instance-file`) are read; every other flag of the Rust release is refused as
`js-agent: --<flag>: <the part it belongs to> is not served by this release yet; the Rust release of js-agent serves
it`, with status 2, so a host whose unit asks for it stays on the Rust release. The flags that were removed, and the
flags of a Mac's build, are refused with the Rust texts. The hello of a Mac is refused the same way.

A flags file is read as the Rust agent reads it: a regular file owned by the user running the agent or by root, not
writable by group or others, at most 64 KiB, one flag word per line.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.fake import FakeFiles
from js_agent_host.flags_file import expand_with
from js_agent_host.seams import FileFacts

var text = String("# the pool of this fleet\n--pool=builders\n\n--no-jobs\n")
var bytes = List[UInt8]()
for b in text.as_bytes():
    bytes.append(b)
var files = FakeFiles().with_facts(
    "/etc/js-agent.flags", FileFacts(True, 0o644, UInt32(0), bytes^)
)
var args = List[String]()
args.append("js-agent")
args.append("--server=https://leases.example:7300")
args.append("--flags-file")
args.append("/etc/js-agent.flags")
var words = expand_with(args, UInt32(1000), files)
assert_equal(len(words), 4)
assert_equal(words[1], "--server=https://leases.example:7300")
assert_equal(words[2], "--pool=builders")
assert_equal(words[3], "--no-jobs")
```

A flag of a part this release does not serve is refused by name, before the parser reads the command line.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.fake import FakeFiles
from js_agent_host.flags import read_agent_flags

var args = List[String]()
args.append("js-agent")
args.append("--server=https://leases.example:7300")
args.append("--pool=p")
args.append("--egress")
args.append("open")
var status = 0
var text = String()
try:
    _ = read_agent_flags(args, UInt32(1000), FakeFiles(), "0.1.0")
except refusal:
    status = refusal.exit_status
    text = refusal.text.copy()
assert_equal(status, 2)
assert_equal(
    text,
    "js-agent: --egress: egress is not served by this release yet; the Rust"
    " release of js-agent serves it\n",
)
```

The hello of a fake Linux host: four CPUs and 16 GiB of memory, no GPU, and a host id derived from its machine id. It is the hello `offer` makes, which holds no capability of the job half (`runtime`, `exec`): the contract's reports are added to it by the agent that runs jobs.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.facts import Platform
from js_agent_host.fake import FakeCommands, FakeFiles
from js_agent_host.flags import read_agent_flags
from js_agent_host.host import offer

var files = FakeFiles().with_file(
    "/proc/meminfo", "MemTotal:       16777216 kB\nMemFree:         2097152 kB\n"
).with_file("/etc/machine-id", "0123456789abcdef0123456789abcdef\n")
var commands = FakeCommands().with_output(
    "/usr/bin/getconf _NPROCESSORS_ONLN", "4\n"
).with_output(
    "/usr/bin/nvidia-smi --query-gpu=index,uuid,name,memory.total"
    " --format=csv,noheader,nounits",
    "",
)
var args = List[String]()
args.append("js-agent")
args.append("--server=https://leases.example:7300")
args.append("--pool=p")
var flags = read_agent_flags(args, UInt32(1000), files, "0.1.0")
var prepared = offer(
    flags, Platform("linux", "x86_64"), commands, files, "0.1.0", UInt32(1000)
)
assert_equal(len(prepared.warnings), 0)
assert_equal(
    prepared.hello.encode(),
    '{"protocol":{"min":1,"max":1},"host_id":"h-63185a8a38866b1ca4318c02b53c08b2",'
    '"pool":"p","agent_version":"0.1.0","shape":{"cpu_millis":4000,'
    '"memory_bytes":17179869184,"gpus":0},"capabilities":{"arch":"x86_64",'
    '"os":"linux"},"gpu_devices":[],"labels":{},"phase":"serving","held":[]}',
)
```

## The modules, one example each

Every public function of the package is called in an example of this page; the examples run as tests with the package.

### text

`js_agent_host.text` holds the Rust string rules the ports lean on: lines, trimming, UTF-8 validation, octal and quoted forms, splitting and the `u64` parse.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.text import (
    debug_quoted,
    is_utf8,
    octal,
    parse_u64,
    rust_lines,
    rust_trim,
    split_on,
    split_whitespace,
)

var lines = rust_lines("a\n\nb\n")
assert_equal(len(lines), 3)
assert_equal(lines[0], "a")
assert_equal(lines[1], "")
assert_equal(lines[2], "b")
assert_equal(rust_trim("  x \n"), "x")

var good = List[UInt8]()
good.append(UInt8(104))
good.append(UInt8(105))
var bad = List[UInt8]()
bad.append(UInt8(0xFF))
assert_true(is_utf8(Span(good)))
assert_true(not is_utf8(Span(bad)))

assert_equal(octal(0o644, 4), "0644")
assert_equal(debug_quoted("a\"b\n"), '"a\\"b\\n"')

var words = split_whitespace(" a  b\tc ")
assert_equal(len(words), 3)
assert_equal(words[2], "c")
var pieces = split_on("a,,b", UInt8(ord(",")))
assert_equal(len(pieces), 3)
assert_equal(pieces[1], "")
assert_equal(parse_u64("42").value(), UInt64(42))
assert_true(not parse_u64("-1"))
```

### trusted_file and seams

`js_agent_host.trusted_file` reads a file only when its owner, its mode, its size and its directory are as the rule says, and `js_agent_host.seams` holds the two reads of the machine (`read_file_facts`, `read_descriptor`). The example makes its own private scratch directory.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.os.path import realpath
from std.tempfile import mkdtemp

from libc.at_calls import OpenFlags, at_cwd, fchmodat, openat
from libc.process_calls import geteuid

from js_agent_host.seams import read_descriptor, read_file_facts
from js_agent_host.trusted_file import (
    SECRET,
    TrustedRefusal,
    directory_of,
    read_trusted,
)

assert_equal(directory_of("/etc/js/creds"), "/etc/js")
assert_equal(directory_of("creds"), ".")

var dir = realpath(mkdtemp())
fchmodat(at_cwd(), dir, 0o700)
var path = dir + "/token"
with open(path, "w") as f:
    f.write("secret\n")
fchmodat(at_cwd(), path, 0o600)
var me = UInt32(Int(geteuid()))
assert_equal(read_trusted(path, me, SECRET, 64), "secret\n")

var kind = TrustedRefusal.SYSTEM
var said = String()
try:
    _ = read_trusted(path, me + 1, SECRET, 64)
except refusal:
    kind = refusal.kind
    said = refusal.message.copy()
assert_true(kind == TrustedRefusal.OWNER_OR_MODE)
assert_equal(
    said,
    "not owned by the expected user, or readable or writable by group or"
    " others",
)

var facts = read_file_facts(path, 64)
assert_true(facts.regular)
assert_equal(facts.mode, 0o600)
assert_equal(facts.uid, me)
assert_equal(len(facts.bytes), 7)

var fd = openat(at_cwd(), path, OpenFlags.READ_ONLY)
var head = read_descriptor(fd.raw(), 3)
assert_equal(String(unsafe_from_utf8=Span(head)), "sec")
_ = fd^
```

### flags_file

`js_agent_host.flags_file` reads the words of a flags file (`words`), the facts of a file from the system (`read_system`), and expands `--flags-file` in a command line (`expand`, which reads the machine's own files, so the example gives it a command line with no such flag).

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.os.path import realpath
from std.tempfile import mkdtemp

from libc.at_calls import at_cwd, fchmodat

from js_agent_host.flags_file import (
    FlagsFileErrorKind,
    expand,
    read_system,
    words,
)

var found = words("# a comment\n--pool=p\n\n  --no-jobs  \n")
assert_equal(len(found), 2)
assert_equal(found[0], "--pool=p")
assert_equal(found[1], "--no-jobs")

var kind = FlagsFileErrorKind.LINE
var said = String()
try:
    _ = words("pool=p\n")
except refusal:
    kind = refusal.kind
    said = refusal.message.copy()
assert_true(kind == FlagsFileErrorKind.NOT_A_FLAG)
assert_equal(said, "line 1: not a flag (every line must start with --)")

var args: List[String] = ["js-agent", "--pool=p"]
var same = expand(args)
assert_equal(len(same), 2)
assert_equal(same[1], "--pool=p")

var dir = realpath(mkdtemp())
fchmodat(at_cwd(), dir, 0o700)
var path = dir + "/flags"
with open(path, "w") as f:
    f.write("--pool=p\n")
fchmodat(at_cwd(), path, 0o600)
var seen = read_system(path)
assert_true(seen.regular)
assert_equal(seen.mode, 0o600)
assert_equal(len(seen.bytes), 9)
```

### host_id

`js_agent_host.host_id` resolves the host id of `--host-id` and `--host-id-from-facts`: the `host_id` of a facts file, judged by its owner and mode, else the id given.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.fake import FakeFiles
from js_agent_host.host_id import FactsErrorKind, host_id_of
from js_agent_host.seams import FileFacts

var text = String('{"schema":1,"host_id":"web-04"}')
var bytes = List[UInt8]()
for b in text.as_bytes():
    bytes.append(b)
var path = String("/var/lib/hostkeeper/facts.json")
var root_owned = FakeFiles().with_facts(
    path, FileFacts(True, 0o644, UInt32(0), bytes.copy())
)
var from_facts = Optional[String](path)
var id = host_id_of(Optional[String](), from_facts, UInt32(1000), root_owned)
assert_equal(id.value(), "web-04")

var given = host_id_of(
    Optional[String]("node-5"), Optional[String](), UInt32(1000), FakeFiles()
)
assert_equal(given.value(), "node-5")

var group_writable = FakeFiles().with_facts(
    path, FileFacts(True, 0o666, UInt32(0), bytes^)
)
var kind = FactsErrorKind.UNREADABLE
var said = String()
try:
    _ = host_id_of(Optional[String](), from_facts, UInt32(1000), group_writable)
except refusal:
    kind = refusal.kind
    said = refusal.message.copy()
assert_true(kind == FactsErrorKind.WRITABLE)
assert_equal(
    said,
    "--host-id-from-facts /var/lib/hostkeeper/facts.json: writable by group or"
    " others (mode 0666)",
)
```

### cgroup

`js_agent_host.cgroup` reads what the process may use: the lowest CPU quota and memory limit on its cgroup path, the cgroup v1 warning, and the parsers of the files.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.cgroup import (
    allowed_cpus,
    cpu_millis,
    cpus_in,
    limit_bytes,
    memory_bytes,
    quota_millis,
    warning,
)
from js_agent_host.fake import FakeFiles

var files = (
    FakeFiles()
    .with_file("/proc/self/cgroup", "0::/\n")
    .with_file("/sys/fs/cgroup/cpu.max", "200000 100000\n")
    .with_file("/sys/fs/cgroup/memory.max", "4294967296\n")
)
assert_equal(cpu_millis(files).value(), UInt64(2000))
assert_equal(memory_bytes(files).value(), UInt64(4294967296))
assert_true(not warning(files))

var v1 = FakeFiles().with_file(
    "/proc/self/cgroup", "12:cpu,cpuacct:/docker/abc\n1:name=systemd:/docker/abc\n"
)
assert_equal(
    warning(v1).value(),
    "/proc/self/cgroup is cgroup v1, whose limits are not read; offering the"
    " machine's totals",
)

assert_equal(quota_millis("150000 100000").value(), UInt64(1500))
assert_true(not quota_millis("max 100000"))
assert_equal(limit_bytes("4294967296\n").value(), UInt64(4294967296))
assert_equal(allowed_cpus("Cpus_allowed_list:\t0-3,8\n").value(), UInt64(5))
assert_equal(cpus_in("2-4").value(), UInt64(3))
assert_true(not cpus_in("4-2"))
```

### facts

`js_agent_host.facts` detects the host: CPUs, memory, GPUs, swap, zswap, the compressor of a Mac, the free space of a volume and the machine id, all through the two seams, and each parser can be called on its own text.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.facts import (
    Platform,
    accelerator,
    accepted,
    apple,
    class_of,
    detect,
    free_bytes,
    host_compressor,
    host_id,
    host_swap_bytes,
    host_zswap,
    machine_id,
    meminfo_total,
    number,
    nvidia,
    one_model,
    parse_compressor_config,
    parse_meminfo_swap_total_bytes,
)
from js_agent_host.fake import FakeCommands, FakeFiles

assert_equal(number("  4\n", "getconf"), UInt64(4))
var said = String()
try:
    _ = number("four", "getconf")
except refusal:
    said = refusal.message.copy()
assert_equal(said, "getconf did not print a number")

assert_equal(class_of("NVIDIA A100-SXM4-80GB").value(), "nvidia-a100-sxm4-80gb")
var smi = (
    "0, GPU-3f1c9a52-0b7e-4d0a-9a55-6f1d2c8b7e01, NVIDIA A100-SXM4-80GB,"
    " 81920\n"
)
var gpus = nvidia(smi)
assert_equal(gpus.count, UInt64(1))
var again = one_model(gpus.devices.copy())
assert_equal(again.count, UInt64(1))
var checked = accepted(gpus^)
var reported = accelerator(
    checked.class_.copy(), checked.count, checked.devices.copy()
).value().copy()
assert_equal(reported.vendor, "nvidia")
assert_equal(reported.model, "nvidia-a100")

var metal: List[String] = ["Apple M2 Pro"]
assert_equal(apple('{"SPDisplaysDataType" : []}', metal).count, UInt64(1))

assert_equal(meminfo_total("MemTotal:       33554432 kB\n"), UInt64(33554432) * 1024)
assert_equal(
    parse_meminfo_swap_total_bytes("SwapTotal:       2097152 kB\n").value(),
    UInt64(2097152) * 1024,
)
assert_true(parse_compressor_config("1\n1\n").value())
assert_true(not parse_compressor_config("0\n1").value())

var linux = Platform("linux", "x86_64")
var mac = Platform("macos", "arm64")
var files = (
    FakeFiles()
    .with_file(
        "/proc/meminfo",
        "MemTotal:       16777216 kB\nSwapTotal:       2097152 kB\n",
    )
    .with_file("/sys/module/zswap/parameters/enabled", "Y\n")
    .with_file("/etc/machine-id", "0123456789abcdef0123456789abcdef\n")
)
assert_equal(host_swap_bytes(linux, files).value(), UInt64(2147483648))
assert_true(host_zswap(linux, files).value())

var sysctl = FakeCommands().with_output(
    "/usr/sbin/sysctl -n vm.compressor.config.compressor_active"
    " vm.compressor.config.swap_active",
    "1\n1\n",
)
assert_true(host_compressor(mac, sysctl).value())

var df = FakeCommands().with_output(
    "/bin/df -P -k /scratch",
    "Filesystem 1024-blocks Used Available Capacity Mounted on\n"
    "/dev/sda1 900 100 10485760 11% /\n",
)
assert_equal(free_bytes(df, "/scratch"), UInt64(10) * (UInt64(1) << 30))

var none = FakeCommands()
var machine = machine_id(linux, none, files)
assert_equal(machine, "0123456789abcdef0123456789abcdef")
assert_equal(host_id(machine), "h-63185a8a38866b1ca4318c02b53c08b2")

var probes = FakeCommands().with_output(
    "/usr/bin/getconf _NPROCESSORS_ONLN", "4\n"
).with_output(
    "/usr/bin/nvidia-smi --query-gpu=index,uuid,name,memory.total"
    " --format=csv,noheader,nounits",
    "",
)
var detected = detect(linux, probes, files, List[String]())
assert_equal(detected.cpu_millis, UInt64(4000))
assert_equal(detected.memory_bytes, UInt64(17179869184))
assert_equal(detected.gpus.count, UInt64(0))
assert_equal(detected.swap_bytes.value(), UInt64(2147483648))
assert_equal(len(detected.warnings), 0)
```

### contract

`js_agent_host.contract` puts the capabilities of the host contract into a hello: the job half, the layers and mount providers, host jobs, the FUSE keys, and, for an agent that runs containers, `report` with the toolkit hook.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import TextMap
from js_wire import GpuDevice, Hello, NetworkCeiling, Phase, ProtocolRange, WireShape

from js_agent_host.contract import (
    ToolkitHook,
    report,
    report_fuse,
    report_fuse_device,
    report_host_jobs,
    report_layered,
    report_mount_providers,
    report_native_jobs,
    report_per_job,
    report_run_files,
)
from js_agent_host.fake import FakeCommands

var hello = Hello(
    ProtocolRange.this(),
    "host-1",
    "builders",
    "0.1.0",
    None,
    WireShape(
        1000, UInt64(1) << 30, UInt64(1), 0, Optional[String]("nvidia-a10"), None, None
    ),
    TextMap(),
    List[GpuDevice](),
    TextMap(),
    Phase.Serving,
    [],
    None,
    None,
    None,
    None,
    None,
    None,
)
report_per_job(hello)
assert_equal(hello.capabilities.get("per-job").value(), "true")
report_layered(hello, True)
assert_equal(hello.capabilities.get("layered-rootfs").value(), "true")
report_run_files(hello, True)
assert_equal(hello.capabilities.get("run-files").value(), "true")
report_host_jobs(hello, True)
assert_equal(hello.capabilities.get("host-jobs").value(), "true")
report_native_jobs(hello, True)
assert_equal(hello.capabilities.get("unix-sockets").value(), "true")
var providers: List[String] = ["tierstore"]
report_mount_providers(hello, providers, True)
assert_equal(hello.capabilities.get("mount-provider.tierstore").value(), "true")

var fuse = report_fuse(hello, True, None, Optional[String]("enable_uring is off"))
assert_equal(len(fuse), 1)
assert_equal(
    fuse[0],
    "--allow-fuse-jobs: fuse-uring is not reported: enable_uring is off",
)
var device = report_fuse_device(hello, True, Optional[String]("no /dev/fuse"))
assert_equal(len(device), 1)
assert_equal(
    device[0],
    "--allow-fuse-device: fuse-device is not reported: no /dev/fuse",
)

var said = String()
try:
    _ = ToolkitHook.from_path(Optional[String]("gpu-check"))
except refusal:
    said = refusal.message.copy()
assert_equal(said, "--gpu-toolkit-hook: gpu-check is not an absolute path")

var hook = ToolkitHook.from_path(Optional[String]("/usr/bin/gpu-check"))
var runner = FakeCommands().with_output("/usr/bin/gpu-check ", "")
var warnings = report(hello, hook, runner, False, None, False, NetworkCeiling(), False)
assert_equal(len(warnings), 0)
assert_equal(hello.capabilities.get("runtime").value(), "container")
assert_equal(hello.capabilities.get("gpu-toolkit").value(), "true")
```

### host

`js_agent_host.host` lowers what was detected by the operator's flags (`capped`, `class_`), reports the capabilities (`capabilities`), sizes the disk offered (`offered_disk_bytes`) and makes the hello (`offer`, shown above).

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.facts import Platform
from js_agent_host.flags import KeyValue
from js_agent_host.host import capabilities, capped, class_, offered_disk_bytes

assert_equal(capped("--gpus", None, UInt64(5)), UInt64(5))
assert_equal(capped("--gpus", Optional[UInt64](UInt64(2)), UInt64(5)), UInt64(2))
var said = String()
try:
    _ = capped("--gpus", Optional[UInt64](UInt64(6)), UInt64(5))
except refusal:
    said = refusal.message.copy()
assert_equal(
    said,
    "--gpus: 6 is above the 5 detected; a flag only lowers what the host has",
)

var seen = Optional[String]("nvidia-h100")
assert_equal(class_(None, UInt64(1), seen).value(), "nvidia-h100")
assert_true(not class_(None, UInt64(0), seen))

var given = List[KeyValue]()
given.append(KeyValue("toolchain", "xcode16"))
var table = capabilities(Platform("linux", "x86_64"), given)
assert_equal(table.get("toolchain").value(), "xcode16")
assert_equal(table.get("os").value(), "linux")
assert_equal(table.get("arch").value(), "x86_64")

var gib = UInt64(1) << 30
assert_equal(offered_disk_bytes(UInt64(10) * gib, Optional[UInt64](UInt64(3))), UInt64(7) * gib)
assert_equal(offered_disk_bytes(UInt64(1) * gib, Optional[UInt64](UInt64(2))), UInt64(0))
```

### cli and flags

`js_agent_host.cli` is the table of the 102 flags of the Rust build for Linux and the refusals by name; `js_agent_host.flags` is the parser of the flags this release serves and the two it ignores.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_host.cli import (
    EXIT_USAGE,
    MACOS_ONLY,
    PROGRAM,
    REMOVED,
    agent_flags,
    foreign_flag,
    not_served_flag,
    removed_flag,
)
from js_agent_host.flags import (
    ABOUT,
    AgentFlags,
    agent_command,
    ignored_flags,
    key_value,
)

assert_equal(String(PROGRAM), "js-agent")
assert_equal(EXIT_USAGE, 2)
assert_equal(len(agent_flags()), 102)
assert_equal(len(MACOS_ONLY()), 18)
var removed = REMOVED()
assert_equal(len(removed), 4)

var runtime: List[String] = ["js-agent", "--runtime", "crun"]
assert_equal(removed_flag(runtime).value(), removed[3].refusal)
var mac_only: List[String] = ["js-agent", "--native-accounts=x"]
assert_equal(removed_flag(mac_only).value(), foreign_flag("native-accounts"))
var egress: List[String] = ["js-agent", "--egress", "open"]
assert_equal(
    not_served_flag(egress).value(),
    "--egress: egress is not served by this release yet; the Rust release of"
    " js-agent serves it",
)
var served: List[String] = ["js-agent", "--pool=p"]
assert_true(not not_served_flag(served))

var pair = key_value("a=b=c")
assert_equal(pair.key, "a")
assert_equal(pair.value, "b=c")
var reason = String()
try:
    _ = key_value("no-equals-sign")
except refusal:
    reason = refusal.reason.copy()
assert_equal(reason, '"no-equals-sign" is not key=value')

var flags = AgentFlags("https://leases.example:7300", "p")
flags.token_file = Optional[String]("/etc/js/token")
var warned = ignored_flags(flags)
assert_equal(len(warned), 1)
assert_equal(
    warned[0],
    "--token-file is accepted and ignored: agents are admitted by host"
    " certificate only (--host-cert and --host-key)",
)

assert_equal(String(ABOUT), "Registers this machine with a lease server and keeps it registered")
var rest: List[String] = ["--server=https://leases.example:7300", "--pool=p"]
var parsed = agent_command("0.1.0").parse(rest)
assert_equal(parsed.string("pool"), "p")
```
