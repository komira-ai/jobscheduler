//! The fake runtime's script of a start's file system (layers and mounts beyond the image):
//! a child of `fake`, so it sets the fake runtime's state as the runtime reads it.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use js_agent::lifecycle::{FsPrepared, JobFs};

use super::FakeRuntime;

impl FakeRuntime {
    /// From now on the runtime gives a job layers and mounts (`layered_rootfs`), binds no
    /// mount of a named root, prepares each run's file system as the test scripts it
    /// (ready by default), and logs each call of it.
    pub fn give_layers(&self) {
        self.state.borrow_mut().fs = Some(FsScript::default());
    }

    pub(super) fn script(&self) -> std::cell::RefMut<'_, FsScript> {
        std::cell::RefMut::map(self.state.borrow_mut(), |state| {
            state.fs.as_mut().expect("give_layers first")
        })
    }

    /// What `resolve_fs` does: logs the call, keeps `fs` as what the run's lookups were last
    /// asked about, and answers as scripted for `run_id` (ready when not scripted).
    pub(super) fn resolved(&self, run_id: &str, image: &str, fs: &JobFs) -> FsPrepared {
        self.log.borrow_mut().push(format!(
            "resolve {run_id} ({} layers, {} mounts, image {image:?})",
            fs.layers.len(),
            fs.mounts.len()
        ));
        self.state
            .borrow_mut()
            .looked_up
            .insert(run_id.to_owned(), fs.clone());
        let answer = self.script().resolved.get(run_id).cloned();
        answer.unwrap_or(FsPrepared::Ready)
    }

    /// From now on `gone_roots` answers the roots `gone`, each with what it answered, until
    /// the next call; none at first.
    pub fn roots_gone(&self, gone: &[(&str, &str)]) {
        let gone = gone
            .iter()
            .map(|(root, why)| ((*root).to_owned(), (*why).to_owned()));
        self.script().gone = gone.collect();
    }

    /// What `gone_roots` answers: the roots [`FakeRuntime::roots_gone`] last named, none for
    /// a runtime that gives no layers.
    pub(super) fn roots_gone_now(&self) -> BTreeMap<String, String> {
        let state = self.state.borrow();
        state
            .fs
            .as_ref()
            .map(|fs| fs.gone.clone())
            .unwrap_or_default()
    }

    /// From now on `served_roots` names `roots`, as a Mac's runtime names its trees root:
    /// every provider attached after it serves beneath them.
    pub fn serves_beneath(&self, roots: &[&str]) {
        self.script().served = roots.iter().map(|root| (*root).to_owned()).collect();
    }

    /// What `served_roots` answers: the roots [`FakeRuntime::serves_beneath`] last named, none
    /// for a runtime that gives no layers.
    pub(super) fn roots_served(&self) -> Vec<String> {
        let state = self.state.borrow();
        let served = state.fs.as_ref().map(|fs| fs.served.clone());
        served.unwrap_or_default()
    }

    /// From now on the runtime takes a mount source below `below` itself
    /// (`owns_host_path`), as a Mac's native runtime takes its put targets.
    pub fn own_host_paths(&self, below: &Path) {
        self.script().owned = Some(below.to_owned());
    }

    /// `resolve_fs` answers `answer` for `run_id` from now on.
    pub fn resolve_answers(&self, run_id: &str, answer: FsPrepared) {
        self.script().resolved.insert(run_id.to_owned(), answer);
    }

    /// The file system `resolve_fs` was last asked about for `run_id`: what its lookups were
    /// to open.
    pub fn looked_up(&self, run_id: &str) -> Option<JobFs> {
        self.state.borrow().looked_up.get(run_id).cloned()
    }

    /// `assemble_fs` answers `answer` for `run_id` from now on.
    pub fn assembly_answers(&self, run_id: &str, answer: FsPrepared) {
        self.script().assembled.insert(run_id.to_owned(), answer);
    }

    /// The layers, mounts and host ports of each `check_job_fs` call.
    pub fn job_fs_checks(&self) -> Vec<(usize, usize, usize)> {
        let state = self.state.borrow();
        state
            .fs
            .as_ref()
            .map(|fs| fs.job_fs_checks.clone())
            .unwrap_or_default()
    }

    /// `check_job_fs` refuses with `code` and `why` from now on.
    pub fn refuse_job_fs(&self, code: &'static str, why: &str) {
        self.script().job_fs_refusal = Some((code, why.to_owned()));
    }

    /// `check_job_fs` accepts again.
    pub fn accept_job_fs(&self) {
        self.script().job_fs_refusal = None;
    }

    /// `check_layer_image` refuses `image`.
    pub fn refuse_layer_image(&self, image: &str) {
        self.script().refused_images.push(image.to_owned());
    }

    /// The sources of `run_id` do not answer once it has ended.
    pub fn sources_gone(&self, run_id: &str) {
        self.script().unreadable.push(run_id.to_owned());
    }

    /// The runs' mounts are under `dir` (`mounts_of`).
    pub fn mount_in(&self, dir: &Path) {
        self.script().mounts = Some(dir.to_owned());
    }
}

/// What the fake answers of a job's file system.
#[derive(Default)]
pub(super) struct FsScript {
    /// What `resolve_fs` answers for a run; ready when not named.
    pub(super) resolved: BTreeMap<String, FsPrepared>,
    /// What `assemble_fs` answers for a run; ready when not named.
    pub(super) assembled: BTreeMap<String, FsPrepared>,
    /// The images of a layer `check_layer_image` refuses.
    pub(super) refused_images: Vec<String>,
    /// What `check_job_fs` refuses with; none: it accepts.
    pub(super) job_fs_refusal: Option<(&'static str, String)>,
    /// What `check_job_fs` was asked: the layers, mounts and host ports of each call.
    pub(super) job_fs_checks: Vec<(usize, usize, usize)>,
    /// The runs whose sources did not answer after they ended (`input_failure`).
    pub(super) unreadable: Vec<String>,
    /// The directory the runs' mounts are under (`mounts_of`).
    pub(super) mounts: Option<PathBuf>,
    /// The host paths below which the runtime takes a mount source itself (`owns_host_path`).
    pub(super) owned: Option<PathBuf>,
    /// The roots `gone_roots` answers, by name, each with what it answered.
    pub(super) gone: BTreeMap<String, String>,
    /// The roots `served_roots` names.
    pub(super) served: Vec<String>,
}
