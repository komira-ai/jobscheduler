# Farm jobs that boot a KVM guest inside their container

Status: design. Every part below is **Designed**: nothing on `main` builds it yet, and section 6 says which pull
request builds each part. The one piece this design copies that is **Built** is the FUSE device a job can ask for
alone (`Constraints.fuse_device`, komira-ai/jobscheduler#1412).

A farm job is an ordinary user in a crun container. It has no root, no capability, no systemd and only loopback
(`docs/release.md`, "The black-box test of the released agent"). The black-box suites of `js-agent` (jobs mode) and
of hostkeeper need root, a full id range, a cgroup root of their own and a real systemd as PID 1. This design gives
them a real kernel instead of a wider container. The job asks for `/dev/kvm`. It runs one virtual machine monitor
(VMM) as its own user. The VMM boots a small Linux guest, and the suite runs in the guest as root. The job container
stays as hardened as any other job.

The pattern is not new. Google's Borg paper, section 6.1, says: "We run each hosted VM in a KVM process that runs as a
Borg task" (https://research.google.com/pubs/archive/43438.pdf). Whether that is still so today is **UNVERIFIED**, and
this design does not depend on it. Here the farm job is the Borg task and the VMM is the KVM process. Firecracker has
the same shape: "Each Firecracker process encapsulates one and only one microVM"
(https://github.com/firecracker-microvm/firecracker/blob/main/docs/design.md).

Relation to other pages:

- komira-ai/jobscheduler#1413 (`blackbox-runner-without-root.md`, on its branch) solves the same problem with a nested
  runtime: `CAP_SYS_ADMIN` in the job's own user namespace, no masked paths, writable cgroups. It stays open as the
  fallback until the first suite passes in a guest (section 6, step f).
- [vm-backend.md](vm-backend.md) section 5.14 is the agent's own VM runtime (`kind: vm`: a VM instead of a
  container, macOS today). This page does not change it. A VM here lives inside an ordinary container job, and the
  agent knows only that the job was given `/dev/kvm`. An agent-level Linux `kind: vm` is later work (section 6).
- [agent-privilege.md](agent-privilege.md) section 8 and `docs/runbooks/fuse-jobs.md` describe the FUSE device a job
  can be given. The KVM device follows that wiring, layer by layer.

Basis of each claim: **Measured** (read on the farm's Linux nodes, read-only, as an ordinary user), **Read** (code on
`main` of the repository named), **Sourced** (an upstream document, with its URL), **UNVERIFIED** (nobody has shown
it yet; the step that settles it is named). Section 7 lists them together.

## 1. End state

### 1.1 What a test target writes

A black-box test that needs a real kernel names a guest image and asks for the KVM device. Everything else is
generated.

```python
load("@buildrules//rules/blackbox:defs.bzl", "blackbox_test", "guest_image")

guest_image(
    name = "agent_guest",
    kernel = ":guest_kernel",            # a pinned kernel (section 1.5)
    packages = [                         # .debs installed into the guest's root disk
        {"url": "...", "sha256": "...", "size": 0, "candidate": "js_agent"},  # the released js-agent
        ":crun_deb",                     # the distro crun, pinned
        ":stand_ins_deb",                # stand-in lease server and mount provider
        ":fixed_oci_image",              # the one OCI image the suite's jobs run, as an OCI layout
    ],
    memory_mib = 4096,                   # guest RAM
    vcpus = 2,
    state_mib = 8192,                    # the guest's writable disk
)

blackbox_test(
    name = "jobs_mount_provider",
    image = "docker://...@sha256:...",   # the farm's one base image, as for every Linux black-box test
    guest = ":agent_guest",
    driver = ":mount_provider_driver",   # runs inside the guest, as root, after systemd is up
    devices = ["kvm"],
)
```

Rules the two targets check when the BUCK file loads (buildrules, `rules/blackbox`):

- `guest` needs `devices = ["kvm"]`. The reverse is allowed: the probe of step c runs its own VMMs and has no
  `guest_image`.
- `memory_mib`, `vcpus` and `state_mib` are required whole numbers above zero. There is no default size.
- Every package is pinned by URL, SHA-256 and size, or is a target built in the same build, as the `packages` of a
  `blackbox_test` already are (buildrules `rules/blackbox/README.md`).

### 1.2 What is generated

| Generated | From | What it is |
|---|---|---|
| The guest package (`.deb`) | `guest_image` | the kernel file, a read-only root disk image (`root.img`) with the packages installed, and `guest.json` (memory, vCPUs, state disk size, kernel command line) |
| The run disk (`run.img`) | `blackbox_test` | a small read-only disk that holds only the target's `driver` program, so one guest image serves many tests |
| The run package (`.deb`) | released by jobscheduler | the in-job program `js-kvm-run` and the pinned VMM binary (section 4) |
| Executor properties | `blackbox_test` | `kvm-device=true`, the job's memory and CPU named exactly (section 2), and the base image as for any test |
| The job | kbf's executor, from the action | a container job with `Constraints.kvm_device` set and `needs` named. Its command is `js-kvm-run` |

Two programs run per test, in two places:

- **In the job:** `js-kvm-run`, as the job's user. The rule makes it the action's command.
- **In the guest:** the target's `driver`, as root, started by the guest agent from `run.img`.

The job's image stays the farm's one base image: the frontend refuses any other digest (buildrules
`rules/blackbox/README.md`, Read). The guest reaches the job as packages unpacked over that image, as every package of
a black-box test does today.

### 1.3 What the job service and the agent do

The KVM device copies the FUSE device of komira-ai/jobscheduler#1412, one name for one name. None of these names is
used on `main` today (`git grep -e kvm_device -e KVM_DEVICE -e kvm-device -e kvm_node -e kvm_env` finds none, Read).

| Layer | FUSE device (Built) | KVM device (Designed) |
|---|---|---|
| Job API field | `Constraints.fuse_device = 9` (`crates/js-proto/proto/jobscheduler/v1/job.proto`) | `Constraints.kvm_device`, the next free field number (10), additive |
| Capability key | `fuse-device` (`js_caps::FUSE_DEVICE`, `crates/js-caps/src/host.rs`), detected, matched exactly | `kvm-device` (`js_caps::KVM_DEVICE`), detected, matched exactly |
| Start field | `JobStartSpec.fuse_device` (`crates/js-agent-wire/src/per_job.rs`), absent when false | `JobStartSpec.kvm_device`, absent when false |
| Agent flag | `--allow-fuse-device` (`crates/js-agent/src/platform/linux.rs`), Linux, crun only | `--allow-kvm-device`, Linux, crun only |
| Probe | `fuse_env::device`: kernel at least 4.18, `/dev/fuse` is char 10:229 | `kvm_env::device`: `/dev/kvm` is char 10:232, and its mode lets the job's host ids read and write it (section 3) |
| Refusal | `fuse-device-not-allowed` (`crates/js-agent-wire/src/refusal.rs`) | `kvm-device-not-allowed` |
| Device node | `fuse_node()` in `crates/js-contain/src/oci/devices.rs` | `kvm_node()`: `/dev/kvm`, char 10:232 |
| Device cgroup | allow `c 10:229 rw` after deny-all `rwm` | allow `c 10:232 rw` after the same deny-all |
| Capabilities, seccomp | none; the plain job's filter | none; the plain job's filter |

What each part does:

- **The job service** places a `kvm_device` job only on a host whose agent reports `kvm-device=true`. It refuses at
  submit a `kvm_device` job with isolation `host` or a native exec, as `validate.rs` does for `fuse_device`.
- **The agent** reports `kvm-device=true` only when it was started with `--allow-kvm-device` and its probe passes.
  When the flag is set and the probe fails, the agent starts anyway, reports no key, and logs why, as
  `report_fuse_device` in `crates/js-agent/src/contract/container.rs` does.
- **A start** with `kvm_device` on an agent that does not report the key is refused `kvm-device-not-allowed` before
  anything is created.
- **Invalid starts.** `kvm_device` with isolation `host` is invalid (`Rule::Inconsistent`): a host job has no
  container to put the node in. `kvm_device` with `fuse` is invalid: `fuse` adds `CAP_SYS_ADMIN`, and a kvm-device
  job holds no capability. `kvm_device` with `fuse_device` is valid: both are nodes with no capability.
- **The container** gets `/dev/kvm` and one device-cgroup rule for it. A job that did not ask has no `/dev/kvm` node,
  and its device cgroup denies 10:232. So it cannot reach KVM, even on an opted-in host (Read: `devices.rs` adds only
  listed nodes and starts from deny-all).
- **The lease limit.** If the owner amends rule B14 (question Q1), the lease of a kvm-device job gets a `memory.max`
  equal to its named memory (section 2.2). Today B14 forbids it, and nothing in this section depends on it.

### 1.4 Inside the job: `js-kvm-run` and the VMM

- `js-kvm-run` runs as the job's user (container id 1000). It starts the VMM as its child, with no root, no jailer
  and no capability.
- Firecracker's jailer needs `chroot` and id changes. The job's seccomp filter allows `chroot` only with
  `CAP_SYS_CHROOT`, and the job holds no capability (Read: `crates/js-contain/src/oci/seccomp.json`). So the jailer
  cannot run in a job. Firecracker's README names the jailer as the way to start it "in production scenarios". It
  does not make the jailer required (Sourced: https://github.com/firecracker-microvm/firecracker/blob/main/README.md).
- The job container is the jail: its own user namespace, no capability, `noNewPrivileges`, the job's seccomp filter,
  the crun AppArmor profile and the lease cgroup.
- The VMM adds its own seccomp filter, per thread, on top of the job's (Sourced:
  https://github.com/firecracker-microvm/firecracker/blob/main/docs/seccomp.md). The kernel applies both filters, so
  the narrower one decides each call. The job's filter allows `seccomp` and `prctl` (Read: `seccomp.json`).
- The job's filter allows `ioctl` with no argument filter, so every KVM ioctl passes (Read). It refuses
  `userfaultfd`, so there is no snapshot restore through UFFD. This design uses no snapshots.
- The VMM's block engine is `Sync`, Firecracker's default. `Async` uses io_uring, and Firecracker says it "is not
  yet suitable for production use" (Sourced:
  https://github.com/firecracker-microvm/firecracker/blob/main/docs/api_requests/block-io-engine.md).

Per run, `js-kvm-run` does these steps:

1. It makes `state.img`, a sparse file of `state_mib` in the job's scratch directory.
2. It writes a new random token, the VMM's config and the kernel command line (which carries the token and
   `panic=-1`, so a guest kernel panic ends the VMM instead of a reboot loop).
3. It starts the VMM with the kernel, `root.img` and `run.img` read-only, `state.img` read-write, a vsock device whose
   host side is a Unix socket in the job's scratch, and the serial console on its own stdout.
4. It connects to the vsock socket, sends `CONNECT <port>`, and tries again until the guest agent's listener answers
   or the boot time limit ends.
5. It sends `Hello` with the token and a `Run` of the driver on `run.img`, then waits for `Exited`.
6. It stops the VMM and exits (the table below).

| What happens | Exit status of `js-kvm-run` |
|---|---|
| The guest sends `Exited` with status `s` | `s` (a status above 255 is reported as 255, with the real value in the log) |
| The driver in the guest ends by signal `k` | 128 + `k` |
| The guest agent sends `Refused` | 2, with the reason in the log |
| No answer before the boot time limit | 3: "the guest did not start" |
| The connection drops, or the VMM ends, before `Exited` (a kernel panic, a VMM crash, a guest that powers off) | 4, with the VMM's exit and the console's last lines in the log |
| The job is told to stop (`SIGTERM`, for example at its wall time) | It sends `Kill`, waits a short grace, kills the VMM, and exits 143 |

The boot time limit and the grace are flags of `js-kvm-run`. Its tests give it a clock of their own, so no test waits
on real time.

The VMM is a child of `js-kvm-run`, in the job's cgroup. When the job ends, the agent removes the lease cgroup, and
it kills every process still in a busy lease first (`cgroup.kill`; Read: `crates/js-contain/src/cgroup.rs`,
`remove_tree`). So the VMM and its guest go with the job. The scratch directory, with the sockets and disks, goes
with the lease. That the VMM leaves nothing outside the cgroup is **UNVERIFIED** until step c.

### 1.5 The guest

- **Kernel.** One pinned Linux kernel, of the same series the farm's hosts run (7.0), so the suites run on the
  kernel the farm runs. It has: cgroup v2 with the cpu, memory, pids and io controllers; overlayfs; FUSE; user
  namespaces; seccomp; virtio-blk; virtio-vsock (`CONFIG_VIRTIO_VSOCKETS`); the 8250 serial console; and what
  Firecracker's kernel policy lists for an x86_64 guest (`CONFIG_VIRTIO_BLK`, `CONFIG_ACPI`, `CONFIG_PCI`,
  `CONFIG_KVM_GUEST`; Sourced: https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md).
  First choice: the distro's packaged kernel, pinned by URL and SHA-256. If the VMM cannot boot it without an
  initramfs, the fallback is a kernel built from a pinned source tarball with a committed config. Step c decides.
