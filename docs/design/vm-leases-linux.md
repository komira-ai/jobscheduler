# VM leases on the Linux hosts

Status: design. Steps 1, 2, 3a, 3b and 3c of section 5 (3b and 3c in section 9.7) are on `main`; every other part is **Designed**, and section 5 says
which pull request builds each part. What this design reuses is **Built**: the `vm` lease kind, the agent's VM runtime, the
driver seam `js-vm-lease`, the helper driver and the guest protocol `js-guest-wire`, all of them for macOS today
([vm-backend.md](vm-backend.md) section 5.14). Section 9 is an addendum: how a VM job takes its action tree as a
read-only provider mount and gives its outputs back to its put mount.

A farm job is an ordinary user in a crun container. It has no root, no capability, no systemd and only loopback
(`docs/release.md`, "The black-box test of the released agent"). The black-box suites of `js-agent` (jobs mode) and
of hostkeeper need root, a full id range, a cgroup root of their own and a real systemd as PID 1. This design does
not widen the container, and no job gets `/dev/kvm`. A client books a **VM**: the existing `vm` lease kind, today
served on Macs only, is served on the Linux hosts too. The agent, which runs as root, starts one Firecracker microVM
for the lease through Firecracker's jailer, as one fixed unprivileged user, inside the lease's own cgroup. The guest
boots systemd, the guest agent runs the client's command as root in the guest, and the client gets back the exit
status, stdout, stderr and the output files it named. The VM is destroyed when the run ends.

Relation to other pages:

- [vm-backend.md](vm-backend.md) section 5.14 is the VM backend of the agent, and section 5.15 how a VM is booked.
  This page keeps every rule of those sections (a fresh VM per run, never reused; booked in full from clone to
  destroy; the restart sweep; a taint when a VM cannot be destroyed; the guest is untrusted). It adds a second
  driver behind the same trait. The Mac driver does not change (section 2.9).
- [capabilities.md](capabilities.md) names the host facts a VM host reports (`vms`, `virt`, `base_images`). This
  page says which keys the Linux agent reports and from what (section 1.4).
- komira-ai/jobscheduler#1413 (`blackbox-runner-without-root.md`, on its branch) solves the same problem with a
  nested runtime in a container. It stays open as the fallback until the first suite passes in a VM (section 5,
  step 6).
- [kbf-on-js-agent.md](kbf-on-js-agent.md) section 11 ("Firecracker (Linux, later)") lists the prerequisites of a
  Firecracker run. This page is the design of those prerequisites for the agent's own VM lease.

Basis of each claim: **Measured** (on the farm's Linux nodes), **Read** (code on
`main`, file and line named), **Sourced** (an upstream document, URL named), **UNVERIFIED** (nobody has shown it
yet; the step that settles it is named). Section 8 lists the UNVERIFIED claims together. Measured claims about
booting VMs come from one probe run as root on one node (section 4); the others were read as an ordinary user.

## 1. End state

### 1.1 What a client books

A client books a VM with the fields of a job it already sends, plus two additive fields, `JobSpec.runtime` and
`JobSpec.vm` (`crates/js-proto/proto/jobscheduler/v1/job.proto`, `Runtime` and `VmSpec`). `Constraints.exec`
stays `container` or `sandbox-exec`: it is the host's mode, not the job's runtime. The job service starts a job
with `runtime = vm` as `kind: vm` (`crates/js-lease-server/src/job_start.rs`, `start_of`) and every other job in
the agent's own runtime. The fields are the ones [vm-backend.md](vm-backend.md) ("`JobSpec`: additive fields")
designs, with the guest image named by digest (`vm.image`) in place of a base image's name; this page builds them
for both operating systems.

| What the client sets | Field | Rule |
|---|---|---|
| The VM, not a container | `JobSpec.runtime = vm` (new, optional; `container` when absent) | An old server or agent never sees it set: the server sends `kind: vm` only to a host that reports `vm.slots` (`crates/js-agent-wire/src/kind.rs:15`). |
| The guest image | `JobSpec.vm.image`: `<name>@sha256:<64 hex>` (new) | Matched by digest against the host's `vm.image` entries (`crates/js-caps/src/matching.rs:134-138`). A host without it is not chosen; an agent that lost it refuses `image-unavailable`. |
| CPUs | `Needs.cpu_millis` (existing) | Rounded up to whole CPUs, the guest's vCPU count (`crates/js-agent/src/vm/runtime.rs:108`). |
| Memory | `Needs.memory_bytes` (existing) | The whole booking: guest RAM plus the VMM's overhead (section 3.1). |
| Lifetime | `JobSpec.wall_limit_seconds` (existing) | The run is stopped at it, counted on the agent's clock (`crates/js-agent-wire/src/per_job.rs`, `wall_ms`). |
| Output files | `JobSpec.vm.outputs`: guest paths, at most 64 (new) | Copied out of the guest after it stops into the job's put mount (sections 2.5 and 9). The job service records and echoes them; no output is copied yet. |
| Inputs | the job's existing `mounts`: the action tree as a read-only provider mount, and one read-write put mount (section 9) | The read-only mounts go to the guest on a read-only disk (sections 2.5 and 9). The job service takes them with the rules of section 9.2 and sends them only to a host that reports `vm-mounts` (step 3c); until step 3b no agent reports it. The agent refuses run files. |

The command and its arguments are the job's existing `command` and `args`, run in the guest as root. A VM has no
network device, no GPU and no run body, as on the Mac today (`crates/js-agent/src/lifecycle/machine/vm.rs`,
`admit_vm`).

### 1.2 What the client gets back

The result is the result every job already gets (`JobResult`, `job.proto:601`), with no new field:

