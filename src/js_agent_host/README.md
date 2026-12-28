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
