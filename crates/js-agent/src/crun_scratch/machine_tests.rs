//! The machine's ports of `js-agent crun-scratch`, on files in a test directory; its programs go
//! to a runner that only notes them, so nothing here mounts, formats or reloads anything.

use std::cell::RefCell;
use std::fs;
use std::os::unix::fs::{PermissionsExt as _, symlink};

use js_testkit::dir::TestDir;

use super::super::Volume;
use super::super::volume::{Entry, Host as _};
use super::{CommandRunner, System};

/// A runner that notes each program and answers `out`.
struct Noting {
    asked: RefCell<Vec<String>>,
}

impl CommandRunner for Noting {
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        self.run_in(program, args, &[])
    }

    fn run_in(
        &self,
        program: &str,
        args: &[&str],
        _env: &[(&str, &str)],
    ) -> Result<String, String> {
        self.asked
            .borrow_mut()
            .push(format!("{program} {}", args.join(" ")));
        Ok("out".to_owned())
    }
}

fn noting() -> Noting {
    Noting {
        asked: RefCell::new(Vec::new()),
    }
}

fn euid() -> u32 {
    rustix::process::geteuid().as_raw()
}

/// What is at a path: nothing, a file and its size, a link and what it names, or anything else;
/// a path below a file is the system's error.
#[test]
fn entries_are_read_without_following_links() {
    let dir = TestDir::under(std::env::temp_dir(), "crun-scratch-entries");
    let runner = noting();
    let host = System::new(&runner, euid());
    let file = dir.path().join("image");
    fs::write(&file, b"12345").unwrap();
    let link = dir.path().join("link");
    symlink(&file, &link).unwrap();
    assert_eq!(host.entry(&dir.path().join("none")).unwrap(), Entry::Absent);
    assert_eq!(host.entry(&file).unwrap(), Entry::File { len: 5 });
    assert_eq!(
        host.entry(&link).unwrap(),
        Entry::Link {
            target: file.clone()
        }
    );
    assert_eq!(host.entry(dir.path()).unwrap(), Entry::Other);
    let below = host.entry(&file.join("x")).unwrap_err();
    assert_eq!(below.kind(), std::io::ErrorKind::NotADirectory);
    assert_eq!(host.read(&file).unwrap(), b"12345");
    assert_eq!(
        host.canonical(&link).unwrap(),
        fs::canonicalize(&file).unwrap()
    );
}

/// A new image is a sparse file of the size, mode 0600, never one that is there; a rename
/// never replaces a file at its target; a directory is made 0711; a file is removed.
#[test]
fn files_are_made_renamed_and_removed_without_replacing_any() {
    let dir = TestDir::under(std::env::temp_dir(), "crun-scratch-files");
    let runner = noting();
    let host = System::new(&runner, euid());
    let new = dir.path().join("image.new");
    host.create(&new, 1 << 30).unwrap();
    let meta = fs::metadata(&new).unwrap();
    assert_eq!(meta.len(), 1 << 30);
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    assert_eq!(
        host.create(&new, 1).unwrap_err().kind(),
        std::io::ErrorKind::AlreadyExists
    );
    assert_eq!(fs::metadata(&new).unwrap().len(), 1 << 30);

    let image = dir.path().join("image");
    fs::write(&image, b"kept").unwrap();
    assert_eq!(
        host.rename(&new, &image).unwrap_err().kind(),
        std::io::ErrorKind::AlreadyExists
    );
    assert_eq!(fs::read(&image).unwrap(), b"kept");
    let moved = dir.path().join("moved");
    host.rename(&new, &moved).unwrap();
    assert!(!new.exists() && moved.exists());

    let sub = dir.path().join("sub");
    host.make_dir(&sub).unwrap();
    assert_eq!(
        fs::metadata(&sub).unwrap().permissions().mode() & 0o777,
        0o711
    );
    host.remove(&moved).unwrap();
    assert!(!moved.exists());
}

/// The programs go to the runner given, by their paths and words.
#[test]
fn programs_go_to_the_runner() {
    let runner = noting();
    let host = System::new(&runner, euid());
    assert_eq!(
        host.run("/usr/bin/mount", &["-t", "xfs"]),
        Ok("out".to_owned())
    );
    assert_eq!(*runner.asked.borrow(), ["/usr/bin/mount -t xfs"]);
}

/// The volume is read from the flags file as the agent reads it: no file is no setting, a file
/// that names an image gives it, and a file the agent refuses (an image without its size) is an
/// error naming the file.
#[test]
fn the_volume_is_read_from_the_flags_file_as_the_agent_reads_it() {
    let dir = TestDir::under(std::env::temp_dir(), "crun-scratch-flags");
    let runner = noting();
    let host = System::new(&runner, euid());
    let flags = dir.path().join("flags");
    assert_eq!(host.volume(&flags), Ok(None));
    let write = |text: &str| {
        fs::write(
            &flags,
            format!("--server=http://127.0.0.1:1\n--pool=farm\n{text}"),
        )
        .unwrap();
        fs::set_permissions(&flags, fs::Permissions::from_mode(0o600)).unwrap();
    };
    write("--scratch-image=/var/lib/js-agent-scratch.img\n--scratch-image-gib=100\n");
    assert_eq!(
        host.volume(&flags),
        Ok(Some(Volume::Image {
            path: "/var/lib/js-agent-scratch.img".into(),
            gib: 100
        }))
    );
    write("");
    assert_eq!(host.volume(&flags), Ok(None));
    write("--scratch-image=/var/lib/js-agent-scratch.img\n");
    let refused = host.volume(&flags).unwrap_err();
    assert!(
        refused.starts_with(&format!("{}: ", flags.display()))
            && refused.contains("--scratch-image-gib <GIB>"),
        "{refused}"
    );
    let below = dir.path().join("flags").join("x");
    assert!(
        host.volume(&below)
            .unwrap_err()
            .starts_with(&format!("{}: ", below.display()))
    );
}
