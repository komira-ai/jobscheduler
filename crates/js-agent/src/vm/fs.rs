//! The file system of a VM run (`docs/design/vm-leases-linux.md`, 9.4): the mounts of a VM
//! start made into the driver's [`VmMount`] list, and the outputs the start declares made
//! into what the guest reports and what the driver copies.
//!
//! The lifecycle's providing has made every provider's source a host path by the time it
//! asks for the last time ([`Runtime::resolve_fs`](crate::lifecycle::Runtime::resolve_fs)).
//! [`VmFs`] then opens each `READ_ONLY` mount's host path beneath the root of the agent's
//! (`--mount-root`, `--mount-root-ro`) it lies beneath, and the mount's `sub_path` beneath
//! that, on a thread of its own for each (a provider's file system may never answer;
//! [`LOOKUP_MS`] bounds the wait on the lifecycle's clock), through [`HostDirs`]; a link that
//! leads out of the root is refused, and so is a path that is not a directory. The `READ_WRITE`
//! mount is the put mount: its host directory is resolved the same way, beneath a root jobs may
//! write, and it is where the declared outputs are copied to ([`OutputPlan`]).

use std::collections::BTreeMap;
use std::fmt;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::{Receiver, TryRecvError, channel};

use js_agent_wire::{JobMount, MountMode, MountSource, refusal};
use js_vm_lease::mount::disk_path;
use js_vm_lease::{OutputCopied, OutputCopy, OwnerIds, VmMount, VmMountMode};

use crate::lifecycle::{FsPrepared, JobFs, MountRoots, NativeRefusal, RuntimeError};

/// How long the lookup of one host path may take, from when it is asked, on the lifecycle's
/// clock.
pub const LOOKUP_MS: u64 = 60_000;

/// What a Linux host gives its VM runtime for a start's mounts: the roots a host path may lie
/// beneath, and the ids the outputs are written with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VmMounts {
    /// The roots of the agent's (`--mount-root`, `--mount-root-ro`).
    pub roots: MountRoots,
    /// The host user and group id of the files the outputs are written as: those of a
    /// container job's own writes.
    pub owner: (u32, u32),
}

/// Why a directory could not be opened beneath its root ([`HostDirs::open`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DirFault {
    /// The path leads out of the root it is opened beneath (a link, or `..`).
    Escapes(String),
    /// The path is missing, is not a directory, cannot be searched, or could not be resolved.
    Unavailable(String),
}

/// What opens a host path, which may wait on a file system: the system's, or a test's.
pub trait HostDirs: Send + Sync + fmt::Debug {
    /// The canonical path of the directory `sub_path` (when given) beneath `rest` beneath
    /// the root `root`, opened beneath the root so that no link leads out of it.
    ///
    /// # Errors
    ///
    /// See [`DirFault`].
    fn open(&self, root: &Path, rest: &Path, sub_path: Option<&Path>) -> Result<PathBuf, DirFault>;
}

/// The refusal of `fault` for the host path `what`.
fn refusal_of(what: &str, fault: DirFault) -> NativeRefusal {
    let (code, why) = match fault {
        DirFault::Escapes(why) => (refusal::INPUT_NOT_ALLOWED, why),
        DirFault::Unavailable(why) => (refusal::INPUT_UNAVAILABLE, why),
    };
    NativeRefusal {
        code,
        why: format!("{what}: {why}"),
    }
}

/// The host paths of a platform that has no mounts (off Linux): none opens.
#[cfg(not(target_os = "linux"))]
#[derive(Debug)]
pub(super) struct NoDirs;

#[cfg(not(target_os = "linux"))]
impl HostDirs for NoDirs {
    fn open(&self, _: &Path, _: &Path, _: Option<&Path>) -> Result<PathBuf, DirFault> {
        Err(DirFault::Unavailable(
            "this host gives a VM no mounts".to_owned(),
        ))
    }
}

/// How one lookup stands.
#[derive(Debug)]
enum Looked {
    /// Asked of a thread: the answer to come.
    Asked(Receiver<Result<PathBuf, NativeRefusal>>),
    /// Opened: the directory's canonical path.
    Found(PathBuf),
    /// Refused.
    Refused(NativeRefusal),
}

/// One host path being looked up, or opened.
#[derive(Debug)]
struct Lookup {
    path: String,
    sub_path: Option<String>,
    /// Whether the mount writes the path, which a root jobs may only read refuses.
    writes: bool,
    asked_ms: u64,
    state: Looked,
}

