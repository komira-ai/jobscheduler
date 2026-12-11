//! [`WithVms`]: the agent's runtime with VM runs beside it. A run whose spec carries the
//! VM kind ([`label::KIND`]) goes to the [`VmRuntime`]; every other run, and every
//! question about the host, goes to the runtime the agent had without VMs. The questions of a
//! run's file system (`resolve_fs`, `assemble_fs`, `discard_fs`) name a run before the run
//! exists, so the lifecycle first says which runs are VM runs ([`Runtime::vm_run`]): theirs go
//! to the VM runtime, every other run's to the other runtime.

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::time::Duration;

use js_agent_wire::{
    CpuSeries, JobUsage, LogReport, LogTail, MemorySeries, NativeSpec, NetworkCeiling, PortRange,
};

use super::VmRuntime;
use crate::lifecycle::{
    Created, Found, FsPrepared, JobFs, LookupStamps, NativeRefusal, OutputsReport, Prepared,
    Removal, RunHandle, RunSpec, Runtime, RuntimeError, Status, Ticket, UnreadLease, Wake,
    Whereabouts, label,
};

/// The agent's runtime and its VM runtime; see the [module](self).
pub struct WithVms {
    vms: VmRuntime,
    other: Box<dyn Runtime>,
    /// The runs the lifecycle said are VM runs ([`Runtime::vm_run`]), until their file
    /// systems are discarded.
    vm_runs: BTreeSet<String>,
}

impl WithVms {
    /// `other`, with VM runs going to `vms`.
    pub fn new(vms: VmRuntime, other: Box<dyn Runtime>) -> Self {
        Self {
            vms,
            other,
            vm_runs: BTreeSet::new(),
        }
    }

    /// The runtime that owns the run `id`.
    fn owner(&mut self, id: &RunHandle) -> &mut dyn Runtime {
        match self.vms.holds(id) {
            true => &mut self.vms,
            false => self.other.as_mut(),
        }
    }

    /// The runtime that prepares the file system of the run `run_id`: the VM runtime for a
    /// run the lifecycle said is a VM run.
    fn fs_owner(&mut self, run_id: &str) -> &mut dyn Runtime {
        match self.vm_runs.contains(run_id) {
            true => &mut self.vms,
            false => self.other.as_mut(),
        }
    }
}

impl Runtime for WithVms {
    fn prepare(&mut self, image: &str, waited: Option<Ticket>) -> Prepared {
        self.other.prepare(image, waited)
    }

    fn set_wake(&mut self, wake: Wake) {
        self.other.set_wake(wake);
    }

    fn start_steps(&mut self, id: &RunHandle) -> Vec<(&'static str, u64)> {
        self.owner(id).start_steps(id)
    }

    fn lookup_stamps(&mut self, id: &RunHandle) -> Option<LookupStamps> {
        self.owner(id).lookup_stamps(id)
    }

    fn create_and_start(&mut self, spec: &RunSpec) -> Result<RunHandle, RuntimeError> {
        match spec.labels.get(label::KIND).map(String::as_str) {
            Some(label::VM_KIND) => self.vms.create_and_start(spec),
            _ => self.other.create_and_start(spec),
        }
    }

    fn begin_create(&mut self, spec: &RunSpec) -> Created {
        match spec.labels.get(label::KIND).map(String::as_str) {
            Some(label::VM_KIND) => self.vms.begin_create(spec),
            _ => self.other.begin_create(spec),
        }
    }

    /// The other runtime's: a VM's create answers at once, so none of it is under way.
    fn poll_create(&mut self, run_id: &str) -> Created {
        self.other.poll_create(run_id)
    }

    /// The other runtime's, for the same reason.
    fn creating(&self, run_id: &str) -> Option<RunHandle> {
        self.other.creating(run_id)
    }

    fn poll(&mut self, id: &RunHandle) -> Result<Status, RuntimeError> {
        self.owner(id).poll(id)
    }

