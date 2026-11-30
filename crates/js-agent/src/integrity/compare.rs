//! One check: the host is read, compared with the baseline, and the baseline takes what it
//! should. Only a process of the job users' range that the baseline did not have is a
//! finding; every other difference, and every input but the process table that cannot be
//! read, is a [`CheckNote`] (see [`super`] for why).

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::time::Duration;

use super::modules::changed_modules;
use super::note::named_changes;
use super::off::Reader;
use super::own::{
    hosts_own_mount, hosts_own_process, is_live, job_can_be_in, runners_own, under_held,
};
use super::{
    HostView, Integrity, Mount, Problem, Process, Snapshot, WATCH_ENTRY_CAP, Watched, code,
};
use crate::lifecycle::{CheckFinding, CheckNote, Checked, Finished};
use crate::pool::Poll;

/// The host as it was read, and the inputs that could not be.
pub(super) struct Reading {
    /// The host. An input that could not be read holds the baseline's value (the process
    /// table, which a check cannot do without, is empty).
    pub(super) snapshot: Snapshot,
    /// The inputs that could not be read, in the order they are read.
    pub(super) unread: Vec<Problem>,
}

/// The process table could not be read, so the check cannot run.
pub(super) struct Blind {
    /// The process table's problem.
    problem: Problem,
    /// The notes of the other inputs that could not be read.
    notes: Vec<CheckNote>,
}

impl Blind {
    /// The reading of the host off the worker that ended without one (`why`: its thread
    /// lost it): the process table was not read, so the check cannot run.
    fn lost(why: &str) -> Self {
        Self {
            problem: Problem {
                code: code::PROCESSES_UNREADABLE,
                detail: format!("the reading of the host {why}"),
            },
            notes: Vec::new(),
        }
    }
}

impl Reading {
    /// The host and the notes of the inputs that could not be read, or [`Blind`] when the
    /// process table is one of them.
    pub(super) fn seen(self) -> Result<(Snapshot, Vec<CheckNote>), Blind> {
        let (blind, others): (Vec<Problem>, Vec<Problem>) = self
            .unread
            .into_iter()
            .partition(|problem| problem.code == code::PROCESSES_UNREADABLE);
        let notes = others
            .iter()
            .map(|problem| CheckNote::new(problem.code, &problem.detail))
            .collect();
        match blind.into_iter().next() {
            Some(problem) => Err(Blind { problem, notes }),
            None => Ok((self.snapshot, notes)),
        }
    }
}

/// What a comparison of the host with the baseline found.
struct Compared {
    /// The processes that are a job's leftover, as the finding names them.
    residue: Vec<String>,
    /// The changes that are the host's own, in the order of the table of the module doc.
    notes: Vec<CheckNote>,
}

/// One look at the host after a job.
struct Looked {
    /// The host as it was compared.
    now: Snapshot,
    /// The processes that are a job's leftover.
    residue: Vec<String>,
    /// The notes of the unreadable inputs, then of the changes.
    notes: Vec<CheckNote>,
}

/// The first look at the host after a job.
enum First {
    /// The host judged: no process would be a leftover, or the checks do not wait.
    Judged(Looked),
    /// A process would be a leftover: the processes of the first look (by
    /// [`Process::key`]), of which the second look judges those still there.
    Again(BTreeSet<(u32, u64)>),
}

/// What [`Integrity::poll_after`] keeps of a first look that waits: the run, and the
/// processes it saw.
pub(super) struct Again {
    run_id: String,
    seen: BTreeSet<(u32, u64)>,
}

/// `read`, or what `baseline` gives and the reason in `unread` when the input could not be
/// read.
fn keep<T>(
    unread: &mut Vec<Problem>,
    code: &'static str,
    read: Result<T, String>,
    baseline: impl FnOnce() -> T,
) -> T {
    read.unwrap_or_else(|detail| {
        unread.push(Problem { code, detail });
        baseline()
    })
}

/// One note of `code` for the things `seen` names, joined, or none for no things.
fn group(code: &'static str, seen: impl IntoIterator<Item = String>) -> Option<CheckNote> {
    let seen: Vec<String> = seen.into_iter().collect();
    (!seen.is_empty()).then(|| CheckNote::new(code, &seen.join(", ")))
}

/// Every input of the host as a view gave it, each with why it could not be read: what the
/// thread of the checks' reads hands the worker (module `off`), which keeps the baseline's
/// value of an input that could not be read ([`Integrity::reading`]).
pub(super) struct Raw {
    processes: Result<Vec<Process>, String>,
    mounts: Result<Vec<Mount>, String>,
    users: Result<BTreeSet<String>, String>,
    groups: Result<BTreeSet<String>, String>,
    modules: Result<BTreeSet<String>, String>,
    watched: Vec<(PathBuf, Result<Watched, String>)>,
}

