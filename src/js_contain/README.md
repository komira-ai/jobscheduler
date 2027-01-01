# js_contain

The container layer of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, sections 2.2 and 2.3, step J17): the
port of parts of the Rust crate `js-contain` and of the lease driver in `crates/js-agent/src/crun`.

- **The spec writer** (`spec`, `container`, `devices`, `hardening`, `seccomp_profile`): `action_config` and `host_config`
  make the OCI `Spec` of a contained or a host job, `config_text` its `config.json` bytes (the golden files of
  `crates/js-contain/tests/fixtures/` are the same in both languages). The seccomp profile is the pinned one, embedded as
  data and checked against `PROFILE_SHA256`.
- **The lease cgroup** (`cgroup`): `LeaseCgroup` over komira's `cgroup`. It books CPU weight and never writes a memory
  limit (`memory.max`, `memory.high`, `memory.swap.max`, `memory.zswap.*`).
- **The crun driver** (`crun`): `CrunDriver` over komira's `oci_runtime` argument lists and the `CrunProcess` seam.
- **The init install** (`init`): the bytes of the container init are given by the caller; the init itself stays Rust.
- **The supervisor start** (`supervise`), **the CPU ceiling** (`cpu_ceiling`) and **the report words** (`words`).

What differs from Rust: time and sleeping are injected (komira `Clock` and `Sleeper`), errors are typed structs with a
kind and a message, and where komira words an OS error its way the text reads `(errno N)` where Rust's reads
`(os error N)`. Images, networking, logs, usage, GPUs, the job file system, NUMA and memory policies are later steps.

The example below is built and run as a test with the package.

## The CPU ceiling

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_contain import cpu_max, cpu_quota_us

assert_equal(cpu_max(1500).value(), "150000 100000")
assert_equal(cpu_max(1).value(), "1000 100000")
assert_false(Bool(cpu_quota_us(0)))
```

## The config of a container

`config_text` gives the `config.json` of a container: the same bytes for the same `ContainerSpec` and `Placement`. A
contained job has the hostname `localhost`, and its config never holds a memory limit.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_contain import (
    ContainerLimits, ContainerSpec, DaemonIds, DeviceNode, EnvVar, HostMount, Isolation, Placement, SharedMount,
    action_config, config_text,
)

var digest = "sha256:" + String("a") * 64
var env: List[EnvVar] = [EnvVar(String("PATH"), String("/bin"))]
var argv: List[String] = ["tool", "--flag"]
var spec = ContainerSpec(
    name=String("lease-1"),
    image="docker.io/library/busybox@" + digest,
    image_digest=digest.copy(),
    dir=String("/scratch/lease-1"),
    mounted_root=None,
    cgroup_parent=String("/js.slice/actions/lease-1"),
    isolation=Isolation.CONTAINED,
    exec_root=String("/job/root"),
    input_root=String("/scratch/lease-1/root"),
    upper=String("/scratch/lease-1/upper"),
    overlay_work=String("/scratch/lease-1/work"),
    working_directory=String(),
    env=env^,
    argv=argv^,
    limits=ContainerLimits(pids=101, shm_mib=102, nofile=103, nproc=104, run_mib=106),
    shared=List[SharedMount](),
    mounts=List[HostMount](),
    devices=List[DeviceNode](),
    fuse=False,
    fuse_device=False,
    listen_ports=List[UInt16](),
)
var placement = Placement(
    rootfs=String("/scratch/oci-images/aaaa/rootfs"),
    cgroup=String("/js.slice/actions/lease-1"),
    ids=DaemonIds(990, 991, 100000, 200000),
    arch=String("amd64"),
    init=String("/scratch/oci-bin/js-init"),
    init_dest=String("/dev/js-init"),
    route_wait_secs=0,
)
assert_equal(action_config(spec, placement).hostname.value(), "localhost")
var text = config_text(spec, placement)
assert_equal(text, config_text(spec, placement))
assert_false('"memory.max"' in text)
```

## The `crun` command of a lease

`CrunDriver.run_arguments` is the argument list of the `crun` that runs a lease's container: the lease's own state
directory and log, and its bundle.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_contain import CrunDriver

var args = CrunDriver("/usr/bin/crun").run_arguments("/scratch/lease-1", "js-0123456789abcdef-r1")
assert_equal(len(args), 10)
assert_equal(args[1], "/scratch/lease-1/crun")
assert_equal(args[3], "/scratch/lease-1/crun.log")
assert_equal(args[6], "run")
assert_equal(args[8], "/scratch/lease-1/bundle")
assert_equal(args[9], "js-0123456789abcdef-r1")
```
