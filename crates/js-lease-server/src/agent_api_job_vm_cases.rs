//! Through the heartbeats: a job that runs in a VM is placed on and started only at a host whose
//! hello reports VM slots and its guest image, and with mounts only at one that also reports
//! `vm-mounts`.

use js_types::VmImage;
use serde_json::json;

use super::*;
use crate::agent_api::job_rig::Rig;

impl Rig {
    /// Registers `host` past the route, as a Linux agent that reports the `per-job` capability,
    /// `slots` VM slots (`vm.slots`) and the guest image `image` (`vm.image`); a `slots` of
    /// `None` leaves `vm.slots` out of the hello.
    pub(crate) fn register_vm(&mut self, host: &str, slots: Option<u64>, image: &VmImage) {
        let mut capabilities = json!({
            "per-job": "true",
            "vm.image": image.as_str(),
            "arch": "x86_64",
        });
        if let Some(slots) = slots {
            capabilities["vm.slots"] = json!(slots.to_string());
        }
        self.register_with(host, capabilities);
    }

    /// Registers `host` as [`Rig::register_vm`] with two VM slots and `image`, and `vm-mounts`
    /// as `vm_mounts` says, when given.
    pub(crate) fn register_vm_mounts(
        &mut self,
        host: &str,
        image: &VmImage,
        vm_mounts: Option<&str>,
    ) {
        let mut capabilities = json!({
            "per-job": "true",
            "vm.image": image.as_str(),
            "vm.slots": "2",
            "arch": "x86_64",
        });
        if let Some(value) = vm_mounts {
            capabilities["vm-mounts"] = json!(value);
        }
        self.register_with(host, capabilities);
    }
}

/// The guest image of a host, named `name`, of the digest made of `fill`.
fn guest(name: &str, fill: &str) -> VmImage {
    VmImage::of(name, &fill.repeat(64)).unwrap()
}

/// A job that runs in a VM from `image`.
fn vm_spec(image: &VmImage) -> js_jobs::JobSpec {
    js_jobs::JobSpec {
        image: None,
        vm: Some(js_jobs::VmJob {
            image: image.clone(),
            outputs: Vec::new(),
        }),
        ..spec()
    }
}

/// A job that runs in a VM is placed on, and started on, only a host whose hello reports
/// `vm.slots` and a `vm.image` of the job's digest: of a host with another digest and one with
/// the digest under another name, the job lands on the second and its start is `kind: vm` with
/// the job's own image text, and the first is sent no start. A host with the image and no
/// `vm.slots` is never sent one: with only it registered the job stays queued, and a job
/// already placed on it is sent no start and stays placed. Catches a VM job placed on or sent
/// to a host that cannot run it (it would run as an action, or be refused for its image).
#[tokio::test]
async fn a_vm_job_is_started_only_on_a_host_reporting_vm_slots_and_its_image() {
    let wanted = guest("linux-base", "c");
    let mut placing = placing_rig("vm_capable");
    placing.register_vm("host-a", Some(2), &guest("linux-base", "d"));
    placing.register_vm("host-b", Some(2), &guest("renamed", "c"));
    let new = NewJob {
        id: Some(JobId::parse("job-v").unwrap()),
        spec: vm_spec(&wanted),
        priority: 0,
        client: None,
    };
    let id = placing.jobs.insert_queued(new).unwrap().record.id;
    for host in ["host-a", "host-b"] {
        let reply = placing.beat(&FakeAgent::new(host)).await.unwrap();
        assert!(reply.commands.is_empty() | (host == "host-b"), "{host}");
    }
    assert_eq!(placing.allocation(&id).host.as_str(), "host-b");
    let sent = starts(&placing.beat(&FakeAgent::new("host-b")).await.unwrap());
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].kind, js_agent_wire::StartKind::Vm);
    assert_eq!(sent[0].image, wanted.as_str());
    assert!(starts(&placing.beat(&FakeAgent::new("host-a")).await.unwrap()).is_empty());

    let mut lacking = placing_rig("vm_no_slots");
    lacking.register_vm("host-a", None, &wanted);
    let new = NewJob {
        id: Some(JobId::parse("job-y").unwrap()),
        spec: vm_spec(&wanted),
        priority: 0,
        client: None,
    };
    let queued = lacking.jobs.insert_queued(new).unwrap().record.id;
    for _ in 0..2 {
        let reply = lacking.beat(&FakeAgent::new("host-a")).await.unwrap();
        assert!(reply.commands.is_empty());
    }
    assert_eq!(lacking.job(&queued).state, JobState::Queued);

    let mut stale = rig("vm_placed_elsewhere", true);
    stale.register_vm("host-a", None, &wanted);
    let (elsewhere, _) =
        super::job_rig::placed(&stale.jobs, "job-w", "host-a", vm_spec(&wanted), BOOKED);
    let reply = stale.beat(&FakeAgent::new("host-a")).await.unwrap();
    assert_eq!(starts(&reply), Vec::new());
    assert_eq!(
        stale.states(&elsewhere.id),
        (JobState::Placed, AllocationStep::Booked)
    );
}

