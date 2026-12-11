//! A VM start's mounts and outputs through the whole lifecycle, on a host whose VMs take
//! them: what the admission lets through and what it refuses, the file system prepared by the
//! VM runtime and never by the other runtime (and the other way round), the run's disks and
//! outputs, and the finding `outputs-failed` for an output that did not reach the put mount.

use std::sync::Arc;

use js_agent::lifecycle::{Event, Lifecycle, NoChecks, Runtime};
use js_agent::vm::{VmRuntime, WithVms};
use js_agent_wire::{Command, JobResult, Outcome, refusal};
use js_vm_lease::fake::{Call, FakeDriver};
use js_vm_lease::{OutputCopy, Step, VmMount, VmMountMode};
use serde_json::{Value, json};

use super::lifecycle::{listing, refused, start_of};
use super::mount_rig::{FakeDirs, OWNER, answered, platform, roots_in};
use super::vm;
use crate::lifecycle::fake::{FakeRuntime, Log, ManualClock};
use crate::lifecycle::{cleanup, config_in, names, reply};
use crate::support::Scratch;

/// A lifecycle over the VM runtime of a host whose VMs take mounts beneath the roots `data`
/// and `ro` (read-only), beside a fake runtime that gives layers, with what a test looks at.
struct Rig {
    life: Lifecycle,
    /// Every event of the lifecycle's applies and steps that went through the rig, in order:
    /// a VM's thread may end the run during any step, so the helpers look here, not only at
    /// the events of the steps they take themselves.
    events: Vec<Event>,
    fake: FakeRuntime,
    log: Log,
    driver: Arc<FakeDriver>,
    dirs: Arc<FakeDirs>,
    dir: Scratch,
}

fn rig(name: &str, driver: FakeDriver) -> Rig {
    let dir = Scratch::new(name);
    let mut config = config_in(&dir, false);
    config.mounts = roots_in(&dir);
    let (log, clock) = (Log::default(), ManualClock::default());
    let fake = FakeRuntime::new(&log, &clock);
    fake.give_layers();
    let (driver, dirs) = (Arc::new(driver), FakeDirs::new());
    let vms = VmRuntime::with_host_dirs(driver.clone(), platform(&config.mounts), dirs.clone());
    let runtime: Box<dyn Runtime> = Box::new(WithVms::new(vms, Box::new(fake.clone())));
    let adopted = Lifecycle::adopt(config, runtime, Box::new(NoChecks), Box::new(clock));
    Rig {
        life: adopted.unwrap().0,
        events: Vec::new(),
        fake,
        log,
        driver,
        dirs,
        dir,
    }
}

impl Rig {
    /// The text of the host path `rest` below the root `name`.
    fn at(&self, name: &str, rest: &str) -> String {
        format!("{}/{rest}", self.dir.path(name).display())
    }

    /// A host-path mount of `rest` below the root `name`, as the server's JSON says it.
    fn mount(&self, (name, rest): (&str, &str), target: &str, mode: &str) -> Value {
        json!({
            "source": { "type": "host_path", "path": self.at(name, rest) },
            "target": target,
            "mode": mode,
        })
    }

    /// Applies `commands`: the events, which the rig also keeps.
    fn apply(&mut self, commands: Vec<Command>) -> Vec<Event> {
        let events = self.life.apply(&reply(commands));
        self.events.extend(events.iter().cloned());
        events
    }

    /// Steps the lifecycle once: the events of the step, which the rig also keeps.
    fn step(&mut self) -> Vec<Event> {
        let events = self.life.step();
        self.events.extend(events.iter().cloned());
        events
    }

    /// Applies the start of `job_id` with `extra`, and steps until the lifecycle says it
    /// started (`started <job>`): the names of the events since the apply. The steps wait on
    /// the lookups of the start's host paths, which threads of the VM runtime answer
    /// ([`answered`]); the VM may run to its end during any of them, which the rig keeps.
    fn started(&mut self, job_id: &str, extra: &Value) -> Vec<String> {
        let from = self.events.len();
        self.apply(vec![start_of(job_id, extra)]);
        let begun = format!("started {job_id}");
        answered(&format!("the event `{begun}`"), || {
            let seen = names(&self.events[from..]).contains(&begun);
            if !seen {
                self.step();
            }
            seen.then_some(())
        });
        names(&self.events[from..])
    }