- **Exit status.** The guest command's exit code. A signal is `128 + signal`, a kill at the agent's stop is 137, the
  wall limit is 124 (`crates/js-agent/src/vm/runtime.rs:97`). Outcomes are those of
  [vm-backend.md](vm-backend.md) ("Lifecycle of one VM run"): `succeeded`, `failed`, `killed`, `timed_out`,
  `out_of_memory` (the guest's own), and `failed_to_start` with `vm-unavailable`, `image-unavailable`,
  `vm-clone-failed`, `vm-boot-timeout` or `vm-guest-protocol`.
- **stdout and stderr.** The last 8 KiB of each, as for every job (`MAX_LOG_STREAM_LEN`,
  `crates/js-agent-wire/src/limits.rs:167`). Live logs of a VM are not built on the Mac either
  (komira-ai/jobscheduler#1186) and stay later work.
- **Output files.** The declared outputs, copied into the job's read-write mount, where a container job would have
  written them ([vm-backend.md](vm-backend.md) lifecycle step 7, komira-ai/jobscheduler#1187). Whether kbf reads them
  from there for a farm action as it does for a container action is **UNVERIFIED**; step 3 of section 5 settles it.
  Section 9 says how the outputs reach the put mount.

### 1.3 What a black-box Buck2 target writes

buildrules' `blackbox_test` has no VM attribute today (`rules/blackbox/defs.bzl:169` in buildrules), and kbf refuses
`kbf-lease=vm` (`LEASE_KINDS = ["action", "whole_machine"]`, `crates/kbf-front/src/execution.rs:109-112` in kbf).
The end state adds one attribute:

```python
blackbox_test(
    name = "agent_jobs_mode",
    vm_image = "//images/vm-guest:blackbox",   # the guest image target (section 2.7)
    cpus = 4,
    memory_gib = 8,
    driver = ":agent_jobs_mode_driver",
)
```

The rule turns `vm_image` into the platform properties `kbf-lease=vm` and `vm.image=<name>@sha256:<hex>` (the
digest of the image target's manifest), and `cpus` and `memory_gib` into `kbf-book-cpus` and `kbf-book-mem-gib`,
the reserved keys a request uses to book capacity (`crates/js-caps/src/matching.rs:35-143`). kbf accepts
`kbf-lease=vm` and sends a job with `runtime = vm`. The test's own code (the suite binary, the packages under test)
reaches the guest as the action's inputs, not in the image: the image is the environment (kernel, systemd, crun),
which changes rarely, and the inputs are the code of the commit under test.

### 1.4 Which hosts offer VMs

A Linux agent offers VMs only when its operator turns the backend on (the flags `--vm-store` and `--vm-driver`, the
absolute path of `js-vmm`; both off by default, step 2)
and its start check passes. The check runs once at agent start, reads only, and checks that:

- `/dev/kvm` opens and answers `KVM_GET_API_VERSION` with 12;
- cgroup v2 is mounted and the agent's lease parent delegates `memory`, `cpu` and `pids`;
- the driver `--vm-driver` names is a file;
- the store's guest image is there: `base/manifest.json` names an image, and `base/vmlinux` and `base/rootfs.ext4`
  exist (their digests are checked at install, not at every start);
- the Firecracker and jailer binaries named in the store's manifest exist and match their SHA-256;
- the fixed VM user exists (section 2.2);
- the cgroup root holds no cgroup named `firecracker`, the one the jailer would move Firecracker into (2.3).

When it passes, the hello reports the keys that exist for the Mac today (`crates/js-agent/src/vm/mod.rs:131-140`)
plus the image list: `vm.slots` (section 1.5), `vm.max_cpus`, `vm.max_mem_gib`, and one `vm.image` entry per guest
image in the store, in the `<name>@sha256:<hex>` form `js-caps` matches. When it fails, the agent reports no `vm.*`
key and logs which check failed; it serves containers as before. The placer reports the driver `vm` for a host with
`vm.slots` at least 1, and fills the host's `vms` from `vm.slots` (`crates/js-sched-placer/src/map.rs`, `host`).

### 1.5 How many VMs a host runs

On the Mac the count is fixed at two (`VM_SLOTS`, `crates/js-agent/src/vm/mod.rs:37`), what macOS lets one host
run. A Linux host has no such limit; its limit is what it can book. On Linux `vm.slots` is the host's schedulable
whole CPUs (each VM books at least one whole CPU, `runtime.rs:108`), so the `vms` dimension never binds before CPU
and memory do. The scheduler already books a VM in full (`crates/js-sched/src/admission.rs:362,386`) and places it
only where its full request fits (`crates/js-sched/src/scheduler/worker.rs:196-203`), so the number of VMs on a host
follows from the booked capacity. The agent's own gate (`VmSlots`) takes the same count from the platform instead of
the constant, and its own accounting still refuses a start that does not fit with `no-capacity`.

## 2. How it works

### 2.1 One run, end to end

1. The scheduler places a `vm` lease on a host that reports `vm.slots` and the image's digest.
2. The job service sends a start with `kind: vm` and the image (step 3 of section 5).
3. The agent admits it (`admit_vm`), takes a slot, creates the lease's cgroup with the Vm policy (section 2.3), and
   hands the run to its VM runtime thread (`crates/js-agent/src/vm/runtime.rs`).
4. The runtime calls the driver: `clone_base`, `boot`, `wait_ready`, `run_command`, `collect`, then always `stop`
   and `destroy` (`crates/js-vm-lease/src/lib.rs`).
5. The result goes to the server; the slot is freed after destroy and the post-run checks.

Nothing in steps 1 to 5 is new on the agent's side but the driver. The new parts are the Linux driver (2.2), the
cgroup policy (2.3), the guest channel on Linux (2.4), the disks (2.5, 2.6) and the image (2.7).

### 2.2 The Linux driver: a helper that starts Firecracker through the jailer

The agent reaches every driver through the `VmDriver` trait of `js-vm-lease` (nine methods: `clone_base`, `boot`,
`wait_ready`, `run_command`, `kill`, `collect`, `stop`, `destroy`, `leftovers`). On the Mac the agent uses
`HelperDriver`: it starts one `js-vmm lease --store <dir>` helper per VM and drives it over the JSON-lines protocol
of `js_vm_lease::protocol` (`crates/js-agent/src/vm/helper.rs`). Linux uses the same `HelperDriver` and the same
protocol. Only the helper's body is new:

- `js-vmm lease` on Linux today is a stub that exits with "VM leases run on macOS only"
  (`crates/js-vmm/src/app.rs:241-252`). On Linux it gets its own `VmDriver` implementation
  (`crates/js-vmm/src/lease_linux.rs`). The Mac's `SystemDriver<S>` and its `System` seam
  (`crates/js-vmm/src/lease_system.rs`, `crates/js-vmm/src/system.rs`) are built on `clonefile`, a machine
  identifier and virtiofs shares. The Linux driver keeps the same store layout (`<store>/base/`,
  `<store>/runs/<name>/`), reuses `DriverTiming`, and has its own seam for the processes (jailer, Firecracker) and
  the disk tools.
- `system_driver` in the agent (`crates/js-agent/src/vm/mod.rs:174`, macOS only, and an error elsewhere at line
  185) returns the `HelperDriver` on Linux too.
- The helper runs as root, as the agent does on Linux (`packaging/js-agent/js-agent.service`). It does not run
  Firecracker itself: it runs Firecracker's jailer, which needs root to build the jail and then drops it.

The helper is one process per VM. It moves itself into the lease's cgroup (2.3) before it starts the jailer, so
the jailer and Firecracker start inside that cgroup, as the probe showed for a service's cgroup (section 4). The
helper writes the VM's configuration into the jail as `vm.json`, as the probe did, and starts each VM with
(Sourced: https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md):

```text
jailer --id <run name> --exec-file <store>/bin/firecracker
       --uid <jsvm uid> --gid <jsvm gid>
       --chroot-base-dir <store>/jail
       --cgroup-version 2
       --new-pid-ns
       -- --no-api --config-file vm.json
```

The jailer clears its environment, copies the Firecracker binary into `<store>/jail/firecracker/<id>/root`, makes a
`/dev/kvm` node in that jail, enters a new mount namespace with `pivot_root` into the jail, chowns the jail to the
given uid and gid, drops to them, and execs Firecracker (jailer.md, "Jailer Operation"). `--new-pid-ns` puts
Firecracker in a PID namespace of its own; the probe ran without it, so it is **UNVERIFIED** on our hosts (section
8). `vm.json` names the kernel, the root disk, the per-run disks (2.5), the machine (`vcpu_count`, `mem_size_mib`)
and the vsock device, and no network device and no balloon device. With `--no-api` there is no API socket: the VM
is fixed from its start. The kernel command line is the probe's: `console=ttyS0 reboot=k panic=1 pci=off quiet
loglevel=1`. `reboot=k` makes Firecracker exit when the guest reboots or powers off, which is how a run ends (2.8).
The seed token is not on the command line (2.4). The helper waits for the guest agent (2.4) within the ready
timeout (`DriverTiming`, 300 s, `crates/js-vmm/src/lease_system.rs`, shared with the Mac driver).

**One fixed uid.** Every VM on a host runs as the same unprivileged user, `jsvm`, which the js-agent package
creates. Firecracker's own advice is a unique uid and gid for each Firecracker process
(https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md, "Jailer Configuration"). With
one uid, what keeps one VMM from another is the jailer's mount namespace and `pivot_root` (one VMM cannot see the
other's jail), the PID namespace (it cannot see the other's processes) and Firecracker's seccomp filters (section
3.3); the shared uid alone would not. This is the chosen trade-off for the first users, which are our own suites. A
uid per slot is the change before agent sessions run code we do not write (section 3.4).

**Fallbacks behind the same driver.** Firecracker served on the probed node (section 4). If a later measurement on
another host shows it cannot, the helper's body changes and nothing above it does: Cloud Hypervisor (needs host kernel 6.8 or newer, README of
https://github.com/cloud-hypervisor/cloud-hypervisor; the probed node runs 7.0, Measured; other hosts' kernels are not measured) or crosvm
(https://github.com/google/crosvm, a BSD-style licence). Neither has Firecracker's jailer; the helper would build the
chroot, namespaces and uid drop itself.

### 2.3 The Vm cgroup policy

`js-contain` creates a lease's cgroup with one of two policies today (`crates/js-contain/src/cgroup.rs:83-88`):
`BuildHost` (a `memory.max` of 1.5 times the booking plus 512 MiB) and `TrackedMemory` (no memory limit, the agent's
policy for a job, B14). A VM lease gets a third policy, `Vm`:

- **Memory: no limit.** As `TrackedMemory`: no `memory.max`, no `memory.high`, no `swap.max` (B14). A VM cannot
  grow past its booking by construction (section 3.1), so no kernel limit is needed.
- **`memory.oom.group = 1`**, as every lease today (`cgroup.rs:305-306`): if the host's slice backstop ever kills in
  the lease, it kills every process in it, the VMM and its helper together, not one thread. The run then ends as a
  lost helper, not `out_of_memory`, and the rescue of 2.8 cleans up.
- **CPU:** `cpu.weight` from the booking, as every lease (`cpu_millis / 10`).
- **The VMM inside the lease, by start.** A lease cgroup is not a leaf: `create_with` writes `+cpu +memory +pids` to
  its own `cgroup.subtree_control` (`cgroup.rs:304`), and under cgroup v2 such a cgroup holds no processes. So the
  Vm policy also makes one child, `<lease>/vmm`, and the processes live there. The child's path travels on the
  `boot` call: `VmDriver::boot` gains an optional cgroup path, and the protocol's `Boot` request an optional `cgroup`
  field (additive; the Mac helper ignores it). On `Boot` the helper, which runs as root, first moves itself into the
  child (it writes `0` to its `cgroup.procs`), then starts the jailer, so the jailer and Firecracker start inside
  it. A helper that never boots a VM, such as the one the rescue starts for `leftovers`, `stop` and `destroy`
  (2.8), never enters a lease cgroup. With `--cgroup-version 2` and no `--cgroup` value, the jailer makes no
  cgroup of its own. It moves the process only into an existing `--parent-cgroup`, whose default is the program's
  name, `firecracker` (jailer.md, `--parent-cgroup`). The probe started the jailer inside a systemd service's cgroup
  with `--cgroup-version 2` and no cgroup values, and Firecracker stayed in that cgroup (section 4). That a helper
  which moved itself into a lease's child cgroup gets the same is **UNVERIFIED** (section 8). So after the start the
  helper checks that `/proc/<firecracker pid>/cgroup` names the child. A mismatch is `vm-clone-failed`, and the VM
  is destroyed. The store's manifest pins the jailer, and the agent's start check refuses a host whose cgroup root
  has a `firecracker` cgroup (1.4). The lease's own files (`memory.current`, `cpu.stat`, `cgroup.kill`) cover the
  child, so everything below reads and acts on the lease cgroup.
- **Usage.** A VM run reports no cgroup and no usage today: the VM runtime keeps the `Runtime` trait's defaults, and
  the split runtime routes a VM run's `cgroup` and `usage` to it (`crates/js-agent/src/vm/split.rs:141,267`).
  On Linux it returns the lease cgroup, so a VM's CPU and memory use are reported as a container's are.

The actions cgroup path is plumbed into crun alone (`crates/js-agent/src/crun/settings.rs:22`); step 2 plumbs the
same settings into the VM runtime, so the lease cgroup sits where every lease's does, under the agent's slice.

### 2.4 The guest channel: vsock to `js-guest-wire`

The guest agent is `kbf-guest` (`crates/js-guest`), and the protocol is `js-guest-wire` version 1 (`Hello` with a
32-byte token, `Run`, `Kill`; `Ready`, `Refused`, `Started`, `Exited`). On the Mac the guest dials the host's vsock
port 5002 and the helper bridges that connection to `runs/<name>/exec.sock` (`EXEC_PORT`, `lease_system.rs`). Linux
keeps the protocol and the port. Four parts of the guest agent change (section 9.4 adds the job's mounts and the working directory `/work`):

- **The Linux vsock dial.** Firecracker hands a connection the guest makes to host port `P` to the Unix socket
  `<uds_path>_P` on the host (https://github.com/firecracker-microvm/firecracker/blob/main/docs/vsock.md,
  "guest-initiated connections"). The helper listens on `<jail>/v.sock_5002` and bridges it as the Mac helper
  bridges its socket. In the guest, `crates/js-guest/src/vsock.rs` builds the macOS `sockaddr_vm` (with `sa_len`
  first), which is wrong on Linux; step 2 adds the Linux layout (`svm_family` first, CID 2 for the host). The guest
  server listens on a Unix socket only today (`crates/js-guest/src/server.rs:35-37`, vsock "planned").
- **A run path that may be root.** `kbf-guest` refuses to run as root on every system
  (`crates/js-guest/src/session.rs:34`, `refuse_root`). In a Linux VM the command must run as root (the suites need
  it). The refusal stays the default; a flag `--root-guest`, which only the Linux guest image's systemd unit passes,
  lifts it. The guest is ours and disposable, so root in it is root in a VM that is destroyed after one run.
- **The token without virtio-fs.** On the Mac the helper writes the token into the inputs share
  (`inputs/kbf-guest.token`), and Firecracker has no shared directory. The helper writes it to a 4 KiB read-only
  *seed disk* instead (a second virtio block device, raw, holding the token as 64 hex characters). The guest agent
  reads it at start from the block device, readable by root only. The token is not put on the kernel command line,
  which any guest process reads in `/proc/cmdline`.

- **The reboot that ends a run.** When the command has ended, its `stdout`, `stderr` and declared outputs are on
  `/outputs` and the `Exited` frame is sent, `kbf-guest` unmounts `/outputs` and runs `systemctl reboot`, as the
  probe's guest did (section 4). With `reboot=k` Firecracker then exits (2.8).

The guest runs one command per boot (`Refusal::AlreadyRan`), as today.

### 2.5 Inputs, outputs and logs without virtio-fs

Firecracker has no virtio-fs; the Mac driver reads stdout and stderr from the outputs share
(`lease_system.rs`, `collect`). On Linux every transfer is a block device that the host never mounts. The probe booted one read-write root drive
only, so the disks below are **UNVERIFIED** (section 8):

- **Inputs disk** (read-only): the helper makes an ext4 image of the run's inputs with `mkfs.ext4 -d <dir>` (a
  regular file, no root and no mount needed) and attaches it read-only. The guest mounts it at `/inputs`. Section
  9.4 says what the image holds when the job has mounts.
- **Outputs disk** (read-write): a sparse file of a fixed size (a store setting) that the guest agent formats and
  mounts at `/outputs` at start. The guest agent writes the command's `stdout` and `stderr` there, as it writes them
  to the outputs share on the Mac. The command writes its declared outputs on this disk through a bind at the put
  mount's target (section 9.4).
- **Collect after the guest's reboot.** The disk is consistent only after the guest has unmounted it. So on Linux the driver's
  `collect` first waits for the guest's own reboot to end Firecracker (2.8), then reads the disk. The guest is untrusted, so the host never mounts
  its disk in the host kernel: the helper reads it with a userspace ext4 reader (e2fsprogs' `debugfs -R rdump`, or a
  Rust reader; step 2 chooses and tests against corrupted images), as the `jsvm` user, with the tail and transfer
  bounds of vm-backend.md ("The guest channel": frames and archives bounded).

### 2.6 The writable root per lease

Every run needs a root file system it may write and that nobody else sees. Two ways:

- **Overlay**: the image's ext4 root attached read-only and shared by every VM on the host, plus a small sparse
  writable disk per run on the store's file system. The guest mounts an overlay of the two as its root before
  systemd starts (an early unit in the image).
- **Copy**: a full copy of the image's root per run. The hosts' ext4 has no reflink (Measured), so it is a real copy
  of every byte, and one node's root file system is 96% full (Measured).

The driver uses the overlay (**UNVERIFIED**: the probe booted a plain read-write root, section 8). A copy costs the whole root image's size on every run, on file systems that cannot
share blocks and have little space left. The probe copied a 2 GiB root per VM; one copy per run is fine for one
VM, but not for every VM on a host.

### 2.7 The guest image as a Buck2 target

The guest image is a Buck2 target in this repository (`images/vm-guest/`), built on the farm, and its output is one
directory: `vmlinux`, `rootfs.ext4` and a `manifest.json` naming both by SHA-256. The image's digest is the SHA-256
of the manifest.

- **The kernel.** A pinned upstream kernel (6.1 or 6.18, the guest versions Firecracker supports,
  https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md), configured from Firecracker's
  published guest config (`resources/guest_configs/microvm-kernel-ci-x86_64-6.1.config` or `...-6.18.config`) plus a
  fragment that the suites need and the step 1 test checks is set: cgroup v2 with the memory, cpu and pids
  controllers, `CONFIG_OVERLAY_FS`, `CONFIG_FUSE_FS`, `CONFIG_USER_NS`, `CONFIG_VIRTIO_VSOCKETS`, `CONFIG_EXT4_FS`.
  Whether the published config already has each of them is **UNVERIFIED**; step 1 reads it.
- **The root file system.** An ext4 image made with `mkfs.ext4 -d` (no root, no mount, no loop device) from a pinned
  base distribution with systemd, the `kbf-guest` binary and its unit (`--root-guest`, the seed disk, `/inputs`,
  `/outputs`), crun from the distribution, and the overlay unit of 2.6. The serial console stays quiet (kernel
  `quiet` and no console output from systemd): full console output cost about 0.7 s of boot in the probe
  (section 4). Firecracker's CI root image, Ubuntu 24.04 with systemd 255, booted in the probe and is the starting
  base; step 1 pins it or a distribution image of the same release.
- **Delivery.** A host holds the image it serves in `<store>/base/` (`vmlinux`, `rootfs.ext4` and
  `manifest.json`), read-only to the agent (vm-backend.md, "Base images"); a start for another digest is placed
  elsewhere or refused `image-unavailable` (open question 1, decided: (a)). js-agent's amd64
  package (docs/release.md, "The Debian package of js-agent"; the files are built by the Buck2 target
  `//packaging/js-agent-vm:files`, `packaging/js-agent-vm/README.md`) installs the image and the driver at
  `/usr/bin/js-vmm`, and Firecracker v1.18.0 and its jailer with their manifest, in the store `/var/lib/js-vm`, at
  the paths the host's flags name, and its `postinst` checks every store file's SHA-256 at install against
  `/usr/share/js-agent/vm/SHA256SUMS`. A separate package for them was retired: hostkeeper installs only a package
  with a run unit or a hook command, which that package had neither of, and js-agent's package has both. The arm64
  package carries none of these files.

### 2.8 Stop, crash and the sweep

- **The end of a run.** The guest runs one command per boot. When the command has ended and its outputs are on
  the outputs disk, the guest agent reboots the guest (2.4), and with `reboot=k` Firecracker exits. In the probe,
  the guest's own `systemctl reboot` ended Firecracker with exit 0 (section 4).
- **Stop.** To stop a run early, the runtime has the existing `Kill` frame sent (`VmDriver::kill`, 2.4): the command
  ends, and the guest reboots as above. The runtime's own grace is the wait for the guest to obey. When it has
  passed, the runtime calls `stop`, and the helper sends `SIGKILL` to Firecracker at once if it still runs; the stop
  grace of `DriverTiming` bounds only the wait for Firecracker to end after it. Firecracker is the first process of its own PID namespace, which ends every process in it
  (**UNVERIFIED**: the probe did not run `--new-pid-ns`, section 8). A run ended this way keeps its exit status but
  may lose its output files, since the outputs disk was not unmounted. The helper never writes the lease's
  `cgroup.kill`, since it lives in the same cgroup. Once Firecracker has
  ended, `stop` deletes the run's jail directory, `<store>/jail/firecracker/<name>/`. The jailer leaves `dev/kvm`,
  `dev/net/tun`, `dev/userfaultfd` and `dev/urandom` in it, all owned by the VM uid (section 4). Left in place, these
  device nodes would let any later process of that uid open `/dev/kvm`, outside any jail. `stop` reports a jail it
  cannot delete as a failed step, and the cleanup order of vm-backend.md keeps the slot booked.
- **Destroy.** The helper removes `<store>/runs/<name>/` (the per-run disks) and any jail directory `stop` left, then
  the helper ends. The agent is outside the lease cgroup. It writes `1` to the lease cgroup's `cgroup.kill`
  (`LeaseCgroup::kill`, `crates/js-contain/src/cgroup.rs:439`) in case anything is left, and removes the cgroup.
  When a `stop` or `destroy` call fails or gets no answer, the agent writes `cgroup.kill` first: that ends the
  helper and the VMM together. It then goes through the rescue below, whose helper never boots and so stays outside
  every lease cgroup; it finds the VMM gone. A destroy that fails
  taints the host, as a failed container removal does today (`crates/js-agent/src/lifecycle/machine/cleanup.rs:320-325`, through
  `Runtime::remove`).
- **A helper that dies.** The VMM lives on in the lease cgroup. The runtime's rescue calls `leftovers()`, then `stop`
  and `destroy` for each (`crates/js-agent/src/vm/runtime.rs:289-300`, `crates/js-agent/src/worker.rs:310-325`).
  The agent writes the `cgroup.kill` of the lease cgroup first. The new helper never boots, so it stays outside the
  lease cgroup, and it deletes the jail and the run. A host-slice OOM kill (`memory.oom.group`) ends the helper with the
  VMM, and the same rescue applies.
- **An agent that restarts.** A VM does not survive its agent (vm-backend.md, restart sweep). At start, before the
  first heartbeat, the agent's sweep (`crates/js-agent/src/worker.rs:817-819`) lists the runs and the jail directories in the store,
  kills each run's cgroup, deletes every jail directory, destroys every run, and reports none as held.
- **Updates.** The package update hook drains a host with the VM backend on, on macOS and on Linux
  (`vms_of` in `crates/js-agent/src/update_hook/machine.rs`, `Drain::VmBackend`). A config change
  (the config hook) hands over in place, and the agent's hand-over itself never leaves a VM run:
  the worker parks only once no VM run runs (`Lifecycle::quiet_for_handover`,
  `Runtime::adopted_by_next`), and the hand-over waits past `--drain-wait` for each to end, so the
  VM job ends with its own result. The config hook hands a VM host over in place only to an agent
  whose `stops:` line lists `vm-handover`, and defers its `cutover` while the agent waits.

### 2.9 The Mac path

Nothing on the Mac changes. The trait, the helper protocol, the guest wire (version 1) and the agent's runtime are
shared; the Mac keeps its two slots, its virtualization framework helper, its shares and its non-root guest. Every
change above is either a Linux body behind a `cfg`, or an additive flag the Mac does not pass.

## 3. Memory, CPU and security

### 3.1 Memory is bounded by construction

A VM's guest RAM is fixed in the VMM configuration at boot (`mem_size_mib`). The VM has no balloon device and no
memory hotplug, so the guest can never use more host memory than that. Firecracker states its own overhead as at
most 5 MiB per VM (https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md). The probe
(section 4) showed guest RAM charged to the VM's cgroup: 1977 to 1984 MiB after a 2048 MiB guest wrote 1800 MiB.
It also showed that memory the guest frees stays charged. So:

- The lease books guest RAM plus the VMM's overhead allowance, and the agent sizes the guest as the booking minus the
  allowance. Today `size_of` makes the guest's memory equal to the booking (`runtime.rs:108`); step 2 subtracts the
  allowance, and refuses a booking below allowance plus a minimum guest.
- The lease books the full guest RAM, never an estimate of what the guest will use: what the guest touches once
  stays charged until the VM ends.
- The allowance is 64 MiB, a first value and not a measured overhead. Firecracker states at most 5 MiB per VM, and
  the probe's charged totals include the guest's own kernel and page cache, so they do not isolate the VMM's share.
  The probe's notes estimate the overhead at under about 64 MiB. The allowance is set once in the agent and
  revisited when a guest that touches all its RAM is measured (section 4, "Not yet measured").
- No `memory.max`, `memory.high` or `swap.max` on the lease (B14). The host's one backstop stays the slice's
  `MemoryMax=` (`packaging/js-agent/deb/jobscheduler-slice.conf:32`).

The host's page cache of the disk files the VMM reads and writes is charged to the same cgroup. It is reclaimable,
but it counts. If the full-RAM measurement shows the overhead growing with disk use, the allowance grows, and the
answer is never a kernel limit on the lease.

### 3.2 CPU

The guest gets the booked whole CPUs as vCPUs. The VMM's own thread (the one that serves the devices) runs in
the same cgroup beside the vCPU threads and adds a little CPU on top. The host's CPU slack setting (1.1 times, B14)
covers that (**UNVERIFIED**: the measurement of many VMs at once, section 4, gives the VMM threads' CPU).

### 3.3 Security layers

From the guest outward:

1. **KVM**: the guest runs in hardware virtualization and sees only the devices the VMM gives it: at most five block
   devices (root, writable layer, seed, inputs, outputs), and one more read-only disk for each read-only mount of the
   job, at most eight (section 9.2); a vsock and a serial console. No network device, no shared directory.
2. **Firecracker**: a small device model, with seccomp filters per thread, on by default
   (https://github.com/firecracker-microvm/firecracker/blob/main/docs/design.md, "Threat containment").
3. **The jailer**: Firecracker runs in a chroot after `pivot_root`, in its own mount and PID namespaces, as the
   unprivileged `jsvm` user, with a file descriptor limit (jailer.md).
4. **The lease cgroup**: CPU weight, the memory accounting of 3.1, and `cgroup.kill`, which the agent writes after
   destroy and for a VMM whose helper failed or is gone (2.8). A normal run ends with the guest's own reboot.

The guest is untrusted on the host side, as on the Mac: every frame is bounded, the output disk is read in
userspace, and no credential goes into a guest (vm-backend.md, "The guest channel").

### 3.4 Side channels

The hosts are Broadwell CPUs (E5-4669 v4) with SMT on: 88 logical CPUs (Measured). Firecracker's advice is to turn
SMT off "in production scenarios that require tenant separation" (prod-host-setup.md). Two vCPUs of different VMs
can run on the two threads of one core and leak through it. For the first users that is fine: every VM runs our own
components (our image, our suites, the code of our commits). It is a stated **blocker** for agent sessions that run
code we do not trust: they need SMT off, core scheduling, or whole cores per VM, chosen with that work. KSM is off
on the hosts (Measured), as the same page advises.

## 4. What a probe on one node measured

A probe ran on one farm node, as root, with the owner's approval. It booted the VMs this page designs by hand, both
with Firecracker run directly as root and through the jailer as one fixed unprivileged uid, and every check passed
in both modes. Its setup:

- **Host.** Broadwell (E5-4669 v4), Ubuntu 24.04, host kernel 7.0.0-43, `/dev/kvm`. Kernel 7.0 is outside the set of
  host kernels Firecracker tests.
- **VMM.** The Firecracker v1.18.0 release binaries (`firecracker` and `jailer`), checked against the release's
  SHA-256 file.
- **Guest.** Firecracker's CI guest kernel 6.18.62 and its CI Ubuntu 24.04 root image (systemd 255): 2 vCPUs,
  2048 MiB, a 2 GiB ext4 root, no network device.
- **Cgroup.** Each VM ran as a transient systemd service in `system.slice`, so Firecracker started inside that
  service's cgroup. The jailer got `--cgroup-version 2` and no cgroup values, and the process stayed in that cgroup.
  The service set `MemoryMax=` and `MemorySwapMax=0` as the probe's own safety cap. This design sets neither on a
  lease (B14).
- **Jailer user.** The jailer dropped to uid and gid 65534, with its chroot in a scratch directory.

What it found (Measured):

| What | Result |
|---|---|
| Firecracker on Broadwell and host kernel 7.0 | Boots: 5 boots, no VMM error. |
| A systemd guest | Boots: `systemctl is-system-running` is `running`, no failed unit. |
| Boot to the guest agent answering over vsock, on the host's clock from the service's start | 1494 to 1576 ms with a quiet serial console (kernel about 690 ms, user space about 800 ms, from `systemd-analyze`); 2297 ms with full console output. Through the jailer: 1575 ms. |
| vsock round trip, host to guest agent | 0.10 to 0.26 ms on average over 200 round trips. |
| In the guest, as root | cgroup v2 (`cpuset cpu io memory hugetlb pids`) with child cgroups; an overlay mount; `/dev/fuse` and a FUSE mount; an unprivileged user namespace; crun 1.14.1 runs a container. |
| Guest RAM charged to the cgroup | `memory.current` 159 to 169 MiB once the guest is ready, and 1977 to 1984 MiB after the guest wrote 1800 MiB to a tmpfs. Memory the guest frees is not given back, since there is no balloon device. |
| Stop | With `reboot=k` on the kernel command line, the guest's `systemctl reboot` ends Firecracker with exit 0, about 5 s into the run. No process and no cgroup is left. |
| The jailer's leftovers | The jail directory is left behind with `dev/kvm`, `dev/net/tun`, `dev/userfaultfd` and `dev/urandom` in it, all owned by the VM uid. The driver deletes the jail directory on stop (section 2.8). |

What this settles for the design:

- Firecracker boots on the probed node, a Broadwell host on kernel 7.0, so the driver starts from Firecracker with no
  fallback (2.2). Other hosts are not measured; the start check of 1.4 refuses a host that cannot run it, and
  komira-ai/jobscheduler#1413 stays open until the first suite passes in a VM.
- The jailer works on kernel 7.0 when Firecracker starts inside the cgroup the jailer is started in, with
  `--cgroup-version 2` and no cgroup values (2.3).
- A VM configured from a config file with `--no-api` boots and ends with the guest's own reboot (2.2, 2.8). The
  probe ran the jailer without `--new-pid-ns`, which this design adds (section 8).
- Memory is bounded by construction (3.1), and a lease books its full guest RAM because freed memory is not returned.
- The guest image keeps a quiet serial console (2.7).
- The guest image installs crun from its distribution. The probe copied the host's crun and libyajl in.

Not yet measured. These are the open measurements of this page:

- **A guest that touches all its RAM**, which gives the exact VMM overhead. The probe did not isolate it: its charged
  totals include the guest's kernel and page cache, and its notes estimate the overhead at under about 64 MiB. Until
  then step 2 sets the allowance of 3.1 to 64 MiB as a first value.
- **Many VMs at once on one host**, which also gives the CPU of the VMM threads (3.2).
- **The boot time of a restore from a snapshot.** Snapshots are later work.
- **The real guest agent and a guest image built as a Buck2 target.** The probe used a Python stand-in agent,
  because `kbf-guest` refuses root today. Steps 1 and 2 build both, and the first suite (step 4) runs them.

## 5. Order of work

One pull request per step. Each step writes its tests first, against the fake driver of `js-vm-lease`
(`FakeDriver`, feature `fake`, `crates/js-vm-lease/src/fake.rs`, its tests `crates/js-vm-lease/tests/fake.rs`, and
`crates/js-agent/tests/agent/vm/`), and runs no VM in a pull request check (B9). This page is the design; the probe
of section 4 already answered whether Firecracker serves.

1. **The guest image target.** `images/vm-guest/`: the pinned kernel with the config fragment, the root image with
   systemd, `kbf-guest` and crun, a quiet console, and the manifest. Tests: the fragment's options are set in the
   built config, and the manifest names both files by digest.
2. **The Linux driver and the agent.** The Linux `VmDriver` in `js-vmm` (`lease_linux.rs`, with the jail deleted on
   stop and the helper's move into the `vmm` cgroup on `Boot`); the optional cgroup of `VmDriver::boot` and of the
   protocol's `Boot` request, with a test that a `Boot` without it still parses; the Linux vsock layout,
   `--root-guest` and the reboot at the end of a run in `kbf-guest`; the seed and per-run disks; the `Vm` cgroup
   policy (with its `vmm` child) in `js-contain`; the slot count from booked capacity; the memory allowance in
   `size_of`; `vms_of` on Linux; and the flags `--vm-store` and `--vm-driver` on Linux (off by default). Tests
   against `FakeDriver` and the process and disk seams of the Linux driver; the real boot runs in the release's
   `blackbox` stage only.
3. **The client side.** `JobSpec.runtime` and `JobSpec.vm` (additive, with the previous-release test of B8), the
   start's `kind: vm` and image in `job_start.rs`, the placer's `vm` driver and `vms`, `vm.image` in the hello, kbf's
   `kbf-lease=vm`, and buildrules' `vm_image`. Step 3a (komira-ai/jobscheduler#1433) built the part in this
   repository. Section 9.7 adds steps 3b (the agent and the driver carry the mounts and the outputs) and 3c (the job
   service accepts mounts on a VM job). Step 3d is kbf's and buildrules' part.
4. **The first suite.** The agent's jobs-mode black-box suite runs in a VM, as one target of `//:blackbox`.
5. **hostkeeper's service-manager suite** in a VM, in hostkeeper's repository, with the same rule.
6. **Close komira-ai/jobscheduler#1413**: the nested-runtime fallback is no longer needed.

Later, and not designed here: agent sessions (many commands per VM, a persistent disk, the SMT decision of 3.4,
snapshots), live logs (komira-ai/jobscheduler#1186), and a warm pool.

## 6. Decisions made on this page

- The VM lease uses no memory limit (B14): it books guest RAM plus an overhead allowance (64 MiB, a first
  value and not a measured overhead), and the guest cannot grow.
- One fixed uid, `jsvm`, for every VM; isolation between VMMs rests on the jailer's namespaces and seccomp.
- The token travels on a read-only seed disk, not on the kernel command line.
- Outputs travel on a block device that the host reads in userspace and never mounts.
- `collect` waits until the guest has rebooted and Firecracker has exited before it reads the outputs disk on Linux.
- The Linux `vm.slots` is the host's schedulable whole CPUs, so capacity decides the VM count.
- The guest image is the environment; the code under test comes in as inputs.
- Firecracker starts inside the lease's `vmm` child cgroup because its helper moved itself there on `Boot`. No jailer
  cgroup value places it. The probe ran the jailer with `--cgroup-version 2` and no cgroup values inside a service's
  cgroup, without `--new-pid-ns` and as uid 65534; the helper's move is **UNVERIFIED** (section 8).
- The VM is configured from a config file with `--no-api`, and a run ends with the guest's own reboot, as in the
  probe. A stop sends `Kill`; after the runtime's grace, `stop` sends `SIGKILL`.
- `stop` deletes the jail directory, so no device node owned by the VM uid outlives its VM.
- The per-run root is an overlay over the shared read-only image root.
- The allowance for the VMM's overhead is 64 MiB until the full-RAM measurement.

## 7. Open questions (the owner chooses)

1. **Where guest images come from.** Decided: (a). (a) The release's package installs the images the release names,
   so every host holds the same set and a start names one of them; or (b) a start may name any image by digest and
   the agent fetches it from the release store. (a) now: the images change rarely and the test code travels as
   inputs; (b) when a second team needs its own image. The image ships in js-agent's amd64 package (2.7), so every amd64 host
   downloads it, whether or not it runs a VM; design PR komira-ai/jobscheduler#1464 drops the root disk from it.

## 8. Claims not yet shown

| Claim | Settled by |
|---|---|
| kbf reads a VM job's outputs from the job's read-write mount as it does a container action's | Step 3 |
| Firecracker's published 6.1 and 6.18 guest configs already set every option of the fragment in 2.7 | Step 1 |
| The VMM's own threads fit within the 1.1 CPU slack | The measurement of many VMs at once (section 4) |
| A helper that moved itself into the lease's `vmm` cgroup starts a jailer whose Firecracker stays there | Step 2's check of `/proc/<pid>/cgroup`; the first suite (step 4) runs it |
| A guest with up to five virtio block devices (root, writable layer, seed, inputs, outputs) boots with `pci=off`, and its early-boot overlay root works | Step 1's image test and step 2 |
| The guest agent reads the token from the seed disk; the helper builds the inputs disk with `mkfs.ext4 -d` and reads the outputs disk after the guest's reboot with a userspace ext4 reader | Step 2 |
| `--new-pid-ns` on our hosts, and `SIGKILL` of Firecracker ending every process of its PID namespace | The first suite (step 4) |

## 9. Addendum: the action tree as a read-only provider mount, the outputs to the put mount

Status: **Built**. Step 3b (9.7), the agent, the driver seam, the Linux helper and the guest, carries a VM job's
mounts and outputs; step 3c, the job service of 9.3, accepts them and sends them only to a host that reports
`vm-mounts`. It changes sections 1.1, 1.2, 2.4, 2.5, 3.3 and 5 (each points here) and adds steps 3b and 3c to
section 5. Steps 2 (komira-ai/jobscheduler#1429) and 3a (komira-ai/jobscheduler#1433) are on `main`. This section
names what it adds to them.

### 9.1 End state

A VM job asks for its action tree as a Mac job does for a farm action. The output declaration is different.

- **The action tree** is a `READ_ONLY` mount whose source is a node-local provider (`Mount.provider`, `job.proto`,
  `ProviderSource`). The client sets the same `provider`, `ref`, `target` and `sub_path` as for a Mac job. kbf sets
  its targets below `/work`.
- **The put mount** is the job's one `READ_WRITE` mount. For kbf it is the put directory at `/work/.kbf-out`.
- **`vm.outputs`** name the files that the job writes below the put mount's target, as guest paths
  (`/work/.kbf-out/pack`). A Mac action declares no output, because the Mac agent commits the put directory itself
  ([mac-one-program.md](mac-one-program.md) section 14). A VM job declares its outputs, because nothing in the guest
  reaches the host.

What the client gets:

- In the guest, each mount is at its target. The command runs in `/work`, as in a container job
  ([job-rootfs.md](job-rootfs.md) section 2.3).
- The guest reads each `READ_ONLY` mount from an **inputs disk** of its own: a read-only virtio block device.
  Firecracker has no shared folders (section 2.5). The host gives the guest no path of its own.
- The command writes its outputs on the outputs disk, through a bind at the put mount's target. After the guest
  exits, the helper copies each `vm.outputs` file from the outputs disk into the put mount, at the same path below
  the mount. The copy ends before the job's result is sent. A client that reads the put mount after the job ends
  finds the outputs there, as for a container job.

What stays refused:

- **Layers.** A VM job names no `spec.layers`. The guest image is the whole root. The job service refuses layers on a
  VM job today, and this addendum keeps that refusal: `crates/js-lease-server/src/job_api/validate.rs`, function
  `vm`, the entry `(!layers.is_empty(), "spec.layers")`, and the `spec.runtime`, `spec.vm` row of the module's table.
  The refusal names `field: spec.layers`. The agent refuses them too (9.4).
- **`spec.image`**, GPUs, an accelerator, a whole host and `isolation = host`: unchanged (the same function).
- **Run files** (`spec.files`): the agent still refuses them (`admit_vm`, `files-unsupported`).
- **`COPY_ON_WRITE` mounts**, a second `READ_WRITE` mount, and more than eight `READ_ONLY` mounts: refused at submit
  (9.3).

### 9.2 What a VM job may name in `mounts`

| Mount | On a VM job |
|---|---|
| `READ_ONLY`, a provider's tree or a host path, at most eight | Made into an inputs disk of its own. The guest binds it at its target, read-only, `nosuid` and `nodev`, and `noexec` when the mount sets `no_exec`. |
| `READ_WRITE`, at most one: the put mount | Never given to the guest. The guest binds a directory of its outputs disk at the target, read-write. The helper copies `vm.outputs` from that directory into the mount after the guest exits. |
| `COPY_ON_WRITE` | Refused at submit, `field: spec.mounts[i].mode`. |
| A second `READ_WRITE` mount | Refused at submit, `field: spec.mounts[i].mode`. |
| A ninth `READ_ONLY` mount | Refused at submit, `field: spec.mounts`. Each such mount is one block device, and the guest has a fixed number of them (3.3). |
| A target at or below `/inputs` or `/outputs` | Refused at submit, `field: spec.mounts[i].target`. These are the guest's own mount points. |

A VM job does not need `no_exec` on a tree. On the Mac a tree must be `no_exec`, because the tree's files would run
on the host ([job-rootfs.md](job-rootfs.md) section 5.4). In a VM the files run in the guest, and the suite binary is
an input (section 1.3). Every other rule of a mount (its target, `sub_path` and `propagation`) is the server's rule for
every job ([job-rootfs.md](job-rootfs.md) section 2.5).

### 9.3 The job service (adds step 3c)

`crates/js-lease-server/src/job_api/validate.rs`, function `vm`:

- It accepts `spec.mounts` on a VM job, with the rules of 9.2.
- It keeps the 3a rules for `vm.outputs` (at most 64 absolute, distinct paths). It does not refuse an output outside
  the put mount: a job that step 3a accepted stays accepted (B8). The agent copies no such output and names it in the
  finding `outputs-failed` (9.5).
- A VM job with mounts records the capability `vm-mounts=true`, and not `layered-rootfs=true`: the guest makes its
  mounts, not the agent's `crun`. Its `Requirements.layered_rootfs` (`crates/js-types`) stays false. It still records
  `mount-provider.<name>=true` for each provider it names (`rootfs::providers`), so that the host must also run the
  provider.
- The function's comment ("It names no mounts either, until the guest's input disk carries them"), the module's table
  row, the comment of `VmSpec.outputs` in `job.proto` and the VM job paragraph of `docs/http-gateway.md` change with
  it.

The capability touches these other places:

- `crates/js-caps`: a constant `VM_MOUNTS` (`host.rs`), the key in `EXACT_KEYS` (`matching.rs`), and a row in the
  report table (`report.rs`). Without it a hello's `vm-mounts` is skipped and a request that names it never matches.
- `crates/js-sched/src/admission_ever.rs` derives `layered-rootfs=true` for a request with layers, mounts or host
  ports. For a VM job with mounts it derives `vm-mounts=true` in its place.
- `crates/js-jobs/src/record.rs`, `uses_layered_rootfs`: false for a VM job. `crates/js-lease-server/src/job_start.rs`,
  `start_of`, sends a job with mounts only to a host that reports `layered-rootfs` today. For a VM job with mounts it
  asks for `vm-mounts` (read from the hello in `agent_api/held.rs` and `admit.rs`, as `layered-rootfs` is). The
  provider gate (`mount-provider.<name>`, `BeatContext::mount_providers`) does not change.
- `crates/js-registry/src/config.rs`: `REPORTED_KEYS` gains `vm-mounts`, so that a pool that does not place by hello
  also gives the placer the key from the host's claim. The array's length changes with it.

The start of a VM job carries its mounts on the existing `fs` of the agent start, as for a container job.

### 9.4 The agent, the driver and the guest (adds step 3b)

**The agent** (`crates/js-agent`):

- **Admission.** Today `admit_fs` (`lifecycle/machine/rootfs.rs`) refuses every start with a file system when the
  start is a VM (`given.vm || !self.runtime.layered_rootfs()`, `rootfs-unsupported-here`). Step 3b changes that
  check for a VM start. It refuses layers and `COPY_ON_WRITE` mounts (`rootfs-unsupported-here`), a second
  `READ_WRITE` mount and a ninth `READ_ONLY` mount (`input-not-allowed`), and lets the rest through to the provider
  checks that follow. The server never sends these. The agent checks again because it is the last place that can stop
  a job that would run without its tree. The header comment of `lifecycle/machine/vm.rs` ("no mounts") changes.
- **Resolution.** A job start's file system is resolved by `Runtime::resolve_fs` and `assemble_fs`. Today the split
  runtime sends both to the container runtime for every run (`vm/split.rs`). Step 3b routes them, and `discard_fs`,
  to the VM runtime for a VM run. The VM runtime asks the provider to prepare and mount each tree, and resolves each
  host path beneath the agent's roots, with the code the container runtime uses
  ([job-rootfs.md](job-rootfs.md) section 4.2). Its `layered_rootfs` stays false.
- **The hello.** The Linux agent reports `vm-mounts=true` when the VM backend is on. `report_mount_providers`
  (`contract.rs`) reports the providers where it reports `layered-rootfs` or `vm-mounts`. The Mac agent reports no
  `vm-mounts`.
- **Outputs.** A VM start names its job's `vm.outputs` in the start's optional field `vm_outputs`
  (`crates/js-agent-wire/src/per_job.rs`; absent when empty, at most 64 absolute paths, only on a start of kind `vm`),
  which step 3c's server fills. The VM runtime gives the driver the outputs at `collect`. It keeps the outcome of the copy and returns
  a failure as `RuntimeError::outputs` from `Runtime::remove`, so that the lifecycle records `outputs-failed`, as
  for a Mac run (`lifecycle/machine/cleanup.rs`). Today the runtime only logs a failed `collect` (`vm/runtime.rs`).

**The driver seam** (`crates/js-vm-lease`, additive, as the optional `cgroup` of `boot` in step 2):

- `VmDriver::boot` and the protocol's `Boot` request gain the run's mount table: for each mount, its index, its
  target, its mode, `no_exec`, and for a `READ_ONLY` mount its resolved host directory.
- `ExecRequest` and the protocol's `RunCommand` request gain the outputs, as paths below the outputs disk
  (`m/<index>/<rest>`), so that the guest reports on them.
- `VmDriver::collect` and the protocol's `Collect` request gain the outputs to copy, the put mount's resolved host
  directory, and the owner ids of the files it writes.
- `VmSize` gains the disk the run books (`disk_bytes`, absent when it books none), which bounds the copies of the
  read-only mounts (below).
- Each new field is optional. A request without them parses as before, and an older helper skips them. The Mac
  helper ignores them. No Mac gets a VM job with mounts, because no Mac reports `vm-mounts`.

**The Linux helper** (`crates/js-vmm/src/lease_linux.rs`, `lease_linux_disks.rs`):

- **The inputs disks.** On `Boot`, the helper makes one image per `READ_ONLY` mount, `inputs-<index>.ext4`, with
  `mkfs.ext4 -d` of a private copy of the resolved directory: no root and no mount are needed (2.5). `mkfs.ext4 -d`
  copies a link as a link, but it runs as root and enters each directory by its path, so a job that can write in its
  mount's directory could put a link in the place of a directory after the agent's lookup and have the tool copy
  what the link points at. The helper therefore first copies the directory into `inputs-<index>.copy/` (mode 0700,
  in the run's directory, which only the helper enters) and gives the tool the copy. The copy opens the directory
  from `/` one name at a time, each with `O_NOFOLLOW`, so a link in its path refuses the start; below it, it opens
  each entry from its directory's descriptor with `O_NOFOLLOW` and copies a link as a link, a file from the opened
  descriptor, and a directory through it. It keeps each entry's owner, mode and times, and keeps two names of one
  file as two names of one copy. It refuses a pipe, a socket or a device, and does not copy extended attributes.
  The copy is bounded. A file is copied as far as the size it had when it was opened (a file the job grows during
  the copy is cut there, one that shrinks keeps that size with a hole for the rest), and only its data, as
  `SEEK_DATA` and `SEEK_HOLE` find it, so a hole stays a hole. The copies of one boot are charged, before each entry
  is made, an inode and their bytes (an inode's 256 bytes in the image, a block for a directory and for a link of
  60 bytes or more, and a file's data in whole blocks) against one budget: the disk the job books (`VmSize`'s
  optional `disk_bytes`, which the agent fills from the run's booked disk), but never more than half of what the
  store's file system has free when the boot begins, and that half when the job books none, since the image made
  of a copy takes about as much again; and half the store's free inodes. Before each image's file is made, the
  budget is also charged what the image's file system writes for itself (two bitmaps and a group descriptor for each
  128 MiB group), since an image is sized from the lengths of its files, sparse or not. A copy that would pass either stops
  at once, and the start fails as `vm-clone-failed` naming the mount, the entry, the limit and the bytes or
  inodes. The copy is removed whether or not the image was made, and a copy a crash left is removed with its run by
  the agent's start sweep (2.8), which destroys every run it finds. The helper sizes each image from the copy's bytes plus a
  margin. Today the one inputs
  image has a fixed size of 256 MiB (`INPUTS_BYTES`). The existing inputs disk stays, and holds `mounts.json`: the
  mount table (index, target, mode, `no_exec`). Each image is attached read-only, with the drive id
  `inputs-<index>`. An image that cannot be made fails the start as `vm-clone-failed`, naming the mount.
- **The outputs.** On `Collect`, after Firecracker has exited (2.5), the helper reads each output from the outputs
  disk with the userspace ext4 reader, as the `jsvm` user. Today `ext4::tail_of` reads only the tail of a file in the
  disk's root directory. Step 3b extends it to read a whole regular file at a path, with the same bounds on every
  field. The helper streams each file into the put mount and does not keep a whole file in memory. The size of the
  outputs disk is the only bound on what a run gives back.
- **The write into the put mount.** The helper runs as root (2.2). It writes with its file-system ids set to the
  owner ids of the `Collect` request: the ids of a container job's writes (`sub_uid + 1000`,
  [docs/runbooks/fuse-layers-and-mounts.md](../runbooks/fuse-layers-and-mounts.md) section 1). It opens the put
  mount's directory and each directory beneath it with `O_NOFOLLOW`, and follows no link. It writes each file under a temporary name in its
  directory, then renames it to its name. A reader of the put mount thus never sees a part of a file. The Mac's
  three-name commit (mac-one-program.md section 14) belongs to the Mac's put ingest and is not used here.

**The guest** (`crates/js-guest`, `kbf-guest` on Linux):

- At start it mounts the inputs disk at `/inputs`, as today, and reads `/inputs/mounts.json`.
- When it gets `Run`, before it starts the command, it makes the binds in order of target, parents first
  ([job-rootfs.md](job-rootfs.md) section 2.3). For a `READ_ONLY` mount it mounts the device `inputs-<index>`
  read-only at the target. For the `READ_WRITE` mount it binds a new directory `/outputs/m/<index>` at the target. It
  makes each target's parent directories on its writable root. A mount that fails refuses the run (`BadRequest`),
  which the runtime reports as `vm-guest-protocol`.
- The command runs in `/work`. Today `run::check` resolves `cwd` against the inputs share, so an empty `cwd` is
  `/inputs`. Step 3b gives `ServerConfig` a working directory apart from the inputs share, set by a flag that the
  Linux guest's unit passes (`/work`). An empty `cwd` is then that directory. The guest makes `/work` when no mount
  gives it. Without the flag the guest works as today, and a test keeps that.
- The guest reports on the `outputs` of `RunRequest` after the command (`report_outputs`), as today. The guest wire
  (`js-guest-wire` version 1) does not change.

### 9.5 Failures

| Case | What happens |
|---|---|
| The provider refuses the ref, fails, or does not mount in time | As for every job: `provider-refused`, `provider-failed` or `input-unavailable: provider-wait` (the server requeues the last). The agent makes nothing for the VM. |
| An inputs image cannot be made (no space in the store, a read error of the source) | `failed_to_start`, `vm-clone-failed`, naming the mount. The helper removes the run's files, as for every failed clone. |
| The copies of the read-only mounts would pass the job's booked disk, half the store's free space or half its free inodes (9.4) | `failed_to_start`, `vm-clone-failed`, naming the mount, the entry or the image, the limit and its bytes or inodes. The copy stops before that entry, and the helper removes the copy and the run's files, as for every failed clone. |
| A mount in the guest fails | `failed_to_start`, `vm-guest-protocol`. |
| A declared output is missing, is not a regular file, or is not below the put mount's target (or the job has no put mount) | The helper does not copy it. The agent records the finding `outputs-failed` with the paths. The exit status does not change. |
| The outputs disk is not clean (the run was stopped with `SIGKILL`, 2.8) | The helper copies no output, and the agent records `outputs-failed`. The log tails are read as before, and the exit status does not change. |
| A write into the put mount fails | The files already renamed stay. The helper removes the temporary file, and the agent records `outputs-failed`. The exit status does not change, as on the Mac. |
| An agent without `vm-mounts` | It gets no VM job with mounts: the placer and the start gate do not send one (9.3). |

### 9.6 What does not change

- The `vm` lease kind, the scheduler's booking of a VM, `JobSpec.runtime` and `JobSpec.vm`: no proto field is added.
  A VM job uses the existing `mounts` and `vm.outputs`, and the job service accepts every VM job that step 3a accepts.
- The agent wire, but for the start's optional `vm_outputs` (9.4): the start already carries the file system. The
  guest wire (`js-guest-wire` version 1).
- The Mac: its driver, its shares, its hello and its native jobs.
- The memory rule (B14): the disks are files in the store, and no memory limit is added.
- What a VM gives a job: no network device, no GPU, no run files, no layers.

### 9.7 Order of work

- **Step 3b, the agent and the driver**, in one pull request: the optional fields of `boot`, `ExecRequest` and
  `collect` and of the protocol's `Boot`, `RunCommand` and `Collect`; the inputs images and the output copy in the
  Linux helper; the whole-file read of `ext4`; the guest's mounts and working directory; `admit_fs` for a VM start;
  the split runtime's routing of the file system; `vm-mounts` and the providers in the hello; `outputs-failed` from
  the VM runtime. The guest unit's flag goes to `images/vm-guest/`. Tests run against `FakeDriver` and the helper's
  process and disk seams, as in step 2. The B8 tests of the protocol: a request without the new fields parses on the
  new helper, and a request with them parses on a reader of the previous release, which skips them.
- **Step 3c, the job service**, after 3b: the mount rules of 9.2 in `validate.rs`, `vm-mounts` in `js-caps`,
  `js-sched`, `js-jobs`, `js-registry` and the start gate, and the docs of 9.3. Interfaces land before the code that
  uses them (P7): no server sends mounts to a VM host until hosts report `vm-mounts`.
- **Step 3d**, kbf's `kbf-lease=vm` and buildrules' `vm_image` (the rest of step 3 in section 5). kbf sends the
  mounts that it sends for a Mac action, and names its pack in `vm.outputs`.
- Step 4 runs after 3d. Its suite reaches the guest as inputs on these disks (1.3).

### 9.8 Claims not yet shown

| Claim | Settled by |
|---|---|
| The helper's copy and `mkfs.ext4 -d` make an image of a provider's lazy tree, reading each file once and following no link out of it | Step 3b's test of the image |
| A guest with up to eight inputs disks beside the five block devices of 3.3 boots with `pci=off` | Step 3b, then the first suite (step 4) |
| A put directory of `tierstore fs` takes a file that the helper writes and renames with the job's host ids, as it takes a container job's | Step 4, the first suite |
| The time to copy a large action tree onto the inputs disks is small beside the run | Step 4 measures it |
