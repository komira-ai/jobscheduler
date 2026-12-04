# The FUSE test environments (`--allow-fuse-device`, `--allow-fuse-jobs`)

A test of a FUSE file system needs to mount one, and a contained job cannot: its container has no
`/dev/fuse` and no capability. An operator can opt a host in to one or both of two modes, each with
its own flag and its own key:

- **The device alone** (`--allow-fuse-device`, key `fuse-device`): the job is given `/dev/fuse` and
  nothing else. It holds no capability and has the seccomp filter of a plain job; it mounts FUSE in
  a user and mount namespace it makes itself. This is the mode for a test that mounts a FUSE file
  system and needs no more, such as a black-box test of a FUSE client.
- **The device and a capability** (`--allow-fuse-jobs`, keys `fuse-jobs` and `fuse-uring`): the job
  is also given `CAP_SYS_ADMIN` in its own user namespace and the io_uring system calls. This is the
  farm's privileged-test environment for kernel tests of FUSE.

Neither is `isolation = host` ([host-jobs.md](host-jobs.md)): the host is not tainted, the job does
not run as root, and it has no network.

## The device alone

A start with `fuse_device` set, on an agent started with `--allow-fuse-device`, runs the job in its
usual container with one difference: `/dev/fuse` (character device 10:229, mode 0666) is in the
job's `/dev`, and the device cgroup allows the job to read and write it. The capability sets stay
empty, the seccomp filter is the one every plain job has, `noNewPrivileges` stays set, and the
network stays `none`.

The job mounts the file system in namespaces of its own: it calls `unshare(CLONE_NEWUSER |
CLONE_NEWNS)` (which the plain filter allows and which needs no capability), opens `/dev/fuse` in
the new user namespace (the kernel checks that the descriptor was opened in the namespace that
mounts), and calls `mount(2)` with an `fd=` option naming that descriptor. `unshare -r -m` does the
first step from a shell. The setuid `fusermount3` is not a route, as `noNewPrivileges` is set.

What the job gains is the device: a FUSE file system it serves itself, mounted where only its own
processes see it. A kernel bug in FUSE is a way to the host, as it is for any host that lets an
unprivileged user mount FUSE (most distributions do, through `fusermount3`). The device alone does
not widen the kernel's surface beyond that, so it may go on a general pool's hosts.

A start that sets both `fuse` and `fuse_device`, or `fuse_device` with `isolation = host`, is
refused as invalid (`field: fuse_device`). A job submitted with `fuseDevice` and `isolation = host`,
or one that runs natively, is refused at submit (`field: spec.constraints.fuseDevice`).

## The device and a capability

A start with `fuse` set, on an agent that allows it, runs the job in its usual container with three
differences:

- **The device.** `/dev/fuse` (character device 10:229, mode 0666) is in the job's `/dev`, and the
  device cgroup allows the job to read and write it.
- **One capability.** `CAP_SYS_ADMIN` is in all five of the process's capability sets. It is a
  capability of the container's own user namespace: the job's ids map to the job user's
  subordinate ids, and `crun` runs as the non-root job user. It gives the job power over its own
  namespaces (it can mount a FUSE file system, and any other type a user namespace may mount, and
  undo the masked and read-only paths of its own mount namespace) and none over the host's.
- **io_uring.** The seccomp filter is the pinned profile resolved for `CAP_SYS_ADMIN`, and the
  three io_uring system calls (`io_uring_setup`, `io_uring_enter`, `io_uring_register`) are
  allowed on top of it, so a FUSE file system can use FUSE over io_uring.

Everything else is unchanged: no host root; the network stays `none`; `noNewPrivileges` stays set
(so the setuid `fusermount3` is not a route: the job mounts with `mount(2)` and an `fd=` option
naming the descriptor it opened on `/dev/fuse`); the namespaces, the cgroup limits and the
mounts are set up as before. A job that asks for the device with `isolation = host` is refused:
a host container sees the host's own devices.

The capability lets the job reach more of the kernel than a plain job (mounts, its network
namespace's settings, `bpf` and `perf_event_open` under the kernel's own sysctls), and a kernel bug
there is a way to the host. Start a host with `--allow-fuse-jobs` only where every job that can be
placed on it is trusted as much as a kernel test is: a pool kept for kernel tests, pinned by
`fuse-jobs`. docs/design/agent-privilege.md ("The FUSE device") gives the argument.

## What the host needs

| Need | For | How |
|---|---|---|
| Kernel 4.18 or newer | `fuse-device` | The agent reads `/proc/sys/kernel/osrelease`. 4.18 is the first kernel that lets a user namespace mount FUSE. |
| Kernel 6.14 or newer | `fuse-jobs` | The agent reads `/proc/sys/kernel/osrelease`. |
| `/dev/fuse` is the FUSE device (char 10:229) | `fuse-device`, `fuse-jobs` | The `fuse` module loaded or built in. |
| `fuse.enable_uring=1` | `fuse-uring` | On the kernel command line, set at boot by the node image (hostkeeper). Never at runtime. |
| `kernel.io_uring_disabled=0` | `fuse-uring` | The sysctl's default; a node image that sets it to 1 or 2 turns io_uring off. |

A kernel without the `enable_uring` parameter counts as off. A kernel without the
`io_uring_disabled` sysctl counts as on.

## Opting a host in

