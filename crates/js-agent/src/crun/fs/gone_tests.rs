//! A root opened afresh by each lookup, through its path as its flag gave it, and a root that is
//! not ready ([`Fs::gone_roots`]): one that cannot be opened, or beneath which a lookup was
//! answered `ENOTCONN`, `EIO` or `ESTALE`, as one beneath a FUSE mount whose server died is. A
//! lookup beneath a root that is not ready is refused at once, and the root is probed until its
//! path answers. With the fakes of [`super::tests`], whose shared `gone` answers every open
//! beneath a root and every check as a file system that has gone does.

use std::collections::BTreeMap;
use std::os::unix::fs::symlink;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use js_agent_wire::refusal;
use js_testkit::dir::TestDir;

use super::fs_tests::open;
use super::tests::{Mounts, Paths, host_layer, scratch, until};
use super::{CHECK_MS, Fs, FsSettings, PROBE_MS, PROBES_HELD};
use crate::lifecycle::{FsPrepared, JobFs, MountRoots, NativeRefusal};

const ENOTCONN: &str = "Transport endpoint is not connected (os error 107)";

/// The answer to the lookups of the run `run`, whose one layer is the host path `path`, once
/// the pool has answered.
pub(super) fn looked_up(fs_: &mut Fs, run: &str, path: &Path) -> FsPrepared {
    let layer = JobFs {
        layers: vec![host_layer(path)],
        mounts: Vec::new(),
    };
    until(|| match fs_.resolve((run, "lease"), "", &layer, 0) {
        FsPrepared::Pending => None,
        other => Some(other),
    })
}

/// The refusal `input-unavailable` with `why`.
fn unavailable(why: String) -> FsPrepared {
    FsPrepared::Refused(NativeRefusal {
        code: refusal::INPUT_UNAVAILABLE,
        why,
    })
}

/// The roots not ready, by name, each with what it answered.
pub(super) fn gone(pairs: &[(&str, String)]) -> BTreeMap<String, String> {
    let pairs = pairs
        .iter()
        .map(|(name, why)| ((*name).to_owned(), why.clone()));
    pairs.collect()
}

/// The file systems of a test whose one root, `tier` (read-only), is given as the link
/// `dir/tier`, which leads to `dir/<to>`.
fn aliased(dir: &TestDir, to: &str) -> Fs {
    let alias = dir.path().join("tier");
    symlink(dir.path().join(to), &alias).expect("the alias");
    let roots = MountRoots::with_read_only(&[], &[("tier".to_owned(), alias)]).expect("roots");
    let settings = FsSettings {
        dir: dir.path().join("mounts"),
        roots,
        calls: Arc::new(Mounts::under(dir.path())),
        paths: Arc::new(Paths::default()),
        image_allow: Vec::new(),
    };
    Fs::open(settings).expect("opened")
}

/// Points the link `dir/tier` at `dir/<to>`, as a provider that mounts its file system again
/// swaps its alias.
fn swap(dir: &TestDir, to: &str) {
    let next = dir.path().join("tier.next");
    symlink(dir.path().join(to), &next).expect("the new alias");
    std::fs::rename(&next, dir.path().join("tier")).expect("swapped");
}

