//! A root whose file system has gone ([`Fs::gone_roots`]): a lookup beneath it answered
//! `ENOTCONN`, `EIO` or `ESTALE`, as one beneath a FUSE mount whose server died is; the root is
//! probed until its path answers, then opened afresh. With the fakes of [`super::tests`],
//! whose shared `gone` answers every open and check as a file system that has gone does.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

use js_agent_wire::refusal;

use super::fs_tests::open;
use super::tests::{Paths, host_layer, scratch, until};
use super::{CHECK_MS, Fs, PROBE_MS};
use crate::lifecycle::{FsPrepared, JobFs, NativeRefusal};

/// The answer to the lookups of the run `run`, whose one layer is the host path `path`, once
/// the pool has answered.
fn looked_up(fs_: &mut Fs, run: &str, path: &Path) -> FsPrepared {
    let layer = JobFs {
        layers: vec![host_layer(path)],
        mounts: Vec::new(),
    };
    until(|| match fs_.resolve((run, "lease"), "", &layer, 0) {
        FsPrepared::Pending => None,
        other => Some(other),
    })
}

/// The roots gone, by name, each with what it answered.
fn gone(pairs: &[(&str, String)]) -> BTreeMap<String, String> {
    let pairs = pairs
        .iter()
        .map(|(name, why)| ((*name).to_owned(), why.clone()));
    pairs.collect()
}

/// Catches a dead mount that goes unnoticed, so every start is sent where its lookup fails, and
/// one that is never noticed to be back, so the descriptor held for its root (opened when the
/// agent started, and answered `ENOTCONN` for ever once its mount died) keeps every start from
/// it: a lookup answered `ENOTCONN` beneath the root `ro` refuses its start `input-unavailable`
/// and makes `ro` gone with that answer; the first call probes it at once, and the probe's own
/// answer (the root's path and the error) replaces it; no probe is asked before [`PROBE_MS`]
/// has passed, though the mount is back; the probe asked then finds the root answering and
/// ends its being gone, and a lookup beneath it succeeds.
#[test]
fn a_root_answered_enotconn_is_gone_until_a_probe_finds_it_answering() {
    let dir = scratch("fs-gone");
    let paths = Paths::default();
    let dead = Arc::clone(&paths.gone);
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let enotconn = "Transport endpoint is not connected (os error 107)";
    assert_eq!(
        looked_up(&mut fs_, "dead", &tree),
        FsPrepared::Refused(NativeRefusal {
            code: refusal::INPUT_UNAVAILABLE,
            why: format!(
                "the host path {} (root ro): tree: {enotconn}",
                tree.display()
            ),
        })
    );
    assert_eq!(fs_.gone_roots(0), gone(&[("ro", enotconn.to_owned())]));
    let root = dir.path().join("ro").canonicalize().expect("the root");
    let probed = gone(&[("ro", format!("{}: {enotconn}", root.display()))]);
    assert_eq!(
        until(|| Some(fs_.gone_roots(1)).filter(|now| *now == probed)),
        probed
    );
    *dead.lock().expect("gone") = None;
    assert_eq!(fs_.gone_roots(1 + PROBE_MS - 1), probed);
    let back = until(|| Some(fs_.gone_roots(1 + PROBE_MS)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    assert_eq!(looked_up(&mut fs_, "back", &tree), FsPrepared::Ready);
}

/// Catches a root taken for gone for an answer about one path beneath it, and one gone for an
/// error of the file system that is not one of a file system that has gone: a missing host
/// path (`ENOENT`) makes no root gone, nor does `EACCES`; `EIO` and `ESTALE` do, each with the
/// kernel's answer, and so does a `sub_path` answered so beneath a host path that was found.
#[test]
fn only_a_file_system_that_has_gone_makes_its_root_gone() {
    let dir = scratch("fs-gone-which");
    let paths = Paths::default();
    let dead = Arc::clone(&paths.gone);
    let (mut fs_, _) = open(&dir, paths);
    let missing = dir.path().join("data/missing");
    let refused = looked_up(&mut fs_, "missing", &missing);
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    assert_eq!(fs_.gone_roots(0), BTreeMap::new());
    for (errno, run) in [
        (libc::EACCES, "eacces"),
        (libc::EIO, "eio"),
        (libc::ESTALE, "estale"),
    ] {
        *dead.lock().expect("gone") = Some(errno);
        let refused = looked_up(&mut fs_, run, &dir.path().join("data/tree"));
        assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
        let why = std::io::Error::from_raw_os_error(errno).to_string();
        let expected = match errno {
            libc::EACCES => BTreeMap::new(),
            _ => gone(&[("data", why)]),
        };
        assert_eq!(fs_.gone_now().clone(), expected, "{run}");
    }
}

/// Catches a probe that blocks the step, or one that never gives up on a root whose path does
/// not answer: a probe held past [`CHECK_MS`] is unanswered, and the root stays gone, named so,
/// until the next probe; that probe, answered by a root that does not answer, keeps it gone
/// with the root's path and the kernel's answer.
#[test]
fn a_probe_that_does_not_answer_in_time_keeps_its_root_gone() {
    let dir = scratch("fs-gone-held");
    let (mut paths, began, go) = Paths::holding_checks();
    let dead = Arc::clone(&paths.gone);
    paths.answer = Some(libc::EIO);
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let refused = looked_up(&mut fs_, "dead", &tree);
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    *dead.lock().expect("gone") = None;
    let enotconn = "Transport endpoint is not connected (os error 107)";
    assert_eq!(fs_.gone_roots(10), gone(&[("ro", enotconn.to_owned())]));
    began.recv().expect("the probe began");
    assert_eq!(
        fs_.gone_roots(10 + CHECK_MS - 1),
        gone(&[("ro", enotconn.to_owned())])
    );
    let late = format!("the probe of the root did not answer in time (bound {CHECK_MS} ms)");
    assert_eq!(fs_.gone_roots(10 + CHECK_MS), gone(&[("ro", late.clone())]));
    go.send(()).expect("the late probe let go");
    let next = 10 + CHECK_MS + PROBE_MS;
    assert_eq!(fs_.gone_roots(next - 1), gone(&[("ro", late)]));
    fs_.gone_roots(next);
    began.recv().expect("the next probe began");
    go.send(()).expect("the next probe let go");
    let root = dir.path().join("ro").canonicalize().expect("the root");
    let eio = format!("{}: Input/output error (os error 5)", root.display());
    let expected = gone(&[("ro", eio)]);
    assert_eq!(
        until(|| Some(fs_.gone_roots(next)).filter(|now| *now == expected)),
        expected
    );
}
