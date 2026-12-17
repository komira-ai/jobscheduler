//! How a root that is not ready comes back ([`Fs::gone_roots`]): a probe of its path that never
//! answers, one that answers an error, and the threads of the assemblies all held, each with the
//! root serving again, must not keep the root not ready. Every time is on the caller's clock, and
//! the root is found ready by the first call at or after [`PROBE_MS`] from the last probe asked,
//! once the probe asked then has answered. A root that may not be listed (as tierstore's
//! answers `OPENDIR` `EACCES`, by design) answers all the same. With the fakes of
//! [`super::tests`].

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use js_agent_wire::MountMode;

use super::fs_tests::{assembly_asked, job, open};
use super::gone_tests::{gone, looked_up};
use super::tests::{Mounts, Paths, mount, scratch, until};
use super::{CHECK_MS, PROBE_MS, PROBES_HELD};
use crate::lifecycle::FsPrepared;
use crate::pool::THREADS;

const EIO: &str = "Input/output error (os error 5)";

/// Catches a provider marked down by one tree's `EIO` because its root may not be listed (the
/// root of tierstore's file system answers `OPENDIR` `EACCES`, so a check of it that lists
/// fails, though its file system answers): with the root `ro` unlisted and every lookup beneath
/// it answered `EIO` (one tree's: a cache that cannot be written yet), each lookup is refused
/// for its own `EIO`, never because the root is not ready, and the root stays ready.
#[test]
fn an_eio_beneath_a_root_that_cannot_be_listed_does_not_mark_it_down() {
    let dir = scratch("fs-unlisted-eio");
    let paths = Paths {
        unlisted: true,
        lookups: Some(libc::EIO),
        ..Paths::default()
    };
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    for run in ["first", "second"] {
        let refused = looked_up(&mut fs_, run, &tree);
        let FsPrepared::Refused(refusal) = &refused else {
            panic!("refused: {refused:?}");
        };
        assert!(refusal.why.contains(EIO), "{refused:?}");
        assert!(!refusal.why.contains("not ready"), "{refused:?}");
        assert_eq!(fs_.gone_roots(10), BTreeMap::new(), "the root answers");
    }
}

