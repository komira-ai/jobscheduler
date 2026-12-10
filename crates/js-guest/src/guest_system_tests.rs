//! The command lines of [`CommandSystem`], and [`Processes`] against programs that
//! succeed, fail and do not exist.

use std::cell::RefCell;

use super::*;
use crate::test_dir::TestDir;

/// Tools that record each command line as one string and succeed.
#[derive(Default)]
struct Recording(RefCell<Vec<String>>);

impl Tools for Recording {
    fn run(&self, program: &str, args: &[&OsStr]) -> Result<(), String> {
        let mut line = program.to_owned();
        for a in args {
            line.push(' ');
            line.push_str(&a.to_string_lossy());
        }
        self.0.borrow_mut().push(line);
        Ok(())
    }
}

fn lines(system: &CommandSystem<Recording>) -> Vec<String> {
    system.0.0.borrow().clone()
}

/// Proves the inputs disk is mounted as ext4 read-only (`-o ro`) and a writable disk
/// without it. Catches an inputs disk mounted read-write, where the command could change
/// what the host gave it, and a writable disk mounted read-only.
#[test]
fn mount_is_read_only_only_when_asked() {
    let system = CommandSystem(Recording::default());
    system
        .mount(Path::new("/dev/i"), Path::new("/inputs"), true)
        .expect("ro");
    system
        .mount(Path::new("/dev/o"), Path::new("/outputs"), false)
        .expect("rw");
    assert_eq!(
        lines(&system),
        [
            "mount -t ext4 -o ro /dev/i /inputs",
            "mount -t ext4 /dev/o /outputs"
        ]
    );
}

/// Proves a run's read-only mount is `mount -t ext4 -o ro,nosuid,nodev` and gains `noexec`
/// only when asked, and that a bind is `mount --bind <source> <target>` with no read-only
/// option. Catches a tree mounted with setuid files or device nodes honoured, a `noexec`
/// that is always or never given, and a put mount that cannot be written.
#[test]
fn a_runs_mounts_are_read_only_trees_and_a_plain_bind() {
    let system = CommandSystem(Recording::default());
    for no_exec in [false, true] {
        system
            .mount_read_only(Path::new("/dev/i0"), Path::new("/work"), no_exec)
            .expect("mounted");
    }
    system
        .bind(Path::new("/outputs/m/1"), Path::new("/work/out"))
        .expect("bound");
    assert_eq!(
        lines(&system),
        [
            "mount -t ext4 -o ro,nosuid,nodev /dev/i0 /work",
            "mount -t ext4 -o ro,nosuid,nodev,noexec /dev/i0 /work",
            "mount --bind /outputs/m/1 /work/out",
        ]
    );
}

/// Proves directories are made with the file system and not a program: the directory and
/// its absent parents are made, one that is there is not an error, and a path below a file is
/// reported with its path. Catches a mount point that is not made (the mount then fails)
/// and a failure that is lost.
#[test]
fn directories_are_made_with_their_parents_and_a_failure_names_the_path() {
    let dir = TestDir::under(std::env::temp_dir(), "kg-guest-system-dirs");
    let system = CommandSystem(Recording::default());
    let deep = dir.join("a/b/c");
    system.make_dirs(&deep).expect("made");
    system.make_dirs(&deep).expect("made again");
    assert!(deep.is_dir());
    assert!(lines(&system).is_empty());

    let file = dir.join("file");
    std::fs::write(&file, b"x").expect("file");
    let err = system
        .make_dirs(&file.join("below"))
        .expect_err("not a directory");
    assert!(
        err.starts_with(&format!("making {}: ", file.join("below").display())),
        "{err}"
    );
}

/// Proves the outputs disk is formatted with `mkfs.ext4 -F -q`, and that unmount, sync
/// and reboot are `umount <target>`, `sync` and `systemctl reboot`. Catches a format that
/// asks a question on a disk that holds a file system signature (no `-F`), a reboot that
/// is not systemd's (which unmounts and stops the services), and a wrong mount point.
#[test]
fn the_other_actions_are_their_commands() {
    let system = CommandSystem(Recording::default());
    system.mkfs_ext4(Path::new("/dev/o")).expect("mkfs");
    system.umount(Path::new("/outputs")).expect("umount");
    system.sync().expect("sync");
    system.reboot().expect("reboot");
    assert_eq!(
        lines(&system),
        [
            "mkfs.ext4 -F -q /dev/o",
            "umount /outputs",
            "sync",
            "systemctl reboot"
        ]
    );
}

/// Proves a program that succeeds is `Ok`, one that exits non-zero names itself and its
/// status, and one that cannot start names itself. Catches a failed mount or format
/// reported as success, after which the agent would dial with no outputs disk.
#[test]
fn processes_report_how_a_program_ended() {
    assert_eq!(Processes.run("true", &[]), Ok(()));
    let failed = Processes.run("false", &[]).expect_err("exits 1");
    assert!(failed.starts_with("false exited with "), "{failed}");
    let missing = Processes
        .run("kbf-guest-no-such-program", &[])
        .expect_err("not found");
    assert!(
        missing.starts_with("starting kbf-guest-no-such-program: "),
        "{missing}"
    );
}
