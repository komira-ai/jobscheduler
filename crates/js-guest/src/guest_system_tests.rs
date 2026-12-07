//! The command lines of [`CommandSystem`], and [`Processes`] against programs that
//! succeed, fail and do not exist.

use std::cell::RefCell;

use super::*;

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
