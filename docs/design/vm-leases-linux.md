# VM leases on the Linux hosts

Status: design. Every part below is **Designed**: nothing on `main` builds it yet, and section 5 says which pull
request builds each part. What this design reuses is **Built**: the `vm` lease kind, the agent's VM runtime, the
driver seam `js-vm-lease`, the helper driver and the guest protocol `js-guest-wire`, all of them for macOS today
([vm-backend.md](vm-backend.md) section 5.14).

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
  step 7).
- [kbf-on-js-agent.md](kbf-on-js-agent.md) section 11 ("Firecracker (Linux, later)") lists the prerequisites of a
  Firecracker run. This page is the design of those prerequisites for the agent's own VM lease.

Basis of each claim: **Measured** (read on the farm's Linux nodes, read-only, as an ordinary user), **Read** (code on
`main`, file and line named), **Sourced** (an upstream document, URL named), **UNVERIFIED** (nobody has shown it
yet; the step that settles it is named). Section 7 lists the UNVERIFIED claims together.

## 1. End state

### 1.1 What a client books

A client books a VM with the fields of a job it already sends, plus one additive field. The job API has no VM field
today: `Constraints.exec` is `container` or `sandbox-exec` (`crates/js-proto/proto/jobscheduler/v1/job.proto:9`,
`crates/js-types/src/job.rs:42`), and the job service always starts the agent's own runtime
(`crates/js-lease-server/src/job_start.rs:344`, `kind: Default::default()`). The field is the one
[vm-backend.md](vm-backend.md) ("`JobSpec`: additive fields") already designs; this page builds it for both
operating systems.

| What the client sets | Field | Rule |
|---|---|---|
| The VM, not a container | `JobSpec.runtime = vm` (new, optional; `container` when absent) | An old server or agent never sees it set: the server sends `kind: vm` only to a host that reports `vm.slots` (`crates/js-agent-wire/src/kind.rs:15`). |
| The guest image | `JobSpec.vm.image`: `<name>@sha256:<64 hex>` (new) | Matched by digest against the host's `vm.image` entries (`crates/js-caps/src/matching.rs:134-138`). A host without it is not chosen; an agent that lost it refuses `image-unavailable`. |
| CPUs | `Needs.cpu_millis` (existing) | Rounded up to whole CPUs, the guest's vCPU count (`crates/js-agent/src/vm/runtime.rs:108`). |
| Memory | `Needs.memory_bytes` (existing) | The whole booking: guest RAM plus the VMM's overhead (section 3.1). |
| Lifetime | `JobSpec.wall_limit_seconds` (existing) | The run is stopped at it, counted on the agent's clock (`crates/js-agent-wire/src/per_job.rs`, `wall_ms`). |
| Output files | `JobSpec.vm.outputs`: guest paths, at most 64 (new) | Copied out of the guest after it stops (section 2.5). |
| Inputs | the job's existing read-only `mounts` and run files | Given to the guest on a read-only disk (section 2.5). |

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
  from there for a farm action as it does for a container action is **UNVERIFIED**; step 4 of section 5 settles it.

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

A Linux agent offers VMs only when its operator turns the backend on (the flag `--vm-store`, off by default, step 3)
and its start probe passes. The probe runs once at agent start, reads only, and checks:

- `/dev/kvm` opens and answers `KVM_GET_API_VERSION` with 12;
- cgroup v2 is mounted and the agent's lease parent delegates `memory`, `cpu` and `pids`;
- the Firecracker and jailer binaries named in the store's manifest exist and match their SHA-256;
- the fixed VM user exists (section 2.2).