    /// The result of `job_id` and every event the rig kept, once the driver was asked to stop
    /// the job's VM and one step has run since. One step is enough, whatever the threads do:
    /// the VM's thread reports the command's end before it asks the driver to stop the VM, so
    /// that step's poll takes the end; the removal in the same step waits for the VM's
    /// destroy, and the rest of the cleanup has no thread of its own here, so the step frees
    /// the slot. A VM that ended in an earlier step (while `started` stepped) has its result
    /// and cleanup among the kept events already.
    fn finished(&mut self, job_id: &str) -> (JobResult, Vec<Event>) {
        self.driver.wait_for(&vm(job_id), Step::Stop);
        self.step();
        let freed = names(&self.events).contains(&format!("freed {job_id}"));
        match (freed, listing(&self.life, job_id).result) {
            (true, Some(result)) => (result, self.events.clone()),
            _ => panic!(
                "{job_id} has no result and no `freed {job_id}` in the step after its VM's stop: {:?}",
                names(&self.events)
            ),
        }
    }

    /// The lines the fake runtime logged that begin with `what`.
    fn logged(&self, what: &str) -> Vec<String> {
        let log = self.log.borrow();
        log.iter()
            .filter(|line| line.starts_with(what))
            .cloned()
            .collect()
    }
}

/// The finding texts of `code` among `events`.
fn findings(events: &[Event], code: &str) -> Vec<String> {
    events
        .iter()
        .filter_map(|event| match event {
            Event::Finding(finding) if finding.code == code => Some(finding.message.clone()),
            _ => None,
        })
        .collect()
}

/// The mounts, the request's outputs and the copy the driver was given for the one VM.
fn given(driver: &FakeDriver) -> (Vec<VmMount>, Vec<String>, Option<OutputCopy>) {
    let calls = driver.calls();
    let mounts = calls.iter().find_map(|call| match call {
        Call::Boot(_, _, _, mounts) => Some(mounts.clone()),
        _ => None,
    });
    let exec = calls.iter().find_map(|call| match call {
        Call::Exec(_, request) => Some(request.outputs.clone()),
        _ => None,
    });
    let copy = calls.iter().find_map(|call| match call {
        Call::Collect(_, _, copy) => Some(copy.clone()),
        _ => None,
    });
    (mounts.unwrap(), exec.unwrap(), copy.unwrap())
}

/// Asserts that a VM start with a read-only mount and a put mount, declaring an output below
/// the put mount, runs end to end: the VM runtime looks up the mounts (the other runtime never
/// hears of the run's file system), the VM boots with both, the guest is asked for the output
/// at its disk path, the driver is asked to copy it with the platform's owner, the job
/// succeeds and nothing is found failed. Catches a VM start whose file system went to the
/// other runtime, a boot without the mounts, and an output that was not asked of the driver.
#[test]
fn a_vm_start_with_mounts_and_an_output_runs_with_both() {
    let mut rig = rig("vm-mounts-life", FakeDriver::new());
    let extra = json!({
        "mounts": [
            rig.mount(("data", "src"), "/work/src", "read_only"),
            rig.mount(("data", "put"), "/work/.kbf-out", "read_write"),
        ],
        "vm_outputs": ["/work/.kbf-out/pack"],
    });
    rig.started("job-vm", &extra);
    let (result, events) = rig.finished("job-vm");
    assert_eq!(result.outcome, Outcome::Succeeded);
    assert_eq!(findings(&events, "outputs-failed"), Vec::<String>::new());

    let (mounts, exec, copy) = given(&rig.driver);
    let data = rig.dir.path("data");
    assert_eq!(
        mounts,
        [
            VmMount {
                index: 0,
                target: "/work/src".to_owned(),
                no_exec: false,
                mode: VmMountMode::ReadOnly {
                    source: data.join("src"),
                },
            },
            VmMount {
                index: 1,
                target: "/work/.kbf-out".to_owned(),
                no_exec: false,
                mode: VmMountMode::ReadWrite,
            },
        ]
    );
    assert_eq!(exec, ["m/1/pack"]);
    let copy = copy.unwrap();
    assert_eq!(
        (copy.index, copy.outputs, copy.put_dir),
        (1, vec!["pack".to_owned()], data.join("put"))
    );
    assert_eq!((copy.owner.uid, copy.owner.gid), OWNER);
    assert_eq!(rig.logged("resolve"), Vec::<String>::new());
    assert_eq!(rig.logged("assemble"), Vec::<String>::new());
    assert_eq!(rig.logged("discard"), Vec::<String>::new());
    assert!(rig.fake.created().is_empty());
}

