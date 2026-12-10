//! A VM run's declared outputs through [`VmRuntime`]: what the guest is asked to report, what
//! the driver is asked to copy into the put mount, and the removal's `outputs-failed` for each
//! way an output fails to reach it. The driver is the recording fake.

use std::path::Path;
use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use js_agent::lifecycle::{FsPrepared, Runtime, RuntimeError};
use js_agent::vm::VmRuntime;
use js_agent_wire::MountMode;
use js_vm_lease::fake::{Call, FakeDriver};
use js_vm_lease::{
    Collected, ExecEnd, ExecRequest, OutputCopy, OwnerIds, Step, VmDriver, VmError, VmMount,
    VmName, VmSize,
};

use super::mount_rig::{FakeDirs, OWNER, fs_of, mount, platform, roots_in, settled};
use super::{ended, spec, vm};
use crate::support::Scratch;

/// The target of the put mount in these tests.
const PUT: &str = "/work/.kbf-out";

/// A driver over the fake whose clone waits until the test opens a gate (when it holds one),
/// and whose collect reports no copy at all (when it is an older helper's).
struct Edited {
    inner: FakeDriver,
    gate: Mutex<Option<Receiver<()>>>,
    silent: bool,
}

impl Edited {
    fn new(inner: FakeDriver) -> Self {
        Self {
            inner,
            gate: Mutex::new(None),
            silent: false,
        }
    }
}

impl VmDriver for Edited {
    fn clone_base(&self, vm: &VmName) -> Result<(), VmError> {
        let gate = self.gate.lock().unwrap().take();
        if let Some(gate) = gate {
            gate.recv().unwrap();
        }
        self.inner.clone_base(vm)
    }
    fn boot(
        &self,
        vm: &VmName,
        size: VmSize,
        cgroup: Option<&Path>,
        mounts: &[VmMount],
    ) -> Result<(), VmError> {
        self.inner.boot(vm, size, cgroup, mounts)
    }
    fn wait_ready(&self, vm: &VmName) -> Result<(), VmError> {
        self.inner.wait_ready(vm)
    }
    fn run_command(&self, vm: &VmName, request: &ExecRequest) -> Result<ExecEnd, VmError> {
        self.inner.run_command(vm, request)
    }
    fn kill(&self, vm: &VmName) {
        self.inner.kill(vm);
    }
    fn collect(
        &self,
        vm: &VmName,
        tail: usize,
        copy: Option<&OutputCopy>,
    ) -> Result<Collected, VmError> {
        let mut collected = self.inner.collect(vm, tail, copy)?;
        if self.silent {
            collected.outputs.clear();
        }
        Ok(collected)
    }
    fn stop(&self, vm: &VmName) -> Result<(), VmError> {
        self.inner.stop(vm)
    }
    fn destroy(&self, vm: &VmName) -> Result<(), VmError> {
        self.inner.destroy(vm)
    }
    fn leftovers(&self) -> Result<Vec<VmName>, VmError> {
        self.inner.leftovers()
    }
}

/// A runtime over `driver` whose host has the roots of `dir`; when `put`, `run-1`'s file
/// system is looked up, one read-write mount at [`PUT`], so it has a put mount.
fn runtime(dir: &Scratch, driver: Arc<dyn VmDriver>, put: bool) -> VmRuntime {
    let platform = platform(&roots_in(dir));
    let mut rt = VmRuntime::with_host_dirs(driver, platform, FakeDirs::new());
    if put {
        let path = format!("{}/put", dir.path("data").display());
        let fs = fs_of(vec![mount(&path, PUT, MountMode::ReadWrite)]);
        assert_eq!(settled(&mut rt, "run-1", &fs, 0), FsPrepared::Ready);
    }
    rt
}

/// Starts `run-1` declaring `outputs`, waits for its VM's end, and removes it.
fn run(rt: &mut VmRuntime, driver: &FakeDriver, outputs: &[&str]) -> Result<(), RuntimeError> {
    let mut start = spec("run-1", &["make"]);
    start.vm_outputs = outputs.iter().map(|output| (*output).to_owned()).collect();
    let id = rt.create_and_start(&start).unwrap();
    let _ = ended(rt, driver, &id);
    rt.remove(&id)
}

/// The text of a failed removal that is `outputs-failed`.
fn outputs_failure(removed: Result<(), RuntimeError>) -> String {
    let failure = removed.unwrap_err();
    assert!(failure.is_outputs(), "{failure}");
    failure.to_string()
}

