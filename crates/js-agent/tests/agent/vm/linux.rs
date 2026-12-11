//! [`VmRuntime`] on a Linux host: the lease cgroup of each run (made before its VM, killed and
//! removed with it), what a booking is sized to, and the rescue of a VM that cannot be stopped
//! or destroyed. A scratch directory stands in for the cgroup mount, where the runtime's
//! writes are plain files; on cgroupfs the interface files vanish with their cgroup, which
//! [`Spy::vanishing`] copies (a plain directory that still holds a file stands for a cgroup
//! `rmdir` refuses).

use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use js_agent::crun::{CgroupSettings, CgroupSource, Seams};
use js_agent::lifecycle::{MountRoots, RunHandle, Runtime, Status};
use js_agent::vm::check::CgroupPlace;
use js_agent::vm::{
    Provision, VMM_ALLOWANCE_MIB, VmCgroups, VmPlatform, VmRuntime, VmSettings, with_vms,
};
use js_agent::{Machine as _, System};
use js_agent_wire::refusal;
use js_vm_lease::fake::{Call, FakeDriver};
use js_vm_lease::{
    Collected, ExecEnd, ExecRequest, OutputCopy, Step, VmDriver, VmError, VmMount, VmName, VmSize,
};

use super::{ended, spec, vm};
use crate::jobs::fake::FakeMachine;
use crate::lifecycle::fake::{FakeRuntime, Log, ManualClock};
use crate::support::Scratch;

/// A grace far above what a fake guest takes to end its command once killed.
const GRACE: Duration = Duration::from_secs(120);

/// The Linux platform over the scratch cgroup mount of `dir`: two slots, the VMM allowance and
/// the minimum guest, leases in `/actions` (which exists).
pub fn platform(dir: &Scratch) -> VmPlatform {
    let mount = dir.path("cgroup");
    std::fs::create_dir_all(mount.join("actions")).unwrap();
    VmPlatform {
        slots: 2,
        allowance_mib: 64,
        min_guest_mib: 256,
        cgroups: Some(VmCgroups {
            mount,
            parent: "/actions".to_owned(),
        }),
        store: None,
        mounts: None,
    }
}

/// The directory of the lease cgroup of the run `run_id` under `dir`'s scratch mount.
pub fn lease_of(dir: &Scratch, run_id: &str) -> PathBuf {
    dir.path("cgroup/actions").join(format!("vm-{run_id}"))
}

/// A driver over the fake that looks at the lease cgroup of the VM it is asked about, and
/// fails stops and destroys when told.
pub struct Spy {
    inner: FakeDriver,
    lease: PathBuf,
    vanishing: bool,
    /// Whether a stop that fails leaves the VM running (the fake is not told).
    stuck: bool,
    stops_fail: AtomicUsize,
    destroys_fail: AtomicUsize,
    /// For each stop: whether the lease's `cgroup.kill` held `1` when the stop was asked.
    kill_at_stop: Mutex<Vec<bool>>,
}

impl Spy {
    /// A spy over `inner` that looks at `lease`.
    pub fn new(inner: FakeDriver, lease: PathBuf) -> Self {
        Self {
            inner,
            lease,
            vanishing: false,
            stuck: false,
            stops_fail: AtomicUsize::new(0),
            destroys_fail: AtomicUsize::new(0),
            kill_at_stop: Mutex::new(Vec::new()),
        }
    }

    /// The same, whose clone empties the lease of its files and makes `cgroup.kill` a
    /// directory, as the files of a cgroup are not there once its processes are: the lease can
    /// then be removed like a cgroup, and a write to `cgroup.kill` fails.
    pub fn vanishing(mut self) -> Self {
        self.vanishing = true;
        self
    }

    /// The same, whose failed stops leave the VM running: its held command does not end, so
    /// nothing of the VM's own end runs until the test lets the command end.
    pub fn stuck(mut self) -> Self {
        self.stuck = true;
        self
    }

