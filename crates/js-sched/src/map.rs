//! Pure conversions between the server's vocabulary (`js_types`: [`Shape`], [`Resources`],
//! [`HostId`]) and the scheduler's (this crate's and `js_types::sched`). The placer renders its
//! hosts and its requests with them, and admission ([`crate::admission_ever`]) asks a host for a
//! request's platform requirements through the same two, [`host`] and [`needs_of`], so what
//! admits a request is what places it.
//!
//! The two vocabularies keep different types on purpose (`js_types::sched` says so), so
//! each conversion here says what it keeps and what it drops. None reads a clock or does
//! I/O.
//!
//! | This server | The scheduler |
//! |---|---|
//! | `Resources` cpu, memory, gpus | `sched::Resources` (a booking vector) |
//! | `Resources` gpu class | the `gpu.kind` platform key, on the host's `NodeCaps` and on the request's `needs`, as the canonical family of the class through the alias table (a class that is not a model name stays as written) |
//! | `Shape` accelerator ([`Shape::accelerator`]) | the host's `accelerator.*` report entries ([`Accelerator::to_capabilities`]), and its `gpu.kind` |
//! | a request's `accelerator.*` capabilities | passed to the scheduler's `needs` as they are; `gpu.kind` is the family of `accelerator.model`, else of the class |
//! | `Shape` | the host's capacity and the `NodeCaps` its node report would give, serving ordinary and whole-machine work |
//! | `Shape` capability `vm.slots` (a count, 1 or more) | the `vm` driver, and the VM slots of the host's capacity (`vms`); absent or 0, neither |
//! | `HostId` | `WorkerId`, same text |
//! | `sched::LeaseId` | its text in the API, `<term>-<seq>` |

use std::collections::BTreeMap;

use js_caps::{
    ACCEL_KEYS, ACCEL_MODEL_KEY, Accelerator, AcceleratorNeed, Model, NodeCaps, ReportError,
    RequestError,
};
use js_types::sched::{LeaseId as SchedLeaseId, WorkerId};
use js_types::{HostId, IdError, Resources, Shape};

/// The driver a shape's node reports: jobs run in containers.
const DRIVER: &str = "container";

/// The driver of a whole-machine request (`LeaseKind::WholeMachine`): a host of a pool
/// serves the pool's whole-node requests, which the engine queues as whole-machine
/// requests (`crate::engine::whole`).
const WHOLE_DRIVER: &str = "native-whole-machine";

/// The driver of a VM request (`LeaseKind::Vm`): a host serves it when its shape reports
/// `vm.slots` of 1 or more.
const VM_DRIVER: &str = "vm";

/// The report key that counts a host's VM slots; the agent reports it and no request names it.
const VM_SLOTS: &str = "vm.slots";

/// The platform key that carries a GPU class.
const GPU_KIND: &str = "gpu.kind";

/// Report keys a shape's resources decide; a capability of the same name is ignored. The
/// `accelerator.*` keys are decided by the shape's accelerator ([`ACCEL_KEYS`]).
const FROM_RESOURCES: [&str; 4] = ["cpus", "mem_gib", "gpu", GPU_KIND];