/// Every input of the host through `view`, in the order they are read: the process table,
/// the mounts, the users, the groups, the modules, then each of the directories `watch`.
pub(super) fn read(view: &dyn HostView, watch: &[PathBuf]) -> Raw {
    Raw {
        processes: view.processes(),
        mounts: view.mounts(),
        users: view.users(),
        groups: view.groups(),
        modules: view.modules(),
        watched: watch
            .iter()
            .map(|dir| (dir.clone(), view.watched(dir)))
            .collect(),
    }
}

impl Integrity {
    /// The host now, with the inputs that could not be read: every input is tried, so the
    /// reasons are all given.
    pub(super) fn observe(&self) -> Reading {
        self.reading(read(&*self.view, &self.watch))
    }

    /// The host as `raw` read it, an input that could not be read holding the baseline's
    /// value (the process table holding none), with the reasons in the order of the inputs.
    pub(super) fn reading(&self, raw: Raw) -> Reading {
        let base = &self.baseline;
        let mut unread = Vec::new();
        let processes = keep(
            &mut unread,
            code::PROCESSES_UNREADABLE,
            raw.processes,
            Vec::new,
        );
        let mounts = keep(
            &mut unread,
            code::MOUNTS_UNREADABLE,
            raw.mounts
                .map(|mounts| mounts.into_iter().collect::<BTreeSet<_>>()),
            || base.mounts.clone(),
        );
        let users = keep(&mut unread, code::USERS_UNREADABLE, raw.users, || {
            base.users.clone()
        });
        let groups = keep(&mut unread, code::GROUPS_UNREADABLE, raw.groups, || {
            base.groups.clone()
        });
        let modules = keep(&mut unread, code::MODULES_UNREADABLE, raw.modules, || {
            base.modules.clone()
        });
        let mut watched = BTreeMap::new();
        for (dir, seen) in raw.watched {
            let digest = match seen {
                Ok(Watched::Digest(digest)) => Some(digest),
                Ok(Watched::TooMany) => {
                    unread.push(Problem {
                        code: code::WATCH_OVER_BOUND,
                        detail: format!("{}: more than {WATCH_ENTRY_CAP} entries", dir.display()),
                    });
                    None
                }
                Err(detail) => {
                    unread.push(Problem {
                        code: code::WATCH_UNREADABLE,
                        detail,
                    });
                    None
                }
            };
            let kept = digest.or_else(|| base.watched.get(&dir).cloned());
            watched.extend(kept.map(|digest| (dir, digest)));
        }
        Reading {
            snapshot: Snapshot {
                processes,
                mounts,
                users,
                groups,
                modules,
                watched,
            },
            unread,
        }
    }

    /// The host after `job`, what is a job's leftover in it, and the notes. A process that
    /// would be a leftover of the job is looked at again after the settle wait, and only what
    /// of the first look is still there is judged; the second look is the host that is
    /// compared, so what else changed during the wait is part of it. A process that starts
    /// during the wait is judged by the next check, and is not in the baseline this one may
    /// take. `restored` is the re-check of a taint read from the marker at start (see
    /// `Integrity::compare`). The wait is the view's ([`HostView::settle`]), on the caller's
    /// thread; [`Integrity::poll_after`] leaves it to the lifecycle instead.
    ///
    /// [`HostView::settle`]: super::HostView::settle
    fn look(&self, job: &Finished<'_>, restored: bool) -> Result<Looked, Blind> {
        match self.first_look(job, restored)? {
            First::Judged(looked) => Ok(looked),
            First::Again(seen) => {
                self.view.settle(self.settle);
                self.second_look(job, restored, &seen)
            }
        }
    }

    /// The first look of [`Integrity::look`]: the host judged, or, when a process would be a
    /// leftover and the checks wait, the processes of this look.
    fn first_look(&self, job: &Finished<'_>, restored: bool) -> Result<First, Blind> {
        self.first_of(self.observe(), job, restored)
    }

    /// [`Integrity::first_look`] of the host as `reading` read it.
    fn first_of(
        &self,
        reading: Reading,
        job: &Finished<'_>,
        restored: bool,
    ) -> Result<First, Blind> {
        let (first, mut notes) = reading.seen()?;
        let found = self.compare(&first, job, restored);
        if self.settle.is_zero() || found.residue.is_empty() {
            notes.extend(found.notes);
            return Ok(First::Judged(Looked {
                now: first,
                residue: found.residue,
                notes,
            }));
        }
        Ok(First::Again(
            first.processes.iter().map(Process::key).collect(),
        ))
    }

    /// The second look of [`Integrity::look`], after the wait: the host now, of whose
    /// processes only those in `seen` (the first look's) are judged.
    fn second_look(
        &self,
        job: &Finished<'_>,
        restored: bool,
        seen: &BTreeSet<(u32, u64)>,
    ) -> Result<Looked, Blind> {
        self.second_of(self.observe(), job, restored, seen)
    }