/// The request and the copy the driver was given for `run-1`.
fn asked(driver: &FakeDriver) -> (Vec<String>, Option<OutputCopy>) {
    let calls = driver.calls();
    let exec = calls.iter().find_map(|call| match call {
        Call::Exec(_, request) => Some(request.outputs.clone()),
        _ => None,
    });
    let copy = calls.iter().find_map(|call| match call {
        Call::Collect(_, _, copy) => Some(copy.clone()),
        _ => None,
    });
    (exec.unwrap(), copy.unwrap())
}

/// Asserts that the outputs below the put mount's target are asked of the guest by their path
/// on the outputs disk, `m/<index of the put mount>/<rest>`, and given to the driver's copy in
/// the job's order with the put mount's index and host directory and the platform's owner ids,
/// and that a run whose outputs were all copied removes cleanly. Catches an output looked for
/// at a path of the disk that is not the put mount's directory, a copy that loses the owner,
/// and a clean run reported as failed.
#[test]
fn the_outputs_below_the_put_mount_are_asked_of_the_guest_and_copied() {
    let dir = Scratch::new("vm-outputs-copied");
    let driver = Arc::new(FakeDriver::new());
    let mut rt = runtime(&dir, driver.clone(), true);
    let (pack, nested) = (format!("{PUT}/pack"), format!("{PUT}/logs/build.txt"));
    assert_eq!(run(&mut rt, &driver, &[&pack, &nested]), Ok(()));

    let (exec, copy) = asked(&driver);
    assert_eq!(exec, ["m/0/pack", "m/0/logs/build.txt"]);
    assert_eq!(
        copy,
        Some(OutputCopy {
            index: 0,
            outputs: vec!["pack".to_owned(), "logs/build.txt".to_owned()],
            put_dir: dir.path("data").join("put"),
            owner: OwnerIds {
                uid: OWNER.0,
                gid: OWNER.1,
            },
        })
    );
    assert_eq!(driver.live(), 0);
}

/// Asserts that an output the put mount's target does not strictly contain is never asked of
/// the guest nor copied, whatever its spelling (a sibling that shares the target's prefix, the
/// target itself, a path outside it, one that climbs out of it), and fails the removal as
/// `outputs-failed` naming each with its reason, while an output below it is still copied.
/// Catches a copy of a file from outside the put mount and an output dropped without a word.
#[test]
fn an_output_outside_the_put_mount_is_not_sent_and_fails_the_removal() {
    let dir = Scratch::new("vm-outputs-outside");
    let driver = Arc::new(FakeDriver::new());
    let mut rt = runtime(&dir, driver.clone(), true);
    let sibling = format!("{PUT}-x/pack");
    let climbing = format!("{PUT}/../escape");
    let ok = format!("{PUT}/ok");
    let outputs = [sibling.as_str(), PUT, "/etc/passwd", &climbing, &ok];
    let removed = run(&mut rt, &driver, &outputs);

    let not_below = "it is not a file below the read-write mount's target /work/.kbf-out";
    assert_eq!(
        outputs_failure(removed),
        format!(
            "outputs not copied: {sibling}: {not_below}; {PUT}: {not_below}; \
             /etc/passwd: {not_below}; {climbing}: {not_below}"
        )
    );
    let (exec, copy) = asked(&driver);
    assert_eq!(exec, ["m/0/ok"]);
    assert_eq!(copy.unwrap().outputs, ["ok"]);
}

/// Asserts that a job with no put mount sends no output and no copy, and every output it
/// declares fails the removal naming that there is nowhere to copy it. Catches outputs silently
/// lost by a job that forgot its read-write mount.
#[test]
fn a_job_with_no_put_mount_fails_every_output() {
    let dir = Scratch::new("vm-outputs-no-put");
    let driver = Arc::new(FakeDriver::new());
    let mut rt = runtime(&dir, driver.clone(), false);
    let removed = run(&mut rt, &driver, &["/work/a", "/work/b"]);
    let why = "the job has no read-write mount to copy it to";
    assert_eq!(
        outputs_failure(removed),
        format!("outputs not copied: /work/a: {why}; /work/b: {why}")
    );
    assert_eq!(asked(&driver), (Vec::new(), None));
}

