//! The agent's start on a Mac makes the scratch volume when the host has none, mounts it on the
//! scratch root's parent (the volume's mount point, with the scratch root a directory on the
//! volume) while that parent is on the state root's file system, as it is after every boot (no
//! file system table names the volume), and makes the directories that are missing:
//! `lifecycle::scratch_volume::mount_at_start`, over the fake Mac of the host setup's tests.

use std::cell::RefCell;
use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use js_agent::flags_file::FileFacts;
use js_agent::lifecycle::scratch_volume::{DISKUTIL, SCRATCH_VOLUME, mount_at_start};
use js_agent::{CommandRunner, FileReader};

use super::fake_mac::{CONTAINER, DEVICE, FakeMac, QUOTA, Volume};

/// The fake Mac as the agent's start sees it: its commands, each recorded, and the devices of
/// its paths.
struct Start {
    mac: Rc<FakeMac>,
    ran: RefCell<Vec<String>>,
}

impl CommandRunner for Start {
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        self.ran
            .borrow_mut()
            .push(format!("{program} {}", args.join(" ")));
        self.mac
            .run(program, args)
            .unwrap_or_else(|| Err(format!("{program}: not found")))
    }

    fn run_in(
        &self,
        program: &str,
        args: &[&str],
        _env: &[(&str, &str)],
    ) -> Result<String, String> {
        self.run(program, args)
    }
}

impl FileReader for Start {
    fn read(&self, path: &str) -> Result<String, String> {
        Err(format!("{path}: not read here"))
    }

    fn link(&self, path: &str) -> Result<String, String> {
        Err(format!("{path}: not read here"))
    }

    fn device(&self, path: &Path) -> Result<u64, String> {
        self.mac
            .look(path)
            .map(|facts| facts.device)
            .map_err(|why| why.to_string())
    }

    fn is_tmpfs(&self, _path: &Path) -> Result<bool, String> {
        Ok(false)
    }

    fn facts(&self, _path: &Path) -> io::Result<FileFacts> {
        Err(io::Error::other("not looked at here"))
    }

    fn entries(&self, _dir: &Path) -> Result<Vec<String>, io::Error> {
        Err(io::Error::from(io::ErrorKind::NotFound))
    }
}

/// A Mac whose state root and scratch volume mount point are directories of a test directory
/// named `name`, one file system until the scratch volume is mounted on the mount point; the
/// scratch root is the directory `runs` of the mount point, which the volume holds and the
/// unmounted mount point does not.
struct Rig {
    _tmp: js_testkit::dir::TestDir,
    state: PathBuf,
    mount: PathBuf,
    scratch: PathBuf,
    start: Start,
}

impl Rig {
    fn new(name: &str) -> Rig {
        let rig = Rig::bare(name);
        fs::create_dir(&rig.state).unwrap();
        fs::create_dir(&rig.mount).unwrap();
        rig
    }

    /// The same Mac with none of the directories made.
    fn bare(name: &str) -> Rig {
        let tmp = js_testkit::dir::TestDir::under(env!("CARGO_TARGET_TMPDIR"), name);
        let (state, mount) = (tmp.path().join("state"), tmp.path().join("scratch"));
        Rig {
            _tmp: tmp,
            state,
            scratch: mount.join("runs"),
            mount,
            start: Start {
                mac: FakeMac::new(),
                ran: RefCell::new(Vec::new()),
            },
        }
    }

    fn mount(&self) -> Result<(), String> {
        mount_at_start(&self.start, &self.start, &self.state, &self.scratch)
    }

    fn add_line(&self) -> String {
        format!(
            "{DISKUTIL} apfs addVolume {CONTAINER} APFS {SCRATCH_VOLUME} -quota {QUOTA} -nomount"
        )
    }

    fn mount_line(&self) -> String {
        format!(
            "{DISKUTIL} mount nobrowse -mountPoint {} {DEVICE}",
            self.mount.display()
        )
    }
}