/// Catches a root held from the agent's start, so a mount provider that mounts its file system
/// again (a switch, a crash, a restart) leaves every later start on the old mount until the
/// agent restarts: with the root `tier` given as a link to the mount `a`, a lookup finds `a`'s
/// tree; with the link swapped to the mount `b`, the next lookup finds `b`'s tree, and `a`'s is
/// missing; with the link leading nowhere (a provider between its mounts), the lookup is
/// refused naming the root, the root is not ready, and a probe of it finds it ready once the
/// link leads to a mount again; a root whose path cannot be opened for another reason (a link
/// that loops) refuses the start and is not taken for a gone mount.
#[test]
fn each_lookup_opens_its_root_through_the_path_given() {
    let dir = scratch("fs-alias");
    for tree in ["a/one", "b/two"] {
        std::fs::create_dir_all(dir.path().join(tree)).expect("a tree");
    }
    let mut fs_ = aliased(&dir, "a");
    let (one, two) = (dir.path().join("tier/one"), dir.path().join("tier/two"));
    assert_eq!(looked_up(&mut fs_, "on-a", &one), FsPrepared::Ready);
    swap(&dir, "b");
    assert_eq!(looked_up(&mut fs_, "on-b", &two), FsPrepared::Ready);
    let missing = looked_up(&mut fs_, "gone-from-b", &one);
    assert!(
        matches!(&missing, FsPrepared::Refused(why) if why.why.contains("No such file")),
        "{missing:?}"
    );
    assert_eq!(fs_.gone_roots(0), BTreeMap::new());
    swap(&dir, "between");
    let root = dir.path().join("tier");
    let nowhere = format!("{}: No such file or directory (os error 2)", root.display());
    assert_eq!(
        looked_up(&mut fs_, "between", &two),
        unavailable(format!(
            "the host path {} (root tier): {nowhere}",
            two.display()
        ))
    );
    assert_eq!(fs_.gone_now().clone(), gone(&[("tier", nowhere)]));
    swap(&dir, "b");
    assert_eq!(fs_.gone_roots(0).len(), 1, "the probe is asked");
    let back = until(|| Some(fs_.gone_roots(0)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    swap(&dir, "tier");
    let looped = looked_up(&mut fs_, "looped", &two);
    assert!(
        matches!(&looped, FsPrepared::Refused(why) if why.why.contains("os error 40")),
        "{looped:?}"
    );
    assert_eq!(
        fs_.gone_now().clone(),
        BTreeMap::new(),
        "a loop is not a gone mount"
    );
    swap(&dir, "b");
    let back = until(|| Some(fs_.gone_roots(0)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    assert_eq!(looked_up(&mut fs_, "back-on-b", &two), FsPrepared::Ready);
}

/// Catches a dead mount that goes unnoticed, so every start is sent where its lookup fails, and
/// a root that is not ready whose starts still wait on it: a lookup answered `ENOTCONN` beneath
/// the root `ro` refuses its start `input-unavailable` and makes `ro` not ready with that
/// answer; a later lookup beneath it is refused at once, naming the root not ready, with no
/// open beneath it; the first call probes it at once, and the probe's own answer (the root's
/// path and the error) replaces the root's; no probe is asked before [`PROBE_MS`] has passed,
/// though the mount is back; the probe asked then finds the root answering and makes it ready,
/// and a lookup beneath it succeeds.
#[test]
fn a_root_answered_enotconn_is_not_ready_until_a_probe_finds_it_answering() {
    let dir = scratch("fs-gone");
    let paths = Paths::default();
    let (dead, opens) = (Arc::clone(&paths.gone), Arc::clone(&paths.opens));
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let named = format!("the host path {} (root ro)", tree.display());
    assert_eq!(
        looked_up(&mut fs_, "dead", &tree),
        unavailable(format!("{named}: tree: {ENOTCONN}"))
    );
    let before = opens.load(Ordering::SeqCst);
    assert_eq!(
        looked_up(&mut fs_, "refused", &tree),
        unavailable(format!("{named}: the root is not ready: {ENOTCONN}"))
    );
    assert_eq!(opens.load(Ordering::SeqCst), before, "nothing opened");
    assert_eq!(fs_.gone_roots(0), gone(&[("ro", ENOTCONN.to_owned())]));
    let root = dir.path().join("ro");
    let probed = gone(&[("ro", format!("{}: {ENOTCONN}", root.display()))]);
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

/// Catches a root taken for not ready for an answer about one path beneath it, and one taken
/// so for an error that is not one of a file system that has gone: a missing host path
/// (`ENOENT`) makes no root not ready, nor does `EACCES`; `EIO` and `ESTALE` do, each with the
/// kernel's answer.
#[test]
fn only_a_file_system_that_has_gone_makes_its_root_not_ready() {
    let dir = scratch("fs-gone-missing");
    let (mut fs_, _) = open(&dir, Paths::default());
    let refused = looked_up(&mut fs_, "missing", &dir.path().join("data/missing"));
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    assert_eq!(fs_.gone_roots(0), BTreeMap::new());
    for (errno, run) in [
        (libc::EACCES, "eacces"),
        (libc::EIO, "eio"),
        (libc::ESTALE, "estale"),
    ] {
        let dir = scratch(&format!("fs-gone-{run}"));
        let paths = Paths::default();
        *paths.gone.lock().expect("gone") = Some(errno);
        let (mut fs_, _) = open(&dir, paths);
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

/// Catches a probe that blocks the step, a hung file system that takes a thread at every
/// [`PROBE_MS`] (a thread for each probe, in time), a root whose probes' answers are lost, a
/// lost probe kept counted, and a later probe's answer taken for the root's once it is ready:
/// with every check held, each until the test lets it go by its number, the first probe held
/// past [`CHECK_MS`] keeps the root not ready, named so; a probe is asked [`PROBE_MS`] after
/// the last while fewer than [`PROBES_HELD`] are held, and none more however long they are
/// held; once the second answers (here the root's path and `EIO`), its answer is the root's,
/// the first, asked before it, is followed no more (its file system answered a later request),
/// and the next is asked at once, the last having been asked long before; once the oldest of
/// the three then held finds the root answering it makes it ready, and the two asked after it
/// are still followed; when they answer, one that the root answers and one `EIO`, the root
/// stays ready and nothing is followed any more.
#[test]
fn the_probes_held_of_a_root_are_bounded_and_one_that_answers_drops_those_asked_before_it() {
    let dir = scratch("fs-gone-held");
    let (paths, began, holds) = Paths::holding_each_check();
    let dead = Arc::clone(&paths.gone);
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    let refused = looked_up(&mut fs_, "dead", &tree);
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    *dead.lock().expect("gone") = Some(libc::EIO);
    let let_go = |number: usize| drop(holds.lock().expect("holds").remove(&number));
    assert_eq!(fs_.gone_roots(10), gone(&[("ro", ENOTCONN.to_owned())]));
    let mut asked = vec![began.recv().expect("the first probe began")];
    assert_eq!(
        fs_.gone_roots(10 + CHECK_MS - 1),
        gone(&[("ro", ENOTCONN.to_owned())])
    );
    let late = format!("the probe of the root did not answer in time (bound {CHECK_MS} ms)");
    assert_eq!(fs_.gone_roots(10 + CHECK_MS), gone(&[("ro", late.clone())]));
    let mut now = 10;
    for _ in 0..PROBES_HELD + 3 {
        now += PROBE_MS;
        assert_eq!(fs_.gone_roots(now), gone(&[("ro", late.clone())]));
        if asked.len() < PROBES_HELD {
            asked.push(began.recv().expect("a later probe began"));
        }
    }
    assert_eq!(fs_held(&fs_), PROBES_HELD, "no more are asked");
    let_go(asked[1]);
    let root = dir.path().join("ro");
    let eio = format!("{}: Input/output error (os error 5)", root.display());
    let eio = gone(&[("ro", eio)]);
    assert_eq!(
        until(|| Some(fs_.gone_roots(now)).filter(|said| *said == eio)),
        eio
    );
    asked.push(began.recv().expect("the probe asked then began"));
    assert_eq!(fs_held(&fs_), 2, "the first is dropped, and one more asked");
    now += PROBE_MS;
    assert_eq!(fs_.gone_roots(now), gone(&[("ro", late)]));
    asked.push(began.recv().expect("one more probe began"));
    assert_eq!(fs_held(&fs_), PROBES_HELD);
    *dead.lock().expect("gone") = None;
    let_go(asked[2]);
    let back = until(|| Some(fs_.gone_roots(now)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
    assert_eq!(fs_held(&fs_), 2, "the probes asked after it are followed");
    let_go(asked[3]);
    let answered = || Some(fs_.gone_roots(now)).filter(|_| fs_held(&fs_) == 1);
    assert_eq!(until(answered), BTreeMap::new(), "ready still");
    *dead.lock().expect("gone") = Some(libc::EIO);
    let_go(asked[4]);
    let answered = || Some(fs_.gone_roots(now)).filter(|_| fs_.probes.is_empty());
    assert_eq!(
        until(answered),
        BTreeMap::new(),
        "ready still, nothing followed"
    );
    let_go(asked[0]);
}

/// The probes of the root `ro` that `fs_` holds.
fn fs_held(fs_: &Fs) -> usize {
    fs_.probes.get("ro").map_or(0, |probes| probes.held.len())
}

/// Catches a root kept not ready by a probe lost without an answer (a thread that panicked):
/// with the root `ro` not ready, its first probe panics, so the root is said not ready for
/// that; the probe asked [`PROBE_MS`] later finds it answering and makes it ready.
#[test]
fn a_probe_lost_without_an_answer_does_not_keep_the_root() {
    let dir = scratch("fs-gone-lost");
    let paths = Paths {
        panic_check: Some(0),
        ..Paths::default()
    };
    let dead = Arc::clone(&paths.gone);
    *dead.lock().expect("gone") = Some(libc::ENOTCONN);
    let (mut fs_, _) = open(&dir, paths);
    let refused = looked_up(&mut fs_, "dead", &dir.path().join("ro/tree"));
    assert!(matches!(refused, FsPrepared::Refused(_)), "{refused:?}");
    *dead.lock().expect("gone") = None;
    assert_eq!(fs_.gone_roots(10), gone(&[("ro", ENOTCONN.to_owned())]));
    let lost = "the probe of the root ended without an answer".to_owned();
    let lost = gone(&[("ro", lost)]);
    assert_eq!(
        until(|| Some(fs_.gone_roots(10)).filter(|said| *said == lost)),
        lost
    );
    let back = until(|| Some(fs_.gone_roots(10 + PROBE_MS)).filter(BTreeMap::is_empty));
    assert_eq!(back, BTreeMap::new());
}

/// Catches one lost tree taken for a lost mount: a provider that lost a tree answers `EIO` for
/// it alone, so a lookup answered `EIO` beneath a root whose own path still answers refuses its
/// start and leaves the root ready, for the starts of every other tree.
#[test]
fn an_eio_beneath_a_root_that_answers_is_the_tree_s_alone() {
    let dir = scratch("fs-gone-one-tree");
    let paths = Paths {
        lookups: Some(libc::EIO),
        ..Paths::default()
    };
    let (mut fs_, _) = open(&dir, paths);
    let tree = dir.path().join("ro/tree");
    assert_eq!(
        looked_up(&mut fs_, "lost", &tree),
        unavailable(format!(
            "the host path {} (root ro): tree: Input/output error (os error 5)",
            tree.display()
        ))
    );
    assert_eq!(fs_.gone_roots(0), BTreeMap::new());
}