/// Asserts that an output the driver reports failed is named with the driver's words, an
/// output it reports copied is not, and the run's exit status stays what the command's was.
/// Catches a failure the driver reported that is not carried to the finding.
#[test]
fn an_output_the_driver_reports_failed_is_named_with_its_words() {
    let dir = Scratch::new("vm-outputs-reported");
    let driver = Arc::new(FakeDriver::new().failing_copy("pack", "no such file"));
    let mut rt = runtime(&dir, driver.clone(), true);
    let (pack, log) = (format!("{PUT}/pack"), format!("{PUT}/log"));
    let removed = run(&mut rt, &driver, &[&pack, &log]);
    assert_eq!(
        outputs_failure(removed),
        format!("outputs not copied: {PUT}/pack: no such file")
    );
}

/// Asserts that an output the driver does not mention at all (a helper of an earlier release
/// copies none) counts as failed, saying the driver did not report it. Catches an output taken
/// for copied because nothing said otherwise.
#[test]
fn an_output_the_driver_does_not_report_is_failed() {
    let dir = Scratch::new("vm-outputs-silent");
    let mut older = Edited::new(FakeDriver::new());
    older.silent = true;
    let driver = Arc::new(older);
    let mut rt = runtime(&dir, driver.clone(), true);
    let pack = format!("{PUT}/pack");
    let removed = run(&mut rt, driver.inner(), &[&pack]);
    assert_eq!(
        outputs_failure(removed),
        format!("outputs not copied: {PUT}/pack: the driver did not report it copied")
    );
}

impl Edited {
    fn inner(&self) -> &FakeDriver {
        &self.inner
    }
}

/// Asserts that when the collect fails, or the command fails before it, every declared output
/// fails the removal with that reason, and that a run with no declared output removes cleanly
/// whatever its collect did. Catches outputs reported copied by a run that never collected, and
/// a finding for a job that declared none.
#[test]
fn a_run_that_collected_nothing_fails_every_output_it_declared() {
    let dir = Scratch::new("vm-outputs-uncollected");
    let output = format!("{PUT}/pack");
    let cases = [
        (Step::Collect, "the output was not collected: "),
        (
            Step::Exec,
            "the run failed before its output was collected: ",
        ),
    ];
    for (step, start) in cases {
        let driver = Arc::new(FakeDriver::new().failing(step));
        let mut rt = runtime(&dir, driver.clone(), true);
        let text = outputs_failure(run(&mut rt, &driver, &[&output]));
        let start = format!("outputs not copied: {output}: {start}");
        assert!(text.starts_with(&start), "{step}: {text}");
        assert!(text.contains(&step.to_string()), "{text}");
        let driver = Arc::new(FakeDriver::new().failing(step));
        let mut rt = runtime(&dir, driver.clone(), true);
        assert_eq!(run(&mut rt, &driver, &[]), Ok(()), "{step}");
    }
}

/// Asserts that a run stopped before its VM was cloned boots nothing, collects nothing, and its
/// declared output fails the removal saying the run was stopped before the guest ran. Catches
/// an output of a run that never ran reported copied.
#[test]
fn a_run_stopped_before_the_guest_ran_fails_its_outputs() {
    let dir = Scratch::new("vm-outputs-stopped");
    let (open, gate) = channel();
    let held = Edited::new(FakeDriver::new());
    *held.gate.lock().unwrap() = Some(gate);
    let driver = Arc::new(held);
    let mut rt = runtime(&dir, driver.clone(), true);
    let mut start = spec("run-1", &["make"]);
    start.vm_outputs = vec![format!("{PUT}/pack")];
    let id = rt.create_and_start(&start).unwrap();
    // The clone is held, so the grace (none) passes and the VM, not yet booted, is forced off.
    rt.stop(&id, Duration::ZERO).unwrap();
    open.send(()).unwrap();
    let removed = rt.remove(&id);
    assert_eq!(
        outputs_failure(removed),
        format!("outputs not copied: {PUT}/pack: the run was stopped before the guest ran")
    );
    assert!(
        !driver
            .inner()
            .calls()
            .iter()
            .any(|call| matches!(call, Call::Collect(..)))
    );
}

/// Asserts that a VM that cannot be destroyed is the removal's error, not `outputs-failed`,
/// whatever its outputs did: the host may still hold the VM, which only a taint answers.
/// Catches a failed destroy hidden behind an output finding.
#[test]
fn a_failed_destroy_is_not_hidden_by_a_failed_output() {
    let dir = Scratch::new("vm-outputs-destroy");
    let driver = Arc::new(FakeDriver::new().failing(Step::Destroy));
    let mut rt = runtime(&dir, driver.clone(), false);
    let failure = run(&mut rt, &driver, &["/work/a"]).unwrap_err();
    assert!(!failure.is_outputs(), "{failure}");
}