/// Why a conversion was refused.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum MapError {
    /// The shape's capabilities are not a node report.
    #[error("shape does not describe a node: {0}")]
    Report(#[from] ReportError),
    /// The request's capabilities are not platform requirements.
    #[error("request capabilities are not platform requirements: {0}")]
    Needs(#[from] RequestError),
    /// The request names its GPU class twice, differently.
    #[error("gpu class {class:?} conflicts with capability {GPU_KIND}={capability:?}")]
    GpuClass {
        /// The class in the resources.
        class: String,
        /// The value of the capability.
        capability: String,
    },
    /// A worker name is not a host id.
    #[error(transparent)]
    Host(#[from] IdError),
}

/// The booking vector of `resources`: CPU, memory, GPU count and disk. The GPU class has no
/// place in it; see [`needs_of`] and [`host`].
pub fn booking(resources: &Resources) -> js_types::sched::Resources {
    js_types::sched::Resources::new(resources.cpu_millis(), resources.memory_bytes())
        .with_gpus(resources.gpus())
        .with_disk_bytes(resources.disk_bytes())
}

/// What a host of `shape` offers the scheduler: its capacity, and the capabilities its
/// node report would carry.
///
/// The report is rendered from the shape: `cpus` (whole cores, rounded down), `mem_gib`
/// (whole GiB, rounded down), `gpu` from its resources, `gpu.kind` and the `accelerator.*`
/// entries from its accelerator ([`Shape::accelerator`]: the canonical family, the count and
/// whatever the alias table or the shape's own `accelerator.*` capabilities state of the
/// variant; a class that is not a model name is reported as `gpu.kind` as written), the
/// `container` driver and the whole-machine one, the `vm` driver when the shape's `vm.slots`
/// capability is 1 or more (its capacity then holds that many VM slots, `vms`; absent or 0 it
/// holds none and the host serves no VM lease), and every capability entry the scheduler
/// reads. A capability named
/// like one of those the resources or the accelerator decide is ignored. A shape must name
/// its `arch`.
///
/// # Errors
/// [`MapError::Report`] when a capability is not a valid report entry (no `arch`, an unknown `arch`,
/// a countable entry that is not a whole number).
pub fn host(shape: &Shape) -> Result<(js_types::sched::Resources, NodeCaps), MapError> {
    let resources = shape.resources();
    let accelerator: Option<Accelerator> = shape.accelerator();
    let mut entries: Vec<(String, String)> = shape
        .capabilities()
        .iter()
        .filter(|(key, _)| !FROM_RESOURCES.contains(&key.as_str()))
        .filter(|(key, _)| !ACCEL_KEYS.contains(&key.as_str()))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    entries.push(("drivers".into(), DRIVER.into()));
    entries.push(("drivers".into(), WHOLE_DRIVER.into()));
    let slots = vm_slots(shape);
    if slots >= 1 {
        entries.push(("drivers".into(), VM_DRIVER.into()));
    }
    entries.push(("cpus".into(), (resources.cpu_millis() / 1000).to_string()));
    entries.push((
        "mem_gib".into(),
        (resources.memory_bytes() >> 30).to_string(),
    ));
    entries.push(("gpu".into(), resources.gpus().to_string()));
    match (&accelerator, resources.gpu_class()) {
        (Some(accelerator), _) => {
            entries.extend(
                accelerator
                    .to_capabilities()
                    .into_iter()
                    .map(|(key, value)| (key.to_owned(), value)),
            );
            entries.push((GPU_KIND.into(), accelerator.model.to_string()));
        }
        (None, Some(class)) => entries.push((GPU_KIND.into(), class.into())),
        (None, None) => {}
    }
    let caps = NodeCaps::from_report(entries.iter().map(|(k, v)| (k.as_str(), v.as_str())))?;
    Ok((booking(resources).with_vms(slots), caps))
}

/// How many VM slots `shape` reports (`vm.slots`): 0 when it reports none or text that is not a
/// count (which [`host`] refuses as a report entry).
fn vm_slots(shape: &Shape) -> u64 {
    let text = shape.capabilities().get(VM_SLOTS);
    text.and_then(|text| text.parse().ok()).unwrap_or(0)
}

/// The canonical family of a GPU class or model through the alias table, or the text as
/// written when it is not a model name.
fn family_of(text: &str) -> String {
    match Model::parse(text) {
        Ok(model) => model.canonical().model.to_string(),
        Err(_) => text.to_owned(),
    }
}

/// What a run asking for `capabilities` and `resources` requires of a node: its
/// capabilities as platform requirements, its accelerator need as the `accelerator.*` keys
/// of [`AcceleratorNeed::requested`] (its own keys over the need its booked GPUs state, so a
/// booked full spelling pins its variant here too, without any key being stored with the
/// request), and its GPU class as `gpu.kind`: the family of its `accelerator.model` when it
/// states one, else of the class.
///
/// # Errors
/// [`MapError::Needs`] when a capability is not a platform key;
/// [`MapError::GpuClass`] when a `gpu.kind` capability names another family than the
/// request's model or class.
pub fn needs_of(
    capabilities: &js_types::Capabilities,
    resources: &Resources,
) -> Result<js_caps::Request, MapError> {
    let model = capabilities
        .get(ACCEL_MODEL_KEY)
        .map(String::as_str)
        .or_else(|| resources.gpu_class());
    let kind = model.map(family_of);
    let need = AcceleratorNeed::requested(capabilities, resources).map_err(RequestError::from)?;
    let stated: Vec<(&str, String)> = need.map(|need| need.to_capabilities()).unwrap_or_default();
    let mut pairs: BTreeMap<&str, &str> = capabilities
        .iter()
        .filter(|(key, _)| !ACCEL_KEYS.contains(&key.as_str()))
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    pairs.extend(stated.iter().map(|(key, value)| (*key, value.as_str())));
    if let Some(kind) = &kind {
        match pairs.insert(GPU_KIND, kind) {
            Some(other) if family_of(other) != *kind => {
                return Err(MapError::GpuClass {
                    class: kind.clone(),
                    capability: other.into(),
                });
            }
            _ => {}
        }
    }
    Ok(js_caps::Request::parse(pairs)?)
}

/// The scheduler's name for `host`: the same text.
pub fn worker(host: &HostId) -> WorkerId {
    WorkerId::new(host.as_str())
}

/// The host a worker names.
///
/// # Errors
/// [`MapError::Host`] when the worker's name is not a host id.
pub fn host_id(worker: &WorkerId) -> Result<HostId, MapError> {
    Ok(HostId::new(worker.as_str())?)
}

/// The text of `lease` in the API: `<term>-<seq>`.
pub fn lease_text(lease: SchedLeaseId) -> String {
    format!("{}-{}", lease.term, lease.seq)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Request as SchedRequest;
    use js_types::sched::{LeaseKind, Qos, WorkKey};
    use js_types::{Capabilities, ClassId, Request};
    use std::time::Duration;

    /// What `request` requires of a node.
    fn needs(request: &Request) -> Result<js_caps::Request, MapError> {
        needs_of(&request.capabilities, &request.resources)
    }

    /// The scheduler's request for `request` as a job named `dedup`: an `action` lease at
    /// `batch` urgency, not hermetic and not cacheable, pinned to the worker of a probe's
    /// host. A test reads whether a node can run it.
    fn job(request: &Request, dedup: &str) -> Result<SchedRequest, MapError> {
        Ok(SchedRequest {
            key: WorkKey::new(request.class.as_str(), dedup),
            qos: Qos::Batch,
            kind: LeaseKind::Action,
            resources: booking(&request.resources),
            needs: needs(request)?,
            hermetic: false,
            do_not_cache: true,
            whole_worker: false,
            pin: request.probe_host.as_ref().map(worker),
        })
    }

    fn resources(cpu: u64, mem: u64, gpus: u64, class: Option<&str>) -> Resources {
        Resources::new(cpu, mem, gpus, class.map(str::to_owned)).unwrap()
    }

    fn request(resources: Resources, capabilities: &[(&str, &str)]) -> Request {
        Request {
            class: ClassId::new("gpu-host").unwrap(),
            resources,
            capabilities: capabilities
                .iter()
                .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
                .collect(),
            max_wall: Duration::from_secs(600),
            labels: BTreeMap::new(),
            validation_run: None,
            probe_host: None,
        }
    }

    fn shape(resources: Resources, capabilities: &[(&str, &str)]) -> Shape {
        // Every test shape names an arch unless it says another.
        let caps: Capabilities = [("arch", "x86_64")]
            .iter()
            .chain(capabilities)
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect();
        Shape::new(resources, caps)
    }

    /// The standard conformance host (8000 millis, 1 GiB, one `conformance-gpu`) books
    /// exactly `Resources::new(8000, 1 << 30).with_gpus(1)`, and its node reports the
    /// GPU, its class, the cores and the memory. Catches swapped or dropped axes.
    #[test]
    fn the_standard_host_maps_to_its_capacity_and_caps() {
        let id = HostId::new("h1").unwrap();
        let host_shape = shape(resources(8000, 1 << 30, 1, Some("conformance-gpu")), &[]);
        let (capacity, caps) = host(&host_shape).unwrap();
        assert_eq!(
            capacity,
            js_types::sched::Resources::new(8000, 1 << 30).with_gpus(1)
        );
        assert_eq!(caps.consumables[&js_caps::Consumable::Cpus], 8);
        assert_eq!(caps.consumables[&js_caps::Consumable::MemGib], 1);
        assert_eq!(caps.consumables[&js_caps::Consumable::Gpus], 1);
        assert_eq!(caps.exact["gpu.kind"], "conformance-gpu");
        assert!(
            LeaseKind::Action
                .drivers()
                .iter()
                .any(|d| caps.drivers.contains(*d))
        );
        assert!(
            LeaseKind::WholeMachine
                .drivers()
                .iter()
                .any(|d| caps.drivers.contains(*d))
        );
        assert_eq!(worker(&id).as_str(), "h1");
    }

    /// The booking keeps cpu and memory in their own axes: unequal values land where
    /// they belong.
    #[test]
    fn booking_keeps_each_axis() {
        let got = booking(&resources(1500, 7 << 30, 2, Some("a100")));
        assert_eq!(got.cpu_millis, 1500);
        assert_eq!(got.memory_bytes, 7 << 30);
        assert_eq!(got.gpus, 2);
        assert_eq!(got.vms, 0);
    }

    /// Disk reaches the scheduler's ledger on both sides: a request's `disk_bytes` lands
    /// in its booking, a shape's lands in the host's capacity, and a request larger than
    /// the host's disk is not runnable on it though cpu and memory fit. Catches a mapping
    /// that copies cpu, memory and GPUs only, which leaves disk 0 on request and capacity,
    /// so nothing is ever refused for disk.
    #[test]
    fn lease_disk_reaches_ledger() {
        let got = booking(&resources(1, 2, 0, None).with_disk_bytes(9 << 30));
        assert_eq!(got.disk_bytes, 9 << 30);
        assert_eq!((got.cpu_millis, got.memory_bytes), (1, 2));
        let (capacity, caps) = host(&shape(
            resources(8000, 1 << 30, 0, None).with_disk_bytes(100 << 30),
            &[],
        ))
        .unwrap();
        assert_eq!(capacity.disk_bytes, 100 << 30);
        let fits = job(
            &request(resources(1000, 1, 0, None).with_disk_bytes(100 << 30), &[]),
            "j",
        )
        .unwrap();
        assert_eq!(fits.resources.disk_bytes, 100 << 30);
        assert!(fits.runnable_on(&caps, &capacity));
        let too_big = job(
            &request(
                resources(1000, 1, 0, None).with_disk_bytes((100 << 30) + 1),
                &[],
            ),
            "j",
        )
        .unwrap();
        assert!(!too_big.runnable_on(&caps, &capacity));
    }

    /// A request that needs the standard host's class is runnable on that host; one that
    /// needs another class is not, though the host has the count. Catches a GPU class
    /// that maps to nothing.
    #[test]
    fn a_class_the_host_lacks_is_not_runnable() {
        let (capacity, caps) = host(&shape(
            resources(8000, 1 << 30, 1, Some("conformance-gpu")),
            &[],
        ))
        .unwrap();
        let fits = job(
            &request(resources(1000, 1, 1, Some("conformance-gpu")), &[]),
            "j",
        )
        .unwrap();
        assert!(fits.runnable_on(&caps, &capacity));
        let wrong = job(&request(resources(1000, 1, 1, Some("h100")), &[]), "j").unwrap();
        assert_eq!(wrong.resources.gpus, 1);
        assert!(!wrong.runnable_on(&caps, &capacity));
        let cpu_only = job(&request(resources(1000, 1, 0, None), &[]), "j").unwrap();
        assert!(cpu_only.runnable_on(&caps, &capacity));
    }

    /// Capabilities travel both ways: a host's `os` satisfies a request for it and not a
    /// request for another; an `arch` in the shape decides what `arch` requests match.
    #[test]
    fn capabilities_are_matched() {
        let (capacity, caps) = host(&shape(
            resources(4000, 1 << 30, 0, None),
            &[("os", "linux"), ("arch", "arm64")],
        ))
        .unwrap();
        let ask = |pairs: &[(&str, &str)]| {
            job(&request(resources(1000, 1, 0, None), pairs), "j").unwrap()
        };
        assert!(ask(&[("os", "linux"), ("arch", "arm64")]).runnable_on(&caps, &capacity));
        assert!(!ask(&[("os", "macos")]).runnable_on(&caps, &capacity));
        assert!(!ask(&[("arch", "x86_64")]).runnable_on(&caps, &capacity));
        let (_, plain) = host(&shape(resources(4000, 1 << 30, 0, None), &[])).unwrap();
        assert!(ask(&[("arch", "x86_64")]).runnable_on(&plain, &capacity));
        assert!(!ask(&[("arch", "arm64")]).runnable_on(&plain, &capacity));
    }

    /// Asserts that a pool shape or static host that writes `arch = "aarch64"` is read as
    /// the node `arm64`: a job asking for `arch=arm64`, or for `arch=aarch64`, runs on it, an
    /// `x86_64` job does not, and it is the node a shape writing `arm64` gives. Catches a
    /// shape refused as an unknown architecture, or kept apart from `arm64` work.
    #[test]
    fn a_shape_that_writes_aarch64_is_an_arm64_node() {
        let arm = |arch: &str| {
            host(&shape(
                resources(4000, 1 << 30, 0, None),
                &[("os", "linux"), ("arch", arch)],
            ))
            .unwrap()
        };
        let (capacity, caps) = arm("aarch64");
        assert_eq!(caps, arm("arm64").1);
        let ask = |pairs: &[(&str, &str)]| {
            job(&request(resources(1000, 1, 0, None), pairs), "j").unwrap()
        };
        assert!(ask(&[("arch", "arm64")]).runnable_on(&caps, &capacity));
        assert!(ask(&[("arch", "aarch64")]).runnable_on(&caps, &capacity));
        assert!(!ask(&[("arch", "x86_64")]).runnable_on(&caps, &capacity));
    }

    /// Bad capabilities are refused with a typed error, not dropped: a shape with an
    /// unknown arch or a non-numeric countable, a request with an unknown key, and a
    /// request whose `gpu.kind` capability contradicts its class.
    #[test]
    fn bad_capabilities_are_refused() {
        let none = resources(1000, 1 << 30, 0, None);
        assert!(matches!(
            host(&shape(none.clone(), &[("arch", "sparc")])),
            Err(MapError::Report(ReportError::UnknownArch(_)))
        ));
        assert!(matches!(
            host(&shape(none.clone(), &[("vm.slots", "many")])),
            Err(MapError::Report(ReportError::NotANumber { .. }))
        ));
        assert!(matches!(
            needs(&request(none, &[("flavour", "x")])),
            Err(MapError::Needs(RequestError::UnknownKey(_)))
        ));
        let gpu = resources(1000, 1, 1, Some("a100"));
        assert_eq!(
            needs(&request(gpu.clone(), &[("gpu.kind", "h100")])).unwrap_err(),
            MapError::GpuClass {
                class: "a100".into(),
                capability: "h100".into(),
            }
        );
        assert!(needs(&request(gpu, &[("gpu.kind", "a100")])).is_ok());
    }

    /// A shape that names no `arch` is refused, naming the key, rather than advertised
    /// as some architecture.
    #[test]
    fn a_shape_without_arch_is_refused() {
        let bare = Shape::new(resources(1000, 1 << 30, 0, None), Capabilities::new());
        let err = host(&bare).unwrap_err();
        assert_eq!(err, MapError::Report(ReportError::NoArch));
        assert!(err.to_string().contains("\"arch\""), "{err}");
    }

    /// Cores and memory are reported in whole units, rounded down: 1500 millis is one
    /// core and 1.5 GiB is one GiB.
    #[test]
    fn partial_cores_and_gib_round_down() {
        let (capacity, caps) = host(&shape(resources(1500, 3 << 29, 0, None), &[])).unwrap();
        assert_eq!(caps.consumables[&js_caps::Consumable::Cpus], 1);
        assert_eq!(caps.consumables[&js_caps::Consumable::MemGib], 1);
        assert_eq!(capacity.cpu_millis, 1500);
        assert_eq!(capacity.memory_bytes, 3 << 29);
    }

    /// A capability that names a key the resources decide does not override them.
    #[test]
    fn resources_decide_their_own_report_keys() {
        let (_, caps) = host(&shape(
            resources(2000, 2 << 30, 0, None),
            &[("cpus", "64"), ("gpu", "8"), ("gpu.kind", "x")],
        ))
        .unwrap();
        assert_eq!(caps.consumables[&js_caps::Consumable::Cpus], 2);
        assert_eq!(caps.consumables[&js_caps::Consumable::Gpus], 0);
        assert!(!caps.exact.contains_key("gpu.kind"));
    }

    /// A host id becomes a worker with the same text and back; a worker name that is not
    /// a host id is refused.
    #[test]
    fn host_and_worker_ids_round_trip() {
        for name in ["h1", "gpu-01.a_b", &"a".repeat(63)] {
            let host = HostId::new(name).unwrap();
            let w = worker(&host);
            assert_eq!(w.as_str(), name);
            assert_eq!(host_id(&w).unwrap(), host);
        }
        for bad in ["", "Upper", "has space", &"a".repeat(64)] {
            assert!(matches!(
                host_id(&WorkerId::new(bad)),
                Err(MapError::Host(_))
            ));
        }
    }

    /// A lease prints as `<term>-<seq>`, the text of `js_types::LeaseId`, at the extremes too.
    #[test]
    fn a_lease_prints_as_term_and_seq() {
        for (term, seq) in [(0, 0), (1, 9), (3, 12), (u64::MAX, u64::MAX)] {
            let text = lease_text(SchedLeaseId::new(term, seq));
            assert_eq!(text, format!("{term}-{seq}"));
            assert_eq!(text, js_types::LeaseId::new(term, seq).to_string());
        }
    }

    /// Asserts that a host whose class is a full spelling reports the canonical family as
    /// `gpu.kind` and states its accelerator (the family, the count, the variant's memory
    /// and form factor), and that a class that is not a model name stays as written.
    /// Catches a report that keeps the raw spelling, which a family request would miss.
    #[test]
    fn a_hosts_accelerator_is_reported_with_its_family_as_gpu_kind() {
        let full = resources(8000, 1 << 30, 8, Some("nvidia-a100-sxm4-80gb"));
        let (_, caps) = host(&shape(full, &[])).unwrap();
        assert_eq!(caps.exact["gpu.kind"], "nvidia-a100");
        let accelerator = caps.accelerator.unwrap();
        assert_eq!(accelerator.model.as_str(), "nvidia-a100");
        assert_eq!(accelerator.count, 8);
        assert_eq!(accelerator.memory_per_device, Some(80 << 30));
        assert_eq!(accelerator.form_factor, Some(js_caps::FormFactor::Sxm));
        let odd = resources(8000, 1 << 30, 1, Some("Not A Model"));
        let (_, caps) = host(&shape(odd, &[])).unwrap();
        assert_eq!(caps.exact["gpu.kind"], "Not A Model");
        assert_eq!(caps.accelerator, None);
    }

    /// Asserts that a shape's own `accelerator.*` capabilities do not override what its
    /// accelerator reports: a shape of eight 80 GiB devices that also writes
    /// `accelerator.count=1` is reported with eight. Catches a capability that shadows the
    /// booked count.
    #[test]
    fn a_shapes_accelerator_keys_are_decided_by_its_accelerator() {
        let full = resources(8000, 1 << 30, 8, Some("nvidia-a100-sxm4-80gb"));
        let (_, caps) = host(&shape(full, &[("accelerator.count", "1")])).unwrap();
        assert_eq!(caps.accelerator.unwrap().count, 8);
    }

    /// Asserts that requests for a family and for the host's own full spelling are placed
    /// on a host of eight `nvidia-a100-sxm4-80gb`, that another family and a variant with
    /// more memory than the host's (the 80 GiB variant on a host of 40 GiB devices) are not,
    /// and that a request with no `accelerator.*` keys is held to the need its booked class
    /// states: the full spelling runs on its variant and not on the 40 GiB one, the family
    /// on any. Catches a family request that is not placed, and a variant that is placed on
    /// a smaller one.
    #[test]
    fn requests_resolve_family_and_variant_against_the_hosts_class() {
        let runnable_on = |host_class: &str, class: &str| {
            let shape = shape(resources(8000, 1 << 30, 8, Some(host_class)), &[]);
            let (capacity, caps) = host(&shape).unwrap();
            let keys = [("accelerator.model", class), ("accelerator.count", "4")];
            let wanted = request(resources(1000, 1, 4, Some(class)), &keys);
            job(&wanted, "j").unwrap().runnable_on(&caps, &capacity)
        };
        let (a80, a40) = ("nvidia-a100-sxm4-80gb", "nvidia-a100-sxm4-40gb");
        assert!(runnable_on(a80, "nvidia-a100"));
        assert!(runnable_on(a80, a80));
        assert!(!runnable_on(a80, "nvidia-h100"));
        assert!(!runnable_on(a40, a80));
        let (capacity, caps) = host(&shape(resources(8000, 1 << 30, 8, Some(a80)), &[])).unwrap();
        let bare = request(resources(1000, 1, 4, Some(a80)), &[]);
        assert!(job(&bare, "j").unwrap().runnable_on(&caps, &capacity));
        let bare_family = request(resources(1000, 1, 4, Some("nvidia-a100")), &[]);
        assert!(
            job(&bare_family, "j")
                .unwrap()
                .runnable_on(&caps, &capacity)
        );
        let (capacity, caps) = host(&shape(resources(8000, 1 << 30, 8, Some(a40)), &[])).unwrap();
        assert!(
            !job(&bare, "j").unwrap().runnable_on(&caps, &capacity),
            "a booked full spelling pins its variant without stored keys"
        );
        let vendor = request(
            resources(1000, 1, 4, Some(a80)),
            &[("accelerator.vendor", "nvidia")],
        );
        assert!(
            !job(&vendor, "j").unwrap().runnable_on(&caps, &capacity),
            "a vendor key beside a booked full spelling keeps its pin"
        );
        let odd = shape(resources(8000, 1 << 30, 8, Some("Not A Model")), &[]);
        let (capacity, caps) = host(&odd).unwrap();
        let same = request(resources(1000, 1, 1, Some("Not A Model")), &[]);
        assert!(job(&same, "j").unwrap().runnable_on(&caps, &capacity));
        let other = request(resources(1000, 1, 1, Some("Not B Model")), &[]);
        assert!(
            !job(&other, "j").unwrap().runnable_on(&caps, &capacity),
            "a class that is not a model name is matched as written"
        );
    }

    /// Asserts that a `gpu.kind` capability that resolves to the family of the request's
    /// class or of its `accelerator.model` is taken, and one that resolves to another
    /// family is `MapError::GpuClass` naming the family and the capability. Catches a
    /// request whose class and capability disagree being placed on either.
    #[test]
    fn a_gpu_kind_capability_must_name_the_requests_family() {
        let full = resources(1000, 1, 1, Some("nvidia-a100-sxm4-80gb"));
        assert!(needs(&request(full.clone(), &[("gpu.kind", "nvidia-a100")])).is_ok());
        assert_eq!(
            needs(&request(full, &[("gpu.kind", "nvidia-h100")])).unwrap_err(),
            MapError::GpuClass {
                class: "nvidia-a100".into(),
                capability: "nvidia-h100".into(),
            }
        );
        let none = resources(1000, 1, 0, None);
        let by_model = [
            ("accelerator.model", "nvidia-h100-80gb-hbm3"),
            ("gpu.kind", "nvidia-a100"),
        ];
        assert_eq!(
            needs(&request(none, &by_model)).unwrap_err(),
            MapError::GpuClass {
                class: "nvidia-h100".into(),
                capability: "nvidia-a100".into(),
            }
        );
    }

    /// The `vm` driver and the VM slots of a host's capacity.
    fn vm_node(slots: &[(&str, &str)]) -> (js_types::sched::Resources, NodeCaps) {
        host(&shape(resources(8000, 16 << 30, 0, None), slots)).unwrap()
    }

    /// A VM lease of `image` booking 2 cores and 4 GiB and one VM slot.
    fn vm_job(image: &str) -> SchedRequest {
        let asked = request(resources(2000, 4 << 30, 0, None), &[("vm.image", image)]);
        SchedRequest {
            kind: LeaseKind::Vm,
            resources: booking(&asked.resources).with_vms(1),
            ..job(&asked, "vm").unwrap()
        }
    }

    /// Asserts that a host reporting `vm.slots` of 3 serves the `vm` lease kind and has 3 VM
    /// slots, and that a host reporting 0 or nothing has no `vm` driver and no slot, while it
    /// still serves actions. Catches a VM host booked with no slot, a host without VM slots
    /// taken for a VM host, and a `vm.slots` count dropped or clamped to two.
    #[test]
    fn a_host_reports_the_vm_driver_and_its_slots_from_vm_slots() {
        let (capacity, caps) = vm_node(&[("vm.slots", "3")]);
        assert_eq!(capacity.vms, 3);
        assert!(caps.drivers.contains("vm"));
        assert!(
            LeaseKind::Vm
                .drivers()
                .iter()
                .any(|d| caps.drivers.contains(*d))
        );
        assert!(caps.drivers.contains("container"));
        for slots in [&[("vm.slots", "0")][..], &[][..]] {
            let (capacity, caps) = vm_node(slots);
            assert_eq!(capacity.vms, 0);
            assert!(!caps.drivers.contains("vm"));
            assert!(caps.drivers.contains("container"));
        }
        let (_, caps) = vm_node(&[("vm.slots", "1")]);
        assert!(caps.drivers.contains("vm"));
    }

    /// Asserts that a VM lease for an image runs on a host with a VM slot that reports an image
    /// of the same digest under any name, and on no host that reports another digest, no image,
    /// no slot (`vm.slots=0` or absent), or a slot count of which none is free. Catches an image
    /// matched by name, a VM lease served by a host with no VM driver, and one that books no
    /// slot.
    #[test]
    fn a_vm_lease_runs_only_on_a_host_with_a_slot_and_the_images_digest() {
        let wanted = format!("base@sha256:{}", "ab".repeat(32));
        let other = format!("base@sha256:{}", "cd".repeat(32));
        let renamed = format!("renamed@sha256:{}", "ab".repeat(32));
        let lease = vm_job(&wanted);
        let runs_on = |caps: &[(&str, &str)]| {
            let (capacity, node) = vm_node(caps);
            lease.runnable_on(&node, &capacity)
        };
        assert!(runs_on(&[("vm.slots", "1"), ("vm.image", &wanted)]));
        assert!(runs_on(&[("vm.slots", "1"), ("vm.image", &renamed)]));
        assert!(!runs_on(&[("vm.slots", "1"), ("vm.image", &other)]));
        assert!(!runs_on(&[("vm.slots", "1")]));
        assert!(!runs_on(&[("vm.slots", "0"), ("vm.image", &wanted)]));
        assert!(!runs_on(&[("vm.image", &wanted)]));
    }
}