    /// The same, whose next `stops` stops and `destroys` destroys fail.
    pub fn failing(self, stops: usize, destroys: usize) -> Self {
        self.stops_fail.store(stops, Ordering::SeqCst);
        self.destroys_fail.store(destroys, Ordering::SeqCst);
        self
    }

    /// What the fake saw.
    pub fn inner(&self) -> &FakeDriver {
        &self.inner
    }

    /// For each stop, whether `cgroup.kill` of the lease held `1` when it was asked.
    pub fn kill_at_stop(&self) -> Vec<bool> {
        self.kill_at_stop.lock().unwrap().clone()
    }

    fn killed(&self) -> bool {
        std::fs::read_to_string(self.lease.join("cgroup.kill")).is_ok_and(|text| text == "1")
    }

    fn fails(count: &AtomicUsize) -> bool {
        count
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1))
            .is_ok()
    }
}

impl VmDriver for Spy {
    fn clone_base(&self, vm: &VmName) -> Result<(), VmError> {
        if self.vanishing {
            for dir in [self.lease.join("vmm"), self.lease.clone()] {
                for entry in std::fs::read_dir(&dir).unwrap() {
                    let path = entry.unwrap().path();
                    if path.is_file() {
                        std::fs::remove_file(path).unwrap();
                    }
                }
            }
            std::fs::create_dir(self.lease.join("cgroup.kill")).unwrap();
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
        self.inner.collect(vm, tail, copy)
    }
    /// Whether the stop fails is decided before the fake's stop, which may let a held command
    /// end: the VM's thread then stops it too, and must not take this stop's failure.
    fn stop(&self, vm: &VmName) -> Result<(), VmError> {
        self.kill_at_stop.lock().unwrap().push(self.killed());
        let fails = Self::fails(&self.stops_fail);
        if !(fails && self.stuck) {
            self.inner.stop(vm)?;
        }
        match fails {
            true => Err(VmError::step(vm, Step::Stop, "the spy was told to fail")),
            false => Ok(()),
        }
    }
    fn destroy(&self, vm: &VmName) -> Result<(), VmError> {
        let fails = Self::fails(&self.destroys_fail);
        self.inner.destroy(vm)?;
        match fails {
            true => Err(VmError::step(vm, Step::Destroy, "the spy was told to fail")),
            false => Ok(()),
        }
    }
    fn leftovers(&self) -> Result<Vec<VmName>, VmError> {
        self.inner.leftovers()
    }
}

/// The steps of one VM that is stopped and destroyed twice: the run, then the rescue.
const RESCUED: [Step; 9] = [
    Step::Clone,
    Step::Boot,
    Step::Ready,
    Step::Exec,
    Step::Collect,
    Step::Stop,
    Step::Destroy,
    Step::Stop,
    Step::Destroy,
];

/// Asserts that a VM run's lease cgroup is `vm-<run id>` under the platform's parent, with no
/// `memory.max`, `memory.high` or `memory.swap.max`, `memory.oom.group` 1 and a `cpu.weight`
/// from the booking (1500 millis, 150), that it has the child `vmm`, and that the VM was booted
/// with that child's path. Catches a VM lease with a memory limit (the VM's memory is booked,
/// never limited), a lease whose VMM does not run in its child, and a lease made after the VM.
#[test]
fn a_vm_run_has_a_lease_cgroup_without_memory_limits() {
    let dir = Scratch::new("vm-linux-lease");
    let driver = Arc::new(FakeDriver::new().holding());
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-1", &["x"])).unwrap();
    driver.wait_for(&vm("run-1"), Step::Exec);

    let lease = lease_of(&dir, "run-1");
    let read = |file: &str| std::fs::read_to_string(lease.join(file)).ok();
    for absent in ["memory.max", "memory.high", "memory.swap.max"] {
        assert_eq!(read(absent), None, "{absent}");
    }
    assert_eq!(read("memory.oom.group").as_deref(), Some("1"));
    assert_eq!(read("cpu.weight").as_deref(), Some("150"));
    assert!(lease.join("vmm").is_dir());
    assert!(driver.calls().contains(&Call::Boot(
        vm("run-1"),
        VmSize {
            cpus: 2,
            memory_mib: 1025 - 64,
            disk_bytes: None,
        },
        Some(lease.join("vmm")),
        Vec::new()
    )));
    driver.finish(&vm("run-1"));
    let _ = rt.remove(&id);
}

/// Asserts that a start whose lease cgroup cannot be made (the platform's parent cgroup is
/// not there) is refused with the cgroup named, makes no VM call, keeps no slot and leaves no
/// cgroup. Catches a VM started outside its lease, and a slot kept by a start that failed.
#[test]
fn a_lease_that_cannot_be_made_refuses_the_start() {
    let dir = Scratch::new("vm-linux-nolease");
    let driver = Arc::new(FakeDriver::new());
    let mut platform = platform(&dir);
    platform.cgroups.as_mut().unwrap().parent = "/missing".to_owned();
    let mut rt = VmRuntime::with_platform(driver.clone(), platform);
    let refused = rt.create_and_start(&spec("run-1", &["x"])).unwrap_err();
    assert!(
        refused.to_string().starts_with("make the lease cgroup "),
        "{refused}"
    );
    assert!(refused.to_string().contains("vm-run-1"), "{refused}");
    assert!(!rt.holds(&RunHandle("run-1".to_owned())));
    assert_eq!(rt.slots().free(), 2);
    assert_eq!(driver.calls(), Vec::<Call>::new());
    assert!(!dir.path("cgroup/missing").exists());
}

/// Asserts that a booking below the VMM allowance plus the minimum guest (319 MiB) is refused
/// naming the booking and the least, before anything is made: no lease cgroup, no slot, no VM
/// call; and that the least booking (320 MiB) boots a 256 MiB guest in its lease. Catches a
/// guest below its floor, and a refused start that leaves a cgroup or a slot.
#[test]
fn a_booking_below_the_allowance_and_the_minimum_guest_is_refused() {
    let dir = Scratch::new("vm-linux-small");
    let driver = Arc::new(FakeDriver::new());
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let mut small = spec("run-1", &["x"]);
    small.memory_bytes = 319 << 20;
    let refused = rt.create_and_start(&small).unwrap_err();
    assert_eq!(
        refused.to_string(),
        "a VM run books 319 MiB of memory, below the 320 MiB a VM needs (64 MiB for the VMM and 256 MiB for the guest)"
    );
    assert!(!lease_of(&dir, "run-1").exists());
    assert_eq!(rt.slots().free(), 2);
    assert_eq!(driver.calls(), Vec::<Call>::new());

    let mut least = spec("run-2", &["x"]);
    least.memory_bytes = 320 << 20;
    let id = rt.create_and_start(&least).unwrap();
    driver.wait_for(&vm("run-2"), Step::Boot);
    assert!(lease_of(&dir, "run-2").is_dir());
    assert!(driver.calls().iter().any(|call| matches!(
        call,
        Call::Boot(
            _,
            VmSize {
                memory_mib: 256,
                ..
            },
            Some(_),
            _
        )
    )));
    assert_eq!(ended(&mut rt, &driver, &id), super::runtime_exit(0));
    let _ = rt.remove(&id);
}

/// Asserts that when a VM ends well its lease cgroup is removed by the removal (which then
/// succeeds), and that a lease that cannot be removed (a file stays, as in a cgroup that
/// `rmdir` refuses) is a failed removal naming the cgroup, with `cgroup.kill` written to it.
/// Catches a lease left on the host after its VM, and a lease that will not go read as removed.
#[test]
fn the_lease_is_removed_with_the_vm_and_one_that_stays_fails_the_removal() {
    let dir = Scratch::new("vm-linux-remove");
    let driver = Arc::new(Spy::new(FakeDriver::new(), lease_of(&dir, "run-1")).vanishing());
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-1", &["x"])).unwrap();
    assert_eq!(ended(&mut rt, driver.inner(), &id), super::runtime_exit(0));
    rt.remove(&id).unwrap();
    assert!(!lease_of(&dir, "run-1").exists());
    assert_eq!(rt.slots().free(), 2);

    let driver = Arc::new(FakeDriver::new());
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-2", &["x"])).unwrap();
    assert_eq!(ended(&mut rt, &driver, &id), super::runtime_exit(0));
    let why = rt.remove(&id).unwrap_err().to_string();
    assert!(why.starts_with("remove cgroup "), "{why}");
    assert!(why.contains("vm-run-2"), "{why}");
    let lease = lease_of(&dir, "run-2");
    assert_eq!(
        std::fs::read_to_string(lease.join("cgroup.kill")).unwrap(),
        "1"
    );
}

/// Asserts that a stop that fails has the lease's `cgroup.kill` written before the stop and
/// the destroy are asked again, that the second try is the VM's end (the removal does not
/// report the driver's failure), and that the first stop saw no kill. Catches a rescue that
/// asks a helper to stop a VM whose monitor still runs, and a failure that is reported though
/// the rescue ended the VM.
#[test]
fn a_failed_stop_kills_the_lease_before_the_rescue_asks_again() {
    let dir = Scratch::new("vm-linux-stop");
    let driver = Arc::new(Spy::new(FakeDriver::new(), lease_of(&dir, "run-1")).failing(1, 0));
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-1", &["x"])).unwrap();
    assert_eq!(ended(&mut rt, driver.inner(), &id), super::runtime_exit(0));
    let why = rt.remove(&id).unwrap_err().to_string();
    assert!(
        why.starts_with("remove cgroup "),
        "the driver's end was not an error: {why}"
    );
    assert_eq!(driver.inner().steps_of(&vm("run-1")), RESCUED);
    assert_eq!(driver.kill_at_stop(), [false, true]);
}

/// Asserts that a destroy that fails twice (the run's and the rescue's) fails the removal with
/// the driver's reason, after the lease was killed and the stop and the destroy asked again,
/// and that the slot is given back all the same (the lifecycle taints the host for such a
/// removal: see `a_vm_that_cannot_be_destroyed_taints_the_host` in the lifecycle tests).
/// Catches a VM that may be left on the host reported as removed.
#[test]
fn a_destroy_that_fails_twice_fails_the_removal() {
    let dir = Scratch::new("vm-linux-destroy");
    let driver = Arc::new(Spy::new(FakeDriver::new(), lease_of(&dir, "run-1")).failing(0, 2));
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-1", &["x"])).unwrap();
    assert_eq!(ended(&mut rt, driver.inner(), &id), super::runtime_exit(0));
    assert_eq!(
        rt.remove(&id).unwrap_err().to_string(),
        "VM run-1: destroy failed: the spy was told to fail"
    );
    assert_eq!(driver.inner().steps_of(&vm("run-1")), RESCUED);
    assert_eq!(driver.kill_at_stop(), [false, true]);
    assert_eq!(rt.slots().free(), 2);
}

/// Asserts that a forced stop (the grace passed) whose driver cannot stop the VM writes the
/// lease's `cgroup.kill` before it returns the failure. Catches a VM left running in its lease
/// by a stop that failed.
#[test]
fn a_forced_stop_that_fails_kills_the_lease() {
    let dir = Scratch::new("vm-linux-forced");
    let lease = lease_of(&dir, "run-1");
    let spy = Spy::new(FakeDriver::new().deaf(), lease.clone()).stuck();
    let driver = Arc::new(spy.failing(1, 0));
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-1", &["x"])).unwrap();
    driver.inner().wait_for(&vm("run-1"), Step::Exec);
    let why = rt.stop(&id, Duration::ZERO).unwrap_err().to_string();
    assert_eq!(why, "VM run-1: stop failed: the spy was told to fail");
    // The VM's command still runs, so only the stop can have written the kill.
    assert_eq!(
        std::fs::read_to_string(lease.join("cgroup.kill")).unwrap(),
        "1"
    );
    driver.inner().finish(&vm("run-1"));
    let _ = rt.remove(&id);
}

/// Asserts that reclaiming kills the lease cgroup of each VM an earlier process left (one that
/// has a lease) before the stop and the destroy, removes it after, and says what stays; and
/// that a VM with no lease is destroyed without one being made. Catches a restarted agent that
/// leaves the VMM of a dead helper running in its lease.
#[test]
fn reclaim_kills_the_lease_of_each_leftover_vm() {
    let dir = Scratch::new("vm-linux-reclaim");
    let platform = platform(&dir);
    let driver = Arc::new(Spy::new(
        FakeDriver::new().leaving(&[vm("old-1"), vm("old-2"), vm("old-3")]),
        lease_of(&dir, "old-2"),
    ));
    // old-1's lease holds nothing a write could fail on: its `cgroup.kill` is a directory, so
    // it can be removed like a cgroup. old-2's stays, and old-3 has none.
    let one = lease_of(&dir, "old-1");
    std::fs::create_dir_all(one.join("cgroup.kill")).unwrap();
    let two = lease_of(&dir, "old-2");
    std::fs::create_dir(&two).unwrap();
    let mut rt = VmRuntime::with_platform(driver.clone(), platform);
    let lines = rt.reclaim();
    assert_eq!(lines.len(), 3, "{lines:?}");
    assert_eq!(
        lines[0],
        "vm: destroyed the VM old-1 an earlier process left"
    );
    assert!(lines[1].starts_with("vm: remove cgroup "), "{lines:?}");
    assert_eq!(
        lines[2],
        "vm: destroyed the VM old-3 an earlier process left"
    );
    assert!(!one.exists());
    assert_eq!(
        std::fs::read_to_string(two.join("cgroup.kill")).unwrap(),
        "1"
    );
    assert!(!lease_of(&dir, "old-3").exists());
    for name in ["old-1", "old-2", "old-3"] {
        assert_eq!(
            driver.inner().steps_of(&vm(name)),
            [Step::Stop, Step::Destroy],
            "{name}"
        );
    }
    // The spy looks at old-2's lease: it is not killed at old-1's stop, and is at old-2's.
    assert_eq!(driver.kill_at_stop(), [false, true, true]);
}

/// Asserts that a run's `cgroup` is its lease while the run is held and the lease is there,
/// that its `usage` is what the lease counted (peak memory, CPU time, throttle counts), that
/// both are `None` for a run the runtime does not hold, and that a runtime without lease
/// cgroups reports neither. Catches a VM run whose use is never reported, and a usage read
/// from a lease that is gone.
#[test]
fn the_runs_cgroup_and_usage_are_its_leases() {
    let dir = Scratch::new("vm-linux-usage");
    let driver = Arc::new(FakeDriver::new().holding());
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-1", &["x"])).unwrap();
    driver.wait_for(&vm("run-1"), Step::Exec);
    let lease = lease_of(&dir, "run-1");
    assert_eq!(rt.cgroup(&id), Some(lease.clone()));
    // Before the lease has counted anything, there is no usage (never a zero for an unknown).
    assert_eq!(rt.usage(&id), None);
    std::fs::write(
        lease.join("cpu.stat"),
        "usage_usec 1234\nuser_usec 1000\nsystem_usec 234\nnr_periods 0\nnr_throttled 0\n",
    )
    .unwrap();
    std::fs::write(lease.join("memory.peak"), "4096\n").unwrap();
    let usage = rt.usage(&id).expect("usage");
    assert_eq!(
        (usage.peak_memory_bytes, usage.cpu_usage_usec),
        (4096, 1234)
    );
    assert_eq!(
        usage.cpu_throttle.map(|t| (t.periods, t.throttled_periods)),
        Some((0, 0))
    );
    assert_eq!(
        (usage.cpu_pressure_some_usec, usage.peak_swap_bytes),
        (None, None)
    );

    let other = RunHandle("other".to_owned());
    assert_eq!((rt.cgroup(&other), rt.usage(&other)), (None, None));
    std::fs::remove_dir_all(&lease).unwrap();
    assert_eq!(rt.cgroup(&id), None);
    driver.finish(&vm("run-1"));
    let _ = rt.remove(&id);

    // A runtime without lease cgroups (a Mac's) has neither.
    let plain = Arc::new(FakeDriver::new().holding());
    let mut rt = VmRuntime::new(plain.clone());
    let id = rt.create_and_start(&spec("run-2", &["x"])).unwrap();
    plain.wait_for(&vm("run-2"), Step::Exec);
    assert_eq!((rt.cgroup(&id), rt.usage(&id)), (None, None));
    plain.finish(&vm("run-2"));
    rt.remove(&id).unwrap();
}

/// Asserts that a slot count of the platform is the gate: with 3 slots three runs are held and
/// a fourth is refused no-capacity in words that give the count (not the Mac's "both"), and
/// that a slot is free again once a run is removed. Catches a gate fixed at the Mac's two.
#[test]
fn the_platforms_slot_count_is_the_gate() {
    let driver = Arc::new(FakeDriver::new().holding());
    let platform = VmPlatform {
        slots: 3,
        allowance_mib: 0,
        min_guest_mib: 0,
        cgroups: None,
        store: None,
        mounts: None,
    };
    let mut rt = VmRuntime::with_platform(driver.clone(), platform);
    let ids: Vec<RunHandle> = ["a", "b", "c"]
        .iter()
        .map(|n| {
            rt.create_and_start(&spec(&format!("run-{n}"), &["x"]))
                .unwrap()
        })
        .collect();
    assert_eq!(rt.slots().free(), 0);
    let words = "all 3 VM slots are in use: another VM is refused, never queued";
    let refused = rt.check_vm("").unwrap_err();
    assert_eq!(
        (refused.code, refused.why.as_str()),
        (refusal::NO_CAPACITY, words)
    );
    assert_eq!(
        rt.create_and_start(&spec("run-d", &["x"]))
            .unwrap_err()
            .to_string(),
        words
    );
    assert!(driver.steps_of(&vm("run-d")).is_empty());
    driver.finish(&vm("run-a"));
    assert!(matches!(
        ended(&mut rt, &driver, &ids[0]),
        Status::Exited(_)
    ));
    rt.remove(&ids[0]).unwrap();
    assert_eq!(rt.slots().free(), 1);
    assert_eq!(rt.check_vm(""), Ok(()));
    for (id, n) in ids.iter().zip(["a", "b", "c"]).skip(1) {
        driver.finish(&vm(&format!("run-{n}")));
        rt.remove(id).unwrap();
    }
    assert_eq!(rt.slots().free(), 3);
}

/// Asserts that a stop of a run whose command is held kills the command (the run ends 137),
/// and that the VM is then destroyed and its lease removed, so nothing of the run is left in
/// the mount. Catches a stop that leaves the lease of a run it ended.
#[test]
fn a_stop_with_a_grace_ends_a_held_run_in_its_lease() {
    let dir = Scratch::new("vm-linux-grace");
    let driver =
        Arc::new(Spy::new(FakeDriver::new().holding(), lease_of(&dir, "run-1")).vanishing());
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let id = rt.create_and_start(&spec("run-1", &["sleep"])).unwrap();
    driver.inner().wait_for(&vm("run-1"), Step::Exec);
    rt.stop(&id, GRACE).unwrap();
    assert_eq!(
        ended(&mut rt, driver.inner(), &id),
        super::runtime_exit(137)
    );
    rt.remove(&id).unwrap();
    assert!(!lease_of(&dir, "run-1").exists());
}

/// A writer the test's subscriber writes every log line into.
#[derive(Clone, Default)]
struct Captured(Arc<Mutex<Vec<u8>>>);

impl io::Write for Captured {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        held.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Asserts that a lease cgroup that cannot be killed (its `cgroup.kill` is a directory, so the
/// write fails) is logged as a warning naming the lease and the failed write, and that the
/// reclaim of the VM it holds goes on: the stop and the destroy are asked, the lease is removed
/// and the VM is reported destroyed. Catches a kill failure that is dropped without a word,
/// and one that stops the reclaim of the VM.
#[test]
fn a_lease_that_cannot_be_killed_is_logged_and_the_reclaim_goes_on() {
    let dir = Scratch::new("vm-linux-kill-warn");
    let driver = Arc::new(FakeDriver::new().leaving(&[vm("old-1")]));
    let lease = lease_of(&dir, "old-1");
    std::fs::create_dir_all(lease.join("cgroup.kill")).unwrap();
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    let captured = Captured::default();
    let writer = captured.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::WARN)
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .finish();

    let lines = tracing::subscriber::with_default(subscriber, || rt.reclaim());

    assert_eq!(
        lines,
        ["vm: destroyed the VM old-1 an earlier process left"]
    );
    assert_eq!(driver.steps_of(&vm("old-1")), [Step::Stop, Step::Destroy]);
    assert!(!lease.exists());
    let logged = String::from_utf8(captured.0.lock().unwrap().clone()).unwrap();
    assert!(
        logged.contains(
            "the VM's lease cgroup was not killed: write cgroup.kill: Is a directory (os error 21)"
        ),
        "{logged}"
    );
    assert!(
        logged.contains(&format!("lease={}", lease.display())),
        "{logged}"
    );
}

/// Asserts that a start whose lease directory is already there and cannot be removed (a file
/// stays in it) is refused with both failures in one message, the make's and the removal's, with
/// no VM call, no slot kept and the directory left as it was. Catches a failed make that hides
/// the cgroup it left behind, and a start that goes on over a lease it did not make.
#[test]
fn a_lease_that_exists_and_cannot_be_cleaned_up_names_both_failures() {
    let dir = Scratch::new("vm-linux-leftlease");
    let driver = Arc::new(FakeDriver::new());
    let lease = lease_of(&dir, "run-1");
    let mut rt = VmRuntime::with_platform(driver.clone(), platform(&dir));
    std::fs::create_dir_all(&lease).unwrap();
    std::fs::write(lease.join("cgroup.procs"), "").unwrap();

    let refused = rt.create_and_start(&spec("run-1", &["x"])).unwrap_err();

    let at = lease.display();
    assert_eq!(
        refused.to_string(),
        format!(
            "make the lease cgroup {at}: File exists (os error 17); \
             remove cgroup {at}: Directory not empty (os error 39)"
        )
    );
    assert!(!rt.holds(&RunHandle("run-1".to_owned())));
    assert_eq!(rt.slots().free(), 2);
    assert_eq!(driver.calls(), Vec::<Call>::new());
    assert!(lease.join("cgroup.procs").is_file());
}

/// Asserts that the VM runtime `with_vms` makes for settings that carry a Linux host's provision
/// has the provision's lease cgroups and a slot for each schedulable whole CPU: with 1000
/// thousandths one VM is booted, in a lease of the provision's mount, with the VMM's allowance
/// taken off its memory, and a second is refused naming the count and makes no lease. Catches a
/// Linux runtime made without cgroups or with a Mac's two slots.
#[test]
fn the_vm_runtime_of_a_linux_host_is_made_from_its_provision() {
    let dir = Scratch::new("vm-linux-provision");
    let mount = dir.path("cgroup");
    std::fs::create_dir_all(mount.join("actions")).unwrap();
    let binary = dir.write("js-vmm", "#!/bin/sh\n", 0o755);
    let store = dir.path("vm-store");
    std::fs::create_dir_all(store.join("base")).unwrap();
    let provision = Provision {
        cgroup_mount: mount,
        cgroup_parent: "/actions".to_owned(),
        cpu_millis: 0,
    };
    let settings = VmSettings::new(Some(&binary), Some(&store))
        .unwrap()
        .unwrap()
        .with_provision(provision)
        .sized_for(1000);
    let driver = Arc::new(FakeDriver::new().holding());
    let machine = FakeMachine::new().with_vms(&driver);
    let other = FakeRuntime::new(&Log::default(), &ManualClock::default());
    let mut rt = with_vms(
        &machine,
        Some(&settings),
        &MountRoots::default(),
        Box::new(other),
    )
    .unwrap();

    let id = rt.create_and_start(&spec("run-1", &["x"])).unwrap();
    driver.wait_for(&vm("run-1"), Step::Exec);
    let lease = lease_of(&dir, "run-1");
    assert!(driver.calls().contains(&Call::Boot(
        vm("run-1"),
        VmSize {
            cpus: 2,
            memory_mib: 1025 - VMM_ALLOWANCE_MIB,
            disk_bytes: None,
        },
        Some(lease.join("vmm")),
        Vec::new()
    )));
    let refused = rt.create_and_start(&spec("run-2", &["x"])).unwrap_err();
    assert_eq!(
        refused.to_string(),
        "all 1 VM slots are in use: another VM is refused, never queued"
    );
    assert!(!lease_of(&dir, "run-2").exists());
    driver.finish(&vm("run-1"));
    assert_eq!(ended(rt.as_mut(), &driver, &id), super::runtime_exit(0));
    let _ = rt.remove(&id);
}

/// Asserts that the VM runtime `with_vms` makes for a Linux host's provision takes a start's
/// mounts only when the agent's own runtime gives the ids of a container job's writes
/// ([`Runtime::container_ids`]): with them the runtime's VMs take mounts and the router says so
/// (and answers the ids as its other runtime's); without them its VMs take none. Catches a
/// host whose VMs write outputs as the wrong user, and one that offers mounts it cannot give.
#[test]
fn a_linux_hosts_vms_take_mounts_only_where_the_container_runtime_gives_ids() {
    let dir = Scratch::new("vm-linux-mounts");
    let mount = dir.path("cgroup");
    std::fs::create_dir_all(mount.join("actions")).unwrap();
    let binary = dir.write("js-vmm", "#!/bin/sh\n", 0o755);
    let store = dir.path("vm-store");
    std::fs::create_dir_all(store.join("base")).unwrap();
    let provision = Provision {
        cgroup_mount: mount,
        cgroup_parent: "/actions".to_owned(),
        cpu_millis: 0,
    };
    let settings = VmSettings::new(Some(&binary), Some(&store))
        .unwrap()
        .unwrap()
        .with_provision(provision)
        .sized_for(2000);
    let machine = FakeMachine::new().with_vms(&Arc::new(FakeDriver::new()));
    let roots = MountRoots::default();
    for ids in [None, Some((101_000, 101_001))] {
        let other = FakeRuntime::new(&Log::default(), &ManualClock::default());
        if let Some(ids) = ids {
            other.give_container_ids(ids);
        }
        let rt = with_vms(&machine, Some(&settings), &roots, Box::new(other)).unwrap();
        assert_eq!(rt.vm_mounts(), ids.is_some());
        assert_eq!(rt.container_ids(), ids);
    }
}

/// Asserts that the real system machine's VM host reads the cgroups the machine's crun runtime
/// is given: fixed cgroup settings come back as the place the start check reads. Catches a start
/// check that reads one cgroup while the runtime sets up another.
#[test]
fn the_system_machines_vm_host_places_the_cgroups_of_its_crun_runtime() {
    let dir = Scratch::new("vm-linux-host");
    let mount = dir.path("cgroup");
    let cgroups = CgroupSource::Fixed(CgroupSettings {
        mount: mount.clone(),
        root: "/unit".to_owned(),
        actions: "/unit/actions".to_owned(),
    });
    let machine = System::new().with_crun(Seams {
        cgroups,
        ..Seams::default()
    });

    assert_eq!(
        machine.vm_host().cgroups(),
        Ok(CgroupPlace {
            mount,
            root: "/unit".to_owned(),
            actions: "/unit/actions".to_owned(),
        })
    );
}