    fn stop(&mut self, id: &RunHandle, grace: Duration) -> Result<(), RuntimeError> {
        self.owner(id).stop(id, grace)
    }

    /// The other runtime's runs together, in one call of its own; the VM ones one after the
    /// other, as a host runs one VM at a time.
    fn stop_all(&mut self, ids: &[RunHandle], grace: Duration) -> Vec<Result<(), RuntimeError>> {
        let others: Vec<RunHandle> = ids
            .iter()
            .filter(|id| !self.vms.holds(id))
            .cloned()
            .collect();
        let mut stopped = self.other.stop_all(&others, grace).into_iter();
        ids.iter()
            .map(|id| match self.vms.holds(id) {
                true => self.vms.stop(id, grace),
                false => stopped.next().unwrap_or(Ok(())),
            })
            .collect()
    }

    fn remove(&mut self, id: &RunHandle) -> Result<(), RuntimeError> {
        self.owner(id).remove(id)
    }

    fn removing(&mut self, id: &RunHandle) -> Removal {
        self.owner(id).removing(id)
    }

    /// The owner's: `false` for a VM run, which is never adopted.
    fn adopted_by_next(&self, id: &RunHandle) -> bool {
        match self.vms.holds(id) {
            true => self.vms.adopted_by_next(id),
            false => self.other.adopted_by_next(id),
        }
    }

    /// The other runtime's: a VM is never adopted.
    fn list_labelled(&mut self) -> Result<Vec<Found>, RuntimeError> {
        self.other.list_labelled()
    }

    fn list_ids(&mut self) -> Result<Vec<RunHandle>, RuntimeError> {
        self.other.list_ids()
    }

    fn log_tail(&mut self, id: &RunHandle) -> Result<Option<LogTail>, RuntimeError> {
        self.owner(id).log_tail(id)
    }

    fn logs_report(&mut self, id: &RunHandle) -> Option<LogReport> {
        self.owner(id).logs_report(id)
    }

    fn outputs_report(&mut self, id: &RunHandle) -> Option<OutputsReport> {
        self.owner(id).outputs_report(id)
    }

    /// The other runtime's: the VM runtime takes no host path as a target of its own.
    fn owns_host_path(&self, path: &str) -> bool {
        self.other.owns_host_path(path)
    }

    fn usage(&mut self, id: &RunHandle) -> Option<JobUsage> {
        self.owner(id).usage(id)
    }

    fn cpu_series(&mut self, id: &RunHandle) -> Option<CpuSeries> {
        self.owner(id).cpu_series(id)
    }

    fn memory_series(&mut self, id: &RunHandle) -> Option<MemorySeries> {
        self.owner(id).memory_series(id)
    }

    fn check_native(&self, native: &NativeSpec) -> Result<(), NativeRefusal> {
        self.other.check_native(native)
    }

    fn check_env(&self, env: &[(String, String)]) -> Result<(), NativeRefusal> {
        self.other.check_env(env)
    }

    fn check_xcode(&self, build: &str) -> Result<(), NativeRefusal> {
        self.other.check_xcode(build)
    }

    fn check_image(&self) -> Result<(), NativeRefusal> {
        self.other.check_image()
    }

    fn check_vm(&self, image: &str) -> Result<(), NativeRefusal> {
        self.vms.check_vm(image)
    }

    fn runs_image_runs(&self) -> bool {
        self.other.runs_image_runs()
    }

    /// The other runtime's leftovers, then the VMs an earlier process left.
    fn reclaim(&mut self) -> Vec<String> {
        let mut lines = self.other.reclaim();
        lines.extend(self.vms.reclaim());
        lines
    }

    fn supports_gpus(&self) -> bool {
        self.other.supports_gpus()
    }

    fn check_egress(&self) -> Result<(), RuntimeError> {
        self.other.check_egress()
    }

    fn network_ceiling(&self) -> NetworkCeiling {
        self.other.network_ceiling()
    }