/// Asserts that a start whose scratch root's parent shares the state root's file system mounts
/// the volume on that parent, `nobrowse`, not on the scratch root, so that the parent is then on a
/// device of its own and the store can lie beside the scratch root; and that a volume macOS
/// mounted in `/Volumes` by itself at the boot is unmounted first. Catches an agent that refuses
/// to start after every reboot of a Mac, and a volume mounted on the scratch root (the store
/// beside it would then be on the state root's volume).
#[test]
fn a_start_mounts_the_scratch_volume_on_the_scratch_roots_parent() {
    let rig = Rig::new("start-volume-unmounted");
    rig.start.mac.with_volume(Volume {
        mount: None,
        owners: true,
    });
    assert_eq!(rig.mount(), Ok(()));
    assert_eq!(rig.start.mac.changes(), [rig.mount_line()]);
    assert_ne!(rig.start.device(&rig.mount), rig.start.device(&rig.state));
    assert_ne!(rig.start.device(&rig.scratch), rig.start.device(&rig.state));

    let rig = Rig::new("start-volume-elsewhere");
    rig.start.mac.with_volume(Volume {
        mount: Some(PathBuf::from("/Volumes/js-agent-scratch")),
        owners: true,
    });
    assert_eq!(rig.mount(), Ok(()));
    assert_eq!(
        rig.start.mac.changes(),
        [format!("{DISKUTIL} unmount {DEVICE}"), rig.mount_line()]
    );
}

/// Asserts that a start whose scratch root's parent is on a file system of its own already (a Mac
/// whose volume was mounted on it by an earlier start or release), or whose state root or parent
/// cannot be looked at, runs no command and is left to the agent's check of its file systems.
#[test]
fn a_start_with_the_roots_apart_or_unlooked_runs_nothing() {
    let rig = Rig::new("start-volume-mounted");
    rig.start.mac.with_volume(Volume {
        mount: Some(rig.mount.clone()),
        owners: true,
    });
    assert_eq!(rig.mount(), Ok(()));
    assert!(rig.start.ran.borrow().is_empty());

    for unlooked in ["state", "mount"] {
        let rig = Rig::new(&format!("start-volume-unlooked-{unlooked}"));
        let path = if unlooked == "state" {
            rig.state.clone()
        } else {
            rig.mount.clone()
        };
        rig.start.mac.look_fails.borrow_mut().insert(path);
        assert_eq!(rig.mount(), Ok(()), "{unlooked}");
        assert!(rig.start.ran.borrow().is_empty(), "{unlooked}");
    }
}

/// Asserts that a start that must mount the volume and cannot ends with the reason, starting
/// `--scratch-root:`: `diskutil` cannot be read, or the mount fails.
#[test]
fn a_start_that_cannot_mount_the_volume_says_why() {
    let rig = Rig::new("start-volume-unread");
    let info = format!("{DISKUTIL} info -plist /System/Volumes/Data");
    rig.start.mac.answer(&info, Err("exit status: 1"));
    assert_eq!(
        rig.mount(),
        Err(format!("--scratch-root: {info}: exit status: 1"))
    );

    let rig = Rig::new("start-volume-unmountable");
    rig.start.mac.with_volume(Volume {
        mount: None,
        owners: true,
    });
    rig.start
        .mac
        .answer(&rig.mount_line(), Err("exit status: 1"));
    assert_eq!(
        rig.mount(),
        Err(format!(
            "--scratch-root: {}: exit status: 1",
            rig.mount_line()
        ))
    );
}

