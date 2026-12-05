# The released agent with jobs, as an ordinary farm job, without root

Status: **Designed, not built.** A design for review before any of it is filed as work. It changes
nothing yet.

The black-box test of the released agent (`docs/release.md`, "The black-box test of the released
agent") runs the agent with `--no-jobs`, because a farm job has no root and the agent's job runtime
is built for a root agent. So no black-box test holds the job side of the agent: mount providers,
`providers_down`, slots, containers. This page shows how the released agent, with jobs, runs inside
one farm job with no host root and no change to how ordinary jobs run.

How claims are marked:

- **Read** means checked against the code on `main`, with the file named.
- **Measured** means a run recorded what happened, and the record is named.
- **Kernel** means Linux behaviour as documented. It has not been run on a farm node.
- **UNVERIFIED** means nobody has checked it. The first farm runs (section 5) check these claims.

## 1. The two questions, answered

**Can black-box tests run without root?** Yes. They never need root on the host. The agent and
`crun` need to be root *of a user namespace*: they map many ids, mount `/proc` and overlays, and
manage cgroups, all inside namespaces that the host's kernel bounds. Today a farm job is uid 1000
with no capabilities, 65536 ids, masked `/proc` paths and a read-only cgroup tree, so the agent
cannot run jobs in it. A test that only mounts FUSE in a namespace of its own needs much less:
just the `/dev/fuse` node (komira-ai/jobscheduler#1322, komira-ai/jobscheduler#1412). One opt-in
job capability, described below, gives the agent's case what it needs. It is still not host root,
and ordinary jobs keep exactly what they have today.

**Does running in a container with chroot make it not matter?** No. chroot is not available, and it
would not help if it were. The pinned seccomp filter refuses `chroot` to a job without
`CAP_SYS_CHROOT`, and a job holds no capability (Read: `crates/js-contain/src/oci/hardening.rs`, the
`chroot` entry of `seccomp.json`). chroot changes only which directory is `/`. It gives no ids, no
mounts and no cgroups, and those are what stop the agent. The farm job is already a container with
its own root, which `crun` makes with `pivot_root`. A mount namespace plus `pivot_root` does
everything chroot would. What matters is what the container lets its process do *inside its own
user namespace*, and that is what this design changes for jobs that ask.

## 2. The end state

- A job may ask for one more capability, the **nested runtime**: the optional, additive field
  `Constraints.nested_runtime`. Admission adds the capability key `nested-runtime=true` to the job's
  requirements. Placement then puts the job only on hosts whose agent reports that key. The job's
  start carries `nested_runtime`. This is the same wiring komira-ai/jobscheduler#1412 uses for
  `fuse_device`.
- A host offers that capability only when its operator starts the agent with
  `--allow-nested-runtime-jobs`. The agent reports `nested-runtime` only when its start probe passes
  (section 3.6). Without the flag, a start that asks for the capability is refused with
  `nested-runtime-not-allowed` and creates nothing.
- Inside such a job, the **released** `js-agent` runs in a new mode, `--sandbox`. It runs real jobs
  through the distribution's `crun`, with its whole job path: image pull and unpack, overlays, slots,
  leases, cgroups, mount roots, the mount provider client and heartbeats. It talks only to stand-ins
  that run in the same farm job:
  - a stand-in lease server;
  - `js-fake-mount-provider` with a directory root, or a FUSE root when the job also asks for
    `fuse_device`;
  - a facts file and certificates that the driver writes in place of hostkeeper's;
  - a fixed OCI image that the driver serves on loopback.

  The agent under test never runs beside a real tierstore, js-lease-server or hostkeeper.
- The contract suites of the agent's job side become `blackbox_test` targets that run this way on
  the farm (section 6).
- Ordinary jobs are unchanged: the same uid 1000, no capabilities, 65536 ids, masked paths,
  read-only cgroup tree, filter and network. A test proves that their `config.json` does not change
  by a byte (task 2).

## 3. How it works, blocker by blocker

The table below starts from what a job gets today (Read: `crates/js-contain/src/oci/spec.rs`,
`hardening.rs`, `mod.rs`):

| | An ordinary job, today | A nested-runtime job |
|---|---|---|
| process user | container uid 1000 (`ACTION_ID`) | container uid 0 |
| capabilities, all five sets | none (`CAP_SYS_ADMIN` alone with `fuse`) | the helper container's eleven (`CAPABILITIES`) plus `CAP_SYS_ADMIN`, all of its own user namespace |
| seccomp | the pinned profile resolved for no capability | the same pinned profile and hash, resolved for that set |
| `noNewPrivileges` | on | on |
| ids mapped | 0..65535 onto the job user's range | 0..65535 onto the same range, and 65536..131071 onto a second, reserved block |
| masked and read-only paths | the twelve and the six of containers/common | none |
| `/sys/fs/cgroup` | private cgroup namespace, read-only | private cgroup namespace, writable, its root (`<lease>/ctr`) owned by the job's root |
| network | loopback only | loopback only |
| host mounts, GPUs, `fuse` (the `CAP_SYS_ADMIN` mode) | as asked | refused with `nested_runtime` |
| `fuse_device` (komira-ai/jobscheduler#1412) | as asked | as asked |

### 3.1 Ids (B2, B4, B6)

**The blockers.** Without `CAP_SETUID` and `CAP_SETGID` in the parent namespace, a process can map
only its own id into a child namespace (Kernel). The setuid `newuidmap` and `newgidmap` give it
nothing, because the job runs with `noNewPrivileges` (Read: `spec.rs`,
`.no_new_privileges(true)`). The agent drops `crun` to `--job-user` and maps through those tools
(Read: `crates/js-contain/src/oci/crun.rs`, `JobDrop`; `crun_host.rs` checks for the tools). A job
namespace holds exactly 65536 ids (Read: `DaemonIds::ACTION_SIZE`, `oci/mod.rs`). The agent inside
needs its own id, one block of 65536 for its jobs' namespaces, and a setup namespace that maps both
(Read: `setup_mappings` maps 65537 ids).

**The mechanism.**

- A nested-runtime job runs as container uid 0 with `CAP_SETUID` and `CAP_SETGID` among its
  capabilities. It can then write the full `uid_map` of a child namespace itself, from ids its own
  namespace maps, with no setuid tool (Kernel).
- Its namespace maps 131072 ids in two blocks:
  - **0..65535** onto the job user's ordinary range, as every job's namespace is mapped. So the
    job's own image, rootfs and overlay work exactly as for any job.
  - **65536..131071** onto a reserved block. That is a second `/etc/subuid` and `/etc/subgid` entry
    of the job user, 65536 ids, disjoint from the first. The agent refuses
    `--allow-nested-runtime-jobs` at start unless both files hold that block.
- In `--sandbox` the agent takes no `--job-user` and never drops: `JobDrop::new` is already `None`
  for a non-root daemon (Read: `crun.rs`), and in `--sandbox` the same holds for uid 0. `crun` runs
  as the agent, root of the job's namespace.
- The agent reads its subordinate block from its own `/proc/self/uid_map`, as the ids 65536..131071
  of its namespace, and not from `/etc/subuid`. Its jobs' namespaces map container 0..65535 onto that
  block, and its setup namespace maps id 0 (itself) and the block. That is the same layout a host
  has, one level down.
- So the agent under test uses the production id layout unchanged: 65536 ids per job namespace,
  container uid 1000. A sandbox with fewer ids would not test the layout that a past fault lived in.
  Inside the inner jobs, files of the stand-in provider owned by uid 1000 of the outer namespace are
  unmapped, as tierstore's files are to a job on a real host.

### 3.2 The start check (B3)

**The blocker.** `require_host_namespaces` refuses an agent whose `/proc` is not the host's. It
compares `/proc/self/ns/{pid,mnt}` with pid 1's, wants pid 2 to be `kthreadd` and wants pid 1 in the
root cgroup. Inside a job the last two always fail. It runs at two sites: `Integrity::start` (Read:
`crates/js-agent/src/integrity/mod.rs`) and the start claims (Read:
`crates/js-agent/src/platform/linux/claims.rs`).

**The mechanism.** `--sandbox` keeps the namespace-link half, because the agent must still see its
jobs' processes and mounts, and in a sandbox pid 1 is the job's init. It replaces the two host-only
facts with the opposite one: the agent refuses `--sandbox` when its `/proc/self/uid_map` is the
initial namespace's (`0 0 4294967295`). So `--sandbox` cannot run on a real host by mistake. Both
call sites take this check. The post-job checks stay: they read only the agent's own `/proc` and
mount table. A check that cannot work in a sandbox is named in task 3 and refused by name, never
skipped silently.

### 3.3 Cgroups (B5)

**The blocker.** The agent's delegate step (Read: `crates/js-contain/src/delegate.rs`,
`delegate_in`) does four things:

1. makes `supervisor` and moves every process there;
2. writes `+cpu +memory +pids` to `cgroup.subtree_control`;
3. writes `memory.min` and `cpu.weight` on the supervisor;
4. makes `actions`.

A job's `/sys/fs/cgroup` is mounted read-only (Read: `spec.rs`, the `cgroup` mount with `ro`).

**The mechanism.**

- A nested-runtime job gets `/sys/fs/cgroup` read-write. Its cgroup namespace's root is
  `<lease>/ctr`.
- The lease already enables `+cpu +memory +pids` for `ctr` (Read: `crates/js-contain/src/cgroup.rs`,
  `SUBTREE`), so `ctr` is offered the three controllers the agent wants.
- `ctr` and its `cgroup.procs`, `cgroup.threads` and `cgroup.subtree_control` must be owned by the
  job's root, the same file set as `JOB_OWNED_FILES`. `crun` may already give a container's cgroup to
  the root of its namespace (UNVERIFIED). If it does not, the outer agent does it as it hands the
  lease over.
- The job cannot raise its own lease's limits. Those files sit in `<lease>`, above its namespace's
  root, and are not given to it (Kernel: cgroup v2 delegation).
- In `--sandbox` the agent runs `delegate_in` on its namespace's root. Today `delegate_in` refuses a
  root of `/` (`DelegateError::RootCgroup`), and in the job's cgroup namespace `/proc/self/cgroup`
  reads `0::/`. So `--sandbox` lets the namespace's root stand in for the unit's cgroup, and only
  there (task 3).
- It writes `memory.min` and `cpu.weight` on its supervisor, as on a host. `memory.min` is a
  protection, not a limit. It never writes `memory.max` on `actions` (B14). Its booking on the outer
  host is the job's booking, as for any job.

### 3.4 `/proc` and `/sys` (B7)

**The blocker.** The kernel refuses a new `proc` or `sysfs` mount in a namespace whose existing one
is not fully visible. The job's masked paths are mounts over parts of `/proc` and `/sys`, so the
inner `crun` cannot mount `/proc` for its jobs (Kernel: `mount_too_revealing`; UNVERIFIED on the
farm). The inner jobs' own `/sys` mount is read-only (Read: `spec.rs`), which a read-only outer
`/sys` allows.

**The mechanism.** A nested-runtime job gets no masked and no read-only paths, as a host job
already does (Read: `crates/js-contain/src/oci/host_spec.rs`, `.masked_paths(Vec::new())`). The
inner agent's jobs get the full masked set again, from its own `config.json`.

### 3.5 Images (B9)

**The blocker.** The farm job has loopback only, and the farm's flags name remote registries.

**The mechanism.**

- The driver serves one fixed OCI image on `127.0.0.1`.
- The agent takes it with `--image-allow-loopback`, an existing flag of the crun runtime that pulls
  over plain HTTP from the host's own loopback (Read: `crates/js-agent/src/lib.rs`, the flag table).
- The agent unpacks the layers with its helper containers, which hold the eleven capabilities in a
  namespace of their own, as on a host. A child namespace starts with every capability, but it
  inherits the job's bounding set, which caps what a later `execve` gains (Kernel). The helpers'
  eleven are inside the job's set, so they keep them.
- The overlay's upper and work directories cannot be on overlayfs, and the job's own root is an
  overlay. So the driver mounts a tmpfs for the agent's state, scratch and image roots. The job may
  mount tmpfs as root of its namespace. The tmpfs pages are charged to the job's cgroup.
- `--scratch-quota` (XFS project quota) is refused in `--sandbox`.
- The job's image must also hold the distribution's `crun` at `/usr/bin/crun`, with its libraries.
  It is added to the `blackbox_test` packages, pinned by URL, SHA-256 and size as the agent's
  package is. Which libraries the base image lacks is UNVERIFIED. The path matters: AppArmor attaches
  the `crun` profile by path, and a copy elsewhere is refused a user namespace (Measured on the hosted
  runner: `docs/design/agent-privilege.md`, control (b)).

### 3.6 Stand-ins and roots (B10)

**The blocker.** The farm's flags name tierstore's roots under `/run/tierstore/fs`, its socket and
its user. None of these exist in a job, and the rule is stand-ins only.

**The mechanism.**

- `js-fake-mount-provider` serves the provider socket with a directory root under the driver's
  tmpfs. Its root refuses listing as tierstore's does, while lookups beneath it answer.
- The flags keep their shape (`--mount-root-ro`, `--mount-root`, `--mount-provider`,
  `--mount-provider-user`), with the driver's paths in place of the farm's.
- The provider's user is a line the driver adds to the job's `/etc/passwd`. Root of its namespace
  may write the file. An ordinary job may not.
- A FUSE root, needed for the kernel's wait state on a dead mount, needs the job to also ask for
  `fuse_device` (komira-ai/jobscheduler#1412).
- `--egress` is `none` in `--sandbox`, and `--host-port`, `--allow-fuse-jobs`, GPUs and
  `--allow-container-engine` are refused there. Each needs the initial network namespace, `setns`
  as host root, or a device.

**The stand-in lease server.** No stand-in lease server exists today. The conformance suite has a
fake *agent* and an in-process rig (Read: `crates/js-conformance/src/agent/fake.rs`,
`tests/real_agent.rs`). The black-box test runs this repository's real js-lease-server in the
driver's process (Read: `crates/js-blackbox/tests/bin/driver/server.rs`). The jobs mode needs a
program of its own, in the manner of `js-fake-mount-provider`, with four parts:

- it speaks the agent API over TLS on loopback;
- it places the jobs a control socket scripts;
- it records every heartbeat (`providers_down` included) and every result for the driver to read;
- it can be cut, restarted and made to place the same job again.

This is task 4.

**The start probe.** With `--allow-nested-runtime-jobs` the outer agent reports `nested-runtime`
only when the host has the reserved id block and the kernel and AppArmor let a probe container do
what section 3.1 needs. The probe maps 131072 ids, makes a 65536-id child namespace and mounts
`proc` in it. Otherwise the agent warns at start, naming what failed, and reports nothing. This is
the same shape as `fuse-jobs` (Read: `crates/js-agent/src/contract/container.rs`).

The probe is not a second check of the reserved block. The block is configuration, checked once at
start. The probe checks the kernel and AppArmor policy of each host, which configuration cannot
show. Without it, a host whose policy refuses the nested namespace would take these jobs and fail
every one. The `--sandbox` refusal in the initial namespace (section 3.2) is not a runtime gate
either. It is what keeps a mode that drops the host checks from ever running as a host's agent.

## 4. What an opted-in job can do, and why that is safe on a shared node

**What it gains.** All of these are inside its own user, mount, pid, cgroup and network namespaces:

- map the 131072 ids of its namespace into child namespaces;
- mount the file systems the kernel allows a user namespace's root: tmpfs, proc, sysfs, overlay,
  and FUSE when it also has the device;
- make cgroups below its own cgroup and enable the three controllers there;
- read the files the masks used to hide;
- call what the filter allows with `CAP_SYS_ADMIN`: `setns`, `sethostname`, `bpf`,
  `perf_event_open` and others;
- change the settings of its own network namespace;
- act as owner of any file whose owner is one of its mapped ids.

**What still bounds it.** These are Kernel claims unless a file is named:

- It holds no capability in the host's user namespace. The kernel checks capabilities for module
  loading, host sysctls, raw devices, mounts in the host's namespaces and `open_by_handle_at`
  against the host's namespace, and the filter keeps `init_module`, `iopl`, `clock_settime` and
  `open_by_handle_at` refused for the capability set it is resolved for (Read: `seccomp.json`).
- A capability in its namespace gives nothing over a file whose owner is not mapped there: host
  root, tierstore, the job user itself and the agent.
- `/proc/sysrq-trigger`, global `/proc/sys` entries and `/proc/kcore` belong to host root, who is
  unmapped, so unmasking makes them visible but neither writable nor readable beyond their
  "others" bits. What it can newly read is host-wide information files such as
  `/proc/timer_list`.
- `noNewPrivileges`, loopback-only networking, the device cgroup (no device but those asked),
  `pids.max` and the lease's limits stay.

**What is new risk, said plainly.**

- **Kernel surface.** As with the `fuse` mode (`docs/design/agent-privilege.md`, section 8), a
  capability of a user namespace reaches more kernel code than a plain job does. A kernel bug there
  is a way to the host. That is why the capability is per host, behind its operator's flag, and
  placed only by its key. A host that runs code its operator does not trust is not started with the
  flag.
- **The shared range.** Its container root is the first id of the job user's ordinary range. Every
  job's container ids are in that range: ordinary jobs run as `sub_uid + 1000`, and the image
  store's published directories belong to `sub_uid` (Read: `docs/design/agent-privilege.md`, the
  unpack row). So this job can write such files *if it can reach them*. It cannot reach them by
  path, because its mount namespace holds only its own root, overlay and scratch, and the old root
  is gone after `pivot_root`. It cannot reach them by handle, because `open_by_handle_at` needs
  `CAP_DAC_READ_SEARCH` of the host's namespace. It cannot reach another job's processes, because
  its pid namespace shows only its own. The design refuses host mounts and GPUs with the capability
  so that no shared host path is bound into it.
  - This is the same separation ordinary jobs already rely on. Jobs share one host identity by
    decision (`docs/design/agent-privilege.md`, "Residual risk: one identity for all jobs").
  - The difference is that this job's root holds `CAP_DAC_OVERRIDE` over that identity, where an
    ordinary job's uid 1000 holds nothing.
  - Task 2's negative tests prove it cannot reach the store or another job's scratch.
  - If the owner wants uid separation as well, a later step maps the job onto the reserved block
    only and gives it its rootfs through an id-mapped mount (`docs/design/job-rootfs.md`,
    `Mount.id_mapping`). That is not part of this design.
- **Booking.** The agent inside sees the host's `/proc/meminfo` and CPU count and reports them to
  its stand-in server. That number goes nowhere but the test. The job itself is booked and contained
  as any job is. No suite may assert on the inner agent's host memory, except the host-reading suite,
  which mounts a fixture over `/proc/meminfo` on purpose.

## 5. The AppArmor point, and the first farm runs

**What is already known.**

- That the farm's nodes run Ubuntu 24.04 is UNVERIFIED: the repository says so of the images it
  builds for elastic providers (`docs/runbooks/machine-images.md`), not of the farm. The restriction
  `kernel.apparmor_restrict_unprivileged_userns=1` is that release's default (Read:
  `docs/design/agent-privilege.md`). The farm's own value is UNVERIFIED.
- `kernel.unprivileged_userns_clone` is a Debian sysctl that the repository never reads. Whether the
  farm's kernel has it does not matter to this design.
- The kernel version of the farm's nodes is UNVERIFIED.
- The host's `/dev/fuse` mode is UNVERIFIED. A job's `/dev/fuse` is a node of its own, `0666`
  (komira-ai/jobscheduler#1412).
- The job's AppArmor label is not set by us: no spec builder of js-contain sets `process.apparmorProfile` (Read:
  `spec.rs`, `host_spec.rs`, `helper.rs`). `crates/js-agent/src/crun_host.rs`, `apparmor`, is the
  agent's start check that a `crun` profile is loaded. It does not set a label.
- So a job runs under whatever label `crun` runs under. On Ubuntu that is the distribution's
  `profile crun /usr/bin/crun flags=(unconfined)` with `userns,`, and children keep that label
  (Measured on the hosted runner with the restriction on: `crates/js-contain/tests/egress_spike`,
  `a2_inner_unshare_works_with_the_restriction_on_under_the_shipped_crun_profile`).
- Measured on the farm (komira-ai/jobscheduler#1322): in a `blackbox_test` job as uid 1000 with no
  capability, `unshare(CLONE_NEWUSER | CLONE_NEWNS)`, the `setgroups`, `uid_map` and `gid_map`
  writes, and a `mount(MS_REC | MS_PRIVATE)` of `/` in the new namespace all succeeded. So the
  restriction did not strip the new namespace's capabilities, and the job's label grants `userns`.
- Not yet measured on the farm:
  - the label's name;
  - a mount of `proc` or `cgroup2`;
  - a multi-id map, which needs the capability;
  - a nested `crun`.

**Probe P0, on today's farm, before any product change.** A `blackbox_test` whose Rust driver
prints, and holds to fixed expectations, the following:

- `/proc/self/attr/apparmor/current`;
- the restriction's value and the kernel release;
- `CapEff`, `NoNewPrivs`, `Seccomp` and `uid_map`;
- then, in a one-id user, mount and pid namespace of its own:
  - a tmpfs mount (expected to work);
  - a `proc` mount (expected `EPERM` while the job's paths are masked);
  - a second user namespace inside the first (expected to work).

Each line is `PASS` or `FAIL` with the errno. This turns the inheritance claim and the farm's
values from UNVERIFIED into Measured.

**Probe P1, the first run of a nested-runtime job.** P1 runs after tasks 1 and 2 merge and an
operator turns the flag on for one pool. The same driver asks for `nested_runtime` and expects, in
order:

1. a 65536-id child map written without `newuidmap`;
2. `proc` mounted in a child pid namespace;
3. a child cgroup with `+memory` enabled;
4. `/usr/bin/crun run` of a one-file image, ending 0;
5. the negative checks of task 2, run on the farm: the image store and another job's scratch
   unreachable, `/proc/sysrq-trigger` not writable, only `lo` seen.

**If P0 or P1 fails.** Each failure names its step, and the step decides the next move:

| Fails at | Means | Then |
|---|---|---|
| the label is `unconfined` or `unprivileged_userns`, or a child namespace has no capabilities | the job does not inherit `crun`'s grant on the farm | the nested-runtime job is given an explicit `process.apparmorProfile`: a profile with `userns,` that the package ships and the host's set-up loads (Measured green on the hosted runner: `a3_job_profile_with_userns_works_with_the_restriction_on`). Loading it on the farm is an operator step, not this design's |
| `exec` of the inner `/usr/bin/crun` loses the grant | the profile is not re-attached at the inner path | the same explicit profile, which then covers the job's whole tree |
| `proc` mount with the paths unmasked | the kernel's visibility check is stricter than this page says | the design stops here: no nested-runtime job is offered, and this page is revised |
| cgroup writes | `ctr` is not given to the job's root | the outer agent hands over `ctr`'s files itself (section 3.3) |
| a child map with the capability | the filter or the kernel refuses `uid_map` writes | the design stops here and this page is revised |

Relaxing the restriction's sysctl on a node is never the fallback. It weakens every process on the
node, and it is the owner's decision alone (`docs/design/agent-privilege.md`).

## 6. Order of work

Each task is one pull request, and each starts with a test that fails before the change.

**0. Probe P0.**
- *Change:* a `blackbox_test` target with a Rust driver, run on today's farm. No product change.
- *First red test:* the driver's own unit test that a missing `CapEff` line or an unexpected `proc`
  mount result is reported `FAIL`, not passed.
- *Unblocks:* nothing on its own. It turns section 5's UNVERIFIED lines into Measured before tasks
  1 and 2 are built on them.

**1. The wire and placement.**
- *Change:* `Constraints.nested_runtime` (an additive optional field), the capability key
  `nested-runtime`, admission and placement, `nested_runtime` in the start, and
  `nested-runtime-not-allowed`.
- *Refused combinations:* with `isolation = host`, native jobs, `fuse`, host mounts and GPUs.
  `fuse_device` is allowed with it.
- *First red tests:*
  - a job that asks has the requirement, and one that does not, does not;
  - placement puts it only on a host that reports the key;
  - each refused combination is refused by name, and `fuse_device` with it is accepted;
  - the previous release's reader ignores the new field (B8).
- *Unblocks:* nothing on its own.

**2. The container.**
- *Change:* `ContainerSpec::nested_runtime` in js-contain:
  - uid 0, and the capability set and resolved filter of section 3;
  - the two-block id map;
  - no masked paths, and a writable cgroup tree with `ctr` given to the job's root;
  - the host flag `--allow-nested-runtime-jobs`, its check of the reserved block and the start probe.
- *First red tests:*
  - a golden `config.json` of a nested-runtime job;
  - **an ordinary job's `config.json` byte-equal to today's golden**;
  - the flag refused at start without the reserved block.
- *Red tests on the hosted Linux runner, in the crun-runtime workflow:* a nested-runtime job
  - writes a 65536-id child map;
  - mounts `proc` in a child pid namespace;
  - enables `+memory` in a child cgroup;
  - runs `/usr/bin/crun run`.
- *Negative tests:* the same job
  - cannot open the image store or a second job's scratch;
  - cannot write `/proc/sysrq-trigger` or a global sysctl;
  - cannot load a module;
  - sees only `lo`.
- *Unblocks:* P1.

**3. The agent's `--sandbox` mode.**
- *Change:*
  - the start check of section 3.2 at both call sites;
  - no `--job-user`, and crun run as the agent;
  - the subordinate block from `/proc/self/uid_map`;
  - the `crun_host` pieces that do not apply (`newuidmap`, the subuid files, the loaded-profile
    list) replaced by the body of section 3.6's probe, run by the agent in `--sandbox` against
    itself;
  - `delegate_in` taking the namespace's root, which it refuses today;
  - roots on a tmpfs;
  - the refused flags of sections 3.5 and 3.6.
- *First red tests:*
  - `--sandbox` refused when `uid_map` is the initial namespace's;
  - each refused flag refused by name;
  - the subordinate block read from a fixture `uid_map`, and refused when the map holds fewer than
    131072 ids;
  - `delegate_in` given a cgroup root of `/` in `--sandbox`, which fails with `RootCgroup` today,
    and still refused outside `--sandbox`.
- *Red test on the hosted runner:* an agent in `--sandbox`, in a user namespace made by the test
  with 131072 ids, runs one job to `ENDED` exit 0 against the conformance rig.
- *Unblocks:* with task 4, every jobs-mode scenario.

**4. The stand-in lease server and the jobs mode of the driver.**
- *Change:*
  - a stand-in lease server program (section 3.6);
  - the driver's jobs mode: the tmpfs, the loopback image, the provider stand-in, the `crun`
    package and the jobs flags;
  - the target asks for `nested_runtime` through `blackbox_test`'s execution properties.
- *First red test:* scenario J2, one placed job reaching `ENDED` exit 0, which is `FAIL` while the
  agent runs `--no-jobs`.
- *Unblocks:* the three suites below, once P1 has passed.

**5. The suites**, each in its own pull request:

- **The mount-provider contract suite.** It covers per-slot reads of a tree the slot's uid does not
  own, re-preparing after a provider restart, the classes of the provider's answers, path shapes,
  and the same job placed again after a refusal. It needs tasks 1 to 4. Its dead-mount scenario
  also needs `fuse_device`.
- **The provider-down suite.** It covers the heartbeat's `providers_down` clearing after a hung,
  failing or idle FUSE root serves again, with jobs then taken. It needs tasks 1 to 4 and
  `fuse_device`, for the kernel's wait state on a FUSE root.
- **The host-reading suite.**
  - *Memory reading:* the reported host memory from fixture `/proc/meminfo` and `memory.stat` files
    mounted over the real ones in a mount namespace of the test's own. A one-id namespace may do
    that today. Whether it needs the agent's job side at all, or runs against `--no-jobs`, is
    UNVERIFIED and is the first thing that pull request checks.
  - *Slice containment:* needs real systemd and a root-owned slice. It does not fit this runner and
    is not part of this design.

**Outside this repository, and not part of this design's pull requests:**

- `blackbox_test` passing the property (komira-ai/buildrules);
- the farm's frontend passing it on, as komira-ai/kbf#2483 does for `fuse-device`;
- an operator adding the reserved block and the flag to one pool's hosts. Section 3.1 says what the
  block is.

## 7. Open questions for the owner

1. The existing `--no-jobs` black-box test runs this repository's real js-lease-server in its own
   process. This design keeps the jobs mode on stand-ins only. Should the `--no-jobs` scenarios move
   to the stand-in lease server of task 4 too?
2. Section 4's shared range: is mount-namespace separation, which ordinary jobs already rely on,
   enough for a job whose root holds capabilities over that range? Or should the id-mapped rootfs
   on the reserved block alone come first?