    /// [`Integrity::second_look`] of the host as `reading` read it.
    fn second_of(
        &self,
        reading: Reading,
        job: &Finished<'_>,
        restored: bool,
        seen: &BTreeSet<(u32, u64)>,
    ) -> Result<Looked, Blind> {
        let (mut later, mut notes) = reading.seen()?;
        later
            .processes
            .retain(|process| seen.contains(&process.key()));
        let found = self.compare(&later, job, restored);
        notes.extend(found.notes);
        Ok(Looked {
            now: later,
            residue: found.residue,
            notes,
        })
    }

    /// What differs between the baseline and `now`: the processes of the job users' range
    /// that are a job's leftover, and the notes in the order of the table of the module doc.
    ///
    /// With `restored` (the re-check of a taint read from the marker at start) the baseline
    /// exempts no process: the baseline of this process was taken with whatever the tainting
    /// job left, so every process is judged by the two rules that need no baseline, a uid of
    /// the job users' range and a parent `init` in a group a job can be in. The agent's own
    /// process is the exception.
    fn compare(&self, now: &Snapshot, job: &Finished<'_>, restored: bool) -> Compared {
        let mine = |text: &str| is_live(job, text);
        let known: BTreeSet<(u32, u64)> = match restored {
            true => BTreeSet::new(),
            false => self.baseline.processes.iter().map(Process::key).collect(),
        };
        let strays: Vec<&Process> = now
            .processes
            .iter()
            .filter(|process| {
                !known.contains(&process.key())
                    && Some(process.pid) != self.agent_pid
                    && !mine(&process.cgroup)
                    && !hosts_own_process(&process.cgroup, self.own.as_deref())
                    && !runners_own(process, self.own.as_deref())
            })
            .collect();
        let own = job.slot.and_then(|slot| self.slot_host_uid(slot));
        let live_uids: BTreeSet<u32> = job
            .live_slots
            .iter()
            .filter_map(|slot| self.slot_host_uid(*slot))
            .collect();
        let as_job = strays
            .iter()
            .filter(|stray| self.users.contains(stray.uid) && !live_uids.contains(&stray.uid));
        let daemonised = strays
            .iter()
            .filter(|stray| stray.ppid == 1 && job_can_be_in(&stray.cgroup, self.own.as_deref()));
        let new_mounts = now
            .mounts
            .difference(&self.baseline.mounts)
            .filter(|mount| {
                !(mine(&mount.root)
                    || mine(&mount.point)
                    || mine(&mount.source)
                    || under_held(job, &mount.point)
                    || hosts_own_mount(mount))
            });
        let moved = now
            .watched
            .iter()
            .filter(|(dir, digest)| self.baseline.watched.get(*dir) != Some(*digest));
        let residue = as_job
            .map(|stray| {
                let slot = job
                    .slot
                    .filter(|_| own == Some(stray.uid))
                    .map_or(String::new(), |slot| format!(" (leftover of slot {slot})"));
                format!(
                    "{} is running after job {}{slot}",
                    self.describe(stray, &now.users),
                    job.run_id
                )
            })
            .collect();
        let notes = [
            group(
                code::DAEMONISED_CHILD,
                daemonised.map(|stray| {
                    format!(
                        "{} is a new child of init after job {}",
                        self.describe(stray, &now.users),
                        job.run_id
                    )
                }),
            ),
            group(
                code::NEW_MOUNT,
                new_mounts.map(|mount| {
                    format!("{} ({}) from {}", mount.point, mount.fstype, mount.source)
                }),
            ),
            group(
                code::USER_CHANGED,
                named_changes(&self.baseline.users, &now.users),
            ),
            group(
                code::GROUP_CHANGED,
                named_changes(&self.baseline.groups, &now.groups),
            ),
            group(
                code::MODULE_CHANGED,
                changed_modules(&self.baseline.modules, &now.modules),
            ),
            group(
                code::WATCH_DIR_CHANGED,
                moved.map(|(dir, _)| format!("{} differs from the baseline", dir.display())),
            ),
        ]
        .into_iter()
        .flatten()
        .collect();
        Compared { residue, notes }
    }

    /// The baseline after a check that found a leftover: it takes everything that only the
    /// notes look at (users, groups, modules, mounts, watched directories, and the processes
    /// outside the job users' range), without the neighbours' containers (see
    /// [`Snapshot::without_live`]), so a noted change is logged once and not after every later
    /// check; and it keeps its own processes of the job users' range, so the leftover is
    /// found again.
    fn absorb(&mut self, now: Snapshot, job: &Finished<'_>) {
        let mut next = now.without_live(job);
        next.processes
            .retain(|process| !self.users.contains(process.uid));
        next.processes.extend(
            self.baseline
                .processes
                .iter()
                .filter(|process| self.users.contains(process.uid))
                .cloned(),
        );
        self.baseline = next;
    }