For the device alone, add the line `--allow-fuse-device` to `/etc/js-agent/flags` and restart the
agent service. Like `--allow-fuse-jobs` below, it is Linux only and is taken with the `crun`
runtime only. When the kernel and `/dev/fuse` are right, the agent's hello carries
`fuse-device=true`; when not, the agent still starts, logs `--allow-fuse-device: fuse-device is not
reported: ...` naming what is missing, and does not report the key. An agent started without the
flag refuses a start with `fuse_device` (`fuse-device-not-allowed`), creating nothing.
`--capability fuse-device=...` is refused as a detected key. The two flags are independent: a host
may carry either or both.

For the device and a capability, add the line `--allow-fuse-jobs` to `/etc/js-agent/flags` and restart the agent service. The flag
is Linux only and is taken with the `crun` runtime only: `js-agent` refuses it at start with
`--allow-container-engine`, which has no way to give a job the device.

The agent then checks the host. When the kernel and `/dev/fuse` are right, its hello carries
`fuse-jobs=true`; when the `enable_uring` parameter is also on and `kernel.io_uring_disabled` is
0, it carries `fuse-uring=true` as well (never `fuse-uring` without `fuse-jobs`). When a condition
fails, the agent still starts, logs a warning that names what is missing
(`--allow-fuse-jobs: fuse-jobs is not reported: ...` or `--allow-fuse-jobs: fuse-uring is not
reported: ...`), and does not report that key. A host that does not report `fuse-jobs` refuses a
start with `fuse` (`fuse-jobs-not-allowed`), creating nothing.

`--capability fuse-jobs=...` and `--capability fuse-uring=...` are refused as detected keys: only
the checks above set them.

## Asking for it, and pinning a pool to such hosts

A job asks for the device alone with the job API's `spec.constraints.fuseDevice = true`
(`--spec.constraints.fuse-device true` on `js job submit` and `js job run`). The server records it
as the job's requirement of the `fuse-device` key, so the scheduler places the job only on a host
whose hello reported `fuse-device=true`; until such a host joins, the job waits in the queue. The
start the agent receives carries `fuse_device`. A pool that must hold only such hosts names
`fuse-device = "true"` in its `[capabilities]` table.

For the capability mode, a test asks for the environment with the platform or exec properties `fuse-jobs=true` and, for a
case that needs FUSE over io_uring, `fuse-uring=true`. `js_caps::Request::from_platform` reads
them as it reads the other capability keys, so the scheduler places the job on a host whose hello
reported the keys, and on no other. The start the agent receives carries `fuse`.

A pool that must hold only such hosts names `fuse-jobs = "true"` in its `[capabilities]` table
(see [farm-node-enroll.md](farm-node-enroll.md)). A host that joins it without reporting the key
is refused `below-floor`: give it the flag, a kernel of 6.14 or newer, and a restart.

The job API (`JobSpec`) has no field to ask for the capability mode, so a server sends `fuse` to
no host; the agent side, the host keys and the container of that mode are in place and tested.

## The farm smoke test

The ignored tests in `crates/js-agent/tests/crun_runtime/fuse.rs` show the environments on a real
host:

- `a_device_only_job_mounts_fuse_in_a_namespace_of_its_own_without_a_capability` runs a busybox job
  with `fuse_device`: it sees `/dev/fuse` as 10:229, holds no capability, has `NoNewPrivs`, sees
  only `lo`, makes a user and mount namespace with `unshare`, mounts a FUSE file system there and
  reads the kernel's `FUSE_INIT` request. A second run without it sees no device and cannot mount.
- `this_host_offers_the_fuse_device_alone` runs the agent's own check of the device alone on the
  host and asserts the host offers `fuse-device`. Both need what the target needs plus `/dev/fuse`, so the
  `js-agent-crun-runtime` workflow runs them.
- `a_fuse_job_mounts_fuse_in_its_own_namespace_and_reads_init` runs a busybox job with `fuse`:
  it sees `/dev/fuse` as 10:229, holds `CAP_SYS_ADMIN` and `NoNewPrivs`, sees only `lo`, mounts
  a FUSE file system on its own and reads the kernel's `FUSE_INIT` request from the descriptor.
  A second run without `fuse` sees no device, holds no capability and cannot mount. It needs
  what the target needs plus `/dev/fuse`, so the `js-agent-crun-runtime` workflow runs it.
- `this_host_offers_fuse_jobs` runs the agent's own check on the host and asserts the host
  offers `fuse-jobs`; it prints the `fuse-uring` answer without asserting it. It needs kernel
  6.14 or newer; the workflow's runners have 6.8, so it skips the test by name.

To run them on a farm node: cordon the node ([cordon-a-node.md](cordon-a-node.md)), build the
target (`cargo test -p js-agent --test crun_runtime --locked --no-run`), run the target's binary
as root in a `Delegate=yes` unit with the job user and image the workflow gives it (the
workflow's step "Run the conformance suite over CrunRuntime in a Delegate=yes unit, as root"
shows the command), with `--include-ignored` replaced by `--ignored --exact` and the tests'
full names (`fuse::a_device_only_job_mounts_fuse_in_a_namespace_of_its_own_without_a_capability`,
`fuse::this_host_offers_the_fuse_device_alone`,
`fuse::a_fuse_job_mounts_fuse_in_its_own_namespace_and_reads_init`,
`fuse::this_host_offers_fuse_jobs`) as the filters. `cargo xtask crun-tests` runs js-contain's
`crun_root` target, not this one, so it is not the way. Uncordon the node afterwards.