/// [`vm_spec`] with a host path as a `READ_ONLY` mount and a put directory as its `READ_WRITE`
/// mount, holding the capability `vm-mounts=true` the job service records for it.
fn mounted_vm_spec(image: &VmImage) -> js_jobs::JobSpec {
    let mount = |source: &str, target: &str, mode| js_agent_wire::JobMount {
        source: js_agent_wire::MountSource::HostPath {
            path: source.to_owned(),
        },
        target: target.to_owned(),
        mode,
        sub_path: None,
        no_exec: false,
        propagation: js_agent_wire::Propagation::Private,
    };
    let mut spec = vm_spec(image);
    spec.mounts = vec![
        mount("/srv/tree", "/work/src", js_agent_wire::MountMode::ReadOnly),
        mount("/srv/put", "/work/out", js_agent_wire::MountMode::ReadWrite),
    ];
    spec.constraints
        .capabilities
        .insert(js_caps::VM_MOUNTS.to_owned(), js_caps::FLAG_SET.to_owned());
    spec
}

/// A VM job with mounts is placed on, and started on, only a host whose hello reports
/// `vm-mounts=true` beside its slots and image: of a host that reports no such key, one that
/// reports `false` and one that reports it, the job lands on the third, and its start is
/// `kind: vm` carrying the job's mounts; the others are sent no start. A job already placed on
/// a host that does not report it is sent no start and stays placed. Catches a VM job's mounts
/// placed on or sent to an agent that cannot make them in its guest.
#[tokio::test]
async fn a_vm_job_with_mounts_is_started_only_on_a_host_reporting_vm_mounts() {
    let wanted = guest("linux-base", "c");
    let mut placing = placing_rig("vm_mounts_capable");
    placing.register_vm_mounts("host-a", &wanted, None);
    placing.register_vm_mounts("host-b", &wanted, Some("false"));
    placing.register_vm_mounts("host-c", &wanted, Some("true"));
    let new = NewJob {
        id: Some(JobId::parse("job-m").unwrap()),
        spec: mounted_vm_spec(&wanted),
        priority: 0,
        client: None,
    };
    let id = placing.jobs.insert_queued(new).unwrap().record.id;
    for host in ["host-a", "host-b", "host-c"] {
        let reply = placing.beat(&FakeAgent::new(host)).await.unwrap();
        assert!(reply.commands.is_empty() | (host == "host-c"), "{host}");
    }
    assert_eq!(placing.allocation(&id).host.as_str(), "host-c");
    let sent = starts(&placing.beat(&FakeAgent::new("host-c")).await.unwrap());
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].kind, js_agent_wire::StartKind::Vm);
    assert_eq!(sent[0].mounts, mounted_vm_spec(&wanted).mounts);
    for host in ["host-a", "host-b"] {
        let reply = placing.beat(&FakeAgent::new(host)).await.unwrap();
        assert!(starts(&reply).is_empty(), "{host}");
    }

    let mut stale = rig("vm_mounts_placed_elsewhere", true);
    stale.register_vm_mounts("host-a", &wanted, None);
    let (elsewhere, _) = super::job_rig::placed(
        &stale.jobs,
        "job-w",
        "host-a",
        mounted_vm_spec(&wanted),
        BOOKED,
    );
    let reply = stale.beat(&FakeAgent::new("host-a")).await.unwrap();
    assert_eq!(starts(&reply), Vec::new());
    assert_eq!(
        stale.states(&elsewhere.id),
        (JobState::Placed, AllocationStep::Booked)
    );
}
