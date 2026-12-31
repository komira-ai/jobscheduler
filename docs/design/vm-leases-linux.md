# VM leases on the Linux hosts

Status: design. Steps 1, 2, 3a, 3b and 3c of section 5 (3b and 3c in section 9.7) are on `main`: they boot the one
fixed guest image whose files ship with the agent. This revision changes what a VM boots. A VM job names an OCI
image as a container job does, and the agent turns that image into the VM's root disk. What no image can give
(Firecracker, the jailer, `js-vmm`, the guest kernel and the guest agent) ships inside the js-agent package, and
nothing else: there is no separate VM package. Steps I1 to I10 of section 5 build that; every part of them is **Designed**. What this design reuses is
**Built**: the `vm` lease kind, the agent's VM runtime, the driver seam `js-vm-lease`, the Linux helper, the per-run
disks, the guest protocol `js-guest-wire`, and the container jobs' image pull (`js-oci`, the agent's `--image-allow`).
Section 9 is an addendum, built: how a VM job takes its action tree as a read-only provider mount and gives its
outputs back to its put mount.

A farm job is an ordinary user in a crun container. It has no root, no capability, no systemd and only loopback
(`docs/release.md`, "The black-box test of the released agent"). The black-box suites of `js-agent` (jobs mode) and
of hostkeeper need root, a full id range, a cgroup root of their own and, for hostkeeper's, a real systemd. This
design does not widen the container, and no job gets `/dev/kvm`. A client books a **VM**: the existing `vm` lease
kind, served on Macs and now on the Linux hosts too. The client names an OCI image by digest, from a registry the
host allows, exactly as for a container job. The agent, which runs as root, fetches the image, builds a read-only
root disk from its layers once per image digest, and starts one Firecracker microVM through Firecracker's jailer, as
one fixed unprivileged user, inside the lease's own cgroup. The guest boots the guest kernel the js-agent package installs, and the guest agent
starts as the guest's first process. It mounts the image's root under a per-run writable layer and runs the job's
command in it as root. The client gets back the exit status, stdout, stderr and the output files it named. The VM is
destroyed when the run ends.

Relation to other pages:

- [vm-backend.md](vm-backend.md) section 5.14 is the VM backend of the agent, and section 5.15 how a VM is booked.
  This page keeps every rule of those sections (a fresh VM per run, never reused; booked in full from clone to
  destroy; the restart sweep; a taint when a VM cannot be destroyed; the guest is untrusted). It adds a second
  driver behind the same trait. The Mac driver does not change (section 2.9).
- [job-rootfs.md](job-rootfs.md) is how a container job names its image and how the agent fetches it (its sections
  2.2, 2.5, 4.1 and 8). A VM job names its image by the same field and the same rules, and the agent fetches it by the
  same path (section 2.7). Only what the agent makes of the layers differs: a directory tree for crun, a disk for a VM.
- [capabilities.md](capabilities.md) names the host facts a VM host reports (`vms`, `virt`, `base_images`). This
  page says which keys the Linux agent reports and from what (section 1.5).
- komira-ai/jobscheduler#1413 (`blackbox-runner-without-root.md`, on its branch) solves the same problem with a
  nested runtime in a container. It stays open as the fallback until the first suite passes in a VM (section 5,
  step 6).
- [kbf-on-js-agent.md](kbf-on-js-agent.md) section 11 ("Firecracker (Linux, later)") asks for "the same digest-pinned
  OCI image" in a Firecracker microVM, with "a rootfs converted from the OCI image". This page is the design of that
  conversion for the agent's own VM lease.

Basis of each claim: **Measured** (on the farm's Linux nodes), **Read** (code on
`main`, file and line named), **Sourced** (an upstream document, URL named), **UNVERIFIED** (nobody has shown it
yet; the step that settles it is named). Section 8 lists the UNVERIFIED claims together. Measured claims about
booting VMs come from one probe run as root on one node (section 4); the others were read as an ordinary user. This
revision measured nothing on a live host.

## 1. End state

### 1.1 What a client books

A client books a VM with the fields of a container job, plus the two fields `JobSpec.runtime` and `JobSpec.vm`
(`crates/js-proto/proto/jobscheduler/v1/job.proto`, `Runtime` and `VmSpec`). `Constraints.exec` stays `container` or
`sandbox-exec`: it is the host's mode, not the job's runtime. The job service starts a job with `runtime = vm` as
`kind: vm` (`crates/js-lease-server/src/job_start.rs`, `start_of`) and every other job in the agent's own runtime.

