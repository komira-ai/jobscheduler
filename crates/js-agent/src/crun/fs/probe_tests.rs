//! How a root that is not ready comes back ([`Fs::gone_roots`]): a probe of its path that never
//! answers, one that answers an error, and the threads of the assemblies all held, each with the
//! root serving again, must not keep the root not ready. Every time is on the caller's clock, and
//! the root is found ready by the first call at or after [`PROBE_MS`] from the last probe asked,
//! once the probe asked then has answered. With the fakes of [`super::tests`].

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use js_agent_wire::MountMode;

use super::fs_tests::{assembly_asked, job, open};
use super::gone_tests::{gone, looked_up};
use super::tests::{Mounts, Paths, mount, scratch, until};
use super::{CHECK_MS, PROBE_MS};
use crate::lifecycle::FsPrepared;
use crate::pool::THREADS;

const EIO: &str = "Input/output error (os error 5)";

/// Catches a root kept not ready for ever by one probe that never answers (a request to a FUSE
/// file system that its provider lost while it handed the mount to a new process, whose thread
/// waits for ever though the file system serves every new request): with the root `ro` made not
/// ready by an `EIO` beneath it and its own path (the check numbered 0), the first probe (the
/// check numbered 1) never answers, and the root serves again; the root is said not ready, its
/// probe late, up to [`PROBE_MS`] after that probe was asked, with no other probe asked; the
/// probe asked then finds the root answering and makes it ready, and a lookup beneath it
/// succeeds. When the first probe answers at last, the root stays ready and no probe is followed
/// any more.
#[test]
fn a_root_whose_first_probe_never_answers_is_ready_once_a_later_probe_answers() {
    let dir = scratch("fs-probe-lost");
    let (paths, began, go) = Paths::holding_check(1);
    let (dead, checks) = (Arc::clone(&paths.gone), Arc::clone(&paths.checks));
    *dead.lock().expect("gone") = Some(libc::EIO);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let refused = looked_up(&mut fs_, "dead", &tree);
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    assert_eq!(fs_.gone_roots(10), gone(&[("ro", EIO.to_owned())]));
    began.recv().expect("the first probe began");
    *dead.lock().expect("gone") = None;
    let late = format!("the probe of the root did not answer in time (bound {CHECK_MS} ms)");
    assert_eq!(fs_.gone_roots(10 + CHECK_MS), gone(&[("ro", late.clone())]));
    assert_eq!(fs_.gone_roots(10 + PROBE_MS - 1), gone(&[("ro", late)]));
    assert_eq!(checks.load(Ordering::SeqCst), 2, "no second probe yet");
    let back = until(|| Some(fs_.gone_roots(10 + PROBE_MS)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    assert_eq!(checks.load(Ordering::SeqCst), 3, "one more probe");
    assert_eq!(looked_up(&mut fs_, "back", &tree), FsPrepared::Ready);
    drop(go);
    let followed = || Some(fs_.gone_roots(10 + PROBE_MS)).filter(|_| fs_.probes.is_empty());
    assert_eq!(until(followed), BTreeMap::new());
}

/// Catches a root kept not ready once a probe has answered it gone: with the root `ro` made not
/// ready by an `EIO`, its first probe answers `EIO` too (the root's path and the error), then
/// the root serves again; no probe is asked before [`PROBE_MS`] from the first, and the probe
/// asked then makes it ready.
#[test]
fn a_root_whose_first_probe_answers_eio_is_ready_once_a_later_probe_answers() {
    let dir = scratch("fs-probe-eio");
    let paths = Paths::default();
    let (dead, checks) = (Arc::clone(&paths.gone), Arc::clone(&paths.checks));
    *dead.lock().expect("gone") = Some(libc::EIO);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let refused = looked_up(&mut fs_, "dead", &tree);
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    assert_eq!(fs_.gone_roots(10), gone(&[("ro", EIO.to_owned())]));
    let root = dir.path().join("ro");
    let probed = gone(&[("ro", format!("{}: {EIO}", root.display()))]);
    assert_eq!(
        until(|| Some(fs_.gone_roots(10)).filter(|now| *now == probed)),
        probed
    );
    *dead.lock().expect("gone") = None;
    assert_eq!(fs_.gone_roots(10 + PROBE_MS - 1), probed);
    assert_eq!(checks.load(Ordering::SeqCst), 2, "no second probe yet");
    let back = until(|| Some(fs_.gone_roots(10 + PROBE_MS)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    assert_eq!(looked_up(&mut fs_, "back", &tree), FsPrepared::Ready);
}

/// Catches a probe that waits behind the assemblies (a provider whose file system holds every
/// thread of the assemblies keeps every other root not ready, though it serves): with every
/// thread of the assemblies held in a clone, the root `ro`, made not ready by a lookup answered
/// `ENOTCONN` and serving again, is found ready by its first probe, asked at once.
#[test]
fn a_root_is_found_ready_while_every_thread_of_the_assemblies_is_held() {
    let dir = scratch("fs-probe-busy");
    let paths = Paths::default();
    let dead = Arc::clone(&paths.gone);
    let (mut fs_, _) = open(&dir, paths);
    let (held, began, go) = Mounts::holding_clones(dir.path());
    fs_.calls = Arc::new(held);
    let tree = dir.path().join("data/tree");
    let start = job(vec![mount(&tree, "/t", MountMode::ReadOnly)]);
    for n in 0..THREADS {
        assembly_asked(&mut fs_, &dir, &format!("run-{n}"), &start);
        began.recv().expect("an assembly began its clone");
    }
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let refused = looked_up(&mut fs_, "dead", &dir.path().join("ro/tree"));
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    *dead.lock().expect("gone") = None;
    let back = until(|| Some(fs_.gone_roots(10)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    drop(go);
}