/// Catches a root that never comes back because it may not be listed (every probe that lists
/// it is answered `EACCES` by tierstore's file system, so the provider stays down for ever
/// while it serves): with the root `ro` unlisted, made not ready by a lookup answered
/// `ENOTCONN` (its file system gone) and its first probe answered so too, then serving again,
/// the probe asked [`PROBE_MS`] later makes it ready, and a lookup beneath it succeeds.
#[test]
fn a_root_that_cannot_be_listed_is_ready_once_its_file_system_answers_again() {
    let dir = scratch("fs-unlisted-back");
    let paths = Paths {
        unlisted: true,
        ..Paths::default()
    };
    let dead = Arc::clone(&paths.gone);
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let refused = looked_up(&mut fs_, "dead", &tree);
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    let gone_why = std::io::Error::from_raw_os_error(libc::ENOTCONN).to_string();
    assert_eq!(fs_.gone_roots(10), gone(&[("ro", gone_why.clone())]));
    let root = dir.path().join("ro");
    let probed = gone(&[("ro", format!("{}: {gone_why}", root.display()))]);
    assert_eq!(
        until(|| Some(fs_.gone_roots(10)).filter(|now| *now == probed)),
        probed
    );
    *dead.lock().expect("gone") = None;
    let back = until(|| Some(fs_.gone_roots(10 + PROBE_MS)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    assert_eq!(looked_up(&mut fs_, "back", &tree), FsPrepared::Ready);
}

/// Catches a refusal taken for a root that has gone: with the root `ro` made not ready by a
/// lookup answered `ENOTCONN` and its first probe answered so too, a probe answered `EACCES`
/// (its file system's own answer, as tierstore's root answers a listing) makes it ready.
#[test]
fn a_probe_answered_a_refusal_makes_the_root_ready() {
    let dir = scratch("fs-probe-refused");
    let paths = Paths::default();
    let dead = Arc::clone(&paths.gone);
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let refused = looked_up(&mut fs_, "dead", &tree);
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    let gone_why = std::io::Error::from_raw_os_error(libc::ENOTCONN).to_string();
    let root = dir.path().join("ro");
    let probed = gone(&[("ro", format!("{}: {gone_why}", root.display()))]);
    assert_eq!(
        until(|| Some(fs_.gone_roots(10)).filter(|now| *now == probed)),
        probed
    );
    *dead.lock().expect("gone") = Some(libc::EACCES);
    let back = until(|| Some(fs_.gone_roots(10 + PROBE_MS)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    *dead.lock().expect("gone") = None;
    assert_eq!(looked_up(&mut fs_, "back", &tree), FsPrepared::Ready);
}

/// Catches a root kept not ready for ever by one probe that never answers (a request to a FUSE
/// file system that its provider lost while it handed the mount to a new process, whose thread
/// waits for ever though the file system serves every new request): with the root `ro` made not
/// ready by an `EIO` beneath it and its own path (the check numbered 0), the first probe (the
/// check numbered 1) never answers, and the root serves again; the root is said not ready, its
/// probe late, up to [`PROBE_MS`] after that probe was asked, with no other probe asked; the
/// probe asked then finds the root answering and makes it ready, and a lookup beneath it
/// succeeds, and the first probe, asked before it, is followed no more; when it answers at last,
/// the root stays ready.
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
    assert!(fs_.probes.is_empty(), "the lost probe is followed no more");
    assert_eq!(checks.load(Ordering::SeqCst), 3, "one more probe");
    assert_eq!(looked_up(&mut fs_, "back", &tree), FsPrepared::Ready);
    drop(go);
    let followed = || Some(fs_.gone_roots(10 + PROBE_MS)).filter(|_| fs_.probes.is_empty());
    assert_eq!(until(followed), BTreeMap::new());
}

/// Catches a root kept not ready for good by the probes its file system lost over the times it
/// went and came back (a FUSE server that reads one request and never answers it each time it
/// is handed over, then serves every request after it: each such probe holds its thread in the
/// kernel for ever). Each cycle makes the root `ro` not ready by an `EIO` beneath it and its own
/// path, has its probe answer `EIO`, has the next probe, asked [`PROBE_MS`] later, never answer,
/// and serves again. The probe asked [`PROBE_MS`] after the lost one finds the root answering
/// and makes it ready, a lookup beneath it succeeds, and the lost probe is followed no more, on
/// every cycle: more cycles than [`PROBES_HELD`] probes for each root, the threads the probes
/// had before, so neither the lost probes counted against the root's bound nor the threads they
/// hold keep a later probe from being asked or from running.
#[test]
fn a_root_is_ready_again_after_more_lost_probes_than_its_bound() {
    let dir = scratch("fs-probe-lost-cycles");
    let (paths, hang, began, go) = Paths::hanging_next();
    let dead = Arc::clone(&paths.gone);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let root = dir.path().join("ro");
    let probed = gone(&[("ro", format!("{}: {EIO}", root.display()))]);
    let late = format!("the probe of the root did not answer in time (bound {CHECK_MS} ms)");
    let cycles = PROBES_HELD * fs_.roots.named().count() + 1;
    let mut now = 10;
    for cycle in 0..cycles {
        *dead.lock().expect("gone") = Some(libc::EIO);
        let refused = looked_up(&mut fs_, &format!("dead-{cycle}"), &tree);
        assert!(
            matches!(refused, FsPrepared::Refused(_)),
            "{cycle}: {refused:?}"
        );
        let answered = until(|| Some(fs_.gone_roots(now)).filter(|said| *said == probed));
        assert_eq!(answered, probed, "{cycle}: its first probe answered");
        hang.store(1, Ordering::SeqCst);
        assert_eq!(fs_.gone_roots(now + PROBE_MS), probed, "{cycle}");
        began
            .recv()
            .expect("the probe that is never answered began");
        *dead.lock().expect("gone") = None;
        let lost = gone(&[("ro", late.clone())]);
        assert_eq!(fs_.gone_roots(now + PROBE_MS + CHECK_MS), lost, "{cycle}");
        let back = until(|| Some(fs_.gone_roots(now + 2 * PROBE_MS)).filter(BTreeMap::is_empty));
        assert_eq!(back, BTreeMap::new(), "{cycle}: ready again");
        assert!(
            fs_.probes.is_empty(),
            "{cycle}: the lost probe is not followed"
        );
        let back = looked_up(&mut fs_, &format!("back-{cycle}"), &tree);
        assert_eq!(back, FsPrepared::Ready, "{cycle}");
        now += 3 * PROBE_MS;
    }
    drop(go);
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