/// Asserts that an output that did not reach the put mount (here: one outside it) is the one
/// finding `outputs-failed`, with the paths and why in full, that the job's result and exit
/// status are the command's own, that the cleanup goes on in its order and the host is not
/// tainted. Catches an output failure that taints the host, one that changes the job's
/// outcome, and a finding that names no path.
#[test]
fn a_failed_output_is_a_finding_and_not_a_taint() {
    let mut rig = rig("vm-mounts-outputs-failed", FakeDriver::new());
    let extra = json!({
        "mounts": [rig.mount(("data", "put"), "/work/.kbf-out", "read_write")],
        "vm_outputs": ["/etc/passwd", "/work/.kbf-out/pack"],
    });
    rig.started("job-vm", &extra);
    let (result, events) = rig.finished("job-vm");
    assert_eq!(
        (result.outcome, result.exit_code),
        (Outcome::Succeeded, Some(0))
    );
    assert_eq!(
        findings(&events, "outputs-failed"),
        [
            "outputs not copied: /etc/passwd: it is not a file below the read-write mount's \
             target /work/.kbf-out"
        ]
    );
    let order = names(&events);
    let position = |name: &str| order.iter().position(|seen| seen == name).unwrap();
    assert!(position("result job-vm") < position("finding job-vm outputs-failed"));
    assert!(position("finding job-vm outputs-failed") < position("container removed job-vm"));
    assert!(
        order.contains(&"scratch removed job-vm".to_owned()),
        "{order:?}"
    );
    assert!(!rig.life.is_tainted());
}

/// Asserts that a VM whose whole life, from its clone to its destroy, is over before the test
/// looks for its result (the driver has destroyed it, and a step has taken its end and its
/// cleanup) is still found finished, with its result and its cleanup in their order. Catches
/// a helper that looks only at the events of the steps it runs itself, which reports a VM
/// that ended while an earlier step ran as one that never finished.
#[test]
fn a_vm_that_ends_before_its_result_is_looked_for_is_found_finished() {
    let mut rig = rig("vm-mounts-ended-early", FakeDriver::new());
    let extra = json!({
        "mounts": [rig.mount(("data", "put"), "/work/.kbf-out", "read_write")],
    });
    rig.started("job-vm", &extra);
    // The VM's thread has run to its end, so the next step takes the end and the cleanup.
    rig.driver.wait_for(&vm("job-vm"), Step::Destroy);
    rig.step();
    let (result, events) = rig.finished("job-vm");
    assert_eq!(result.outcome, Outcome::Succeeded);
    let ended: Vec<String> = std::iter::once("result job-vm".to_owned())
        .chain(cleanup("job-vm"))
        .collect();
    let order = names(&events);
    let seen: Vec<String> = order
        .into_iter()
        .filter(|name| ended.contains(name))
        .collect();
    assert_eq!(seen, ended);
}

/// Asserts that a VM start whose file system a VM that takes mounts still cannot take is
/// refused at admission with the code of what is wrong and makes nothing: a layer or a
/// copy-on-write mount (`rootfs-unsupported-here`), a second read-write mount, a ninth
/// read-only one, a host path beneath no root, a read-write mount beneath a read-only root
/// and a provider's tree this agent was not given (`input-not-allowed`). Catches a VM run with
/// less than it asked for, and a start let past the checks of the host paths.
#[test]
fn a_vm_start_the_vm_cannot_take_is_refused_with_its_code() {
    let cases = [
        ("layer", "layers", refusal::ROOTFS_UNSUPPORTED_HERE),
        ("copy-on-write", "mounts", refusal::ROOTFS_UNSUPPORTED_HERE),
        ("second read-write", "mounts", refusal::INPUT_NOT_ALLOWED),
        ("ninth read-only", "mounts", refusal::INPUT_NOT_ALLOWED),
        ("beneath no root", "mounts", refusal::INPUT_NOT_ALLOWED),
        (
            "read-write in a read-only root",
            "mounts",
            refusal::INPUT_NOT_ALLOWED,
        ),
        ("provider not given", "mounts", refusal::INPUT_NOT_ALLOWED),
    ];
    for (what, _, code) in cases {
        let mut rig = rig("vm-mounts-refused", FakeDriver::new());
        let at = |name: &str, rest: &str| rig.at(name, rest);
        let extra = match what {
            "layer" => json!({ "layers": [{ "type": "host_path", "path": at("data", "l") }] }),
            "copy-on-write" => {
                json!({ "mounts": [rig.mount(("data", "a"), "/work/a", "copy_on_write")] })
            }
            "second read-write" => json!({ "mounts": [
                rig.mount(("data", "a"), "/work/a", "read_write"),
                rig.mount(("data", "b"), "/work/b", "read_write"),
            ] }),
            "ninth read-only" => {
                let all: Vec<Value> = (0..9)
                    .map(|n| {
                        rig.mount(
                            ("data", &format!("t{n}")),
                            &format!("/work/t{n}"),
                            "read_only",
                        )
                    })
                    .collect();
                json!({ "mounts": all })
            }
            "beneath no root" => json!({ "mounts": [{
                "source": { "type": "host_path", "path": "/elsewhere/tree" },
                "target": "/work/a",
            }] }),
            "read-write in a read-only root" => {
                json!({ "mounts": [rig.mount(("ro", "a"), "/work/a", "read_write")] })
            }
            _ => json!({ "mounts": [{
                "source": { "type": "provider", "provider": "tierstore", "ref": "k1" },
                "target": "/work/a",
            }] }),
        };
        let events = rig.apply(vec![start_of("job-vm", &extra)]);
        assert_eq!(refused(&events, "job-vm").0, code, "{what}");
        assert!(rig.driver.calls().is_empty(), "{what}");
        assert!(rig.dirs.opened().is_empty(), "{what}");
        assert!(rig.logged("resolve").is_empty(), "{what}");
    }
}

