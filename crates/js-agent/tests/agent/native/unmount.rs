//! The file systems a run leaves mounted below its run directory: unmounted when the run is
//! removed, after its processes are swept and before its outputs are copied, with a failure
//! logged and never stopping the removal.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use js_agent::lifecycle::{RunHandle, Runtime as _};
use js_agent::native::Unmounter;
use js_agent_wire::{OutputKind, OutputSpec};

use super::{Rig, native};

/// The directories the unmounter of a test was asked about, in order.
type Calls = Arc<Mutex<Vec<PathBuf>>>;

/// The handle of the first run of a rig (lease `7.0`).
fn handle() -> RunHandle {
    RunHandle("7.0".to_owned())
}

/// The directories `calls` holds.
fn asked(calls: &Calls) -> Vec<PathBuf> {
    calls.lock().unwrap_or_else(PoisonError::into_inner).clone()
}

/// An unmounter that notes the directory it is asked about, then does what unmounting does
/// to a directory a file system hid files under: it makes `out.txt` there, holding `bytes`.
fn revealing(calls: &Calls, bytes: &'static [u8]) -> Unmounter {
    let calls = calls.clone();
    Arc::new(move |dir: &Path| {
        calls
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(dir.to_owned());
        fs::write(dir.join("out.txt"), bytes).map_err(|why| why.to_string())
    })
}

/// A rig over `unmounter` whose run `r1` declares the output `out.txt` and has started, and
/// the name of the account it runs as.
fn started(name: &str, unmounter: Unmounter) -> (Rig, String) {
    let mut rig = Rig::new(name).unmounting(unmounter);
    let mut body = native("/bin/sh", &[]);
    body.outputs = vec![OutputSpec {
        path: "out.txt".to_owned(),
        kind: OutputKind::File,
    }];
    let spec = rig.spec("r1", body);
    rig.rt.create_and_start(&spec).unwrap();
    let account = rig.launcher.last().var("USER").unwrap().to_owned();
    (rig, account)
}

/// Where the outputs of the run `r1` of `rig` are copied to.
fn collected(rig: &Rig) -> PathBuf {
    rig.dir.path("scratch").join("r1").join("outputs")
}

/// Asserts that a removal unmounts below the run directory, and only there, once the run has
/// ended and not before, and before the outputs are copied: the unmounter is asked about
/// `<home>/exec` alone, nothing is asked while the run exists, and the file it reveals (what
/// a mount hid) is the copy the removal makes of the declared output. Catches an unmount after
/// the outputs are read (the copy would find nothing or the hidden file), one of the home or
/// of another place than the run directory, and one that never happens.
#[test]
fn a_mount_below_the_run_directory_is_unmounted_before_the_outputs_are_collected() {
    let calls = Calls::default();
    let (mut rig, account) = started("unmount-order", revealing(&calls, b"under the mount"));
    let exec = rig.home_of(&account).join("exec");
    rig.settle(&handle());
    assert_eq!(asked(&calls), Vec::<PathBuf>::new());
    assert!(
        !collected(&rig).exists(),
        "nothing is copied before the removal"
    );

    rig.rt.remove(&handle()).unwrap();

    assert_eq!(asked(&calls), [exec]);
    assert_eq!(
        fs::read(collected(&rig).join("out.txt")).unwrap(),
        b"under the mount"
    );
    assert!(!rig.home_of(&account).exists(), "the account was retired");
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

/// Asserts that an unmount that fails does not lose the run: the removal logs the failure,
/// naming the run and what the unmounter said, still copies the output the job wrote, still
/// retires the account and succeeds. Catches a removal that stops at the failed unmount (the
/// account would stay lent and the outputs uncopied), and one that drops the failure without
/// a word.
#[test]
fn a_failed_unmount_is_logged_and_the_removal_goes_on() {
    let calls = Calls::default();
    let log = calls.clone();
    let refusing: Unmounter = Arc::new(move |dir: &Path| {
        log.lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(dir.to_owned());
        Err("unmounting /mnt/x: Resource busy".to_owned())
    });
    let (mut rig, account) = started("unmount-refused", refusing);
    let exec = rig.home_of(&account).join("exec");
    fs::write(exec.join("out.txt"), b"the job's own").unwrap();
    rig.settle(&handle());
    let captured = Captured::default();
    let writer = captured.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::WARN)
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .finish();

    let removed = tracing::subscriber::with_default(subscriber, || rig.rt.remove(&handle()));

    assert_eq!(removed, Ok(()));
    assert_eq!(asked(&calls), [exec]);
    let logged = String::from_utf8(captured.0.lock().unwrap().clone()).unwrap();
    assert!(
        logged.contains(
            "native 7.0: not every mount below exec/ was unmounted: \
             unmounting /mnt/x: Resource busy"
        ),
        "{logged}"
    );
    assert_eq!(
        fs::read(collected(&rig).join("out.txt")).unwrap(),
        b"the job's own"
    );
    assert!(!rig.home_of(&account).exists(), "the account was retired");
    assert!(!rig.accounts.records().contains(&account));
}
