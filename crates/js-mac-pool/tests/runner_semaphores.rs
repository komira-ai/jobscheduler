//! POSIX named semaphores under the generated profile and the real `sandbox-exec` on a macOS
//! runner, as the runner's own user (no root).
//!
//! A named semaphore outlives every process of its user until it is unlinked or the Mac
//! restarts, and macOS lists no semaphore names, so no reset between two runs of a reused uid
//! can find one: the next run could open it by its name. The profile's floor therefore lets a
//! run create one only under the prefix `/mp-`, the names CPython's `multiprocessing` gives its
//! locks, and leaves opening, waiting, posting and unlinking allowed.
//!
//! Each refusal has a control: the same name is created without the sandbox, so the refusal is
//! the profile's and not the name's. Every semaphore a test makes is unlinked before its
//! assertions, so a failing test leaves nothing on the Mac. The file runs in `beta.yml`'s
//! workspace `cargo test` step on hosted macOS (js-mac-pool is not excluded there).

#![cfg(target_os = "macos")]

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use js_mac_pool::seatbelt::{AbsPath, Caps, Net, Policy, Profile, ReadModel, SlotLayout};

/// A scratch tree under the build's own target directory: `run/`, the run directory, granted
/// to the run. Removed when dropped.
struct Scene {
    base: PathBuf,
    run: PathBuf,
    uid_entry: PathBuf,
}

impl Scene {
    fn new(tag: &str) -> Self {
        let root = Path::new(env!("CARGO_TARGET_TMPDIR"));
        let base = root.join(format!("mac-pool-sem-{tag}-{}", std::process::id()));
        let run = base.join("run");
        std::fs::create_dir_all(&run).expect("run directory");
        let temp = Command::new("/usr/bin/getconf")
            .arg("DARWIN_USER_TEMP_DIR")
            .output()
            .expect("getconf");
        assert!(temp.status.success(), "getconf DARWIN_USER_TEMP_DIR");
        let temp = PathBuf::from(String::from_utf8(temp.stdout).expect("utf8").trim());
        let temp = temp.canonicalize().expect("the user temp directory exists");
        let uid_entry = temp.parent().expect("the user entry").to_owned();
        Self {
            base: base.canonicalize().expect("base"),
            run: run.canonicalize().expect("run"),
            uid_entry,
        }
    }

    /// Runs `program args` under the profile of a job at `Net::Off` with the open read model.
    fn sandboxed(&self, program: &str, args: &[OsString]) -> Output {
        let layout = SlotLayout {
            trees: None,
            run: AbsPath::new(&self.run).expect("run path"),
            uid_entry: Some(AbsPath::new(&self.uid_entry).expect("entry path")),
            inputs: vec![],
            read_denies: vec![],
            mounts: vec![],
        };
        let caps = Caps {
            net: Net::Off,
            read_model: ReadModel::Open,
        };
        let policy = Policy::base(layout, caps).expect("policy");
        let profile = Profile::for_policy(&policy).expect("profile");
        let argv = profile.argv(AbsPath::parse(program).expect("program"), args);
        Command::new(&argv[0])
            .args(&argv[1..])
            .output()
            .expect("sandbox-exec starts")
    }

    /// The semaphore probe, built without the sandbox in the run directory.
    fn probe(&self) -> String {
        let source = self.run.join("sem.c");
        let exe = self.run.join("sem");
        std::fs::write(&source, SEM_C).expect("source");
        let built = control(
            "/usr/bin/clang",
            &[source.into_os_string(), "-o".into(), exe.clone().into()],
        );
        assert!(built.status.success(), "clang: {}", describe(&built));
        exe.to_str().expect("utf8").to_owned()
    }
}

impl Drop for Scene {
    fn drop(&mut self) {
        // Best effort: the runner is discarded anyway.
        let _ = std::fs::remove_dir_all(&self.base);
    }
}

/// `sem <verb> <name>`: `make` creates a named semaphore (`O_CREAT | O_EXCL`, as CPython's
/// `SemLock` does) and keeps it; `open` opens one that exists by its name, waits on it and
/// posts to it (as a `multiprocessing` child started by `spawn` does with its parent's lock);
/// `unlink` removes one. Prints `ok`, or the `errno` of the call that failed.
const SEM_C: &str = r#"#include <errno.h>
#include <fcntl.h>
#include <semaphore.h>
#include <stdio.h>
#include <string.h>
static int failed(void) { printf("errno %d\n", errno); return 1; }
int main(int argc, char **argv) {
    if (argc != 3) return 2;
    const char *verb = argv[1], *name = argv[2];
    if (strcmp(verb, "make") == 0) {
        sem_t *sem = sem_open(name, O_CREAT | O_EXCL, 0600, 1);
        if (sem == SEM_FAILED) return failed();
        sem_close(sem);
    } else if (strcmp(verb, "open") == 0) {
        sem_t *sem = sem_open(name, 0);
        if (sem == SEM_FAILED) return failed();
        if (sem_wait(sem) != 0) return failed();
        if (sem_post(sem) != 0) return failed();
        sem_close(sem);
    } else if (strcmp(verb, "unlink") == 0) {
        if (sem_unlink(name) != 0) return failed();
    } else {
        return 2;
    }
    puts("ok");
    return 0;
}
"#;

fn args(list: &[&str]) -> Vec<OsString> {
    list.iter().map(OsString::from).collect()
}

fn control(program: &str, args: &[OsString]) -> Output {
    Command::new(program)
        .args(args)
        .output()
        .expect("control starts")
}