/// Asserts the boundary of the mounts a VM takes: eight read-only mounts and one read-write
/// mount are admitted and boot the VM with all nine disks' worth of mounts, in order. Catches
/// a bound set one too low.
#[test]
fn a_vm_start_with_eight_read_only_mounts_and_a_put_mount_is_admitted() {
    let mut rig = rig("vm-mounts-eight", FakeDriver::new());
    let mut mounts: Vec<Value> = (0..8)
        .map(|n| {
            rig.mount(
                ("data", &format!("t{n}")),
                &format!("/work/t{n}"),
                "read_only",
            )
        })
        .collect();
    mounts.push(rig.mount(("data", "put"), "/work/.kbf-out", "read_write"));
    let events = rig.started("job-vm", &json!({ "mounts": mounts }));
    assert!(events.contains(&"started job-vm".to_owned()), "{events:?}");
    let (result, _) = rig.finished("job-vm");
    assert_eq!(result.outcome, Outcome::Succeeded);
    let (booted, exec, copy) = given(&rig.driver);
    assert_eq!(booted.len(), 9);
    assert_eq!(booted[8].mode, VmMountMode::ReadWrite);
    assert_eq!((exec, copy), (Vec::new(), None));
}

/// Asserts that a container start and a VM start of one agent each have their file system
/// prepared by their own runtime: the container's lookups, assembly and discard reach the other
/// runtime and nothing of the VM runtime's, the VM's reach the VM runtime and never the other
/// runtime (the run is no VM run any more once discarded). Catches a VM run's host paths
/// looked up by the container runtime, and a container run's sent to the VM runtime, which
/// would refuse it.
#[test]
fn a_container_start_and_a_vm_start_are_prepared_by_their_own_runtimes() {
    // The VM's command is held while the container run is prepared, so both runs are live
    // at once and the VM ends only when the test lets it.
    let mut rig = rig("vm-mounts-routing", FakeDriver::new().holding());
    let vm_mounts = json!({ "mounts": [rig.mount(("data", "vm-tree"), "/work/t", "read_only")] });
    let host_mounts = json!({
        "kind": "action",
        "mounts": [rig.mount(("data", "host-tree"), "/work/t", "read_only")],
    });
    rig.started("job-vm", &vm_mounts);
    rig.apply(vec![start_of("job-host", &host_mounts)]);
    for _ in 0..4 {
        rig.step();
    }
    assert!(!rig.logged("resolve job-host").is_empty());
    assert_eq!(rig.logged("assemble job-host").len(), 1);
    assert_eq!(rig.logged("resolve job-vm"), Vec::<String>::new());
    assert_eq!(rig.logged("assemble job-vm"), Vec::<String>::new());
    let opened = rig.dirs.opened();
    assert_eq!(opened.len(), 1);
    assert!(opened[0].1.ends_with("vm-tree"), "{opened:?}");

    rig.driver.wait_for(&vm("job-vm"), Step::Exec);
    rig.driver.finish(&vm("job-vm"));
    let (result, _) = rig.finished("job-vm");
    assert_eq!(result.outcome, Outcome::Succeeded);
    rig.fake.exit("job-host", 0);
    for _ in 0..8 {
        rig.step();
    }
    assert_eq!(rig.logged("discard job-host"), ["discard job-host"]);
    assert_eq!(rig.logged("discard job-vm"), Vec::<String>::new());
    assert_eq!(rig.driver.steps_of(&vm("job-host")), []);
}