- **Root disk.** `root.img` is read-only. It holds an Ubuntu 24.04 root (the base image's release) with the target's
  packages installed by `dpkg`, maintainer scripts included. It is built with no root in the build job, for example
  with `mmdebstrap --mode=unshare` and then `mkfs` from a source directory, with fixed timestamps and a fixed file
  system id. That this runs in a farm job is **UNVERIFIED** until step d.
- **Writable state.** The guest formats `state.img` at boot and mounts it as the upper layer of an overlay over `/`.
  Nothing the guest writes reaches the job, except the console and the control channel.
- **Init.** systemd is PID 1. The guest agent is a systemd service that starts after `multi-user.target`.
- **What the guest holds.** The component under test, crun, the stand-ins, and the suite's one fixed OCI image as a
  layout. Never two of our components together. The agent's guest holds a stand-in lease server and a stand-in mount
  provider, not js-lease-server or tierstore. hostkeeper's guest holds a tierstore-shaped fixture, not tierstore.

**The guest agent** is the server of `crates/js-guest`, built for Linux. The crate today is a macOS guest agent (its
binary is `kbf-guest`), so the Linux build needs real changes, each with its own tests (step d):

- A Linux vsock listener. The `Stream` seam exists (`crates/js-guest/src/server.rs`), but the vsock listener is
  marked "planned" there. `crates/js-guest/src/vsock.rs` builds the macOS `sockaddr_vm` layout, which is not the
  Linux one.
- Root allowed on Linux. On macOS `session.rs` refuses root; in the Linux guest, root is the point.
- No shares. `RunRequest`'s `cwd` and `outputs` are paths in the macOS shares (`crates/js-guest-wire/src/wire.rs`).
  The Linux build runs the driver with `cwd` on `run.img`, sends its stdout and stderr to the console, and returns
  no output files.
- The token comes from the kernel command line, not from a file in a share.
- The macOS-only modules (`mkuser*`, `sim*`, `mount`, `shutdown`) are not built.

The binary is `js-guest-linux`, so no image built for macOS changes.

### 1.6 The control channel

- vsock, seen by the job as a Unix socket. Firecracker maps guest vsock ports to a Unix socket path; a connection
  from the host side sends `CONNECT <port>` (Sourced:
  https://github.com/firecracker-microvm/firecracker/blob/main/docs/vsock.md). Cloud Hypervisor does the same, and
  says: "Host kernel: no VSOCK support is required, because the device is emulated in userspace" (Sourced:
  https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/vsock.md).
- Firecracker's vsock page lists `CONFIG_VHOST_VSOCK=m` as a host prerequisite. The same page says Firecracker does
  not use the host's vhost code. The two statements conflict. The container has no `/dev/vhost-vsock` node, so step c
  shows whether Firecracker works without it. `/dev/vhost-vsock` exists on the hosts sampled (Measured).
- The frames are those of `crates/js-guest-wire` (`src/wire.rs`): host `Hello`, `Run`, `Kill`; guest `Ready`,
  `Refused`, `Started`, `Exited`. The codec reads and writes any byte stream and opens no socket (Read), so it is used
  unchanged.
- The token. Only the job can reach the socket, which is in its own scratch directory. The token is still new for
  each run, so a guest that was not started by this run cannot be mistaken for it. The protocol's `Hello` already
  carries one.
- The serial console carries the guest's boot log and the driver's output to the job's stdout, so the test's log has
  both. A black-box test passes on its exit status and returns no files.

### 1.7 No network

The guest has no network device. Every component in the guest talks to its stand-ins on the guest's own loopback,
and the OCI image the suite's jobs run is on the root disk. The VMM needs no tap device and no capability for one.

## 2. Memory, CPU and disk, bounded by construction

### 2.1 What a guest costs

A guest's memory is anonymous memory of the VMM process. The pages the guest touches are charged to the job's cgroup
like any memory of the job. A guest cannot use more than its configured RAM. Firecracker states that its VMM threads
have "a memory overhead `<= 5 MiB`" (Sourced: https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md).
The job also holds `js-kvm-run` and the host page cache of the disk files, which the kernel can reclaim.

This design has no balloon device. So a guest does not give touched pages back to the host while it runs. A guest
that once filled its page cache holds all of its RAM. The size is a fact of the target, not an estimate: a guest of
4 GiB holds up to 4 GiB, whatever it did last time. ([vm-backend.md](vm-backend.md), D26, says the same of macOS:
the configured size is the ceiling.)

Whether all of this shows in the job's `memory.current` and `memory.peak`, and whether KVM's own memory for the guest
is charged to the job, is **UNVERIFIED** until step c.

### 2.2 The booking and the limit

- **The job names its memory.** The `blackbox_test` rule sets the job's memory to `memory_mib` plus a fixed overhead
  (the VMM, `js-kvm-run`, room for page cache). kbf's executor sends it as the job's named `needs.memory_bytes`. The
  overhead is one constant in the rule. It is set from step c's measurement, and only a new measurement changes it.
- A job that names its CPU and its memory is not sized from history, and the service never raises it (Read:
  `crates/js-sched-placer/src/sizes.rs`, `JobSizes::sized`; `crates/js-jobs/src/memory_retry.rs`,
  `MemoryEnd::Named`). kbf names no memory today: a share is sized from its class (Read: kbf
  `crates/kbf-server/src/executor/submit.rs`, `Booking::needs`). Step a2 adds the named form, for actions that carry
  it.
- **If Q1 is yes, the lease gets `memory.max` equal to the named memory**, on the lease and on the container's own
  cgroup, and `memory.swap.max` of 0. With no swap limit, a lease at its `memory.max` is first reclaimed into swap
  (Read: `crates/js-contain/src/cgroup.rs`, header). With 0, a guest over its size is killed at once.
- The agent then passes that limit to `oom_outcome` (Read: `crates/js-agent/src/crun/spec.rs`, `end_of`, which
  passes no limit today). A kill at the limit is `OomOutcome::OwnLimit`. The job named its memory, so it ends
  `FAILED` with reason `MEMORY` and is not retried.
- So a guest whose target sized it too small, or an overhead that grew, fails in its own job and names its cause.
  Other jobs and the host are not pressed.

Why a limit here and nowhere else. Rule B14 forbids a per-lease `memory.max`, because a limit at a learned booking
"would turn a wrong estimate into a kill" ([memory-over-time.md](memory-over-time.md), section 3). A kvm-device job's
booking is not an estimate. It is the guest's configured size plus a measured constant.

Without a limit, an underbooked guest is found only when the host runs short. A farm node's jobs once filled 250 GB
of a 251 GiB host. The node thrashed and lost its network for five hours ([memory-over-time.md](memory-over-time.md),
section 3, step 5). Now the slice backstop (`MemoryMax=85%` on `jobscheduler.slice`,
`packaging/js-agent/deb/jobscheduler-slice.conf`) ends such a run. But it ends the job the kernel picks, not the job
that was wrong.

This needs the owner's amendment of B14 (question Q1): "no per-lease `memory.max`, except on a lease whose start
carries `kvm_device`, where it equals the job's named memory". The amendment and the limit are their own pull request
(step a1b), apart from the device. If the owner declines, step a1b is dropped. The job still names its memory, and the
slice backstop stays the only kernel bound.

### 2.3 CPU

- Each vCPU is a thread of the VMM in the job's cgroup. The VMM adds a few threads of its own (Sourced: Firecracker's
  seccomp page names the VMM, API and vCPU threads). So a guest of `vcpus` vCPUs uses at most `vcpus` cores plus the
  VMM's own threads.
- The rule names the job's CPU as `vcpus × 1000` millicores (`needs.cpu_millis`), so the job's `cpu.weight` follows
  its vCPUs, as for any job (`crates/js-contain/src/cgroup.rs`, `cpu_weight`). The VMM's own threads are not booked;
  they are small, and step c measures them. If step c finds them above a tenth of a core per guest, the rule adds a
  CPU overhead constant, as it does for memory.
- No `cpu.max` is added. CPU slack stays the pool's setting (default 1.1), and nothing here exceeds it.
- Whether a vCPU's guest time shows in the job's `cpu.stat` `usage_usec` (which the agent reads at the end of a run,
  `crates/js-agent/src/crun/spec.rs`, `usage_of`) is **UNVERIFIED** until step c. If it does not, the CPU a guest uses
  is not seen by the job's history or the host's load, and the design stops at step c.

### 2.4 Disk

`state.img` is a sparse file in the job's scratch directory. It can never grow above `state_mib`, the size it was made
with. kbf books no disk for a share; the job writes to its host's scratch with no quota (Read: kbf
`crates/kbf-server/src/executor/submit.rs`, `Booking::needs`). Disk caps are not limited by B14. Whether the job's
scratch is on disk or in memory on the farm is **UNVERIFIED** until step c; if it is in memory, `state_mib` is added
to the job's named memory.