When it passes, the hello reports the keys that exist for the Mac today (`crates/js-agent/src/vm/mod.rs:131-140`)
plus the image list: `vm.slots` (section 1.5), `vm.max_cpus`, `vm.max_mem_gib`, and one `vm.image` entry per guest
image in the store, in the `<name>@sha256:<hex>` form `js-caps` matches. When it fails, the agent reports no `vm.*`
key and logs which check failed; it serves containers as before. The placer reports the driver `vm` for a host with
`vm.slots` at least 1, and fills the host's `vms` from `vm.slots` (today it reports only `container` and
`native-whole-machine`, `crates/js-sched-placer/src/map.rs:98-99`, and never sets `vms`, which stays 0).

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
2. The job service sends a start with `kind: vm` and the image (step 4 of section 5).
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
  (`crates/js-vmm/src/app.rs:241-252`). It gets a Linux `SystemDriver` beside the Mac one
  (`crates/js-vmm/src/lease_system.rs`), with the same store layout (`<store>/base/`, `<store>/runs/<name>/`).
- `system_driver` in the agent (`crates/js-agent/src/vm/mod.rs:174`, macOS only, and an error elsewhere at line
  185) returns the `HelperDriver` on Linux too.
- The helper runs as root, as the agent does on Linux (`packaging/js-agent/js-agent.service`). It does not run
  Firecracker itself: it runs Firecracker's jailer, which needs root to build the jail and then drops it.

The helper starts each VM with (Sourced: https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md):

```text
jailer --id <run name> --exec-file <store>/bin/firecracker
       --uid <jsvm uid> --gid <jsvm gid>
       --chroot-base-dir <store>/jail
       --cgroup-version 2 --parent-cgroup <the lease cgroup, relative to /sys/fs/cgroup>
       --new-pid-ns
       -- --api-sock api.sock
```

The jailer clears its environment, copies the Firecracker binary into `<store>/jail/firecracker/<id>/root`, makes a
`/dev/kvm` node in that jail, enters a new mount namespace with `pivot_root` into the jail, chowns the jail to the
given uid and gid, drops to them, and execs Firecracker (jailer.md, "Jailer Operation"). `--new-pid-ns` puts
Firecracker in a PID namespace of its own. The helper then configures the VM through the API socket inside the jail:
the kernel, the root disk, the per-run disks (2.5), the machine (`vcpu_count`, `mem_size_mib`), the vsock device,
and no network device and no balloon device. It starts the instance and waits for the guest agent (2.4) within the
ready timeout (`DriverTiming`, 300 s, `crates/js-vmm/src/lease_system.rs`).

**One fixed uid.** Every VM on a host runs as the same unprivileged user, `jsvm`, which the js-agent package
creates. Firecracker's own advice is a unique uid and gid for each Firecracker process
(https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md, "Jailer Configuration"). With
one uid, what keeps one VMM from another is the jailer's mount namespace and `pivot_root` (one VMM cannot see the
other's jail), the PID namespace (it cannot see the other's processes) and Firecracker's seccomp filters (section
3.3); the shared uid alone would not. This is the chosen trade-off for the first users, which are our own suites. A
uid per slot is the change before agent sessions run code we do not write (section 3.4).