    /// The check after `job`, as [`CheckHook::run`](crate::lifecycle::CheckHook::run), or as
    /// [`CheckHook::run_restored`](crate::lifecycle::CheckHook::run_restored) when `restored`.
    /// The notes of the check are kept for [`CheckHook::notes`](crate::lifecycle::CheckHook::notes).
    pub(super) fn judge(&mut self, job: &Finished<'_>, restored: bool) -> Result<(), CheckFinding> {
        let looked = self.look(job, restored);
        self.verdict(looked, job)
    }

    /// The check after `job` as [`CheckHook::poll`](crate::lifecycle::CheckHook::poll): the
    /// first look, and when it would wait, [`Checked::Wait`] with the processes it saw kept
    /// for the run; the next call for the same run takes the second look and gives the
    /// verdict. A call for another run forgets what was kept and looks first. Checks that
    /// read the host off the worker ([`Integrity::reading_off`]) take each look as
    /// [`Integrity::poll_read`] does.
    ///
    /// [`Integrity::reading_off`]: super::Integrity::reading_off
    pub(super) fn poll_after(&mut self, job: &Finished<'_>) -> Checked {
        if let Some(reader) = self.reader.take() {
            let checked = self.poll_read(&reader, job);
            self.reader = Some(reader);
            return checked;
        }
        let look = match self.pending.take() {
            Some(again) if again.run_id == job.run_id => {
                self.second_look(job, false, &again.seen).map(First::Judged)
            }
            _ => self.first_look(job, false),
        };
        self.after_look(look, job)
    }

    /// [`Integrity::poll_after`] with the host read on the thread of `reader`: the first call
    /// for a run (or the first after its settle wait) asks for a reading and answers a wait
    /// of no time, and each later call adds what it names of the host's other jobs to what
    /// the calls before it named, and judges once the reading is in, against all of it
    /// (module `off`). A call for another run forgets the reading of the run before it.
    fn poll_read(&mut self, reader: &Reader, job: &Finished<'_>) -> Checked {
        let out = match self.out.take() {
            Some(out) if out.run_id() == job.run_id => out,
            _ => {
                let again = self.pending.take();
                let seen = again.filter(|again| again.run_id == job.run_id);
                self.out = Some(reader.ask(job, seen.map(|again| again.seen), &self.watch));
                return Checked::Wait(Duration::ZERO);
            }
        };
        let (out, answer) = out.follow(job);
        let raw = match answer {
            Poll::Waiting => {
                self.out = Some(out);
                return Checked::Wait(Duration::ZERO);
            }
            Poll::Answered(raw) => Ok(raw),
            Poll::Unanswered(why) => Err(Blind::lost(why)),
        };
        let (books, seen) = out.into_books();
        let finished = books.finished(job);
        let look = match (raw, seen) {
            (Err(blind), _) => Err(blind),
            (Ok(raw), Some(seen)) => self
                .second_of(self.reading(raw), &finished, false, &seen)
                .map(First::Judged),
            (Ok(raw), None) => self.first_of(self.reading(raw), &finished, false),
        };
        self.after_look(look, &finished)
    }

    /// The verdict of a look after `job`, or the settle wait of a first look that would find
    /// a leftover, whose processes are kept for the second look of the next call.
    fn after_look(&mut self, look: Result<First, Blind>, job: &Finished<'_>) -> Checked {
        let looked = match look {
            Err(blind) => Err(blind),
            Ok(First::Judged(looked)) => Ok(looked),
            Ok(First::Again(seen)) => {
                self.pending = Some(Again {
                    run_id: job.run_id.to_owned(),
                    seen,
                });
                return Checked::Wait(self.settle);
            }
        };
        Checked::Done(self.verdict(looked, job))
    }

    /// The verdict of a check after `job` that looked as `looked`: the notes kept, and the
    /// baseline taken (a pass) or what only the notes look at absorbed (a leftover).
    fn verdict(
        &mut self,
        looked: Result<Looked, Blind>,
        job: &Finished<'_>,
    ) -> Result<(), CheckFinding> {
        match looked {
            Err(blind) => {
                self.notes = blind.notes;
                Err(CheckFinding::unchecked(
                    blind.problem.code,
                    &blind.problem.detail,
                ))
            }
            Ok(looked) => {
                self.notes = looked.notes;
                match looked.residue.is_empty() {
                    true => {
                        self.baseline = looked.now.without_live(job);
                        Ok(())
                    }
                    false => {
                        let detail = looked.residue.join(", ");
                        self.absorb(looked.now, job);
                        Err(CheckFinding::residue(code::PROCESS_AS_JOB_USER, &detail))
                    }
                }
            }
        }
    }
}