/// What is being prepared for one run.
#[derive(Debug, Default)]
struct Prep {
    /// The start's mounts, as the last call gave them: a mount's place in it is its index.
    fs: JobFs,
    lookups: Vec<Lookup>,
}

impl Prep {
    /// Takes the answers of the lookups at `now_ms`: one that was refused is the answer at
    /// once, whatever another still waits for.
    fn poll(&mut self, now_ms: u64) -> FsPrepared {
        let mut waiting = false;
        for lookup in &mut self.lookups {
            if let Looked::Asked(answer) = &lookup.state {
                lookup.state = match answer.try_recv() {
                    Ok(Ok(dir)) => Looked::Found(dir),
                    Ok(Err(refused)) => Looked::Refused(refused),
                    Err(TryRecvError::Empty) => {
                        let late = now_ms.saturating_sub(lookup.asked_ms) >= LOOKUP_MS;
                        waiting |= !late;
                        match late {
                            true => Looked::Refused(NativeRefusal {
                                code: refusal::INPUT_UNAVAILABLE,
                                why: format!(
                                    "the lookup of {} did not answer (bound {LOOKUP_MS} ms)",
                                    lookup.path
                                ),
                            }),
                            false => continue,
                        }
                    }
                    Err(TryRecvError::Disconnected) => Looked::Refused(NativeRefusal {
                        code: refusal::INPUT_UNAVAILABLE,
                        why: format!("the lookup of {} ended without an answer", lookup.path),
                    }),
                };
            }
            if let Looked::Refused(refused) = &lookup.state {
                return FsPrepared::Refused(refused.clone());
            }
        }
        match waiting {
            true => FsPrepared::Pending,
            false => FsPrepared::Ready,
        }
    }

    /// The directory the lookup of `mount` opened, when it has.
    fn found(&self, mount: &JobMount) -> Option<&Path> {
        let MountSource::HostPath { path } = &mount.source else {
            return None;
        };
        let (sub_path, writes) = (
            mount.sub_path.as_deref(),
            mount.mode == MountMode::ReadWrite,
        );
        let lookup = self
            .lookups
            .iter()
            .find(|lookup| lookup.is_of(path, sub_path, writes))?;
        match &lookup.state {
            Looked::Found(dir) => Some(dir.as_path()),
            Looked::Asked(_) | Looked::Refused(_) => None,
        }
    }
}

impl Lookup {
    /// Whether this is the lookup of `path` and `sub_path` for a mount that writes it or not.
    fn is_of(&self, path: &str, sub_path: Option<&str>, writes: bool) -> bool {
        self.path == path && self.sub_path.as_deref() == sub_path && self.writes == writes
    }
}

/// The put mount of a run: where its declared outputs are copied to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Put {
    /// The mount's place among the start's mounts.
    pub index: u32,
    /// The mount's target in the guest.
    pub target: String,
    /// The mount's resolved host directory.
    pub dir: PathBuf,
    /// The ids the copied files get.
    pub owner: (u32, u32),
}

/// What a start's mounts come to for the driver.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct FsPlan {
    /// The mounts, in the start's order.
    pub mounts: Vec<VmMount>,
    /// The put mount, when the start has one.
    pub put: Option<Put>,
}

/// The file systems of a VM runtime's runs; see the [module](self).
pub(super) struct VmFs {
    roots: MountRoots,
    owner: (u32, u32),
    dirs: Arc<dyn HostDirs>,
    /// By run id.
    preps: BTreeMap<String, Prep>,
}

impl fmt::Debug for VmFs {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VmFs")
            .field("runs", &self.preps.len())
            .finish_non_exhaustive()
    }
}

impl VmFs {
    /// The file systems of a host that gives `mounts`, whose host paths `dirs` opens.
    pub(super) fn new(mounts: &VmMounts, dirs: Arc<dyn HostDirs>) -> Self {
        Self {
            roots: mounts.roots.clone(),
            owner: mounts.owner,
            dirs,
            preps: BTreeMap::new(),
        }
    }

    /// Begins, or follows, the lookups of the host paths of the run `run_id`'s `fs`, as
    /// [`Runtime::resolve_fs`](crate::lifecycle::Runtime::resolve_fs) asks. Each host path
    /// of a mount is looked up once per mode; a later call with other mounts (the providers'
    /// answers added) keeps the lookups begun and asks the new ones.
    pub(super) fn resolve(&mut self, run_id: &str, fs: &JobFs, now_ms: u64) -> FsPrepared {
        let mut prep = self.preps.remove(run_id).unwrap_or_default();
        if prep.fs != *fs {
            prep.lookups = self.reconcile(std::mem::take(&mut prep.lookups), fs, now_ms);
            prep.fs = fs.clone();
        }
        let answer = prep.poll(now_ms);
        self.preps.insert(run_id.to_owned(), prep);
        answer
    }