**Fallbacks behind the same driver.** If the probe (section 4) shows Firecracker cannot serve, the helper's body
changes and nothing above it does: Cloud Hypervisor (needs host kernel 6.8 or newer, README of
https://github.com/cloud-hypervisor/cloud-hypervisor; our hosts run 7.0, Measured) or crosvm
(https://github.com/google/crosvm, a BSD-style licence). Neither has Firecracker's jailer; the helper would build the
chroot, namespaces and uid drop itself.

### 2.3 The Vm cgroup policy

`js-contain` creates a lease's cgroup with one of two policies today (`crates/js-contain/src/cgroup.rs:83-88`):
`BuildHost` (a `memory.max` of 1.5 times the booking plus 512 MiB) and `TrackedMemory` (no memory limit, the agent's
policy for a job, B14). A VM lease gets a third policy, `Vm`:

- **Memory: no limit.** As `TrackedMemory`: no `memory.max`, no `memory.high`, no `swap.max` (B14). A VM cannot
  grow past its booking by construction (section 3.1), so no kernel limit is needed.
- **`memory.oom.group = 1`**, as every lease today (`cgroup.rs:305-306`): if the host's slice backstop ever kills in
  the lease, it kills the whole VMM, not one thread of it.
- **CPU:** `cpu.weight` from the booking, as every lease (`cpu_millis / 10`).
- **A leaf.** With `--cgroup-version 2` and no `--cgroup` value, the jailer makes no cgroup of its own: "the jailer
  will move the process to the specified cgroup", the `--parent-cgroup` one. The move fails when that cgroup has a
  domain controller in its `cgroup.subtree_control` ("no internal process constraint"), and "if the cgroup specified
  with --parent-cgroup does not exist, the jailer does not move the process to any cgroup and proceeds without
  error" (jailer.md, `--parent-cgroup`). So the Vm policy writes
  `+cpu +memory +pids` to the parent's `subtree_control`, never the leaf's, and the helper checks after the start that
  `/proc/<firecracker pid>/cgroup` names the lease's leaf. A mismatch is `vm-clone-failed` and the VM is destroyed.
- **Usage.** A VM run reports no cgroup and no usage today: the VM runtime keeps the `Runtime` trait's defaults, and
  the split runtime routes a VM run's `cgroup` and `usage` to it (`crates/js-agent/src/vm/split.rs:141,267`); on Linux it returns the lease cgroup, so a VM's CPU and memory use are reported as a
  container's are.

The actions cgroup path is plumbed into crun alone (`crates/js-agent/src/crun/settings.rs:22`); step 3 plumbs the
same settings into the VM runtime, so the lease cgroup sits where every lease's does, under the agent's slice.

### 2.4 The guest channel: vsock to `js-guest-wire`

The guest agent is `kbf-guest` (`crates/js-guest`), and the protocol is `js-guest-wire` version 1 (`Hello` with a
32-byte token, `Run`, `Kill`; `Ready`, `Refused`, `Started`, `Exited`). On the Mac the guest dials the host's vsock
port 5002 and the helper bridges that connection to `runs/<name>/exec.sock` (`EXEC_PORT`, `lease_system.rs`). Linux
keeps the protocol and the port. Three parts of the guest agent change:

- **The Linux vsock dial.** Firecracker hands a connection the guest makes to host port `P` to the Unix socket
  `<uds_path>_P` on the host (https://github.com/firecracker-microvm/firecracker/blob/main/docs/vsock.md,
  "guest-initiated connections"). The helper listens on `<jail>/v.sock_5002` and bridges it as the Mac helper
  bridges its socket. In the guest, `crates/js-guest/src/vsock.rs` builds the macOS `sockaddr_vm` (with `sa_len`
  first), which is wrong on Linux; step 3 adds the Linux layout (`svm_family` first, CID 2 for the host). The guest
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

The guest runs one command per boot (`Refusal::AlreadyRan`), as today.

### 2.5 Inputs, outputs and logs without virtio-fs

Firecracker has no virtio-fs; the Mac driver reads stdout and stderr from the outputs share
(`lease_system.rs`, `collect`). On Linux every transfer is a block device that the host never mounts:

- **Inputs disk** (read-only): the helper makes an ext4 image of the run's inputs with `mkfs.ext4 -d <dir>` (a
  regular file, no root and no mount needed) and attaches it read-only. The guest mounts it at `/inputs`.
- **Outputs disk** (read-write): a sparse file of a fixed size (a store setting) that the guest agent formats and
  mounts at `/outputs` at start. The guest agent writes the command's `stdout` and `stderr` there, as it writes them
  to the outputs share on the Mac, and copies the declared outputs there when the command ends.
- **Collect after stop.** The disk is consistent only after the guest has unmounted it. So on Linux the driver's
  `collect` first shuts the guest down (2.8), then reads the disk. The guest is untrusted, so the host never mounts
  its disk in the host kernel: the helper reads it with a userspace ext4 reader (e2fsprogs' `debugfs -R rdump`, or a
  Rust reader; step 3 chooses and tests against corrupted images), as the `jsvm` user, with the tail and transfer
  bounds of vm-backend.md ("The guest channel": frames and archives bounded).

### 2.6 The writable root per lease

Every run needs a root file system it may write and that nobody else sees. Two ways:

- **Overlay**: the image's ext4 root attached read-only and shared by every VM on the host, plus a small sparse
  writable disk per run on the store's file system. The guest mounts an overlay of the two as its root before
  systemd starts (an early unit in the image).
- **Copy**: a full copy of the image's root per run. The hosts' ext4 has no reflink (Measured), so it is a real copy
  of every byte, and one node's root file system is 96% full (Measured).

The probe measures the free space of the store's file system, whether a reflink copy works, and the time of a full
copy of the probe's root image (section 4, check 8). The rule: copy when a reflink copy works; otherwise overlay.
On today's hosts that is the overlay.

### 2.7 The guest image as a Buck2 target

The guest image is a Buck2 target in this repository (`images/vm-guest/`), built on the farm, and its output is one
directory: `vmlinux`, `rootfs.ext4` and a `manifest.json` naming both by SHA-256. The image's digest is the SHA-256
of the manifest.

- **The kernel.** A pinned upstream kernel (6.1 or 6.18, the guest versions Firecracker supports,
  https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md), configured from Firecracker's
  published guest config (`resources/guest_configs/microvm-kernel-ci-x86_64-6.1.config` or `...-6.18.config`) plus a
  fragment that the suites need and the step 2 test checks is set: cgroup v2 with the memory, cpu and pids
  controllers, `CONFIG_OVERLAY_FS`, `CONFIG_FUSE_FS`, `CONFIG_USER_NS`, `CONFIG_VIRTIO_VSOCKETS`, `CONFIG_EXT4_FS`.
  Whether the published config already has each of them is **UNVERIFIED**; step 2 reads it.
- **The root file system.** An ext4 image made with `mkfs.ext4 -d` (no root, no mount, no loop device) from a pinned
  base distribution with systemd, the `kbf-guest` binary and its unit (`--root-guest`, the seed disk, `/inputs`,
  `/outputs`), crun, and the overlay unit of 2.6. Which base distribution is a step 2 choice; Firecracker's own CI
  root is a minimal Ubuntu, whose init system is **UNVERIFIED** (getting-started.md does not name it).
- **Delivery.** A host holds the images it serves in `<store>/base/<name>@sha256:<hex>/`, read-only to the agent
  (vm-backend.md, "Base images"). The js-agent package installs the images a release names; a start for another
  digest is placed elsewhere or refused `image-unavailable` (open question 2).

### 2.8 Stop, crash and the sweep

- **Stop.** The helper asks the guest to shut down (Firecracker's `SendCtrlAltDel` action through the API socket),
  waits the stop grace (`DriverTiming`, 60 s), then writes `1` to the lease cgroup's `cgroup.kill`
  (`LeaseCgroup::kill`, `crates/js-contain/src/cgroup.rs:439`). That ends Firecracker and every thread of it at once.
- **Destroy.** The helper removes `<store>/runs/<name>/` and `<store>/jail/firecracker/<name>/` (the jail's
  `/dev/kvm` node, the per-run disks), then the agent removes the lease cgroup. A destroy that fails taints the host,
  as a failed container removal does today (`crates/js-agent/src/lifecycle/machine/cleanup.rs:320-325`, through
  `Runtime::remove`).
- **A helper that dies.** The VMM lives on in the lease cgroup. The runtime's rescue calls `leftovers()`, then `stop`
  and `destroy` for each (`crates/js-agent/src/vm/runtime.rs:289-300`, `worker.rs:310-325`); `stop` reaches it
  through the cgroup recorded in `runs/<name>/spec.json`.
- **An agent that restarts.** A VM does not survive its agent (vm-backend.md, restart sweep). At start, before the
  first heartbeat, the agent's sweep (`worker.rs:817-819`) lists the runs in the store, kills each one's cgroup and
  destroys it, and reports none as held.
- **Updates.** The update hook drains VM leases only on macOS today (`crates/js-agent/src/update_hook/machine.rs:307`
  and `313`, `vms_of`); step 3 makes it drain them on Linux when the backend is on.

### 2.9 The Mac path

Nothing on the Mac changes. The trait, the helper protocol, the guest wire (version 1) and the agent's runtime are
shared; the Mac keeps its two slots, its virtualization framework helper, its shares and its non-root guest. Every
change above is either a Linux body behind a `cfg`, or an additive flag the Mac does not pass.

## 3. Memory, CPU and security

### 3.1 Memory is bounded by construction

A VM's guest RAM is fixed in the VMM configuration at boot (`mem_size_mib`). The VM has no balloon device and no
memory hotplug, so the guest can never use more host memory than that. Firecracker states its own overhead as at
most 5 MiB per VM (https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md). So:

- The lease books guest RAM plus the VMM's overhead allowance, and the agent sizes the guest as the booking minus the
  allowance. Today `size_of` makes the guest's memory equal to the booking (`runtime.rs:108`); step 3 subtracts the
  allowance, and refuses a booking below allowance plus a minimum guest.
- The allowance is the overhead the probe measures (section 4, check 6), with headroom, set once in the agent.
- No `memory.max`, `memory.high` or `swap.max` on the lease (B14). The host's one backstop stays the slice's
  `MemoryMax=` (`packaging/js-agent/deb/jobscheduler-slice.conf:32`).

Guest RAM is charged to the cgroup of the process that touches it (the VMM's anonymous memory). The probe checks
that it lands in the lease cgroup's `memory.current`. One part may not be bounded: the host's page cache of the
disk files the VMM reads and writes is charged to the same cgroup. It is reclaimable, but it counts. If the probe
shows the overhead grows with disk use and is not bounded, that is open question 1, not a kernel limit.

### 3.2 CPU

The guest gets the booked whole CPUs as vCPUs. The VMM's own threads (the API thread and the device thread) run in
the same cgroup beside the vCPU threads and add a little CPU on top. The host's CPU slack setting (1.1 times, B14)
covers that; the probe reads the VMM's CPU time during the run so a later page can check it (**UNVERIFIED** until
then).

### 3.3 Security layers

From the guest outward:

1. **KVM**: the guest runs in hardware virtualization and sees only the devices the VMM gives it: at most five block
   devices (root, writable layer, seed, inputs, outputs), a vsock and a serial console. No network device, no shared directory.
2. **Firecracker**: a small device model, with seccomp filters per thread, on by default
   (https://github.com/firecracker-microvm/firecracker/blob/main/docs/design.md, "Threat containment").
3. **The jailer**: Firecracker runs in a chroot after `pivot_root`, in its own mount and PID namespaces, as the
   unprivileged `jsvm` user, with a file descriptor limit (jailer.md).
4. **The lease cgroup**: CPU weight, the memory accounting of 3.1, and `cgroup.kill` as the one way to end it.

The guest is untrusted on the host side, as on the Mac: every frame is bounded, the output disk is read in
userspace, and no credential goes into a guest (vm-backend.md, "The guest channel").

### 3.4 Side channels

The hosts are Broadwell CPUs (E5-4669 v4) with SMT on: 88 logical CPUs (Measured). Firecracker's advice is to turn
SMT off "in production scenarios that require tenant separation" (prod-host-setup.md). Two vCPUs of different VMs
can run on the two threads of one core and leak through it. For the first users that is fine: every VM runs our own
components (our image, our suites, the code of our commits). It is a stated **blocker** for agent sessions that run
code we do not trust: they need SMT off, core scheduling, or whole cores per VM, chosen with that work. KSM is off
on the hosts (Measured), as the same page advises.

## 4. The probe (P0)

The probe is a held script, `tools/held/vm-probe/vm_probe.sh`, run by hand on one node. It answers, before any code
of section 5 step 2 or later is written, whether Firecracker serves on our hosts.

**What it changes.** It is a dry run by default: it reads the host and prints what it found and the run it would do,
and changes nothing. With `--run` (as root) it boots one VM and writes only below `--out-dir` (the workspace scratch
directory): a copy of the root image, the jail, the console log and the readings. It makes one cgroup directly under
`--cgroup-parent` and removes it at the end. It creates no user (`--uid` must name an unused uid), installs
nothing, loads no module and changes no host setting. `--out-dir` must not be mounted `nodev`: the
jail's `/dev/kvm` node lives there. It removes no file; the owner removes `--out-dir` with the
workspace's scratch tool afterwards.

**What it needs.** A Firecracker release's `firecracker` and `jailer` binaries, a guest kernel (`vmlinux`) and a root
image (ext4) with systemd, crun and socat. Firecracker's CI artifacts carry the first three; the root image for P0 is
made by hand from Firecracker's CI root plus those packages, since the image target is step 2.

**How it runs.** It writes a check script and a systemd unit into its copy of the root image with `debugfs -w` (no
mount), makes a 4 KiB seed disk holding a random nonce, starts a socat listener on the jail's `v.sock_5002`, and
starts the jailer as in 2.2 with Firecracker's `--config-file` and no API socket. The guest's unit runs as root at
boot, prints one line `VMPROBE <check> ok|fail <detail>` per check on the serial console, and reboots, which ends
Firecracker. The host side reads the cgroup while the guest holds memory.

| # | Check | How | A failure means |
|---|---|---|---|
| 1 | Firecracker boots on Broadwell and kernel 7.0 | The console shows the guest's first line; the CPU model and the host's kernel release are recorded | The VMM cannot run here: try Cloud Hypervisor, then crosvm, behind the same driver; if neither boots, stop. |
| 2 | A systemd guest boots | The guest's `/proc/1/comm` is `systemd` | A guest image fault (kernel config or root image), not the VMM: fix the image. |
| 3 | The guest agent runs as root and completes a vsock round trip | The root unit reads the nonce from the seed disk, sends it to host port 5002 and gets it back; the host's listener saw the same nonce | No guest-to-host vsock: try the host-initiated form (`CONNECT 5002`), then Cloud Hypervisor (same hybrid vsock) or crosvm (`/dev/vhost-vsock`, present on the hosts, Measured). |
| 4 | crun, FUSE and cgroup v2 work in the guest | `crun run` of a one-command bundle; `/dev/fuse` and `fuse` in `/proc/filesystems`; `/sys/fs/cgroup` is `cgroup2fs`; an overlay mount; `unshare --user` | Kernel config or root image: fix the image. |
| 5 | Cold boot time to agent ready | From the jailer's start to the guest's `ready` line, on the host's clock | A figure only. Above 60 s, the lease start timeout and the suites' budget are revisited before step 3. |
| 6 | Guest RAM is charged to the lease cgroup | The guest fills 512 MiB of its RAM; the host reads `memory.current` and `memory.peak` of the lease cgroup; the guest reports the RAM it uses; overhead = peak minus guest use | Not charged: the booking-by-construction of 3.1 fails; stop and ask. Overhead not bounded: open question 1. |
| 7 | The jailer works on kernel 7.0 | The jailer ran with `--cgroup-version 2 --parent-cgroup`, Firecracker's process is in the probe's cgroup, runs as `--uid`, and has seccomp on (`Seccomp: 2`) | Fix the arguments if it is ours; else run Firecracker under the helper's own chroot and uid drop, or Cloud Hypervisor. |
| 8 | Disk numbers for 2.6 | Free space of `--out-dir`'s file system, whether a reflink copy works within it, the time of the root image copy | Decides overlay or copy (2.6); no failure. |

Every check's line and the measurements go to `summary.txt` in the run's own directory below `--out-dir`
(`vmprobe-<seconds>/`); the script exits 0 only when checks 1 to 4, 6 and 7 passed and its cgroup was removed.

## 5. Order of work

One pull request per step. Each step writes its tests first, against the fake driver of `js-vm-lease`
(`FakeDriver`, feature `fake`, `crates/js-vm-lease/src/fake.rs`, its tests `crates/js-vm-lease/tests/fake.rs`, and `crates/js-agent/tests/agent/vm/`), and runs
no VM in a pull request check (B9).

1. **The probe.** `tools/held/vm-probe/vm_probe.sh`, with its Rust test (`crates/xtask/tests/vm_probe_script.rs`)
   that runs it with stand-in tools. This pull request. The owner runs it on one node; its summary decides the rest.
2. **The guest image target.** `images/vm-guest/`: the pinned kernel with the config fragment, the root image with
   systemd, `kbf-guest` and crun, and the manifest. Tests: the fragment's options are set in the built config, and
   the manifest names both files by digest.
3. **The Linux driver and the agent.** The Linux `SystemDriver` in `js-vmm`, the Linux vsock layout and
   `--root-guest` in `kbf-guest`, the seed and per-run disks, the `Vm` cgroup policy in `js-contain`, the slot count
   from booked capacity, the memory allowance in `size_of`, `vms_of` on Linux, and the flag `--vm-store` on Linux
   (off by default). Tests against `FakeDriver` and the `System` and `VmProcess` seams of `lease_system.rs`; the
   real boot runs in the release's `blackbox` stage only.
4. **The client side.** `JobSpec.runtime` and `JobSpec.vm` (additive, with the previous-release test of B8), the
   start's `kind: vm` and image in `job_start.rs`, the placer's `vm` driver and `vms`, `vm.image` in the hello, kbf's
   `kbf-lease=vm`, and buildrules' `vm_image`.
5. **The first suite.** The agent's jobs-mode black-box suite runs in a VM, as one target of `//:blackbox`.
6. **hostkeeper's service-manager suite** in a VM, in hostkeeper's repository, with the same rule.
7. **Close komira-ai/jobscheduler#1413**: the nested-runtime fallback is no longer needed.

Later, and not designed here: agent sessions (many commands per VM, a persistent disk, the SMT decision of 3.4,
snapshots), live logs (komira-ai/jobscheduler#1186), and a warm pool.

## 6. Decisions made on this page

- The VM lease uses no memory limit (B14): it books guest RAM plus a measured overhead, and the guest cannot grow.
- One fixed uid, `jsvm`, for every VM; isolation between VMMs rests on the jailer's namespaces and seccomp.
- The token travels on a read-only seed disk, not on the kernel command line.
- Outputs travel on a block device that the host reads in userspace and never mounts.
- `collect` shuts the guest down before it reads the outputs disk on Linux.
- The Linux `vm.slots` is the host's schedulable whole CPUs, so capacity decides the VM count.
- The guest image is the environment; the code under test comes in as inputs.
- The probe is a held script with a Rust test that runs it under stand-ins; nothing runs it in CI.

## 7. Open questions (the owner chooses)

1. **If the VMM's overhead is not bounded** (check 6: page cache of the disk files grows the lease's
   `memory.current` with disk use). Recommendation: book a larger fixed allowance and open the disk files with the
   host's page cache bypassed if Firecracker allows it (**UNVERIFIED**); not a `memory.max` on the lease, which B14
   forbids. The answer is needed only if the probe shows it.
2. **Where guest images come from.** (a) The js-agent package installs the images the release names, so every host
   holds the same set and a start names one of them; or (b) a start may name any image by digest and the agent
   fetches it from the release store. Recommendation: (a) now: the images change rarely and the test code travels
   as inputs; (b) when a second team needs its own image.

## 8. Claims not yet shown

| Claim | Settled by |
|---|---|
| kbf reads a VM job's outputs from the job's read-write mount as it does a container action's | Step 4 |
| Firecracker's published 6.1 and 6.18 guest configs already set every option of the fragment in 2.7 | Step 2 |
| Firecracker's CI root image uses systemd | Step 2 (the image target uses its own base) |
| The VMM's own threads fit within the 1.1 CPU slack | The probe's CPU reading, then step 3 |
| Firecracker can bypass the host page cache for its disk files | Open question 1, only if needed |