    fn host_ports(&self) -> Vec<PortRange> {
        self.other.host_ports()
    }

    /// The other runtime's: a VM is never adopted.
    fn host_port_lost(&self, id: &RunHandle) -> Option<String> {
        self.other.host_port_lost(id)
    }

    fn check_native_egress(&self, native: &NativeSpec) -> Result<(), RuntimeError> {
        self.other.check_native_egress(native)
    }

    /// The other runtime's: the VM runtime gives no layers, and answers for its mounts in
    /// [`Runtime::vm_mounts`].
    fn layered_rootfs(&self) -> bool {
        self.other.layered_rootfs()
    }

    /// The VM runtime's: whether its platform has mounts.
    fn vm_mounts(&self) -> bool {
        self.vms.vm_mounts()
    }

    fn vm_run(&mut self, run_id: &str) {
        self.vm_runs.insert(run_id.to_owned());
    }

    /// The other runtime's: the ids are its containers' (the VM runtime was given them when
    /// it was made).
    fn container_ids(&self) -> Option<(u32, u32)> {
        self.other.container_ids()
    }

    fn check_layer_image(&self, image: &str) -> Result<(), String> {
        self.other.check_layer_image(image)
    }

    fn binds_named_mounts(&self) -> bool {
        self.other.binds_named_mounts()
    }

    fn resolve_fs(&mut self, run_id: &str, image: &str, fs: &JobFs, now_ms: u64) -> FsPrepared {
        self.fs_owner(run_id).resolve_fs(run_id, image, fs, now_ms)
    }

    fn assemble_fs(&mut self, run_id: &str, now_ms: u64) -> FsPrepared {
        self.fs_owner(run_id).assemble_fs(run_id, now_ms)
    }

    /// The run's owner's, and the run is no VM run any more: the lifecycle discards a run's
    /// file system at every cleanup of its directories, before they are removed.
    fn discard_fs(&mut self, run_id: &str) -> Result<(), RuntimeError> {
        let discarded = self.fs_owner(run_id).discard_fs(run_id);
        self.vm_runs.remove(run_id);
        discarded
    }

    fn mounts_of(&self, run_id: &str) -> Option<PathBuf> {
        self.other.mounts_of(run_id)
    }

    /// The other runtime's: the VM runtime keeps no record of roots that are not ready.
    fn gone_roots(&mut self, now_ms: u64) -> BTreeMap<String, String> {
        self.other.gone_roots(now_ms)
    }

    /// The other runtime's, for the same reason.
    fn served_roots(&self) -> Vec<String> {
        self.other.served_roots()
    }

    /// The other runtime's: the VM runtime keeps no failure of a run's inputs.
    fn input_failure(&self, id: &RunHandle) -> Option<String> {
        self.other.input_failure(id)
    }

    /// The other runtime's: a VM's end is never held.
    fn ends_held(&self, id: &RunHandle) -> bool {
        self.other.ends_held(id)
    }

    /// The other runtime's: a VM tells no kill for its host's memory, and the other runtime
    /// holds none of its runs.
    fn host_memory_kill(&self, id: &RunHandle) -> bool {
        self.other.host_memory_kill(id)
    }

    fn cgroup(&mut self, id: &RunHandle) -> Option<PathBuf> {
        self.owner(id).cgroup(id)
    }

    fn lease_dir(&self, run_id: &str) -> Option<PathBuf> {
        self.other.lease_dir(run_id)
    }

    fn tmp_dir(&self, run_id: &str) -> Option<PathBuf> {
        self.other.tmp_dir(run_id)
    }

    fn places_in_cgroup(&self) -> bool {
        self.other.places_in_cgroup()
    }

    fn whereabouts(&mut self, id: &RunHandle) -> Whereabouts {
        self.owner(id).whereabouts(id)
    }

    fn unread_leases(&self) -> Vec<UnreadLease> {
        self.other.unread_leases()
    }
}