    /// The lookups for the host paths of the mounts of `fs`, in their order: those of `held`
    /// that are still wanted, and a new one for each other.
    fn reconcile(&self, held: Vec<Lookup>, fs: &JobFs, now_ms: u64) -> Vec<Lookup> {
        let mut held: Vec<Option<Lookup>> = held.into_iter().map(Some).collect();
        let mut lookups = Vec::new();
        for mount in &fs.mounts {
            let MountSource::HostPath { path } = &mount.source else {
                continue;
            };
            let sub_path = mount.sub_path.as_deref();
            let writes = mount.mode == MountMode::ReadWrite;
            let kept = held
                .iter_mut()
                .find(|slot| {
                    slot.as_ref()
                        .is_some_and(|l| l.is_of(path, sub_path, writes))
                })
                .and_then(Option::take);
            lookups.push(kept.unwrap_or_else(|| self.look_up(path, sub_path, writes, now_ms)));
        }
        lookups
    }

    /// Asks a thread to open `path` beneath its root, and `sub_path` beneath it. A path
    /// beneath no root, and a path to write beneath a root jobs may only read, is refused
    /// without a thread.
    fn look_up(&self, path: &str, sub_path: Option<&str>, writes: bool, now_ms: u64) -> Lookup {
        let lookup = |state| Lookup {
            path: path.to_owned(),
            sub_path: sub_path.map(str::to_owned),
            writes,
            asked_ms: now_ms,
            state,
        };
        let not_allowed = |why: String| {
            lookup(Looked::Refused(NativeRefusal {
                code: refusal::INPUT_NOT_ALLOWED,
                why,
            }))
        };
        let Some(beneath) = self.roots.beneath(path) else {
            return not_allowed(format!(
                "{path} lies beneath no --mount-root or --mount-root-ro"
            ));
        };
        if writes && beneath.read_only {
            let root = beneath.name;
            return not_allowed(format!(
                "{path} lies beneath the root {root}, which is read-only"
            ));
        }
        let (given, rest) = (beneath.given.to_owned(), beneath.rest.clone());
        let named = format!("the host path {path} (root {})", beneath.name);
        let (dirs, sub) = (Arc::clone(&self.dirs), sub_path.map(PathBuf::from));
        let (answer, answered) = channel();
        std::thread::spawn(move || {
            let opened = dirs.open(&given, &rest, sub.as_deref());
            let _ = answer.send(opened.map_err(|fault| refusal_of(&named, fault)));
        });
        lookup(Looked::Asked(answered))
    }

    /// Forgets what is prepared for the run `run_id`.
    pub(super) fn discard(&mut self, run_id: &str) {
        self.preps.remove(run_id);
    }

    /// The mounts of the run `run_id` as the driver is given them, and the run's put mount,
    /// taking what was prepared: `None` for a run that has none prepared (a start with no
    /// file system).
    ///
    /// # Errors
    ///
    /// A mount that a VM does not take (a copy-on-write one, a second read-write one), or one
    /// whose host directory is not open yet (a source a provider has not answered).
    pub(super) fn take(&mut self, run_id: &str) -> Option<Result<FsPlan, RuntimeError>> {
        let prep = self.preps.remove(run_id)?;
        let mut plan = FsPlan::default();
        for (index, mount) in prep.fs.mounts.iter().enumerate() {
            let index = u32::try_from(index).unwrap_or(u32::MAX);
            let Some(dir) = prep.found(mount) else {
                let why = format!("mount {index} ({}) has no host directory", mount.target);
                return Some(Err(RuntimeError::new(why)));
            };
            let mode = match mount.mode {
                MountMode::ReadOnly => VmMountMode::ReadOnly {
                    source: dir.to_path_buf(),
                },
                MountMode::ReadWrite if plan.put.is_none() => {
                    let (target, owner) = (mount.target.clone(), self.owner);
                    let dir = dir.to_path_buf();
                    plan.put = Some(Put {
                        index,
                        target,
                        dir,
                        owner,
                    });
                    VmMountMode::ReadWrite
                }
                MountMode::ReadWrite => {
                    return Some(Err(RuntimeError::new("a VM takes one read-write mount")));
                }
                MountMode::CopyOnWrite => {
                    return Some(Err(RuntimeError::new("a VM takes no copy-on-write mount")));
                }
            };
            plan.mounts.push(VmMount {
                index,
                target: mount.target.clone(),
                no_exec: mount.no_exec,
                mode,
            });
        }
        Some(Ok(plan))
    }
}

