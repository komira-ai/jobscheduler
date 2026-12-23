# Host jobs (`isolation = host`)

A job normally runs in a container. A job submitted with `isolation = host` runs on the machine
itself, for work that has to change the machine and cannot do that from inside a container. Such a
job leaves the machine in a state nobody can vouch for, so the scheduler taints the machine for
good when the job is placed. The taint is `host-job`, the agent makes it too on the job's completion, and it does not depend on
what the post-job checks find: they taint only for what a contained job can leave behind, so a host job, which can change
anything on the machine, is not left to them.

## What the scheduler does

1. **Admission.** `SubmitJob` accepts a host job only when a registered host's agent reported the
   `host-jobs` capability in its hello. Otherwise the job is refused `no-capable-host` and nothing
   is recorded. A machine a provider could launch is never counted: a machine that has not said
   hello has reported nothing.
2. **Placement.** The job is placed only on a host that reported `host-jobs`. The commit that
   places the job also books its allocation and writes the host's taint row in the job store
   (`taint/<host id>`), all in one transaction. If the host was tainted before, the commit fails
   and the job stays queued for another host. The start is sent to the agent only after the commit.
3. **The taint.** Right after the commit the server taints the host in the registry and writes
   the taint into the host's binding: reason `host-job`, run id the job's id. The first taint a
   host has stands, so a host that was already tainted for another reason keeps that reason.
4. **Afterwards.** The host takes no other job and no lease. A host job may be placed on a host
   that already runs contained jobs; those finish as they would, and nothing new is placed
   beside them. The host job itself still starts
   and runs, and its result is recorded like any other job's. The job service's `ListHosts`
   shows `taint_reason` `host-job`; the lease server's own `GET /v1/hosts` shows
   `taint {reason, run_id}`, the run id being the job's id.

The job store's taint row holds the taint until the host's binding does: once the binding with
the taint is written, the row is deleted, and the binding is the taint's record from then on, as
it is for every other taint. If the server stops between the two writes, the next start puts the
row's taint on the binding, writes the bindings and only then deletes the row, so nothing is
lost. The taint survives the host's own hello and a server restart.

A server build from before host jobs reads a host job's row as a contained job and does not read
the taint rows, so do not roll the server back to such a build while a host job is recorded.

Host jobs are jobs only.

## Taking a host out of service afterwards

Nothing in the scheduler clears a host job's taint by itself: the machine must be reimaged. The
server makes this taint itself (the agent's marker does not hold it), so the agent's word does
not end it: a reimaged agent, which holds no marker and says at every heartbeat that it holds no
taint, leaves the host job's taint in the server. It is cleared once the machine is reimaged: an
operator calls `ClearHostTaint` (`js host host-taint --host-id ID`), which clears the taint the
server stores for the host. The call does not reach the agent: if the agent's `taint.json` is
still on the host, move it aside first with `js-agent clear-taint`
(docs/runbooks/clear-a-taint.md; a reimaged host has none), or the agent says at its next
heartbeat that it is tainted, and the server takes that as the host's taint again (reason
`host-tainted`).
A job store taint row that a failed write left behind (the server logs a warning that names the
host) is put back on the binding at the next start; start the server once after such a warning,
then clear the taint with the call. Until it is cleared the host keeps counting toward the
pool's `max_machines`, when its pool file names one. A host that will not come back under its id (a machine given up, or one
that joins again under another id) stops counting once its id is retired: once it is lost and
its taint cleared, `RetireHost` (`js host retire --host-id ID`) deletes its row, binding and
record (docs/http-gateway.md).

## What the agent needs

Start the Linux agent with `--allow-host-jobs`, and without `--allow-container-engine`. Only the
`crun` runtime launches a host job, so `js-agent` refuses `--allow-host-jobs` at start with
`--allow-container-engine` (the container engine runs contained jobs only), and a macOS build
has no such flag (its native runtime runs contained jobs only). An agent
that took the flag reports `host-jobs` in its hello; no other agent does, and
`--capability host-jobs=...` is refused as a detected key. Without an agent that reports it, every
host job is refused `no-capable-host` at submit, and no host is tainted for a job it cannot start.
An agent started without the flag refuses a host start it is sent (`host-jobs-not-allowed`) and
creates nothing.

## What host isolation means

A host job is an OCI container that `crun` runs as root and that shares the machine:

- **The host's namespaces.** Its processes are in the host's pid, network, mount, IPC, UTS and
  cgroup namespaces, with no user namespace: its root is the machine's root, it sees and can signal
  every process, and it has the machine's network whatever the agent's `--egress` ceiling.
- **The host's `/`.** Its root is the machine's own file system, as it is mounted, writable, and it
  is given no mount of its own: it starts in the run's scratch directory and reaches every other
  path at its place on the host. A host job that asks for a mount, run files or a GPU is refused (it
  sees the host's own paths and devices).
- **The host's `/dev`, as `crun` prepares a container's.** Starting a host job, `crun` makes the
  standard device nodes and links missing from the machine's `/dev` and replaces `/dev/ptmx` with
  a link to `pts/ptmx` (where `devpts` is mounted `ptmxmode=000`, only root can then open it). The
  agent's host starts on a machine hold one lock, `/dev/.js-host-start.lock`, until `crun` has
  passed that step, so two of them never replace `/dev/ptmx` at once (which made one fail to start,
  exit 126, `creating symlink for /dev/ptmx: File exists`).
- **Every privilege.** It runs as uid 0 with every capability, no seccomp filter and no masked
  path, so it can install packages, load a kernel module or write anywhere.
- **Its own cgroup.** It runs in `ctr` below its lease's cgroup, which the booking limits as it
  does a contained job's: its CPU, memory and pids are accounted and bounded there, and a stop
  (SIGTERM, then the lease's `cgroup.kill` once the grace is spent) or a cancel ends it whole,
  whatever it started. The job also ends whole when its program does: a contained job's other
  processes end with its PID namespace, and a host job, which shares the host's, has its init
  kill every process the program left below it. A host job cannot leave a process running
  after it ends; a service it means to leave running must be started by the host's own
  service manager. Being root, a host job can move a process of its own out of that cgroup;
  that is one of the reasons the machine is tainted for good.

The image's config still gives the program and the environment (its entrypoint and the start's
arguments, run from the host's root), and the image is pulled when the job's container is made.

The scheduler's taint is permanent: the machine takes no other job or lease, and it must be
reimaged before it is used again (see "Taking a host out of service afterwards" above).
