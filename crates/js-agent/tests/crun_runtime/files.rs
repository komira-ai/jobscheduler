//! Run files over a real `crun`, as root: the secrets a start carries, written by the
//! agent's [`FilesRoot`] in the layout the crun runtime's agent opens
//! ([`js_agent::lifecycle::DirLayout::Searchable`]), handed to the job by the runtime, and
//! bound read-only at `/run/js-files`.
//!
//! Every crun run is the same job ids on the host (the job user's first subordinate id plus
//! the container's user), so the modes of a run's files keep out other users, not another
//! run. What keeps one run's secret from another is that each container is bound its own
//! run's directory only, sees none of the files root, and has a pid namespace of its own, so
//! `/proc/<pid>/root` reaches no other container's mounts. The test reads the secrets from
//! inside two containers at once and looks for the first run's from the second.

use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;
use std::time::Duration;

use js_agent::lifecycle::{Body, Exit, Runtime as _, Status};
use js_agent_wire::RunFile;

use crate::runtime_suite::{Program, Subject as _, spec_of};
use crate::subject::crun_subject;

/// The secret of run A. Run B is never told it: its program holds no part of it.
const SECRET_A: &str = "secret-of-run-a-7c41e2";
/// The secret of run B.
const SECRET_B: &str = "secret-of-run-b-93d0f5";

fn mode(path: &Path) -> u32 {
    fs::symlink_metadata(path)
        .expect("stat")
        .permissions()
        .mode()
        & 0o7777
}

/// The lines `out` holds between the line `--name` and the next line starting `--`.
fn section<'a>(out: &'a str, name: &str) -> Vec<&'a str> {
    let head = format!("--{name}");
    out.lines()
        .skip_while(|line| *line != head)
        .skip(1)
        .take_while(|line| !line.starts_with("--"))
        .filter(|line| !line.is_empty())
        .collect()
}

/// Asserts that a second job cannot read the first job's secret file while both run. Run
/// A is given a file `grant` holding its secret and is up (it read the file and opened its
/// pipe); run B is given its own `grant` and looks for A's secret everywhere it could
/// reach it: its own `/run/js-files`, A's directory by its host path, the files root by
/// its host path, and the root of every process it can see through `/proc/<pid>/root`.
/// A read its own secret and B read its own (each through the same mount and probe, so
/// the probe can find a secret: `/proc/1/root` shows B its own), B's files directory lists
/// `grant` alone, both host paths are absent from B's view, and A's secret is in nothing B
/// printed. On the host each run's directory is `0500` and its file `0400` after the
/// hand-over. Catches the files root bound in place of the run's directory, a container
/// that shares a pid namespace with another, and a hand-over or mount that leaves a run
/// without its own secret.
#[test]
#[ignore = "real crun: run through cargo xtask crun-tests"]
fn secret_of_job_a_unreadable_by_job_b() {
    let mut s = crun_subject("files-a-b");
    s.prepared();
    let (mut runtime, root) = s.open_with_files("files-a-b");
    let grant = |secret: &str| {
        vec![RunFile {
            name: "grant".to_owned(),
            contents: secret.to_owned(),
        }]
    };

    let sync_a = s.sync_dir("fa");
    let mut spec_a = spec_of(&mut s, "fa", Program::Hold);
    spec_a.files = Some(root.write("fa", &grant(SECRET_A)).expect("write A's files"));
    spec_a.body = Body::Container {
        image: s.image(),
        args: vec![
            "/bin/sh".to_owned(),
            "-c".to_owned(),
            "cat /run/js-files/grant > /mnt/sync/fa/own; echo up > /mnt/sync/fa/ready; \
             exec sleep 100000"
                .to_owned(),
        ],
    };
    let a = runtime.create_and_start(&spec_a).expect("start A");
    // Blocks until A opens its pipe: A is up and has read its file.
    let up = fs::read_to_string(sync_a.join("ready")).expect("read A's pipe");
    assert_eq!(up.trim(), "up");
    assert_eq!(
        fs::read_to_string(sync_a.join("own")).expect("A's copy"),
        SECRET_A
    );

    let a_host = root.of("fa");
    let script = format!(
        "echo --own; cat /run/js-files/grant; echo; \
         echo --list; ls -A /run/js-files; \
         echo --host; cat {a}/grant 2>&1; ls -A {root} 2>&1; \
         echo --procs; for r in /proc/[0-9]*/root; do cat \"$r/run/js-files/grant\" 2>&1; echo; done; \
         echo --end",
        a = a_host.display(),
        root = root.path().display(),
    );
    let mut spec_b = spec_of(&mut s, "fb", Program::Exit(0));
    spec_b.files = Some(root.write("fb", &grant(SECRET_B)).expect("write B's files"));
    spec_b.body = Body::Container {
        image: s.image(),
        args: vec!["/bin/sh".to_owned(), "-c".to_owned(), script],
    };
    let b = runtime.create_and_start(&spec_b).expect("start B");
    runtime.wait_ended(&b);
    let ended = Status::Exited(Exit {
        code: 0,
        oom_killed: false,
    });
    assert_eq!(runtime.poll(&b), Ok(ended));
    let tail = runtime
        .log_tail(&b)
        .expect("B's log tail")
        .expect("B is held");
    let said = format!("stdout:\n{}\nstderr:\n{}", tail.stdout, tail.stderr);

    for run in ["fa", "fb"] {
        let dir = root.of(run);
        assert_eq!(
            (mode(&dir), mode(&dir.join("grant"))),
            (0o500, 0o400),
            "{run}"
        );
    }
    assert_eq!(section(&tail.stdout, "own"), [SECRET_B], "{said}");
    assert_eq!(section(&tail.stdout, "list"), ["grant"], "{said}");
    let host = section(&tail.stdout, "host");
    assert_eq!(host.len(), 2, "{said}");
    assert!(
        host.iter()
            .all(|line| line.ends_with("No such file or directory")),
        "{said}"
    );
    assert!(
        section(&tail.stdout, "procs").contains(&SECRET_B),
        "B's probe of /proc reaches its own files: {said}"
    );
    assert!(
        !tail.stdout.contains(SECRET_A) && !tail.stderr.contains(SECRET_A),
        "B read A's secret: {said}"
    );

    runtime.stop(&a, Duration::ZERO).expect("stop A");
    runtime.wait_ended(&a);
    for (id, run) in [(a, "fa"), (b, "fb")] {
        runtime.remove(&id).expect("remove");
        root.remove(run).expect("remove the run's files");
    }
}