### 2.5 A cap on guests per host

Memory and CPU booking already bound the guests: each guest is booked in full. A further cap is needed only for a
cost that no job's cgroup holds, for example KVM's own kernel memory, if step c finds it uncharged.

- Step c measures guests at once on the one opted-in host, each its own job: 1, 2, 4 and so on, until a cost appears
  that no job's cgroup holds, or the host's booking is full.
- Step c2 sets the cap from that measurement before a second host opts in: an agent flag `--kvm-device-jobs <n>`,
  the most kvm-device jobs at once. A start beyond `n` is refused `no-capacity`. If step c finds no cost outside the
  cgroups, step c2 records the measurement on this page and adds no flag.
- With the flag, the placer does not count guests (question Q4). Under `--placement js-sched`, a start refused
  `no-capacity` is placed on another host (Read: `crates/js-sched/src/queue_status.rs`; test
  `a_start_refused_for_capacity_is_placed_on_another_host_and_started_there` in
  `crates/js-lease-server/src/agent_api_job_tests.rs`). If no other host reports the key, the job waits in the queue.

## 3. Host access to `/dev/kvm`

On the farm's Linux hosts `/dev/kvm` is `crw-rw---- root:kvm`, the `kvm` group has no member, and its gid is not the
same on every host (994 on one, 993 on the others). `/dev/fuse` and `/dev/net/tun` are `crw-rw-rw-` (Measured). A job
cannot open `/dev/kvm` today: in the job's user namespace the node's owner and group are unmapped, so only the
"other" bits apply.