| What the client sets | Field | Rule |
|---|---|---|
| The VM, not a container | `JobSpec.runtime = vm` (optional; `container` when absent) | The server sends `kind: vm` only to a host that reports `vm.slots` (`crates/js-agent-wire/src/kind.rs:15`). |
| The image | `JobSpec.image` (field 2, the container job's field): `NAME[:TAG]@sha256:<64 hex>` | The same grammar and the same submit check as for a container job (`ImageDigestRef`, `crates/js-lease-server/src/job_api/validate.rs`, `field: spec.image`): a digest is required, a tag alone is refused. The agent holds it to its `--image-allow` entries, as a container job's image, and refuses one outside them `image-not-allowed` ([job-rootfs.md](job-rootfs.md) section 8). For a VM start it does so at admission, before any fetch, with the check a container job's image layer gets (`check_layer`, `crates/js-agent/src/crun/rootfs.rs`); a container job's own image is refused at its pull. The server places the job only on a host that reports `vm-image-root=true` (1.5). |
| The command and environment | `command`, `args`, `env` (existing) | As for a container job: the image's `ENTRYPOINT`, `CMD` and `ENV` apply, and the job's arguments follow the entrypoint and replace `CMD` (`crates/js-agent/src/image/mod.rs`, `ImageConfig::apply`). The image's `WORKDIR` and `USER` are not used: the command runs as root in `/work` (2.4). |
| CPUs | `Needs.cpu_millis` (existing) | Rounded up to whole CPUs, the guest's vCPU count (`crates/js-agent/src/vm/runtime.rs`, `size_of`). |
| Memory | `Needs.memory_bytes` (existing) | The whole booking: guest RAM plus the VMM's overhead (section 3.1). |
| Lifetime | `JobSpec.wall_limit_seconds` (existing) | The run is stopped at it, counted on the agent's clock (`crates/js-agent-wire/src/per_job.rs`, `wall_ms`). |
| Output files | `JobSpec.vm.outputs`: guest paths, at most 64 (existing) | Copied out of the guest after it stops into the job's put mount (sections 2.5 and 9). |
| Inputs | the job's existing `mounts`: the action tree as a read-only provider mount, and one read-write put mount (section 9) | As built in steps 3b and 3c (section 9). |

What a VM job still may not name: `spec.layers` (the image is the whole root; layers on a VM are later work), run
files, a GPU, an accelerator, the whole host, `isolation = host` (section 9.1). A VM has no network device, as on the
Mac today (`crates/js-agent/src/lifecycle/machine/vm.rs`, `admit_vm`).

**`spec.vm.image` goes away.** Today a VM job must name the one guest image a host's package installed, in
`VmSpec.image` (field 1, `<name>@sha256:<hex>`, the SHA-256 of that image's own manifest, not an OCI digest). In the
end state a VM job names `spec.image` instead. The field stays in `job.proto` with its number (B8: never renumbered
or reused) and is marked deprecated. The server takes exactly one of the two on a VM job: both refused naming
`spec.vm.image`, neither refused naming `spec.image`. A job that names `spec.vm.image` is placed only where a host
still reports that guest image, as today, until step I10 (section 5) retires the fixed guest image. **Built:** such a
job is refused `no-capable-host` at submit when no host that is not leaving reports a VM slot and an image of its
digest (`can_ever_serve`, `crates/js-sched/src/admission_ever.rs`), and the refusal's detail names the digest; a job
already queued when the last such host goes away waits until its pool's `max_queue_wait` ends it `no-capacity`.
After I10 the server refuses such a job at submit, naming `spec.vm.image` (section 6).

### 1.2 What the client gets back

The result is the result every job already gets (`JobResult`, `job.proto`), with no new field:

- **Exit status.** The guest command's exit code. A signal is `128 + signal`, a kill at the agent's stop is 137, the
  wall limit is 124 (`crates/js-agent/src/vm/runtime.rs`). Outcomes are those of
  [vm-backend.md](vm-backend.md) ("Lifecycle of one VM run"): `succeeded`, `failed`, `killed`, `timed_out`,
  `out_of_memory` (the guest's own), and `failed_to_start` with `vm-unavailable`, `vm-clone-failed`,
  `vm-boot-timeout` or `vm-guest-protocol`.
- **Image failures**, as for a container job ([job-rootfs.md](job-rootfs.md) section 8, row "An image or image layer
  outside `--image-allow`" and LR15): `image-not-allowed` at admission, and a failed pull as a container job's failed
  pull. A root disk that cannot be built from the image (2.7) is `failed_to_start`, `vm-clone-failed`, naming the
  image and the layer, the entry or the tool that failed. A root disk that does not fit the host's image budget even
  after the budget let go of every root no run holds is `no-capacity`, as a container image that does not fit.
- **stdout and stderr.** The last 8 KiB of each, as for every job (`MAX_LOG_STREAM_LEN`,
  `crates/js-agent-wire/src/limits.rs`). Live logs of a VM stay later work (komira-ai/jobscheduler#1186).
- **Output files.** The declared outputs, copied into the job's read-write mount (section 9).

### 1.3 What the image must and must not contain

The image is the job's whole root file system, as a container job's image is its container's root. The guest
brings the kernel and the first process; the image brings everything the command needs.

| The image | Rule |
|---|---|
| Platform | One `linux/amd64` image manifest: `spec.image` pins that manifest's digest, not an index's, and a digest that names an index fails as it does for a container job (`crates/js-agent/src/image/mod.rs`, "one image and not an index, for this machine's platform"). |
| A kernel, an initrd, modules | Not needed and not used. The guest boots the packaged guest kernel, which has every option a job needs built in and loads no modules (2.10). A `/boot` or `/lib/modules` in the image is ordinary files. |
| An init, systemd | Not needed. The guest agent is the guest's first process (2.4). The command runs as the first process of a PID namespace of its own, so an image that ships systemd may run it as the command, and gets it as PID 1 there (2.4). |
| A shell, `mount`, `mkfs`, util-linux | Not needed. The guest agent makes its mounts with system calls, and the host formats every disk. |
| The command | Must be in the image, with its libraries: argv[0] is found on the `PATH` of the job's environment, as for a container job. |
| `/work`, `/proc`, `/sys`, `/dev`, `/sys/fs/cgroup`, `/tmp` | Made by the guest agent in the run's root if the image lacks them (2.4); the image need not have them. |
| Device nodes, FIFOs | Skipped when the disk is built, as the container unpack skips them (`crates/js-contain/src/unpack.rs`); the guest agent mounts a `devtmpfs` at `/dev`. |
| setuid and setgid bits | Kept. The container unpack drops them because its files are on the host; a VM's root is a disk only the guest kernel reads, and the command already runs as root in a guest that is destroyed after one run. |
| Owners | Kept as the layer's headers give them, any id: the disk is built from the headers, not from files on the host (2.7). |
| Size | The root disk is about the image's unpacked size. It must fit the host's image budget (2.7); one that does not is `no-capacity`. |
| Network | None at run time. An image that needs a network to start its command fails as the command fails. |

### 1.4 What a black-box Buck2 target writes, and how today's users move

The fixed guest image is `//images/vm-guest:blackbox` (`images/vm-guest/BUCK`, Read): a Buck2 directory of
`vmlinux`, `rootfs.ext4` and `manifest.json`, named `blackbox@sha256:<digest of manifest.json>`. Its users today:

- **The package that installs the VM files** puts it in `<store>/base/` (`packaging/js-agent-vm/BUCK`, attribute
  `image`: js-agent's own amd64 package, 1.7).
- **The planned black-box rule.** buildrules' `blackbox_test` was to gain `vm_image = "//images/vm-guest:blackbox"` and
  turn it into the platform properties `kbf-lease=vm` and `vm.image=<name>@sha256:<hex>`, and kbf was to accept
  `kbf-lease=vm` and send `runtime = vm` with `vm.image` (step 3d). Neither is built: no target of this repository
  names `vm_image` or `kbf-lease=vm` (Read: grep of every `BUCK` and `.bzl` file), and buildrules' rule
  (`rules/blackbox/defs.bzl:169` in buildrules) and kbf (`LEASE_KINDS = ["action", "whole_machine"]`,
  `crates/kbf-front/src/execution.rs:109-112` in kbf) have no VM part. So no shipped client sends `vm.image`.

In the end state:

```text
blackbox_test(
    name = "agent_jobs_mode",
    vm = True,                                     # book a VM, not a container
    image = "//images/blackbox-env:image",         # an OCI image target, pushed by digest (step I9)
    cpus = 4,
    memory_gib = 8,
    driver = ":agent_jobs_mode_driver",
)
```

- The rule turns `vm = True` into `kbf-lease=vm`, and names its image with the platform property kbf already reads
  for a container action's image (that property is kbf's, and kbf's repository was not read for this page). It never
  sends `vm.image`, and the planned `vm_image` attribute is not added: it was never built. `cpus`
  and `memory_gib` become `kbf-book-cpus` and `kbf-book-mem-gib`, the reserved keys a request uses to book capacity
  (`RESERVED_KEYS`, `crates/js-caps/src/matching.rs`).
- kbf accepts `kbf-lease=vm` and sends a job with `runtime = vm` and `spec.image` set from the action's image, the
  field it sends for a container action.
- `//images/vm-guest:blackbox` is replaced by an OCI image target, the black-box environment (step I9): the same
  pinned Ubuntu 24.04 base, systemd and crun the guest image holds today, built as an OCI image instead of an ext4
  file, and with no kernel, no `kbf-guest` and no `js-vm-overlay-init`. The release pushes it by digest to a
  registry the farm's container jobs already pull from (section 6), before its `blackbox` stage runs; a pull request never pushes
  (B9).
- The test's own code (the suite binary, the packages under test) still reaches the guest as the action's inputs, not
  in the image (section 9): the image is the environment, which changes rarely, and the inputs are the code of the
  commit under test.

### 1.5 Which hosts offer VMs

A Linux agent offers VMs only when its operator turns the backend on (the flags `--vm-store` and `--vm-driver`, the
absolute path of `js-vmm`; both off by default) and its start check passes. The check runs once at agent start,
reads only, and checks that:

- `/dev/kvm` opens and answers `KVM_GET_API_VERSION` with 12;
- cgroup v2 is mounted and the agent's lease parent delegates `memory`, `cpu` and `pids`;
- the driver `--vm-driver` names is a file;
- the Firecracker and jailer binaries exist and match their SHA-256: from step I7 those the package's manifest
  `/usr/lib/js-agent/vm/manifest.json` names (1.7); before it, those of the store's `bin/manifest.json`, as today;
- the fixed VM user exists (section 2.2);
- the cgroup root holds no cgroup named `firecracker`, the one the jailer would move Firecracker into (2.3);
- **changed:** today's check that `<store>/base/` holds the fixed guest image no longer fails the backend. It decides
  only whether the hello reports `vm.image` (below), so a store without `base/` (after step I10) still serves VMs.

Two new items gate only the image root, never the backend:

- the package's guest is there and the driver is the package's: `/usr/lib/js-agent/vm/manifest.json` names `vmlinux`
  and `initrd`, both files match their SHA-256, and `--vm-driver` names the package's `/usr/bin/js-vmm`. One package
  ships the guest and the `js-vmm` that knows `boot`'s `root` (1.7), so a host that passes has a helper that boots
  an image's root. The agent then copies the two guest files into the store (2.7);
- the agent has an image budget (`--image-budget-gib`, 2.7), since VM roots are bounded only by it.

When the check passes, the hello reports what it reports today (`report` in `crates/js-agent/src/vm/mod.rs`, and
`crates/js-agent/src/platform/linux/vm.rs`): `vm.slots` (section 1.6), `vm.max_cpus`, `vm.max_mem_gib`, `vm-mounts`
and, while `<store>/base/` holds the fixed guest image, `vm.image`. When the two new items pass too, it also reports
**`vm-image-root=true`** (new, a detected key the operator cannot set, as `layered-rootfs`). A failure of either new
item withholds `vm-image-root` alone and is logged, so a new agent without a budget, or with a `--vm-driver` of its own, serves
the fixed guest image as today. When a check of the first list fails, the agent reports no `vm.*` key and no
`vm-image-root` and logs which check failed; it serves containers as before. The placer reports the driver `vm` for a host with `vm.slots`
at least 1, and fills the host's `vms` from `vm.slots` (`crates/js-sched-placer/src/map.rs`, `host`).

As for a container job, no host advertises which images it holds or which registries it allows
([job-rootfs.md](job-rootfs.md) section 2.6): the image's place in the host's cache is not a placement input, and an
image outside a host's `--image-allow` is refused there `image-not-allowed`.

### 1.6 How many VMs a host runs

On the Mac the count is fixed at two (`VM_SLOTS`, `crates/js-agent/src/vm/mod.rs:37`), what macOS lets one host
run. A Linux host has no such limit; its limit is what it can book. On Linux `vm.slots` is the host's schedulable
whole CPUs (each VM books at least one whole CPU, `size_of`), so the `vms` dimension never binds before CPU
and memory do. The scheduler already books a VM in full (`crates/js-sched/src/admission.rs:362,386`) and places it
only where its full request fits (`crates/js-sched/src/scheduler/worker.rs:196-203`), so the number of VMs on a host
follows from the booked capacity. The agent's own gate (`VmSlots`) takes the same count from the platform instead of
the constant, and its own accounting still refuses a start that does not fit with `no-capacity`.

### 1.7 What ships where: one package, js-agent's

A Linux host's agent has one package, VMs included. hostkeeper installs a package only when it has a unit to run or a
hook command, and refuses one with neither, by design; a package of VM files alone (the VM payload package the release
built before, `packaging/js-vm-payload/`) therefore could not be installed by it. Today's VM files (`js-vmm`,
Firecracker, the jailer and the fixed guest image) move into js-agent's own package, root disk included; that move is
the starting point of this design, not part of it. That move also retires `js-vm-payload` as a package: the release
stops building and publishing it, hostkeeper's desired state and the apt suites drop it, and `packaging/js-vm-payload/`
goes, with the docs and site pages that name it. Whatever of that is still on `main` when step I10 lands, I10 removes
(the workflows `artifacts.yml`, `farm.yml`, `release.yml` and `hostkeeper-desired.yml`, `crates/xtask`,
`docs/release.md`, `docs/farm.md`, `docs/design/jobscheduler-design.md`, `docs/install.md` and its test),
so the end state has no `js-vm-payload` at all. This design assumes the files keep the paths the payload package gave them
(`/usr/bin/js-vmm`, `/var/lib/js-vm/bin/`, `/var/lib/js-vm/base/`); if the move chose others, steps I5 and I10 start
from those.

In the end state js-agent's amd64 package holds, for VMs, only what no OCI image can give:

| Path | What |
|---|---|
| `/usr/bin/js-vmm` | The driver: the helper the agent starts once per VM, and the root disk builder (2.7). The path the hosts' `--vm-driver` names today. |
| `/usr/lib/js-agent/vm/firecracker`, `jailer` | Firecracker v1.18.0 and its jailer for x86_64, from the pinned release archive (`packaging/js-agent-vm/BUCK`), unchanged. |
| `/usr/lib/js-agent/vm/vmlinux` | The guest kernel (2.10). |
| `/usr/lib/js-agent/vm/initrd` | The guest agent: an uncompressed `newc` cpio archive holding `kbf-guest` as `/init`, and nothing else (2.10). |
| `/usr/lib/js-agent/vm/manifest.json` | `js-vmm` and the four files above by SHA-256 and size, which the agent's start check reads (1.5). |
| `/usr/share/js-agent/licenses/firecracker/LICENSE`, `NOTICE`, `THIRD-PARTY` | Firecracker's licence files. |

- **No root disk.** The fixed guest image's `rootfs.ext4` is nearly all of the VM files' size: the retired `js-vm-payload`
  `.deb` is about 93 MiB beside a js-agent `.deb` of about 7 MiB (the sizes of the release's `.deb` files; not
  measured for this page), and a js-agent package that carries the root disk is about that big. It leaves the package in step I10, with the rest of `base/`.
- **Only the amd64 package.** Firecracker's pinned archive is x86_64. The arm64 package carries no VM file, and an
  arm64 agent given the VM flags fails the start check's driver item and serves containers only.
- **The store keeps only runtime state.** `/var/lib/js-vm` holds `runs/` and `jail/` (made by the helper per VM, as
  today), `roots/` (the image disks, 2.7) and `guest/<sha256>/` (the agent's copy of the packaged kernel and initrd
  on the store's file system, 2.7). After step I10 no package installs a file in it; the directory itself comes from
  one line of js-agent's tmpfiles file (`d /var/lib/js-vm 0755 root root -`), so `jsvm` can traverse it.
- **The dependency.** The amd64 package depends on `e2fsprogs`: the helper makes the per-run disks with `mkfs.ext4`,
  and the root disk builder uses `mkfs.ext4`, `debugfs`, `resize2fs` and `e2fsck`, all four from that package. It is
  `Priority: required` on Ubuntu, so hostkeeper's install finds nothing else to install.
- **How the package is built.** `cargo xtask release deb` builds the js-agent packages on GitHub's hosted runners
  (`packaging/js-agent/deb/README.md`, `crates/xtask/src/release/deb.rs`), but the guest kernel and `js-vmm` are built
  on the build farm. So a new farm job of artifacts.yml, `vm-files` (a call of farm.yml), builds
  one Buck2 target that gathers them (`//packaging/js-agent-vm:files`: `js-vmm` from the release build, the pinned
  Firecracker archive's two binaries, `:guest`'s `vmlinux` and `initrd`, and the manifest), and a job `deb-amd64`
  makes the amd64 package: it needs `build` (for the x86_64 `js-agent` binary) and `vm-files`, and runs
  `cargo xtask release deb` with an option naming the directory. A matrix leg cannot wait for a job of its own, so
  `build`'s matrix will make the arm64 package only (its amd64 leg loses `deb` and `deb_arch`), and `sums` will need
  `deb-amd64`. `deb.rs`, which has one `Depends` and one file list for both architectures today, will make them per
  architecture. If the move of today's files already built the package this way, steps I5 and I10 only
  change the list of files.
- **The checks.** `postinst` checks nothing new: the agent's start check reads every VM file against the package's
  manifest (1.5).

## 2. How it works

### 2.1 One run, end to end

1. The scheduler places a `vm` lease on a host that reports `vm.slots` and `vm-image-root`.
2. The job service sends a start with `kind: vm`, the image in the start's `image` field, and the new optional field
   `vm_image_root = true` (2.7). A start without the field is a fixed-guest-image start, as today.
3. The agent admits it (`admit_vm`): it checks the image against `--image-allow` (`image-not-allowed`, no I/O, new
   for a VM start), takes a slot, and moves the start to `Stage::Preparing`.
4. **Preparing.** A VM start with mounts already waits there for its providers and host paths
   (`crates/js-agent/src/lifecycle/machine/prepare.rs`, section 9); today a VM start asks no image there. New: the
   agent's VM runtime makes sure the image's root disk is in the store, building it if it is not (2.7), and holds it
   for the run, so every VM start that names `spec.image` waits in this stage, with or without mounts.
5. The agent creates the lease's cgroup with the Vm policy (2.3) and hands the run to its VM runtime thread
   (`crates/js-agent/src/vm/runtime.rs`).
6. The runtime calls the driver: `clone_base`, `boot` (now naming the root disk), `wait_ready`, `run_command`,
   `collect`, then always `stop` and `destroy` (`crates/js-vm-lease/src/lib.rs`).
7. The result goes to the server; the slot and the root's hold are freed after destroy and the post-run checks.

What is new: the image's root in the preparing stage of a VM start, the root disk cache (2.7), the root disk named on `boot` (2.2),
and the guest agent as the guest's first process (2.4). The driver, the cgroup policy, the disks and the stop paths
are on `main` (steps 2 and 3b).

### 2.2 The Linux driver: a helper that starts Firecracker through the jailer

The agent reaches every driver through the `VmDriver` trait of `js-vm-lease` (nine methods: `clone_base`, `boot`,
`wait_ready`, `run_command`, `kill`, `collect`, `stop`, `destroy`, `leftovers`). On the Mac the agent uses
`HelperDriver`: it starts one `js-vmm lease --store <dir>` helper per VM and drives it over the JSON-lines protocol
of `js_vm_lease::protocol` (`crates/js-agent/src/vm/helper.rs`). Linux uses the same `HelperDriver` and the same
protocol. Only the helper's body differs (Built in step 2):

- `js-vmm lease` on Linux is its own `VmDriver` implementation (`crates/js-vmm/src/lease_linux.rs`); only a platform
  that is neither macOS nor Linux gets the stub that exits with "VM leases run on macOS only"
  (`crates/js-vmm/src/app.rs`). The Mac's `SystemDriver<S>` and its `System` seam
  (`crates/js-vmm/src/lease_system.rs`, `crates/js-vmm/src/system.rs`) are built on `clonefile`, a machine
  identifier and virtiofs shares. The Linux driver keeps the same store layout (`<store>/base/`,
  `<store>/runs/<name>/`), reuses `DriverTiming`, and has its own seam for the processes (jailer, Firecracker) and
  the disk tools.
- `system_driver` in the agent (`crates/js-agent/src/vm/mod.rs`) returns the `HelperDriver` on macOS and Linux.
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
8). `vm.json` names the kernel, the initrd when the root is an image's (2.4), the root disk, the per-run disks (2.5), the machine (`vcpu_count`, `mem_size_mib`)
and the vsock device, and no network device and no balloon device. With `--no-api` there is no API socket: the VM
is fixed from its start. The kernel command line is the probe's: `console=ttyS0 reboot=k panic=1 pci=off quiet
loglevel=1`; for a fixed guest image it adds the root and the overlay init, and for an image's root it adds the
arguments of `kbf-guest init` (2.4). `reboot=k` makes Firecracker exit when the guest reboots or powers off, which is how a run ends (2.8).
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

`js-contain` creates a lease's cgroup with one of its policies (`crates/js-contain/src/cgroup.rs`): `BuildHost` (a
`memory.max` of 1.5 times the booking plus 512 MiB), `TrackedMemory` (no memory limit, the agent's policy for a job,
B14) and, for a VM lease, `Vm` (Built in step 2):

- **Memory: no limit.** As `TrackedMemory`: no `memory.max`, no `memory.high`, no `swap.max` (B14). A VM cannot
  grow past its booking by construction (section 3.1), so no kernel limit is needed.
- **`memory.oom.group = 1`**, as every lease today (`cgroup.rs:305-306`): if the host's own out-of-memory killer ever kills in
  the lease, it kills every process in it, the VMM and its helper together, not one thread. The run then ends as a
  lost helper, not `out_of_memory`, and the rescue of 2.8 cleans up.
- **CPU:** `cpu.weight` from the booking, as every lease (`cpu_millis / 10`).
- **The VMM inside the lease, by start.** A lease cgroup is not a leaf: `create_with` writes `+cpu +memory +pids` to
  its own `cgroup.subtree_control` (`cgroup.rs:304`), and under cgroup v2 such a cgroup holds no processes. So the
  Vm policy also makes one child, `<lease>/vmm`, and the processes live there. The child's path travels on the
  `boot` call: `VmDriver::boot` takes an optional cgroup path, and the protocol's `Boot` request an optional `cgroup`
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
  has a `firecracker` cgroup (1.5). The lease's own files (`memory.current`, `cpu.stat`, `cgroup.kill`) cover the
  child, so everything below reads and acts on the lease cgroup.
- **Usage.** On Linux the VM runtime returns the lease cgroup and its usage, and the split runtime routes a VM run's
  `cgroup` and `usage` to it (`crates/js-agent/src/vm/split.rs`), so a VM's CPU and memory use are reported as a
  container's are.

The VM runtime makes its leases in the same actions cgroup as crun (`crates/js-agent/src/vm/lease.rs`), so the lease
cgroup sits where every lease's does, under the agent's slice.


### 2.4 The guest agent as the guest's first process

Today the guest is a systemd system. The kernel starts `js-vm-overlay-init` (`init=` on the kernel command line,
`crates/js-vmm/src/lease_linux_disks.rs:34`), which mounts the overlay root and execs systemd
(`crates/js-vm-image/src/overlay.rs`), and systemd starts `kbf-guest serve` as a unit
(`images/vm-guest/files/kbf-guest.service`). `kbf-guest` makes its mounts with the image's `mount`, formats the
outputs disk with the image's `mkfs.ext4`, and ends the run with `systemctl reboot`
(`crates/js-guest/src/guest_system.rs`, Read). None of that can be asked of an arbitrary image. In the end state the
guest agent is the first process of the guest, from the packaged initrd, and needs nothing from the image:

1. **Boot.** Firecracker loads the packaged `vmlinux` and `initrd` (`boot-source.initrd_path` in `vm.json`). The
   kernel unpacks the initrd into its initial memory file system and runs `/init`, which is `kbf-guest`. The kernel
   command line is today's without `root=` and `init=`: `console=ttyS0 reboot=k panic=1 pci=off quiet loglevel=1`,
   then `--` and the arguments of `kbf-guest init` (below), which the kernel passes to `/init`.
2. **The guest's own file systems.** `kbf-guest init` mounts `proc`, `sysfs`, `devtmpfs` and `cgroup2` in the
   initrd's root with `mount(2)`, as PID 1 does. It reads the token from the seed disk (as today: 64 hex characters,
   root only, never on the kernel command line).
3. **The disks.** The guest finds each disk by its place among the drives, as `kbf-guest serve` does today, never
   by its drive id: Firecracker does not give the guest a drive's `drive_id` as the virtio serial (the serial it
   sets is made of the backing file's device and inode numbers), so `/dev/disk/by-id/virtio-<id>` never names a
   drive. Firecracker attaches the drives in the order `vm.json` lists them, and with `pci=off` the kernel names them
   in that order, `/dev/vda` to `/dev/vdz`, then `/dev/vdaa` and on (`js_guest::mounts::device`). One list,
   `js_guest::mounts::DRIVES`, gives the five fixed drives and their order, and both sides read it: the helper's
   `vm_config` (`crates/js-vmm/src/lease_linux_disks.rs`) writes them first, from it, and the guest's places count
   from it. They are the root (`rootfs`, `/dev/vda`), the run's writable disk (`overlay`, `/dev/vdb`), the
   seed (`/dev/vdc`), the inputs disk (`/dev/vdd`) and the outputs disk (`/dev/vde`). Then comes one drive
   `inputs-<index>` per read-only mount, in the order the mount table in `mounts.json` lists the read-only mounts,
   which the helper writes from the same mounts: the disk of a read-only mount is at
   `MountTable::position(index)`, the five plus the read-only mounts the table lists before it. `kbf-guest init`
   mounts the inputs disk at `/inputs` read-only and the outputs disk at `/outputs` read-write. The host formatted
   the outputs disk (2.5), so the guest runs no `mkfs`. It reads `/inputs/mounts.json` (section 9.4).

   A drive added out of this order moves every drive after it one place on, and the guest then reads the wrong disk:
   a seed disk that does not hold the 64 hex characters of the token leaves the guest no token, so it never dials and
   the run fails at the ready timeout, and a read-only mount's disk is mounted at another mount's target. A sixth
   entry in `DRIVES` does not compile until `vm_config` lists it (it takes the five by destructuring the list), and
   the read-only mounts' places follow it, since `position` counts from `DRIVES.len()`. A new entry anywhere but at
   the end also moves the places that are written out as literals: `root=/dev/vda` and `--overlay /dev/vdb` on the
   kernel command line (`BOOT_ARGS`), and `/dev/vdc`, `/dev/vdd` and `/dev/vde` in
   `images/vm-guest/files/kbf-guest.service`. Tests tie these together: `js-guest`
   `mounts_tests::the_fixed_drives_are_the_first_five_devices` holds the list's order,
   `main_tests::the_units_command_line_parses_and_one_transport_is_required` and
   `main_tests::the_unit_waits_for_the_devices_of_the_disks_it_reads` hold the unit's devices to their places in
   `DRIVES`, and `js-vmm` `lease_linux_mount_tests::every_drive_is_at_the_place_the_guest_finds_it` places every
   drive of a written `vm.json` by the guest's rules and checks `root=` and `--overlay` against `device(0)` and
   `device(1)`.
4. **The run's root.** It mounts the root disk (`/dev/vda`, read-only, `ext4`) at `/run/lower`, the per-run writable
   disk (`/dev/vdb`, `ext4`) at `/run/upper-disk`, and an overlay of the two at `/run/root`:
   `lowerdir=/run/lower,upperdir=/run/upper-disk/upper,workdir=/run/upper-disk/work`. This is what
   `js-vm-overlay-init` does today, done with system calls. It makes `/work`, `/proc`, `/sys`, `/dev`, `/tmp` and
   `/sys/fs/cgroup` in `/run/root` if the image lacks them (on the writable layer).
   A step of 2 to 4 that fails does not end the guest: `kbf-guest init` still dials the host and refuses the `Run`
   with `BadRequest` naming the step, so the run fails `vm-guest-protocol` at once and not at the ready timeout. Only
   a token it cannot read or a dial that never answers ends the guest, by a panic.
5. **The channel.** It dials the host over vsock (CID 2, port 5002) and serves `js-guest-wire` version 1 as today:
   `Hello` with the token, one `Run`, `Kill`. The protocol does not change. The run's argv and environment are the
   ones the agent computed from the job and the image's config (1.1); `cwd` is relative to `/work`, as `--workdir`
   makes it today.
6. **The job's mounts**, when the `Run` arrives, as built in step 3b (section 9.4: the guest makes its binds when it
   gets `Run`), but beneath `/run/root`: each `READ_ONLY` mount's disk at its target, the put mount's directory
   `/outputs/m/<index>` bound at its target. Parents first; a mount that fails refuses the run (`BadRequest`), which
   the runtime reports as `vm-guest-protocol`.
7. **The command.** It starts the command in new mount, PID, cgroup, UTS and IPC namespaces. The initrd's root is the
   kernel's initial memory file system, which `pivot_root` cannot leave, so in the child, before the command runs, it
   enters the run's root as `switch_root` and runc without `pivot_root` do: bind `/run/root` on itself, `chdir` into
   it, move it onto `/` (`MS_MOVE`), and `chroot(".")`. It then mounts a fresh `proc`, `sysfs` read-only, a fresh
   `cgroup2` (in the new cgroup namespace, so it shows the namespace's root), and a fresh `tmpfs` on `/dev` holding
   only `null`, `zero`, `full`, `random`, `urandom`, `tty` and `fuse`, with `devpts` and `shm`: no block device, so
   the seed, inputs and outputs disks are not in the command's `/dev`. It enters `/work`, then execs argv[0] from the
   job's `PATH`. stdout and stderr go to files on `/outputs`, as today. The command runs as root, so it could still
   reach what it was not shown (a chroot does not hold root); the guest is untrusted on the host side all the same
   (3.3), and the token is a credential for the one connection the guest agent has already made, worth nothing to
   the command. The command is PID 1 of its namespace. Its own children that it does not reap are reaped when it
   ends, and when it ends the kernel kills every process left in its namespace, so the run's process group drain of
   today (`crates/js-guest/src/run.rs`, `kill_group`) becomes a kill of the namespace's first process. The cgroup
   namespace is rooted at a child cgroup `/job` with `memory`, `cpu` and `pids` enabled, so the command has a cgroup
   root of its own, as the black-box suites need. An image that ships systemd may name `/sbin/init` as its command
   and gets systemd as PID 1 of the namespace, as under `systemd-nspawn`; how a suite then runs its test and returns
   its exit status through systemd is the suite's choice (**UNVERIFIED** that systemd 255 runs so in our guest; step
   5, hostkeeper's suite, settles it).
8. **The end.** When the command has ended, `kbf-guest` writes the log tails and reports on the outputs, sends
   `Exited`, syncs, unmounts the job's mounts, the run's root and `/outputs`, and calls `reboot(2)`. With `reboot=k`
   Firecracker exits (section 4: the guest's own reboot ended Firecracker with exit 0). If `kbf-guest` itself fails
   as PID 1, the kernel panics, and `panic=1` reboots, which ends Firecracker too; the run ends as a lost guest
   (`vm-guest-protocol`), and the stop paths of 2.8 apply.

`kbf-guest init` is a new subcommand of the same binary, Linux only. `serve` stays as it is, so the fixed guest image
keeps working until step I10. `--root-guest`, the token, the vsock dial, the mount table and the `Run` checks are
shared. The guest runs one command per boot (`Refusal::AlreadyRan`), as today.

### 2.5 Inputs, outputs and logs without virtio-fs

As built in steps 2 and 3b (section 9.4): Firecracker has no virtio-fs, so every transfer is a block device the host
never mounts. The inputs disk (read-only, `mkfs.ext4 -d`) holds `mounts.json`, and each read-only mount gets its own
read-only inputs disk. The outputs disk is a sparse file of a fixed size. The guest agent writes the command's
`stdout` and `stderr` there, and the command writes its declared outputs there through a bind at the put mount's
target. The driver's `collect` waits for the guest's own reboot to end Firecracker, then reads the outputs disk with
the helper's userspace ext4 reader (`crate::ext4`), as the `jsvm` user.

One change: when `boot` names a root disk (2.7), the helper formats the outputs disk itself with `mkfs.ext4` in
`clone_base`, as it formats the per-run writable disk today (`crates/js-vmm/src/lease_linux.rs`, `clone_base`),
and `kbf-guest init` only mounts it. A start without a root disk keeps today's order, where the guest formats it.

### 2.6 The writable root per lease

Built (Read): `clone_base` makes a sparse 4 GiB `overlay.ext4` per run and formats it (`OVERLAY_BYTES`,
`crates/js-vmm/src/lease_linux_disks.rs:18`), and `vm.json` attaches the shared root read-only as the first drive
(`/dev/vda`) and the run's writable disk read-write as the second (`/dev/vdb`). Today `js-vm-overlay-init` mounts
the overlay of the two and pivots into it before systemd starts.

In the end state the disks are the same, but the read-only root is the image's root disk (2.7), and `kbf-guest init`
mounts the overlay (2.4, step 4). The run's writes go to its own disk, which `destroy` deletes with the run. The root
disk is shared, by hard link, by every VM of the host that runs the same image, and no VM can write it: Firecracker
attaches it read-only, and the file in the store is owned by root and not writable by the `jsvm` user.

The writable disk stays the fixed sparse 4 GiB of `main`: a job that writes more than that to its root gets `ENOSPC`
in the guest, its own result. Sizing it from the job's booked disk is later work; the outputs go to their own disk.

A full copy of the root per run was the other way, and stays rejected: the hosts' ext4 has no reflink (Measured), so
a copy is every byte of the image on every run, on file systems with little space left (one node's root file system
is 96% full, Measured).

### 2.7 From an OCI image to a root disk

**Where the layers come from.** The same path a container job's image takes: the agent's verified pull through
`js-oci` ([job-rootfs.md](job-rootfs.md) section 4.1; `crates/js-agent/src/image/`, `RegistryImages` and `JobFetch`).
The pin is checked as for a container job: the manifest's bytes must hash to the pinned digest, the config is read
under its size limit, and every layer file must hash to the digest its manifest gives, as it is received. The same
`--image-allow` entries, the same registry credentials (`--registry-credentials`), the same address policy (https
only, no private or metadata addresses unless allowed) and the same single flight per image apply. The fetch runs in
a process of its own as an unprivileged user, as it does for a container job (`JobFetch`), and hands the files it
fetched back to the agent. What differs is where they go: the verified layer files and the config, into a staging
directory of the VM store, and no unpacked tree.

**How the disk is built.** The store already has the code: `js-vm-image`'s root file system build
(`crates/js-vm-image/src/rootfs.rs`, Read), which makes today's `rootfs.ext4` with no root, no mount and no loop
device. It reads tar archives into a table of entries (each one's owner, mode, times and extended attributes from its
header) and staged bytes, runs `mkfs.ext4 -d` over the staged tree, gives each path its table entry with a `debugfs`
script, shrinks the result with `resize2fs -M` and checks it with `e2fsck -fn`. Step I3 moves that code from the
build into a library both use, and adds the one thing an OCI image needs and the Ubuntu base does not: the layers in
order, with OCI whiteouts (`.wh.<name>` deletes `<name>` as the lower layers left it, `.wh..wh..opq` empties its
directory of what the lower layers left), with the rules of the container unpack for paths (`..` refused, a link met
on the way followed as a chroot would, never written through, `crates/js-contain/src/unpack.rs`). Device nodes and
FIFOs are skipped (1.3).

**Who builds it.** A new subcommand `js-vmm root-disk` runs the build. The agent, as root, makes the staging
directory `<store>/roots/.stage-<hex>-<n>/` (mode 0700), puts the fetched layer files in it, and gives it to the
fetch's unprivileged user, not to `jsvm`: a builder that the image's bytes could subvert must not share a uid with the
running VMMs. The builder runs as that user, in the agent's slice, with no network, and parses the layers as tar
archives; the host's kernel never mounts the result. Names reach `debugfs` as script lines, so the builder refuses a
name that holds a newline, a NUL or another control byte (`vm-clone-failed`, naming the layer and the entry) and
quotes every other name. When the builder has exited, the agent opens `root.ext4` in the staging directory with
`O_NOFOLLOW`, checks it is a regular file, makes it owned by root and readable by every user and writable by no one
(`fchown`, `fchmod` on that descriptor), runs `e2fsck -fn` on it itself, and only then renames the staging directory
to `<store>/roots/<hex>/`. So a root that can be seen in its place is complete, root's, and checked, as a directory
of the container image store is complete once it exists (`crates/js-contain/src/oci/image.rs:59-70`). The staged
layers and bytes are removed when the build ends, whether or not it succeeded.

**Where it is kept.** `<store>/roots/<digest hex>/root.ext4`, keyed by the image's manifest digest (the pin), on the
store's file system so the helper can hard-link it into each jail as it links the base image today
(`lease_linux.rs:248-255`). Two starts of one image wait on one build (the agent's single flight per image digest).

**When a build fails.** The fetch and the build are part of the start's preparing stage and end with it: at the
server's start deadline, at a cancel, and at an agent stop, the agent kills the builder and removes its staging
directory. A build that fails (a bad layer, a name refused above, `ENOSPC` in the store) fails the start
`vm-clone-failed`, naming the image and the layer or step; a failed build is not remembered, and the next start of
the image builds again. An agent that restarts finds no builder of its own: the start sweep removes every `.stage-*`
directory of `roots/`.

**What holds a disk.** A run holds its root from the preparing stage until `destroy` has ended, under the lock the
container image store uses for a lease's pin (`crates/js-contain/src/oci/pin.rs`). The hold is taken under the
book's lock in the same step that enters a finished root in the book, or that finds it there, so no root is in the
book unheld between its build and its run. A held disk is never let go.

**How the cache is bounded: one LRU.** The VM roots join the container images' budget (`--image-budget-gib`,
`crates/js-agent/src/crun/budget.rs`, `Book`). It is one budget over the unpacked images of the crun runtime and the
VM roots together, with one order of use: an entry is used when a run takes it, when the run lets it go, and when a
pull or a build asks for it (a counter, not a clock, as today). The rules:

- **Let go at 90%, down to 80%.** When an admission brings the book's bytes to 90% of the budget or more, the agent
  lets go of entries no run holds, least recently used first, until the bytes are at most 80% of the budget, then
  admits. An admission happens twice for a root. Before the fetch the book books staging bytes: the sum of the layer
  sizes the manifest gives, three times over (the compressed layers, the staged bytes and the disk being written).
  After the build the root's measured bytes replace that booking. Each admission lets go by the marks.
- **Holds.** An entry a run holds is never let go (a container image pinned by a lease; a VM root held by a run).
- **No room.** A new entry that does not fit under the budget after every unheld entry has been let go fails the start
  `no-capacity`, removes what it brought, and nothing it caused to be let go comes back, as a container image that
  does not fit today. An image whose root is larger than the whole budget fails so on every host with that budget.
- **Measured, not guessed.** A root's bytes are the blocks its file takes, read after the build; a container image's
  are counted as today.
- **At agent start** the book loads the roots it finds, as it loads the images (`load`), and the start sweep removes
  every `.stage-*` directory of `roots/`.

The budget is required on a host that serves `vm-image-root` (1.5). The disk offered is reduced by the part of the
budget the stores do not hold, as today.

**This changes container jobs too.** Today the book lets go only what a new image needs, at admission. With the
marks, a host whose book reaches 90% lets go down to 80%, so it keeps fewer unheld images and pulls some of them
again sooner. That holds on every host with a budget, with or without VMs. The marks land as their own step (I6),
before any VM root joins the book, so the change to container hosts can be seen alone.

**Telling the start apart.** The start's `image` field already carries a VM start's image (today the
`<name>@sha256:<hex>` of the fixed guest image). A start with the new optional field `vm_image_root = true`
(`crates/js-agent-wire/src/per_job.rs`, absent when false, only on a start of kind `vm`, else `invalid-job` naming
`vm_image_root`) carries an OCI reference there, checked with the container grammar. The server sets it only for a
job that names `spec.image`, and sends such a start only to a host that reports `vm-image-root` (1.5), so an agent
that predates the field never gets one.

**The driver seam.** `VmDriver::boot` and the protocol's `Boot` request gain an optional `root`: the digest hex of a
root in `<store>/roots/`. With it the helper links `<store>/roots/<hex>/root.ext4` as the read-only root drive,
the store's copies `<store>/guest/<sha256>/vmlinux` and `initrd` as the boot source, formats the outputs disk (2.5), and writes the
kernel command line of 2.4. Without it the helper boots `<store>/base/` as today. The field is additive: a request
without it parses as before, and an older helper skips it (the B8 tests of section 5, step I4).

**The kernel and initrd on the store's file system.** The helper hard-links every file a jail needs, which needs
them on the store's file system (`lease_linux.rs:248-255`); the package's files are under `/usr/lib`, which may be
another. So at start, when the image-root items of the check pass, the agent copies `vmlinux` and `initrd` into
`<store>/guest/<sha256 of the package manifest>/` if that directory is not there (a staging directory, checked against
the manifest, renamed in last), and removes the other `guest/` directories no run holds. Firecracker itself needs no
copy: the jailer copies the binary it is given into each jail (2.2). Today the helper takes both the jailer and its
`--exec-file` from `<store>/bin/` (`Layout::bin`, `crates/js-vmm/src/lease_linux_disks.rs`). From step I4,
`js-vmm lease` takes the directory of `firecracker` and `jailer` as a flag (`--bin-dir`, default `<store>/bin`, so a
helper started without it is today's), and from step I7 the agent starts it with
`--bin-dir /usr/lib/js-agent/vm`, whose two binaries its start check hashed.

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
- **Updates.** The package update hook hands a Linux host with the VM backend on over like any
  other, its container runs left to the new agent (`crates/js-agent/src/update_hook/step/vm_runs.rs`).
  No agent adopts a VM run, so the hook asks the agent it stops to stop its VM runs at the hand-over
  (the line `vm-runs: stop` of the handover file): each ends `killed` with the detail `host-stop`,
  the server runs it again, and the container runs are not touched. An agent that does this lists
  `vm-stop` on its `stops:` line. When the previous agent does not list it, the hook hands over if
  no VM run runs, which it reads from the lease cgroups `vm-<run id>` (2.3) of the agent's unit, and
  drains the host (`Drain::VmRun`) if one does or it cannot tell. On macOS a host with the VM
  backend on is still drained (`Drain::VmBackend`).
  A config change (the config hook) hands over in place and does not ask for the stop. The agent's
  hand-over never leaves a VM run: the worker parks only once no VM run runs
  (`Lifecycle::quiet_for_handover`, `Runtime::adopted_by_next`). When it is not asked to stop them,
  the hand-over waits past `--drain-wait` for each to end, so the VM job ends with its own result.
  The config hook hands a VM host over in place only to an agent whose `stops:` line lists
  `vm-handover`, and defers its `cutover` while the agent waits.

- **The root's hold.** The agent lets go of the run's hold on its root (2.7) after `destroy` has ended, and not
  before: until then the jail may still hold a link to the root disk. A run whose destroy failed keeps its hold, as
  it keeps its slot. The restart sweep lets go of no hold, because a restarted agent holds none: it destroys every
  run it finds first, then loads the book.

### 2.9 The Mac path

Nothing on the Mac changes. The trait, the helper protocol, the guest wire (version 1) and the agent's runtime are
shared; the Mac keeps its two slots, its virtualization framework helper, its shares and its non-root guest. A Mac
reports no `vm-image-root`, so the server sends it no VM job that names `spec.image`. Every change above is either a
Linux body behind a `cfg`, or an additive field the Mac does not use.

### 2.10 The guest kernel and the guest agent as a Buck2 target

`images/vm-guest/` keeps its kernel: the pinned Linux 6.18.62, configured from Firecracker's published guest config
plus `fragment.config`, which the image test checks is set in the built `.config` (`images/vm-guest/BUCK`,
`:vmlinux`, Read). The test also checks that the built `.config` has what js-agent's egress ruleset uses
(`images/vm-guest/README.md`). The fragment gains what an initrd boot and a guest agent as PID 1 need: `CONFIG_BLK_DEV_INITRD`,
`CONFIG_DEVTMPFS`, `CONFIG_PID_NS`, `CONFIG_CGROUP_NS`, `CONFIG_UTS_NS` and `CONFIG_IPC_NS`. Whether Firecracker's
published config already sets each of them is **UNVERIFIED**; step I1's test reads the built config either way. The
kernel loads no modules: every option a job needs is built in, as today.

A new target `:initrd` makes the uncompressed `newc` cpio archive that holds `kbf-guest` as `/init`, mode 0755,
owned by root, and nothing else. `kbf-guest` there is a static executable, since the initrd holds no C library
(**UNVERIFIED** that the repository's Rust toolchain builds the crate static; step I1 settles it, and if it cannot,
the archive also holds the dynamic loader and the libraries `ldd` names, from the same pinned Ubuntu base). A new
target `:guest` is the directory of `vmlinux` and `initrd` that the js-agent package's VM files take (1.7).

`:rootfs`, `:blackbox` and the binary `js-vm-overlay-init` stay until step I10, which removes them with `base/`.

### 2.11 How others turn an OCI image into a microVM's root, and why this page picks a file per image

| | What is cached, keyed by | What each VM gets | What the host needs | Source |
|---|---|---|---|---|
| firecracker-containerd, devmapper snapshotter | Each layer as a thin snapshot of the one below it, in containerd's snapshot store | A thin device (copy-on-write) on top of the image, attached as a drive beside a shared VM root image that holds the in-guest agent and runc; the VM's own root is overlaid with `init=/sbin/overlay-init` | A device-mapper thin pool (the guide makes it from two sparse files with `losetup` and `dmsetup`, and warns that loopback is "slow and not intended for use in production"), containerd, root | https://github.com/firecracker-microvm/firecracker-containerd/blob/main/docs/getting-started.md |
| Fly.io Machines | The image, in containerd configured on an LVM2 thin pool | A block device synthesised from the image's snapshot (LVM2 copy-on-write) for each VM; a Rust `init` mounts what Linux needs and starts the entrypoint from a config file injected into the VM | An LVM2 thin pool, containerd, root | https://fly.io/blog/docker-without-docker/ |
| Kata Containers | A guest image with the kata-agent, shared read-only by every VM; the container image apart from it | The container root shared from a host overlay over virtio-fs (one `virtiofsd` per VM), or, with the devmapper snapshotter, the container's block device used directly. Firecracker has no virtio-fs, so with Firecracker only the block device fits (inferred, not from this source) | virtiofsd, or a device-mapper thin pool, containerd, root | https://kata-containers.github.io/kata-containers/design/architecture/storage |
| This page | The image's root as one read-only ext4 file per image digest, in the VM store, under the one image budget | A hard link of that file as a read-only drive, and a sparse writable disk of its own; the guest agent mounts the overlay of the two | `e2fsprogs` (a dependency of the package that holds the VM files) and the store directory; no thin pool, no daemon, no mount on the host | Read: `crates/js-vm-image/src/rootfs.rs`, `crates/js-vmm/src/lease_linux.rs` |

All three share one idea with this page: the image is unpacked or converted once per host and shared, a VM gets a
writable layer of its own, and a small agent in the guest, not the image, is the first process (Fly's init, the
kata-agent, firecracker-containerd's agent). They differ in where the sharing happens. The others share blocks with a
device-mapper thin pool. This page shares one file and puts the copy-on-write in the guest, with an overlay over two
disks.

Why the file, for our hosts:

- **No new host setup.** A thin pool is a block device or two loop files that someone sizes, creates at boot, watches
  for its metadata filling, and repairs. Our hosts have none today, and the agent's package installs into a directory. A file
  per image needs the store directory the hosts already have, and `mkfs.ext4` and `debugfs`, which the VM files' package
  already depends on.
- **No daemon.** containerd and its snapshotter would be a second image store beside the agent's own pull
  (`js-oci`), with its own registry policy. This page keeps one pull, one allow-list and one budget for both kinds of
  job.
- **The host never mounts what the image holds.** containerd applies a layer to a devmapper snapshot by mounting the
  snapshot's file system on the host (**UNVERIFIED** from a source for firecracker-containerd; it is how containerd's
  snapshotters apply a layer). Here the layers are read by an unprivileged process as tar archives, and the disk is written by
  `mkfs.ext4 -d` and `debugfs` in user space; only the guest kernel ever mounts it.
- **The per-run layer is built.** The overlay of a read-only root and a sparse writable disk is on `main` (2.6); only
  who mounts it changes.
- **What it costs.** One full copy of the image's root per image digest and host, not per VM, plus the time to build
  it on the first start of an image on a host. Two images that share a layer do not share it on disk, as two container
  images do not today ([job-rootfs.md](job-rootfs.md) section 1). Block-level sharing between images is what a thin
  pool would add; it can come later behind the same `root` field of `boot`, if the build time or the disk it takes
  proves too high (section 8 names the measurement).

Not chosen either: **one read-only disk per layer**, with the overlay of all of them in the guest, which would share
layers between images with no thin pool. An image's layer count is unbounded, while a guest's block devices are few
(3.3), and the root would then be many disks per VM; **virtio-fs** (Firecracker has none); **guest pull** (Kata's confidential containers pull in the
guest; our VM has no network, by design); **EROFS or squashfs** for the read-only root. EROFS would make a smaller
disk and needs no `debugfs` pass, but it would add a second file system to the guest kernel and a second userspace
tool to the package, where ext4 is already in both, with a tested builder. It stays the first change to try if the
build's time or size is the problem.

### 2.12 The fixed guest image until the new path ships

Until step I10, every part of the fixed guest image keeps working as built: the package installs `<store>/base/`, the
agent reports it in `vm.image` and checks a start's `vm.image` against it (`crates/js-agent/src/vm/image.rs`,
`runtime.rs`, `check_image`), the helper boots it when `boot` names no root, and the guest runs `kbf-guest serve`
under systemd. An agent before step I7 never reports `vm-image-root` and never gets a start that names
`spec.image`. Nothing in steps I1 to I9 changes how a host serves the fixed guest image (step I6 changes only when the
container images' budget lets go, 2.7). Step I10 removes the fixed image
once a release has shipped the new path and the first suite passes on it (section 5).

### 2.13 How the package changes with no missing file

The files move inside one package, so no host ever has two packages to order. What is left is the order within a
package upgrade: dpkg replaces the files before hostkeeper's update hook hands the running agent over, so for a moment
the old agent runs beside the new files. So each release adds only what its own agent reads, and removes only what the
agent of the release before it no longer reads:

1. **Step I5's release adds** `/usr/lib/js-agent/vm/` (Firecracker, the jailer, the kernel, the initrd, the manifest)
   beside today's `<store>/bin/` and `<store>/base/`, and removes nothing. Its agent still reads `<store>/bin/`.
2. **Step I7's release** has the agent read Firecracker and the jailer from `/usr/lib/js-agent/vm/` (`--bin-dir`,
   2.7) and the kernel and initrd for an image's root; it still reads `<store>/base/` for the fixed guest image.
   The package is unchanged.
3. **Step I10's release removes** `<store>/bin/` and `<store>/base/` from the package, root disk included. Its own
   agent reads neither; the agent of I7 to I9 that runs until the hand-over reads `<store>/bin/` for nothing and
   `<store>/base/` only for a fixed-image start, which no server sends once it refuses `spec.vm.image` (section 6) and every
   host reports `vm-image-root`. A fixed-image start that still reaches an old agent in that moment fails
   `vm-clone-failed`, naming the missing file, as any failed clone; whether the job service places it again or the
   client resubmits is the existing rule for that failure, not changed here. dpkg deletes only the package's own files, so `runs/`, `jail/`, `roots/` and `guest/`
   stay.

The hosts' flags never change: `--vm-driver /usr/bin/js-vmm` and `--vm-store /var/lib/js-vm` name the same paths
before and after. Nothing is left to remove from hostkeeper's desired state for VMs: there is no VM service.

## 3. Memory, CPU and security

### 3.1 Memory is bounded by construction

A VM's guest RAM is fixed in the VMM configuration at boot (`mem_size_mib`). The VM has no balloon device and no
memory hotplug, so the guest can never use more host memory than that. Firecracker states its own overhead as at
most 5 MiB per VM (https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md). The probe
(section 4) showed guest RAM charged to the VM's cgroup: 1977 to 1984 MiB after a 2048 MiB guest wrote 1800 MiB.
It also showed that memory the guest frees stays charged. So:

- The lease books guest RAM plus the VMM's overhead allowance, and the agent sizes the guest as the booking minus the
  allowance (`size_of`, `crates/js-agent/src/vm/runtime.rs`, Built in step 2), and refuses a booking below
  allowance plus a minimum guest.
- The lease books the full guest RAM, never an estimate of what the guest will use: what the guest touches once
  stays charged until the VM ends.
- The allowance is 64 MiB, a first value and not a measured overhead. Firecracker states at most 5 MiB per VM, and
  the probe's charged totals include the guest's own kernel and page cache, so they do not isolate the VMM's share.
  The probe's notes estimate the overhead at under about 64 MiB. The allowance is set once in the agent and
  revisited when a guest that touches all its RAM is measured (section 4, "Not yet measured").
- No `memory.max`, `memory.high` or `swap.max` on the lease (B14). The slice has none either: the
  package's `jobscheduler-slice.conf` sets only `MemoryMin=`. The host's swap is the margin, and placement protects the host.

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

The image is untrusted on the host side too. Its layers are verified against the pin as they arrive (2.7), read as
tar archives by an unprivileged process, and written into the root disk in user space; the host kernel never mounts
a root disk, and Firecracker attaches it read-only.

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
  fallback (2.2). Other hosts are not measured; the start check of 1.5 refuses a host that cannot run it, and
  komira-ai/jobscheduler#1413 stays open until the first suite passes in a VM.
- The jailer works on kernel 7.0 when Firecracker starts inside the cgroup the jailer is started in, with
  `--cgroup-version 2` and no cgroup values (2.3).
- A VM configured from a config file with `--no-api` boots and ends with the guest's own reboot (2.2, 2.8). The
  probe ran the jailer without `--new-pid-ns`, which this design adds (section 8).
- Memory is bounded by construction (3.1), and a lease books its full guest RAM because freed memory is not returned.
- The guest keeps a quiet serial console (2.4).
- The black-box environment image installs crun from its distribution (1.4). The probe copied the host's crun and
  libyajl in.

Not yet measured. These are the open measurements of this page:

- **A guest that touches all its RAM**, which gives the exact VMM overhead. The probe did not isolate it: its charged
  totals include the guest's kernel and page cache, and its notes estimate the overhead at under about 64 MiB. Until
  then the allowance of 3.1 stays 64 MiB as a first value (`VMM_ALLOWANCE_MIB`).
- **Many VMs at once on one host**, which also gives the CPU of the VMM threads (3.2).
- **The boot time of a restore from a snapshot.** Snapshots are later work.
- **The real guest agent as the guest's first process, and a root built from an OCI image.** The probe used a Python
  stand-in agent under systemd and a root copied by hand. Steps I1 to I4 build both, and the first suite (step 4)
  runs them.

## 5. Order of work

One pull request per step. Each step writes its tests first, against the fake driver of `js-vm-lease`
(`FakeDriver`, feature `fake`, `crates/js-vm-lease/src/fake.rs`, its tests `crates/js-vm-lease/tests/fake.rs`, and
`crates/js-agent/tests/agent/vm/`) or against the seams named below, and runs no VM in a pull request check (B9).

On `main` (the fixed guest image):

1. **The guest image target.** `images/vm-guest/`: the pinned kernel with the config fragment, the root image with
   systemd, `kbf-guest` and crun, and the manifest.
2. **The Linux driver and the agent** (komira-ai/jobscheduler#1429): the Linux `VmDriver` in `js-vmm`, the per-run
   disks, the `Vm` cgroup policy, the Linux guest agent, and the flags `--vm-store` and `--vm-driver` (off by default).
3. **The client side.** Step 3a (komira-ai/jobscheduler#1433): `JobSpec.runtime` and `JobSpec.vm`, the start's
   `kind: vm`, the placer's `vm` driver. Steps 3b and 3c (section 9.7): the job's mounts and outputs.

The OCI image as the root (this revision). Each step names the test that fails first, before its code exists:

| Step | What | The test that fails first |
|---|---|---|
| **I1. The guest kernel and the guest agent's initrd** | `images/vm-guest/`: the fragment's new options (2.10), the targets `:initrd` and `:guest`, a static `kbf-guest` | The image test (`js-vm-image check`) of `:guest`, built on the build farm as `//images/vm-guest:test` is today (`docs/farm.md`), not in a GitHub-hosted check: the fragment's options are set in the built `.config`; the manifest names exactly `vmlinux` and `initrd` by digest; the cpio holds exactly `/init`, mode 0755, owned by root, a static ELF executable. |
| **I2. `kbf-guest init`** | `crates/js-guest`: the init of 2.4 behind the `GuestSystem` seam, with the mounts made by system calls and the end by `reboot(2)`; `serve` unchanged | Against a recording `GuestSystem`: the guest's file systems, the disks and the overlay root are mounted in the order of 2.4 before the first dial; the job's mounts are made beneath `/run/root` when the `Run` arrives; the command's child moves `/run/root` onto `/` and enters it with `chroot`, never `pivot_root`, mounts a `/dev` with no block device and a fresh `cgroup2`, and runs with the `Run` request's argv, environment and `/work`; a failed unmount still ends in `reboot(2)`; a root mount that fails refuses the `Run` with `BadRequest` naming the step. |
| **I3. The root disk builder** | `crates/js-vm-image`: the root file system build as a library, with OCI layers and whiteouts (2.7); `js-vmm root-disk` | Against tar fixtures, each disk read back with the helper's userspace ext4 reader: a whiteout removes the lower layer's file and not the same layer's; an opaque whiteout empties its directory of the lower layers only; an entry with `..` and a link that leads out are refused; a device node and a FIFO are skipped; setuid bits and owners above 65,535 are kept; a hard link across a layer's entries is one inode; `e2fsck -fn` finds nothing to fix. |
| **I4. The driver seam and the helper** | `crates/js-vm-lease`: the optional `root` of `VmDriver::boot` and of the protocol's `Boot`; `crates/js-vmm`: `roots/`, the jail links, `initrd_path`, the kernel command line of 2.4, the outputs disk formatted on the host | A `Boot` request without `root` parses on the new helper, and a request with it parses on a reader of the previous release, which skips it (B8). Against the helper's process and disk seams: a boot with a root links `roots/<hex>/root.ext4` and the store's `guest/<sha256>/vmlinux` and `initrd` into the jail, and, with `--bin-dir`, runs the jailer and its `--exec-file` from that directory; without it, from `<store>/bin` as today and writes the `vm.json` of the golden; a boot without one is today's, byte for byte. |
| **I5. The new VM files in js-agent's package** | `//packaging/js-agent-vm:files` (`js-vmm`, Firecracker and the jailer, `vmlinux`, `initrd`, the manifest), built by the farm job `vm-files`; the job `deb-amd64` and `cargo xtask release deb`'s option for its directory; the files under `/usr/lib/js-agent/vm/` beside today's (2.13, step 1); per-architecture `Depends` and file list; the tmpfiles line for `/var/lib/js-vm`; `packaging/js-agent/deb/README.md` | `crates/xtask`'s deb tests: the amd64 package lists the new files under `/usr/lib/js-agent/vm/`, owned by root, with a manifest naming each by SHA-256 and size, and still lists today's VM files; the arm64 package lists none; the amd64 control file depends on `e2fsprogs`. The release workflow's test: `deb-amd64` needs `build` and `vm-files`, `build`'s matrix makes no amd64 package, and `sums` needs `deb-amd64`. The target's own test: the manifest matches the files. |
| **I6. One book with the let-go marks** | `crates/js-agent/src/crun/budget.rs`: the 90%/80% marks for the container images it books today (2.7), before any VM root joins it | On a container host with a budget: an admission that brings the book to 90% lets go least recently used unheld images until it is at most 80%; an admission below 90% lets go nothing; a pinned image is never let go; an image that does not fit after every unheld one is gone is `no-capacity` and removes what it brought. |
| **I7. The agent** | `crates/js-agent`: the image's root in the preparing stage of a VM start, the registry check of a VM start at admission, the fetch into the VM store, the single-flight build as the fetch's user, the hand-over of the finished root to root, the hold, the roots in the one book, the start check's package items (Firecracker and the jailer from `/usr/lib/js-agent/vm/`) and its guest and budget items (gating `vm-image-root` alone), the copy of the kernel and initrd into the store, the package's `js-vmm` started with `--bin-dir /usr/lib/js-agent/vm`, `vm-image-root` in the hello; `crates/js-agent-wire`: the start's optional `vm_image_root` | Against `FakeDriver` and a fake image source: a start naming an image outside `--image-allow` is refused `image-not-allowed` before any fetch; two starts of one image build once; the book lets go container images and VM roots in one order of use; a held root is never let go, and a root is never in the book unheld between its build and its run; a root that does not fit is `no-capacity` and leaves no staging behind; a build killed at the start deadline leaves no staging behind; the hold ends after `destroy` and not before; an agent without a budget, or whose `--vm-driver` names another `js-vmm` than the package's, reports no `vm-image-root` and still reports `vm.slots` and `vm.image`; the start check names the first package file that is missing or differs from the manifest; the guest copy in the store is made once per package manifest, from a staging directory, and an older copy no run holds is removed. The wire's B8 tests: a start without `vm_image_root` parses as before, and one with it is skipped by a reader of the previous release. |
| **I8. The job service** | `validate.rs`: `spec.image` on a VM job, exactly one of `spec.image` and `spec.vm.image`, the image's command and environment rules; `vm-image-root` in `js-caps`, `js-sched`, `js-registry` and the start gate; `job.proto` comments; `docs/http-gateway.md`; the CLI's goldens | A VM job with `spec.image` is accepted and asks for `vm-image-root=true`, not `vm.image`; one with both is refused naming `spec.vm.image`; one with neither naming `spec.image`; a start for it is unsendable to a host without `vm-image-root`; every VM job the previous release accepted is still accepted (B8). Interfaces land before the code that uses them (P7): no server sends such a start until hosts report `vm-image-root`. |
| **I9. The black-box environment image** | `images/blackbox-env/`: the OCI image of 1.4 (Ubuntu 24.04, systemd, crun), built on the farm, pushed by digest by the release | The image's test: its manifest and config are the pinned ones, its layers hold systemd and crun and no kernel, `kbf-guest` or `js-vm-overlay-init`. The push is the release's, on `main`, by digest, to the registry of section 6. |
| **I10. Retire the fixed guest image** | The package drops `<store>/bin/` and `<store>/base/`, root disk included (2.13, step 3); `:rootfs`, `:blackbox`, `js-vm-overlay-init`, the guest's systemd unit, the agent's `vm.image` report, image check and reading of the store's `bin/`, the helper's boot of `base/` and the `<store>/bin` default of its `--bin-dir` (which then becomes required) go, and any `js-vm-payload` leftover of 1.7; the server refuses `spec.vm.image` at submit (section 6) | Lands only after a release has shipped I1 to I9 and the first suite (step 4) has passed on the new path. Its tests: `crates/xtask`'s deb test lists no file under `/var/lib/js-vm/` and no `rootfs.ext4`; an agent whose store has no `base/` reports `vm-image-root` and no `vm.image`, and refuses a start without `vm_image_root` `image-unavailable`, as it refuses an image it does not hold today. The helper's protocol keeps `Boot` without `root` parseable (B8); with no `base/` such a boot fails `vm-clone-failed` naming the missing file. The job service's test: a VM job naming `spec.vm.image` is refused `INVALID_ARGUMENT` naming `spec.vm.image`. |

Then, as before, each with the test that fails first:

| Step | What | The test that fails first |
|---|---|---|
| **3d. kbf and buildrules** | kbf's `kbf-lease=vm` and buildrules' VM attribute (1.4), after I8 and I9, in their repositories | kbf's: an action with `kbf-lease=vm` becomes a job with `runtime = vm`, `spec.image` from the action's image, the mounts it sends for a Mac action, and its pack in `vm.outputs`, and never `vm.image`. buildrules': a `blackbox_test` with `vm = True` yields `kbf-lease=vm` and its image's property. |
| **4. The first suite** | The agent's jobs-mode black-box suite in a VM, on the black-box environment image, as one target of `//:blackbox` | The target itself, in the release's `blackbox` stage on the farm (never in a pull request, B9): it fails until 3d and I1 to I9 are in a release, then passes. |
| **5. hostkeeper's service-manager suite** | In a VM, in hostkeeper's repository, with systemd as its command (2.4, step 7) | The suite's first check that systemd answers `systemctl is-system-running` with `running` inside the command's namespaces. |
| **6. Close komira-ai/jobscheduler#1413** | The nested-runtime fallback is no longer needed | None: it closes an issue once step 4 has passed. |

Later, and not designed here: `spec.layers` on a VM job, block-level sharing of layers between images (2.11), agent
sessions (many commands per VM, a persistent disk, the SMT decision of 3.4, snapshots), live logs
(komira-ai/jobscheduler#1186), and a warm pool.

## 6. Decisions made on this page

- A VM job names its image in `spec.image`, the container job's field, with the container job's grammar, allow-list,
  credentials and pin check. `spec.vm.image` is deprecated, kept in the proto, and accepted only while hosts serve the
  fixed guest image.
- The command and environment come from the job and the image's config by the container job's rule. `WORKDIR` and
  `USER` are not used: the command runs as root in `/work`, as on `main`.
- The agent fetches by the container path and builds one read-only ext4 root per image digest on the host, with the
  existing `js-vm-image` builder extended with OCI whiteouts, as the fetch's unprivileged user (not `jsvm`), never
  mounted on the host; the agent makes the finished disk root's and checks it before it is seen in the store.
- The roots share the container images' budget: one LRU, let go at 90% down to 80%, a held entry never let go,
  `no-capacity` when a new entry does not fit. The marks also change container hosts, and land as their own step
  (I6). A host serves `vm-image-root` only with a budget.
- The new start check items (the package's guest, the budget) gate `vm-image-root` alone, so a new agent on today's
  package keeps serving the fixed guest image.
- The run's root is an overlay, mounted in the guest, of the shared read-only root and the run's own sparse disk.
- The guest agent is the guest's first process, from an initrd the js-agent package installs; it makes its mounts with system
  calls, and the host formats every disk. The image needs no init, no systemd and no tools.
- The command runs as PID 1 of its own PID, mount, cgroup, UTS and IPC namespaces, moved into the image's root as
  `switch_root` does (the initrd's root cannot be pivoted from), with a fresh `/dev` that holds no block device, so
  systemd in an image can be the command and a run's leftovers end with it.
- setuid bits and owners above 65,535 are kept in a VM's root; device nodes and FIFOs are skipped.
- Firecracker, the jailer, `js-vmm`, the guest kernel and the guest agent's initrd ship in js-agent's amd64 package,
  under `/usr/lib/js-agent/vm/` (and `js-vmm` at `/usr/bin/js-vmm`), with their manifest; there is no separate VM
  package, and the store keeps only runtime state. Each release adds only what its agent reads and removes only what
  the agent before it no longer reads (2.13), so the hosts' flags never change.
- One fixed uid, `jsvm`, for every VM; isolation between VMMs rests on the jailer's namespaces and seccomp.
- The token travels on a read-only seed disk, not on the kernel command line.
- Outputs travel on a block device that the host reads in userspace and never mounts; `collect` waits until the guest
  has rebooted and Firecracker has exited.
- The Linux `vm.slots` is the host's schedulable whole CPUs, so capacity decides the VM count.
- The image is the environment; the code under test comes in as inputs.
- Firecracker starts inside the lease's `vmm` child cgroup because its helper moved itself there on `Boot`.
- The VM is configured from a config file with `--no-api`, and a run ends with the guest's own reboot. A stop sends
  `Kill`; after the runtime's grace, `stop` sends `SIGKILL`. `stop` deletes the jail directory.
- **The black-box environment image** (1.4, step I9) is published by the release on `main`, by digest only, to the
  registry the farm's container jobs already pull from (`js-oci` can push, `crates/js-oci/src/push.rs`), with no
  operator step, as the release publishes the apt suites. Every VM host's `--image-allow` admits that registry's
  prefix. A pull request never pushes (B9). Decided by the owner.
- **`spec.vm.image` after step I10** is refused at submit with `INVALID_ARGUMENT` naming `spec.vm.image`: no host then
  holds a fixed guest image, and a failure is named, never a silent wait. A job the release before I10 accepted is then
  refused; the owner accepts this exception to B8 because no shipped client sends the field (1.4). Decided by the
  owner.
- The VM lease uses no memory limit (B14): it books guest RAM plus an overhead allowance (64 MiB, a first value and
  not a measured overhead), and the guest cannot grow.

## 7. Open questions (the owner chooses)

None. The earlier question 1 ("Where guest images come from", answered (a): the package installs the images the
release names) is superseded: the owner's answer now is (b) in the container job's form, a start names any image by
digest and the agent fetches it from a registry its `--image-allow` admits. The two questions this revision raised
are decided (section 6: the black-box environment image's registry, and `spec.vm.image` after step I10).

## 8. Claims not yet shown

| Claim | Settled by |
|---|---|
| kbf reads a VM job's outputs from the job's read-write mount as it does a container action's | Step 3d |
| The VMM's own threads fit within the 1.1 CPU slack | The measurement of many VMs at once (section 4) |
| A helper that moved itself into the lease's `vmm` cgroup starts a jailer whose Firecracker stays there | Step 2's check of `/proc/<pid>/cgroup`; the first suite (step 4) runs it |
| A guest with its block devices (root, writable layer, seed, inputs, outputs, and up to eight more inputs disks) boots with `pci=off` | The first suite (step 4) |
| `--new-pid-ns` on our hosts, and `SIGKILL` of Firecracker ending every process of its PID namespace | The first suite (step 4) |
| Firecracker's published 6.18 guest config already sets the fragment's new options of 2.10 | Step I1's test |
| The repository's Rust toolchain builds `kbf-guest` as a static executable | Step I1 |
| The guest boots from the initrd with `kbf-guest init` as PID 1 and mounts the overlay root with system calls | Step I2's tests on the seam; the first suite (step 4) on a real guest |
| systemd 255 runs as PID 1 of the command's namespaces in the guest, with the cgroup namespace of 2.4 | Step 5, hostkeeper's suite |
| The extended builder makes, from an OCI image's layers, a disk whose files, owners and modes are the image's | Step I3's tests |
| containerd applies a layer to a devmapper snapshot by mounting the snapshot on the host (2.11) | Not settled by a step: it is an upstream fact this page did not source, and the choice of 2.11 does not rest on it alone |
| The time to build a root on the first start of an image, and the disk a root takes beside the image's compressed size, are small beside a run and the budget | Step 4 measures them on the farm's release stage; nothing is measured on a live host before |

## 9. Addendum: the action tree as a read-only provider mount, the outputs to the put mount

Status: **Built** (step 3d, kbf's and buildrules' part, is not). Step 3b (9.7), the agent, the driver seam, the Linux helper and the guest, carries a VM job's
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

- **Layers.** A VM job names no `spec.layers`. The image is the whole root (the fixed guest image, or, after step I8,
  the job's `spec.image`, section 2.7). The job service refuses layers on a VM job today, and this addendum keeps that
  refusal: `crates/js-lease-server/src/job_api/validate.rs`, function
  `vm`, the entry `(!layers.is_empty(), "spec.layers")`, and the `spec.runtime`, `spec.vm` row of the module's table.
  The refusal names `field: spec.layers`. The agent refuses them too (9.4).
- **`spec.image`**, GPUs, an accelerator, a whole host and `isolation = host`: unchanged by this addendum (the same
  function). Step I8 (section 5) accepts `spec.image` on a VM job.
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
an input (section 1.4). Every other rule of a mount (its target, `sub_path` and `propagation`) is the server's rule for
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
  `inputs-<index>`, after the five fixed drives and in the order the mount table lists the `READ_ONLY` mounts, so
  that the guest finds it by its place (2.4, step 3). An image that cannot be made fails the start as
  `vm-clone-failed`, naming the mount.
- **The outputs.** On `Collect`, after Firecracker has exited (2.5), the helper reads each output from the outputs
  disk with the userspace ext4 reader, as the `jsvm` user. Today `ext4::tail_of` reads only the tail of a file in the
  disk's root directory. Step 3b extends it to read a whole regular file at a path, with the same bounds on every
  field. The helper streams each file into the put mount and does not keep a whole file in memory. The size of the
  outputs disk is the only bound on what a run gives back.
- **The write into the put mount.** The helper runs as root (2.2). It writes with its file-system ids set to the
  owner ids of the `Collect` request: the ids of a container job's writes (`sub_uid + 1000`,
  [docs/runbooks/fuse-layers-and-mounts.md](../runbooks/fuse-layers-and-mounts.md) section 1). It opens the put
  mount's directory and each directory beneath it with `O_NOFOLLOW`, and follows no link. It writes each file under a temporary name in its
  directory, closes it, then renames it to its name. A reader of the put mount thus never sees a part of a file. The
  temporary name ends in `.part` (`.js-vm-copy.part`), and the file is closed before the rename, because a farm
  job's put mount is a put directory of tierstore's file system: it makes a file only under a `.part` name, takes
  any other name it holds nothing under for a directory, and commits the file under its key at the rename to a name
  without `.part`, which it refuses while the file is open. The Mac's three-name commit (mac-one-program.md section
  14) belongs to the Mac's put ingest and is not used here.

**The guest** (`crates/js-guest`, `kbf-guest` on Linux; for an image's root, `kbf-guest init` makes the same mounts
beneath the run's root, section 2.4):

- At start it mounts the inputs disk at `/inputs`, as today, and reads `/inputs/mounts.json`.
- When it gets `Run`, before it starts the command, it makes the binds in order of target, parents first
  ([job-rootfs.md](job-rootfs.md) section 2.3). For a `READ_ONLY` mount it mounts the device at the mount's place
  among the drives, `device(table.position(index))` (2.4, step 3), read-only at the target. For the `READ_WRITE`
  mount it binds a new directory `/outputs/m/<index>` at the target. It makes each target's parent directories on its
  writable root. A mount that fails refuses the run (`BadRequest`), which the runtime reports as `vm-guest-protocol`.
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
- Step 4 runs after 3d. Its suite reaches the guest as inputs on these disks (1.4).

### 9.8 Claims not yet shown

| Claim | Settled by |
|---|---|
| The helper's copy and `mkfs.ext4 -d` make an image of a provider's lazy tree, reading each file once and following no link out of it | Step 3b's test of the image |
| A guest with up to eight inputs disks beside the five block devices of 3.3 boots with `pci=off` | Step 3b, then the first suite (step 4) |
| A put directory of `tierstore fs` takes a file that the helper writes and renames with the job's host ids, as it takes a container job's | Step 4, the first suite |
| The time to copy a large action tree onto the inputs disks is small beside the run | Step 4 measures it |