/// One declared output of a run.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Declared {
    /// The output as the start named it: a guest path.
    guest: String,
    /// What it is to the driver: the path below the put mount's target, or why it is not sent.
    sent: Result<String, String>,
}

/// The outputs a VM run declares, and how they reach the driver: those that lie below the put
/// mount's target are asked of the guest and copied, and every other is a failed output from
/// the start.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct OutputPlan {
    declared: Vec<Declared>,
    /// The copy `collect` is asked for; none when no output is sent.
    copy: Option<OutputCopy>,
}

impl OutputPlan {
    /// The plan for `outputs`, the guest paths a start declares, and its put mount, when it
    /// has one.
    pub(super) fn new(outputs: &[String], put: Option<&Put>) -> Self {
        let declared: Vec<Declared> = outputs
            .iter()
            .map(|guest| Declared {
                guest: guest.clone(),
                sent: put_rest(guest, put),
            })
            .collect();
        let rests: Vec<String> = declared
            .iter()
            .filter_map(|output| output.sent.clone().ok())
            .collect();
        let copy = put.filter(|_| !rests.is_empty()).map(|put| OutputCopy {
            index: put.index,
            outputs: rests,
            put_dir: put.dir.clone(),
            owner: OwnerIds {
                uid: put.owner.0,
                gid: put.owner.1,
            },
        });
        Self { declared, copy }
    }

    /// The paths below the outputs disk the guest reports on: [`disk_path`] of each output
    /// that is sent.
    pub(super) fn disk_paths(&self) -> Vec<String> {
        let index = self.copy.as_ref().map_or(0, |copy| copy.index);
        let sent = self
            .declared
            .iter()
            .filter_map(|output| output.sent.as_ref().ok());
        sent.map(|rest| disk_path(index, rest)).collect()
    }

    /// The copy the driver is asked for at collect; none when no output is sent.
    pub(super) fn copy(&self) -> Option<&OutputCopy> {
        self.copy.as_ref()
    }

    /// Each output that failed, as the declared path and why: those not sent, and, of those
    /// sent, those the driver reported failed or did not report. `copied` is how the run's
    /// collect went: what the driver reported, or why nothing was collected; `None` for a run
    /// that ended before it.
    pub(super) fn failures(
        &self,
        copied: Option<&Result<Vec<OutputCopied>, String>>,
    ) -> Vec<String> {
        let reported = match copied {
            Some(Ok(reported)) => Ok(reported.as_slice()),
            Some(Err(why)) => Err(why.as_str()),
            None => Err("the run ended before its outputs were collected"),
        };
        let failed = |output: &Declared| -> Option<String> {
            let rest = match &output.sent {
                Ok(rest) => rest,
                Err(why) => return Some(why.clone()),
            };
            let entry = match reported {
                Ok(reported) => reported.iter().find(|entry| &entry.path == rest),
                Err(why) => return Some(why.to_owned()),
            };
            match entry {
                Some(entry) => entry.error.clone(),
                None => Some("the driver did not report it copied".to_owned()),
            }
        };
        let failures = self.declared.iter().filter_map(|output| {
            let why = failed(output)?;
            Some(format!("{}: {why}", output.guest))
        });
        failures.collect()
    }
}

/// The path of `guest` below the put mount's target, or why it is not one: `put` is none, or
/// `guest` is not strictly below the target, component by component, by plain names.
fn put_rest(guest: &str, put: Option<&Put>) -> Result<String, String> {
    let Some(put) = put else {
        return Err("the job has no read-write mount to copy it to".to_owned());
    };
    let not_below = || {
        format!(
            "it is not a file below the read-write mount's target {}",
            put.target
        )
    };
    let below = Path::new(guest)
        .strip_prefix(&put.target)
        .map_err(|_| not_below())?;
    let names: Option<Vec<&str>> = below
        .components()
        .map(|part| match part {
            Component::Normal(name) => name.to_str(),
            _ => None,
        })
        .collect();
    match names {
        Some(names) if !names.is_empty() => Ok(names.join("/")),
        _ => Err(not_below()),
    }
}