crun gives a user-namespace container a host device by a bind mount, not by `mknod`, and the bind branch sets no mode
and no owner (Sourced: https://github.com/containers/crun/blob/main/src/libcrun/linux.c, `libcrun_create_dev`;
`mknod_and_set_attrs` sets them only on the `mknod` branch). So the host node's own mode decides what the job can do,
and the agent cannot grant access through the OCI spec. `/dev/fuse` working in jobs agrees with this. That the farm's
crun takes this branch for `/dev/kvm` is **UNVERIFIED** until step c.

Every crun job runs as the same host ids: the job user's first subordinate uid plus 1000, and its first subordinate
gid plus 1000 (Read: `crates/js-contain/src/oci/lease.rs`, `container_ids`; komira-ai/jobscheduler#1410). Three ways
to let those ids open the node. Each is a udev rule that hostkeeper writes on opted-in hosts only, never the agent:

| | Mode `0666` | The job's host gid, mode `0660` | An ACL for the job's host uid |
|---|---|---|---|
| Rule | `KERNEL=="kvm", MODE="0666"` | `KERNEL=="kvm", GROUP="<subordinate gid + 1000>", MODE="0660"` | `KERNEL=="kvm", RUN+="setfacl -m u:<subordinate uid + 1000>:rw $devnode"` |
| Who reaches KVM | every process on the host: its services, any local user, and jobs given the node | jobs given the node, and no other process on the host | the same as the group |
| Precedent | `/dev/fuse` and `/dev/net/tun` on these hosts; systemd's upstream default for `/dev/kvm` is `0666` (Sourced: https://github.com/systemd/systemd/blob/main/meson_options.txt, `dev-kvm-mode`) | none on the farm | Firecracker's getting-started page (Sourced: https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md) |
| Costs | nothing | hostkeeper reads the job user's subordinate range from the host. The gid is a number with no group name; that udev takes a bare number is **UNVERIFIED** | a program run on each device event; a second tool on the host |
| Agent's probe | the "other" bits are `rw` | the group is the job's host gid and the group bits are `rw` | the ACL names the job's host uid with `rw` |

The security cost, plainly:

- **KVM is a large kernel surface.** The job's seccomp filter does not filter `ioctl`, so it gives no protection
  against a KVM bug (Read). An opted-in host trusts every job given the node not to attack KVM.
- **Who can ask.** Any farm action can set `kvm-device=true`. The farm builds only our own repositories, so the code
  in a guest is our released components, our stand-ins and our tests. That is why this is acceptable. It is a fact of
  who uses the farm, not a control in this design (question Q5).
- **Jobs that did not ask are not exposed.** They have no node, and their device cgroup denies 10:232 (section 1.3).
- **Host and native jobs.** A job with isolation `host`, or a native job, is not in a crun container. With `0666` it
  reaches KVM like any host process. With the group or the ACL it reaches KVM only if it runs as the job's host ids.
- **The host's own processes.** This is where the rules differ. With `0666`, every service and local user can reach
  KVM. With the group or the ACL, none can.
- **Side channels.** The hosts are Broadwell Xeons (E5-4669 v4, Measured), with the kernel's mitigations for L1TF and
  MDS. A guest adds to what those mitigations must hold. This too is acceptable only for our own code in the guest.
- **Opt-in per host.** hostkeeper writes the rule and the agent flag only on a host that its own host configuration
  names. The default is off, and no host is named until the owner names one. A host that is not named keeps today's
  `0660 root:kvm`.

Recommendation (question Q2): the job's host gid with mode `0660`. It closes KVM to the host's own services at no cost
to the jobs, with one static rule and no program per event. `0666` is the fallback if step c shows the group does not
reach the job through crun's bind mount.

## 4. The VMM

Sources for this table:
Firecracker [README](https://github.com/firecracker-microvm/firecracker/blob/main/README.md),
[getting-started](https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md),
[seccomp](https://github.com/firecracker-microvm/firecracker/blob/main/docs/seccomp.md);
Cloud Hypervisor [README](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/README.md),
[cloud-hypervisor/Cargo.toml](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/cloud-hypervisor/Cargo.toml),
[seccomp](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/seccomp.md);
QEMU [microvm](https://github.com/qemu/qemu/blob/master/docs/system/i386/microvm.rst),
[COPYING](https://github.com/qemu/qemu/blob/master/COPYING),
[qemu-options.hx](https://github.com/qemu/qemu/blob/master/qemu-options.hx) (`-sandbox`, off by default),
[hw/virtio/vhost-vsock.c](https://github.com/qemu/qemu/blob/master/hw/virtio/vhost-vsock.c).

| | Firecracker | Cloud Hypervisor | QEMU `microvm` |
|---|---|---|---|
| Licence | Apache 2.0 | `Apache-2.0 AND BSD-3-Clause` | GPL-2.0 |
| Host needs | read and write on `/dev/kvm`; no root without the jailer | host kernel 6.8 or newer; an unprivileged run is not stated (**UNVERIFIED**) | `-enable-kvm` |
| Tested hosts | Intel Cascade Lake and newer, host kernels 5.10, 6.1 and 6.18. The README says it supports only 8th-generation Intel EC2 instances on 6.1 or 6.18. Broadwell and 7.0 are outside what it tests | none named | wide |
| Seccomp | its own, per thread, on by default | its own, per thread, on by default | none by default |
| Control channel | vsock as a Unix socket | vsock as a Unix socket | vhost-vsock opens `/dev/vhost-vsock`, which the job does not have |
| Size | smallest device model; no virtio-fs | larger; virtio-fs, PCI | largest surface |

Choice: **Firecracker**, if step c shows that it boots our guest on these hosts, runs under the job's seccomp filter
and AppArmor profile as the job's user, and boots a kernel with the options of section 1.5. It is the smallest, and
the most used in this shape. If it fails any of these, **Cloud Hypervisor**, which step c measures beside it. QEMU
`microvm` only if both fail: it has the largest surface, and its vsock needs a device the job does not have.

The VMM binary ships in the `js-kvm-run` package, pinned by URL and SHA-256 of the upstream release, with its licence
notice. Firecracker's own figures (at most 125 ms from its start call to the guest's `/sbin/init`, at most 5 MiB of
VMM overhead, from its
[SPECIFICATION.md](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)) are its targets on
its hardware. Step c measures ours.

## 5. Which suites move

| Suite | Moves to a guest? | Why |
|---|---|---|
| js-agent jobs mode: the mount-provider contract suite, the provider-down suite and the host-reading suite (also called the jobs-host suite), the three suites of komira-ai/jobscheduler#1413, section 6 | **Yes, first** | The guest gives what #1413's blockers B2 to B10 ask for: real root with a full id range, `newuidmap`, a cgroup v2 root to delegate from, an unmasked `/proc`, overlayfs and `/dev/fuse`. The agent runs as on a farm host, with no `--sandbox` mode and no change to its start check. That this holds is **UNVERIFIED** until step f |
| js-agent slice containment (the `jobscheduler.slice` backstop under a real systemd) | **Yes** | #1413 leaves it out: it "needs real systemd and a root-owned slice" |
| hostkeeper's service-manager contract, Linux legs (real systemd, real apt and needrestart) | **Yes** | It needs real systemd as PID 1 and root. Today hostkeeper's real adapters run in GitHub-hosted root jobs (`privileged` and `first-boot` in hostkeeper `.github/workflows/privileged.yml`, and the copy of `privileged` in `pr-device.yml`). A throwaway guest per test is the root pool it lacks. Its Mac legs stay on farm Macs, and its `openrc-device` job (Alpine OpenRC in docker) stays as it is |
| tierstore live update, the `switch` case | **Later, if wanted** | It runs today with an emulation of systemd's file-descriptor store (tierstore `crates/tierstore-blackbox/src/manager.rs`). A real systemd gives more fidelity. It removes no blocker |
| tierstore mount-provider cases | No | They need `/dev/fuse` in a job, which is a FUSE question, not a VM one: komira-ai/jobscheduler#1412 on the job side, and the frontend passing the device on (komira-ai/kbf#2483) |
| kbf | No, not here | kbf's real-service tests (`executor_real_service_integration`, `cutover_real_service_integration`) start js-agent as root under systemd today. Moving them is kbf's choice, and they run two of our components together, which a guest does not change |
| js-server (js-lease-server) | No | Its black-box test runs it in the driver's process with no root, FUSE or systemd (`crates/js-blackbox/tests/bin/driver/server.rs`) |
| js-blackbox `released_blackbox` and `install_smoke` | No | They need no root (`crates/js-blackbox/BUCK`) |

The rule stays: a suite tests one component against stand-ins. A guest is a place where two components could run
together. That does not make such a suite allowed.

## 6. Order of work

One pull request per step, tests first in each. Steps a1 to a3 change no host. Nothing reaches a host before step b.

| Step | Repository | What | Tests (written first) |
|---|---|---|---|
| a1 | jobscheduler | The KVM device constraint, off by default (section 1.3) | Against stand-ins, one per layer, as in #1412: the proto field round-trips and a previous reader skips it; a previous-release agent reads a start with `kvm_device`; the server records the key and refuses `host` and native jobs; the placer places only on a host that reports the key; the agent reports the key only where the flag and the probe agree, and logs why not; a start without consent is refused `kvm-device-not-allowed` and creates nothing; `kvm_device` with `host` or `fuse` is an invalid start, and with `fuse_device` is valid; the flag is refused on every runtime but crun and with `--no-jobs`; the crun stand-in's bundle has the node, the one rule, no capability and the plain filter; the golden OCI config |
| a1b | jobscheduler | Only if Q1 is yes: `memory.max` and `memory.swap.max` 0 on a kvm-device lease, the limit passed to `oom_outcome`, and the B14 amendment in `AGENTS.md` | the lease and container cgroups hold the named memory and swap 0; a lease without `kvm_device` still has neither; a kill at the limit is `OwnLimit` and the named job ends `FAILED` `MEMORY` with no retry |
| a2 | kbf | The executor passes `kvm-device=true` from the action's platform to `Constraints.kvm_device`, and the action's named memory and CPU to `needs`. komira-ai/kbf#2483 passes `fuse-jobs` the same way; the named needs are new | Against the fake job client: the device and the named needs reach the submit; an action without them submits as today; a named memory or CPU that is not a whole number above zero is refused by name |
| a3 | buildrules | `devices = ["kvm"]` (property `kvm-device=true`), `guest_image`, `blackbox_test(guest = ...)` with `run.img`, and the named memory and CPU properties | Load-time cases in `rules/blackbox/tests/BUCK`: `guest` without `kvm` is refused; a missing or zero size is refused; the properties of a guest test equal their expected set |
| b | hostkeeper | A release that, on the one host its configuration names, writes the udev rule chosen by Q2 and the flag line `--allow-kvm-device`. If step c shows the chosen rule does not reach the job, a second release writes the fallback | The update hook's own tests with a fake host: a host not named gets nothing; a named host gets the rule and the flag. On the host, the hook checks the node's mode after the rule applies, and fails the update if it is wrong |
| c | jobscheduler | The probe: a `blackbox_test` with `devices = ["kvm"]` and no `guest_image`, placed on the one opted-in host. It carries, as pinned packages, both VMM binaries, a small pinned test kernel, and an initramfs whose init sends one vsock message to the host and powers off | It passes when each VMM boots the test guest and its message arrives. It reports the figures below in its log and does not assert any time |
| c2 | jobscheduler, hostkeeper | From step c's figures: the memory overhead constant in the rule (a3), and the cap `--kvm-device-jobs <n>` if a cost outside the cgroups was found (section 2.5) | the `(n+1)`-th kvm-device start is refused `no-capacity`, and a start after one ends is taken |
| d | buildrules, jobscheduler | The guest image: `guest_image` builds `root.img` and the guest package; jobscheduler releases `js-guest-linux` (section 1.5) | The image built twice from the same pins has the same files with the same contents; `js-guest-linux` against a stand-in host on a Unix socket: `Hello` with a wrong token is refused, one run per boot, `Kill` ends the driver's process group, root is allowed; a guest of the image boots under the probe's VMM |
| e | jobscheduler | `js-kvm-run` (section 1.4) | Against a stand-in guest on a Unix socket, with no VMM and a test clock: each row of the exit table in section 1.4; a guest that never answers; a dropped connection; a `Refused`; `SIGTERM` during boot and during a run; an oversized frame |
| f | jobscheduler | The first suite in a guest: the js-agent mount-provider contract suite, with #1413's stand-in lease server (its task 4) | The suite itself. Then komira-ai/jobscheduler#1413 is closed |
| g | hostkeeper | The service-manager suite's Linux legs in a systemd guest | The suite itself. The GitHub-hosted root jobs it covers go only if Q3 is yes |

What step c measures, on the one opted-in host, as the job's user. Each figure goes to the test's log:

1. `open("/dev/kvm")` and `KVM_CREATE_VM` (through the `kvm-ioctls` crate), and whether the crun AppArmor profile
   and the device cgroup allow them.
2. Whether the node in the container has the host's mode and owner (crun's bind branch, section 3), for the rule in
   use.
3. For Firecracker and for Cloud Hypervisor: whether it boots the test guest under the job's seccomp filter with no
   `/dev/vhost-vsock` in the container, and the time from the VMM's start to the guest's vsock message.
4. Whether the guest kernel of section 1.5 boots and has its options (cgroup v2, overlayfs, FUSE, user namespaces).
5. The VMM's resident memory; the job's `memory.current` and `memory.peak` before and after the guest touches all of
   its RAM; `cpu.stat` `usage_usec` while the guest keeps its vCPUs busy. The job reads its own cgroup as
   `/sys/fs/cgroup` (Read: the comment in `crates/js-agent/src/crun/spec.rs` on the container's limits).
6. Teardown: the job ends while the guest runs, and no process or memory of it is left after the lease cgroup goes.
7. Whether the job's scratch directory is on disk or in memory (section 2.4).
8. Guests at once, each its own job, as section 2.5 says.

Later, and not part of this design: an agent-level Linux `kind: vm` with full booking (it needs a Linux driver behind
`VmDriver` in `crates/js-vm-lease`, and lifting `VM_SLOTS = 2` and the macOS gating in `crates/js-agent/src/vm/mod.rs`);
and arm64 hosts, which need a second kernel and image.

## 7. What is known and what is not

| Claim | Basis | Settled by |
|---|---|---|
| The farm's five Linux hosts have VT-x with EPT, nested virtualization on, 88 logical CPUs, about 252 GiB, kernels 7.0 | Measured (read-only) | - |
| `/dev/kvm` is `0660 root:kvm`, no member, gid not the same on every host; `/dev/fuse` and `/dev/net/tun` are `0666`; `/dev/vhost-vsock` exists | Measured | - |
| The job's filter allows `ioctl` unfiltered, refuses `userfaultfd`, and allows `chroot` only with `CAP_SYS_CHROOT` | Read: `crates/js-contain/src/oci/seccomp.json` | - |
| A job without the device has no node and a deny-all device cgroup | Read: `crates/js-contain/src/oci/devices.rs` | - |
| crun binds a host device in a user namespace and sets no mode or owner | Sourced (code read of crun) | step c |
| AppArmor's crun profile allows `/dev/kvm` | **UNVERIFIED** | step c |
| Firecracker and Cloud Hypervisor run under the job's filter as the job's user on these hosts | **UNVERIFIED** | step c |
| Firecracker needs no `/dev/vhost-vsock` | **UNVERIFIED** (its page is not consistent) | step c |
| Guest RAM and vCPU time are charged to the job's cgroup; KVM's own memory is or is not | **UNVERIFIED** | step c |
| The VMM dies with the job's cgroup | **UNVERIFIED** | step c |
| The job's scratch is on disk | **UNVERIFIED** | step c |
| udev takes a bare number for `GROUP=` | **UNVERIFIED** | step b |
| A guest of section 1.5 runs the agent's jobs mode and real systemd | **UNVERIFIED** | steps c, f |
| The guest's root disk can be built with no root in a farm job | **UNVERIFIED** | step d |
| The Borg paper's statement about hosted VMs holds today | **UNVERIFIED** | not needed |

## 8. Open questions for the owner

- **Q1. Amend B14 for kvm-device leases.** Allow `memory.max` equal to the job's named memory, with `memory.swap.max`
  0, on a lease whose start carries `kvm_device`, and nowhere else. Recommendation: yes. A guest's size is fixed by
  its target, so the limit cannot turn an estimate into a kill. It turns a wrong target into one failed job instead
  of a pressed host.
- **Q2. How hosts open `/dev/kvm`.** The job's host gid with mode `0660`, an ACL for the job's host uid, or mode
  `0666`. Recommendation: the gid. `0666` only if step c shows the gid does not reach the job.
- **Q3. hostkeeper's GitHub-hosted root jobs.** When the service-manager suite passes in a guest (step g), remove the
  Linux root jobs whose tests it covers (`privileged` and `first-boot`, and the copy in `pr-device.yml`).
  Recommendation: yes. The suite on the farm is the gate; the hosted runner is only glue.
- **Q4. If a cap is needed, it stays in the agent.** The agent refuses beyond `n` with `no-capacity`, and the placer
  does not count guests. Recommendation: yes. A count in the placer is a scheduler change that nothing has shown is
  needed, and with full booking the cap should bind rarely.
- **Q5. Who may ask for `kvm-device`.** Any farm action, or only an allowed list of targets. Recommendation: any
  farm action, while the farm builds only our own repositories. If the farm ever runs work that is not ours, this
  question comes back before that work runs.

## 9. Considered and not chosen

- **The nested runtime of komira-ai/jobscheduler#1413.** It gives the job `CAP_SYS_ADMIN` in its own user namespace
  and widens the host kernel's namespace and mount surface. It cannot give a real systemd. It is kept open as the
  fallback until step f passes.
- **The Firecracker jailer.** It needs `chroot` and id changes that a job does not have.
- **A device grant through the OCI spec.** crun's bind branch does not use the spec's mode and owner (section 3).
- **The agent changing the node's mode.** The host's devices are hostkeeper's; the agent only reads them.
- **virtio-fs for the guest's files.** It needs a daemon of its own. A read-only block image needs nothing.
- **gVisor.** It replaces the kernel that the suites must test against.
- **A guest network.** No suite needs one. The guest's loopback is enough.
- **Snapshots to make the boot shorter.** They need `userfaultfd` or a restore from a file, and nothing has shown
  that the boot is too slow.
- **A guest cap before a measurement.** Section 2.5: the cap comes from step c, or not at all.
