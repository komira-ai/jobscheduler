//! The scheduler's request for a queued job ([`job_request`]), what it requires of a host's
//! capabilities ([`job_capabilities`]), and the scheduler's booking of a job allocation
//! ([`booking`]): an `action` lease, or a `vm` lease with one VM slot for a job that runs in a VM.

use js_jobs::{Booked, JobRecord, JobSpec};
use js_sched::Request;
use js_types::sched::{LeaseKind, Qos, WorkKey};
use js_types::{EXEC_KEY, Resources};

use crate::map::{self, MapError};

/// The platform key a VM job's guest image is required under; a host reports its images under it
/// and the scheduler matches it by digest.
const VM_IMAGE: &str = "vm.image";

/// The scheduler's request for the queued `job`, which needs `resources`: its capabilities
/// (`layered-rootfs` among them for a job with layers, mounts or host ports), with its `os`,
/// `arch` and `exec` when it names them, as platform requirements, its GPU class as
/// `gpu.kind`, and the booking of `resources`, as an `action` lease at `batch` urgency, named
/// by its job id. A job that runs in a VM (`spec.vm`) is a `vm` lease instead: it books the
/// same CPUs and memory in full and one VM slot, and requires a host that reports its image.
/// Admission asks a host for the same capabilities ([`job_capabilities`]), so a job is placed
/// only where it was admitted.
///
/// # Errors
/// As [`map::needs_of`].
pub fn job_request(job: &JobRecord, resources: &Resources) -> Result<Request, MapError> {
    let capabilities = job_capabilities(&job.spec);
    let (kind, booked) = match job.spec.vm {
        Some(_) => (LeaseKind::Vm, map::booking(resources).with_vms(1)),
        None => (LeaseKind::Action, map::booking(resources)),
    };
    Ok(Request {
        key: WorkKey::new("job", job.id.as_str()),
        qos: Qos::Batch,
        kind,
        resources: booked,
        needs: map::needs_of(&capabilities, resources)?,
        hermetic: false,
        do_not_cache: true,
        whole_worker: false,
        pin: None,
    })
}

/// What a job of `spec` requires of a host's capabilities: its constraints' capabilities, with
/// its `os`, `arch` and `exec` when it names them, and `vm.image` (its guest image, matched by
/// digest) when it runs in a VM. The request of a queued job ([`job_request`])
/// and of a whole-host job (`crate::engine::whole_jobs`) are made of it, so both are placed
/// only on a host of the platform they name, and so are the requirements admission asks a
/// host for when the job is submitted (`js_types::Requirements::capabilities`), so a job is
/// admitted only where it could be placed.
pub fn job_capabilities(spec: &JobSpec) -> js_types::Capabilities {
    let constraints = &spec.constraints;
    let mut capabilities = constraints.capabilities.clone();
    let exec = constraints.exec.map(|mode| mode.name().to_owned());
    let named = [
        ("os", constraints.os.clone()),
        ("arch", constraints.arch.clone()),
        (EXEC_KEY, exec),
    ];
    let named = named
        .into_iter()
        .filter_map(|(key, value)| value.map(|value| (key.to_owned(), value)));
    capabilities.extend(named);
    if let Some(vm) = &spec.vm {
        capabilities.insert(VM_IMAGE.to_owned(), vm.image.as_str().to_owned());
    }
    capabilities
}

/// The scheduler's booking of `booked`, and whether it is the whole host.
pub(super) fn booking(booked: Booked) -> (js_types::sched::Resources, bool) {
    match booked {
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes,
            accelerators,
            // The scheduler books no open files: the walk's ledger holds a host to its budget.
            open_files: _,
        } => {
            let resources = js_types::sched::Resources::new(cpu_millis, memory_bytes)
                .with_gpus(accelerators)
                .with_disk_bytes(disk_bytes);
            (resources, false)
        }
        Booked::WholeHost => (js_types::sched::Resources::new(0, 0), true),
    }
}