fn describe(out: &Output) -> String {
    format!(
        "{:?} stdout={} stderr={}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    )
}

/// What the probe printed.
fn said(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

/// Catches: a run that can create a named semaphore under a name of its own, which the next
/// run of the same reused uid could open by that name (the isolation test's `/jsi…` seed is
/// one). The names are the boundary cases of the grant: the isolation test's spelling, the
/// prefix without its slash, the prefix without its dash, and the prefix in capitals. Each is
/// refused under the profile with `EPERM` (errno 1), leaves nothing (a later open finds no such
/// name, errno 2), and is created without the sandbox, so the refusal is the profile's.
#[test]
fn a_run_cannot_create_a_posix_semaphore_outside_the_allowed_prefix() {
    let scene = Scene::new("outside");
    let probe = scene.probe();
    let pid = std::process::id();
    for name in [
        format!("/jsi{pid}"),
        format!("mp-{pid}"),
        format!("/mp{pid}"),
        format!("/MP-{pid}"),
    ] {
        let name = name.as_str();
        let run = scene.sandboxed(&probe, &args(&["make", name]));
        if said(&run) == "ok" {
            // Made after all: unlinked before the assertion fails, so the Mac keeps nothing.
            control(&probe, &args(&["unlink", name]));
        }
        let left = control(&probe, &args(&["open", name]));
        let made = control(&probe, &args(&["make", name]));
        let unlinked = control(&probe, &args(&["unlink", name]));
        assert_eq!(
            said(&run),
            "errno 1",
            "sandboxed make {name}: {}",
            describe(&run)
        );
        assert_eq!(
            said(&left),
            "errno 2",
            "nothing was left {name}: {}",
            describe(&left)
        );
        assert_eq!(
            said(&made),
            "ok",
            "control make {name}: {}",
            describe(&made)
        );
        assert_eq!(
            said(&unlinked),
            "ok",
            "control unlink {name}: {}",
            describe(&unlinked)
        );
    }
}

/// Catches: a grant that does not match the names CPython's `multiprocessing` makes (`/mp-`
/// and eight random characters), which would break every Python lock, queue and process pool
/// in a native job. A run creates one, a second run opens it by its name, waits and posts (a
/// `spawn` child with its parent's lock), and a run unlinks it (the resource tracker); after
/// that no such name is left.
#[test]
fn a_run_can_create_and_open_a_python_style_mp_semaphore() {
    let scene = Scene::new("mp");
    let probe = scene.probe();
    let name = format!("/mp-js{}", std::process::id());
    let name = name.as_str();
    let made = scene.sandboxed(&probe, &args(&["make", name]));
    let opened = scene.sandboxed(&probe, &args(&["open", name]));
    let unlinked = scene.sandboxed(&probe, &args(&["unlink", name]));
    if said(&unlinked) != "ok" {
        control(&probe, &args(&["unlink", name]));
    }
    let left = control(&probe, &args(&["open", name]));
    assert_eq!(said(&made), "ok", "sandboxed make: {}", describe(&made));
    assert_eq!(said(&opened), "ok", "sandboxed open: {}", describe(&opened));
    assert_eq!(
        said(&unlinked),
        "ok",
        "sandboxed unlink: {}",
        describe(&unlinked)
    );
    assert_eq!(
        said(&left),
        "errno 2",
        "nothing was left: {}",
        describe(&left)
    );
}

/// Catches: a floor that denies more than the create, which would keep a run from using a
/// semaphore that exists under any name (one the system or the job's parent made). The
/// control makes one outside the prefix; a run opens it, waits and posts, and unlinks it.
#[test]
fn a_run_can_open_and_unlink_a_semaphore_outside_the_prefix_that_exists() {
    let scene = Scene::new("exists");
    let probe = scene.probe();
    let name = format!("/jsx{}", std::process::id());
    let name = name.as_str();
    let made = control(&probe, &args(&["make", name]));
    assert_eq!(said(&made), "ok", "control make: {}", describe(&made));
    let opened = scene.sandboxed(&probe, &args(&["open", name]));
    let unlinked = scene.sandboxed(&probe, &args(&["unlink", name]));
    if said(&unlinked) != "ok" {
        control(&probe, &args(&["unlink", name]));
    }
    assert_eq!(said(&opened), "ok", "sandboxed open: {}", describe(&opened));
    assert_eq!(
        said(&unlinked),
        "ok",
        "sandboxed unlink: {}",
        describe(&unlinked)
    );
}

/// A `multiprocessing` program in the `spawn` start method (the default on macOS): a lock and
/// an event made by the parent, a child process that takes the lock and sets the event. Prints
/// `ok` when the child exited 0 and set the event.
const MP_PY: &str = r#"import multiprocessing as mp


def child(lock, done):
    with lock:
        done.set()


if __name__ == "__main__":
    ctx = mp.get_context("spawn")
    lock = ctx.Lock()
    done = ctx.Event()
    proc = ctx.Process(target=child, args=(lock, done))
    proc.start()
    proc.join()
    print("ok" if proc.exitcode == 0 and done.is_set() else f"exit {proc.exitcode}")
"#;

/// Catches: a profile under which Python's own `multiprocessing` cannot make or share a lock,
/// whatever the C probe above says about names. The control runs the same program without
/// the sandbox, so a failure under it is the profile's.
#[test]
fn python_multiprocessing_locks_work_under_the_profile() {
    let scene = Scene::new("python");
    let script = scene.run.join("mp_lock.py");
    std::fs::write(&script, MP_PY).expect("script");
    let script = args(&[script.to_str().expect("utf8")]);
    let free = control("/usr/bin/python3", &script);
    assert_eq!(said(&free), "ok", "control: {}", describe(&free));
    let held = scene.sandboxed("/usr/bin/python3", &script);
    assert_eq!(said(&held), "ok", "sandboxed: {}", describe(&held));
}
