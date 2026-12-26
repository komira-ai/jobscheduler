# js_caps

Worker capabilities, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust crate
`js-caps`. It reads the text a node reports about its CPU and GPUs, holds the host contract and the open-file
table, and matches an action's capability request against a node. It is pure: it reads no clock, no file and no
socket. It builds on `js_types` (the architecture, the ISA levels and the accelerator vocabulary), which it
re-exports, and on komira's `containers` for the ordered sets.

Rust's `Request::from_platform` and `NodeCaps::from_report` are the free functions `request_from_platform` and
`node_caps_from_report`, because a Mojo type cannot gain methods in another module. The examples below are built
and run as tests with the package.

## A node's CPU

`CpuCaps.from_linux_cpuinfo` reads the `flags` or `Features` line of `/proc/cpuinfo`; `CpuCaps.from_macos_sysctl`
reads the `hw.optional` lines of `sysctl`. The highest ISA level whose features are all present is the node's
level.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_caps import Arch, CpuCaps, IsaLevel, X86Level

var cpu = CpuCaps.from_linux_cpuinfo("processor\t: 0\nflags\t\t: cmov cx8 fpu fxsr mmx syscall sse sse2 lm cx16 lahf_lm popcnt pni ssse3 sse4_1 sse4_2\n")
assert_true(cpu.arch() == Arch.X86_64)
assert_true(cpu.has("sse4_2"))
assert_false(cpu.has("avx2"))
assert_true(cpu.level().value() == IsaLevel.X86_64(X86Level.V2))
```

A text that is no CPU description is refused with a typed error:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_caps import CpuCaps

var message = String()
try:
    _ = CpuCaps.from_macos_sysctl("hw.optional.avx2_0: 1\n")
except e:
    message = String(e)
assert_equal(message, "sysctl text has no `hw.optional.arm64: 1`; only Apple silicon Macs are supported")
```

## A node's GPUs

`gpus_from_linux_pci` counts the display and 3D controllers among the PCI functions a node lists, as the
`class` and `vendor` files of sysfs print them. A server's management VGA is not a GPU.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_caps import PciFunction, gpus_from_linux_pci

var functions = List[PciFunction]()
functions.append(PciFunction(String("0x030000\n"), String("0x1a03\n")))
functions.append(PciFunction(String("0x030200\n"), String("0x10de\n")))
functions.append(PciFunction(String("0x030200\n"), String("0x10de\n")))
functions.append(PciFunction(String("0x020000\n"), String("0x15b3\n")))
assert_equal(gpus_from_linux_pci(functions), UInt64(2))
```

## The host contract and the open-file table

`HostContract.check` compares what a host reported with what its execution mode needs and names the first breach.
`HostOpenFiles` reads the Mac agent's open-file table and charges a job its ask, or the default.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_caps import Breach, HostContract, HostOpenFiles, TextMap
from js_types import ExecMode

var contract = HostContract(ExecMode.Container, False)
var reported = TextMap()
var message = String()
try:
    contract.check(reported)
except e:
    message = String(e)
assert_true(message.byte_length() > 0)

var table = HostOpenFiles.new(1000, 100, 10).value().copy()
assert_equal(table.charge(0), UInt64(10))
assert_equal(table.charge(50), UInt64(50))
assert_true(table.takes(100))
assert_true(not table.takes(101))
```

## A request against a node

`Request.parse` reads the capability properties an action names and refuses an unknown key. `unmet` names what a
node lacks, in the words of the request.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_caps import CapEntry, CpuCaps, NodeCaps, Request

var cpu = CpuCaps.from_linux_cpuinfo("flags\t: fpu sse2 lm\n")
var node = NodeCaps(cpu^)
var wanted = List[CapEntry]()
wanted.append(CapEntry(String("arch"), String("x86_64")))
wanted.append(CapEntry(String("cpu.feature"), String("avx2")))
var request = Request.parse(wanted)
assert_false(request.matches(node))
var unmet = request.unmet(node)
assert_equal(len(unmet), 1)
assert_equal(String(unmet[0]), "cpu.feature=avx2")

var unknown = List[CapEntry]()
unknown.append(CapEntry(String("tier"), String("gold")))
var refused = String()
try:
    _ = Request.parse(unknown)
except e:
    refused = String(e)
assert_equal(refused, 'unknown capability key "tier"')
```

## A platform and a report

`request_from_platform` reads the REAPI platform properties of an action (`OSFamily`, `ISA`, `Arch` and the
package's own keys, in any case), and `node_caps_from_report` reads a node's registration report.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_caps import CapEntry, node_caps_from_report, request_from_platform

var props = List[CapEntry]()
props.append(CapEntry(String("OSFamily"), String("Darwin")))
props.append(CapEntry(String("container-image"), String("ignored")))
var request = request_from_platform(props)

var entries = List[CapEntry]()
entries.append(CapEntry(String("arch"), String("arm64")))
entries.append(CapEntry(String("os"), String("macos")))
var node = node_caps_from_report(entries)
assert_true(request.matches(node))
```

## An accelerator request

`request_need` turns the accelerator fields of a request into the need a node must meet, and refuses an object whose
model or count disagrees with the `gpu_class` and `gpus` pair.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_caps import AcceleratorRequest, request_need

var need = request_need(UInt64(2), None, None)
assert_equal(need.gpus, UInt64(2))
assert_equal(len(need.capabilities), 0)

var asked = AcceleratorRequest.default()
asked.count = Optional[UInt32](UInt32(4))
var refused = False
try:
    _ = request_need(UInt64(2), Optional[String](String("nvidia-a100")), Optional[AcceleratorRequest](asked^))
except e:
    refused = True
    assert_equal(String(e), "accelerator.count 4 differs from gpus 2")
assert_true(refused)
```
