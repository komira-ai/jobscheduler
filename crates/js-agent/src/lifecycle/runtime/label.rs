//! Container labels the agent writes, under the prefix the wire reserves, so a job's own
//! labels (which may not use the prefix) cannot forge them. They carry what a restarted
//! agent needs to account for a container it finds: whose it is and what it booked.

/// The run's id.
pub const RUN: &str = "jobscheduler.dev/run-id";
/// The lease the run belongs to.
pub const LEASE: &str = "jobscheduler.dev/lease-id";
/// The booked thousandths of a CPU core.
pub const CPU_MILLIS: &str = "jobscheduler.dev/cpu-millis";
/// The booked bytes of memory.
pub const MEMORY_BYTES: &str = "jobscheduler.dev/memory-bytes";
/// The booked bytes of scratch disk. A container without it (made by an earlier agent)
/// is read as booking none.
pub const DISK_BYTES: &str = "jobscheduler.dev/disk-bytes";
/// The booked GPU indices, comma separated; empty for none.
pub const GPUS: &str = "jobscheduler.dev/gpus";
/// The wall-time limit in milliseconds.
pub const WALL_MS: &str = "jobscheduler.dev/wall-ms";
/// `host` for a job that may change the host, `contained` for the rest. A container
/// without it (made by an earlier agent) is a contained job's. An agent that finds a
/// `host` one after a restart taints the host.
pub const ISOLATION: &str = "jobscheduler.dev/isolation";
/// The slot the run holds (`slot-uid` of the module documentation of the lifecycle),
/// as a number; absent on a container an earlier agent made.
pub const SLOT: &str = "jobscheduler.dev/slot";
/// `job` on every container the agent makes (its run id is the job id and its lease id
/// the allocation id): a restarted agent takes over a container with this label and
/// evicts one without it or with another value (one an older release's run start made).
pub const KEYING: &str = "jobscheduler.dev/keying";
/// The host ports of a run the `crun` runtime offers them to (`RunSpec::host_ports`), each
/// `HOST` when the job port is the host port and `HOST:JOB` when it is not, comma
/// separated in the start's order, so a restarted agent offers them again; absent on a
/// run with none and on a container an earlier agent made.
pub const HOST_PORTS: &str = "jobscheduler.dev/host-ports";
/// The network level a `crun` run was admitted at (`none`, `allow-list` or `open`;
/// `none` for a run on the host's network), so a restarted agent takes over the wiring of
/// a wired run; absent on a container an earlier agent made.
pub const NETWORK: &str = "jobscheduler.dev/network";
/// The ports a wired `crun` run declared, each `HOST:CONTAINER`, comma separated in the
/// start's order, so a restarted agent takes over their forwards; absent on a run with
/// none.
pub const NETWORK_PORTS: &str = "jobscheduler.dev/network-ports";
/// The id the agent registered under. A runtime puts it on every container it makes
/// and lists only the containers that carry it, so two agents sharing one runtime
/// never adopt each other's jobs.
pub const AGENT: &str = "jobscheduler.dev/agent";
/// When a runtime made the container, in milliseconds since the Unix epoch; a
/// runtime that can read it back reports a restarted container's age from it.
pub const CREATED_MS: &str = "jobscheduler.dev/created-ms";
/// [`VM_KIND`] on the run of a VM start ([`js_agent_wire::StartKind::Vm`]): the
/// runtime runs it in a fresh VM of its own ([`crate::vm`]). Absent on every other run.
pub const KIND: &str = "jobscheduler.dev/kind";
/// The value of [`KIND`] on the run of a VM start.
pub const VM_KIND: &str = "vm";