/// Asserts that a start whose Data volume's container holds no scratch volume (a first install or
/// a rebuilt Mac, where the update hook has not run) makes it with a quota of nine tenths of the
/// container's free space, reads it back, mounts it on the scratch root's parent, and makes the
/// scratch root on it. Catches an agent that refuses to start until the update hook has run.
#[test]
fn a_start_makes_the_scratch_volume_when_the_container_holds_none() {
    let rig = Rig::new("start-volume-made");
    assert_eq!(rig.mount(), Ok(()));
    assert_eq!(rig.start.mac.changes(), [rig.add_line(), rig.mount_line()]);
    assert!(rig.scratch.is_dir());
    assert_ne!(rig.start.device(&rig.mount), rig.start.device(&rig.state));
    assert_ne!(rig.start.device(&rig.scratch), rig.start.device(&rig.state));
}

/// Asserts that a start makes the state root, the scratch volume's mount point and the scratch
/// root when they are not there, with the modes 0700, 0711 and 0700 (whatever the umask), and
/// leaves a state root that is there with the mode it has. Catches a start that fails on a Mac
/// whose directories the update hook has not made, and one that changes a directory's mode.
#[test]
fn a_start_makes_the_missing_directories_with_their_modes() {
    let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;

    let rig = Rig::bare("start-dirs-missing");
    let state = rig.state.join("deep/state");
    let scratch = rig.mount.join("deeper/runs");
    rig.start.mac.with_volume(Volume {
        mount: None,
        owners: true,
    });
    assert_eq!(
        mount_at_start(&rig.start, &rig.start, &state, &scratch),
        Ok(())
    );
    assert_eq!(mode(&state), 0o700);
    assert_eq!(mode(scratch.parent().unwrap()), 0o711);
    assert_eq!(mode(&scratch), 0o700);

    let rig = Rig::new("start-dirs-present");
    fs::set_permissions(&rig.state, fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!(rig.mount(), Ok(()));
    assert_eq!(mode(&rig.state), 0o755);
    assert_eq!(mode(&rig.scratch), 0o700);
}

/// Asserts that a start whose make leaves no scratch volume listed ends with the exact text, and
/// that a make `diskutil` refuses ends with the command and its error. Catches a start that goes
/// on to mount a volume that is not there.
#[test]
fn a_start_whose_make_fails_says_why() {
    let rig = Rig::new("start-make-unlisted");
    rig.start.mac.answer(&rig.add_line(), Ok(""));
    assert_eq!(
        rig.mount(),
        Err(format!(
            "--scratch-root: {DISKUTIL} does not list {SCRATCH_VOLUME} in {CONTAINER} after it \
             made it"
        ))
    );
    assert!(!rig.scratch.exists());

    let rig = Rig::new("start-make-refused");
    rig.start.mac.answer(&rig.add_line(), Err("exit status: 1"));
    assert_eq!(
        rig.mount(),
        Err(format!(
            "--scratch-root: {}: exit status: 1",
            rig.add_line()
        ))
    );
}

/// Asserts that a start that cannot make a directory (the state root or the mount point
/// below a regular file, or the scratch root a regular file) ends naming it, starting `--scratch-root:`. Catches a
/// start that goes on with a directory that is not there.
#[test]
fn a_start_that_cannot_make_a_directory_names_it() {
    let said = |rig: &Rig, state: &Path, scratch: &Path, made: &Path| {
        let err = mount_at_start(&rig.start, &rig.start, state, scratch).unwrap_err();
        let head = format!("--scratch-root: {} cannot be made: ", made.display());
        assert!(err.starts_with(&head), "{err}");
    };

    let rig = Rig::new("start-dir-state");
    let file = rig.state.join("file");
    fs::write(&file, "").unwrap();
    let state = file.join("state");
    said(&rig, &state, &rig.scratch, &state);

    let rig = Rig::new("start-dir-mount");
    let file = rig.state.join("file");
    fs::write(&file, "").unwrap();
    let mount = file.join("scratch");
    said(&rig, &rig.state, &mount.join("runs"), &mount);

    let rig = Rig::new("start-dir-scratch");
    fs::write(&rig.scratch, "").unwrap();
    said(&rig, &rig.state, &rig.scratch, &rig.scratch);
}
