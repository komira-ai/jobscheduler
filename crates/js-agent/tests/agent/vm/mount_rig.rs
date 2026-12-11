//! What the tests of a VM run's mounts and outputs share: host directories a test scripts
//! ([`FakeDirs`]), the roots and the platform of a host whose VMs take mounts, and the
//! mounts a start names.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Instant;

use js_agent::lifecycle::{FsPrepared, JobFs, MountRoots, Runtime};
use js_agent::vm::{DirFault, HostDirs, VmMounts, VmPlatform};
use js_agent_wire::{JobMount, MountMode, MountSource, Propagation};
use js_vm_lease::fake::HANG_GUARD;

use crate::support::Scratch;

/// The ids the outputs of a run are written with in these tests.
pub const OWNER: (u32, u32) = (101_000, 101_001);

/// One call of [`FakeDirs`]: the root, the path beneath it and the `sub_path`.
pub type Opened = (PathBuf, PathBuf, Option<PathBuf>);

#[derive(Default)]
struct Script {
    opened: Vec<Opened>,
    faults: BTreeMap<PathBuf, DirFault>,
    panics: BTreeSet<PathBuf>,
    holds: BTreeMap<PathBuf, Receiver<()>>,
}

/// Host directories that open as a test says: each path opens to itself below its root unless
/// the test refused it, made it panic, or held it until the test lets it go.
#[derive(Debug, Default)]
pub struct FakeDirs {
    script: Mutex<Script>,
}

impl std::fmt::Debug for Script {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Script")
    }
}

impl FakeDirs {
    /// Directories that all open.
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn script(&self) -> std::sync::MutexGuard<'_, Script> {
        self.script.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// From now on the path `rest` beneath a root opens to `fault`.
    pub fn refuse(&self, rest: &str, fault: DirFault) {
        self.script().faults.insert(PathBuf::from(rest), fault);
    }

    /// From now on opening `rest` panics.
    pub fn panic_on(&self, rest: &str) {
        self.script().panics.insert(PathBuf::from(rest));
    }

    /// From now on opening `rest` waits until the returned sender is used or dropped.
    pub fn hold(&self, rest: &str) -> Sender<()> {
        let (release, held) = channel();
        self.script().holds.insert(PathBuf::from(rest), held);
        release
    }

    /// Every call made so far, in the order they began.
    pub fn opened(&self) -> Vec<Opened> {
        self.script().opened.clone()
    }
}

impl HostDirs for FakeDirs {
    fn open(&self, root: &Path, rest: &Path, sub_path: Option<&Path>) -> Result<PathBuf, DirFault> {
        let (fault, held) = {
            let mut script = self.script();
            script.opened.push((
                root.to_owned(),
                rest.to_owned(),
                sub_path.map(Path::to_owned),
            ));
            assert!(!script.panics.contains(rest), "the fake directories panic");
            (script.faults.get(rest).cloned(), script.holds.remove(rest))
        };
        if let Some(held) = held {
            let _ = held.recv();
        }
        if let Some(fault) = fault {
            return Err(fault);
        }
        let opened = root.join(rest);
        Ok(sub_path.map_or(opened.clone(), |sub| opened.join(sub)))
    }
}

/// The roots of a host that has `data` (read-write) and `ro` (read-only), both in `dir`.
pub fn roots_in(dir: &Scratch) -> MountRoots {
    for name in ["data", "ro"] {
        std::fs::create_dir_all(dir.path(name)).unwrap();
    }
    MountRoots::with_read_only(
        &[("data".to_owned(), dir.path("data"))],
        &[("ro".to_owned(), dir.path("ro"))],
    )
    .unwrap()
}

/// A platform of the Mac's numbers whose VMs take mounts beneath `roots`.
pub fn platform(roots: &MountRoots) -> VmPlatform {
    VmPlatform {
        mounts: Some(VmMounts {
            roots: roots.clone(),
            owner: OWNER,
        }),
        ..VmPlatform::mac()
    }
}

/// A mount of the host path `path` at `target`.
pub fn mount(path: &str, target: &str, mode: MountMode) -> JobMount {
    JobMount {
        source: MountSource::HostPath {
            path: path.to_owned(),
        },
        target: target.to_owned(),
        mode,
        sub_path: None,
        no_exec: false,
        propagation: Propagation::Private,
    }
}

/// A mount of the provider `tierstore`'s tree `key` at `target`: it has no host path.
pub fn provided(key: &str, target: &str) -> JobMount {
    JobMount {
        source: MountSource::Provider {
            provider: "tierstore".to_owned(),
            reference: key.to_owned(),
        },
        ..mount("", target, MountMode::ReadOnly)
    }
}

/// The start's file system of `mounts`.
pub fn fs_of(mounts: Vec<JobMount>) -> JobFs {
    JobFs {
        layers: Vec::new(),
        mounts,
    }
}

/// What `poll` answers once it answers: it is asked again, the thread yielding between, while
/// it says `None`. It waits for what a thread of the VM runtime does that nothing signals to a
/// test: a lookup of a host path, whose thread sends its answer on a channel the runtime reads
/// at its next poll. The wait gives up after the driver's [`HANG_GUARD`], far above what a
/// lookup of the fake directories takes (it joins two paths and sends), so a correct run never
/// reaches it; it only turns a lookup that never answers into a failure naming `what`.
pub fn answered<T>(what: &str, mut poll: impl FnMut() -> Option<T>) -> T {
    let until = Instant::now() + HANG_GUARD;
    loop {
        if let Some(answer) = poll() {
            return answer;
        }
        assert!(Instant::now() < until, "{what} never came");
        std::thread::yield_now();
    }
}

/// The answer of `rt` to the lookups of the run `run_id`'s `fs` once it is not pending, asked at
/// `now_ms` of the test's own clock.
pub fn settled(rt: &mut dyn Runtime, run_id: &str, fs: &JobFs, now_ms: u64) -> FsPrepared {
    let what = format!("the answer to the lookups of {run_id}");
    answered(&what, || match rt.resolve_fs(run_id, "", fs, now_ms) {
        FsPrepared::Pending => None,
        answer => Some(answer),
    })
}
