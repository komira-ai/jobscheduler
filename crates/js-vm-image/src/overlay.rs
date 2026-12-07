//! `js-vm-overlay-init`: the guest's first program (docs/design/vm-leases-linux.md, section
//! 2.6). Every VM of a host boots the image's root file system read-only; the run's own writable
//! disk is put over it as an overlay, and systemd starts on that overlay, so a run writes only
//! to its own disk.
//!
//! A unit of systemd cannot change the root systemd itself runs from, so this runs before it:
//! the driver boots the kernel with `init=/usr/sbin/js-vm-overlay-init` and, after `--` on the
//! kernel's command line, the arguments the kernel hands to init:
//!
//! ```text
//! js-vm-overlay-init [--overlay <device>]
//! ```
//!
//! With `--overlay /dev/vdb` it mounts that device (an ext4 file system, which the driver makes)
//! at `/overlay`, makes `/overlay/root` and `/overlay/work`, mounts the overlay of the
//! read-only root under the device's `root` at `/mnt`, moves the root there with `pivot_root`
//! (the read-only root stays at `/rom`) and starts `/sbin/init`, systemd, in its place, as
//! process 1. With no argument it starts `/sbin/init` on the root as it is. It never returns: if
//! a step fails it says which on the console and exits, and the kernel stops the VM.
//!
//! The mounts are util-linux's `mount` and `pivot_root` of the image. `--root <dir>` puts every
//! path under `<dir>` instead of `/`; the tests use it, with stand-ins for those programs.

use std::os::unix::process::CommandExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

use crate::Error;
use crate::exec::{Cmd, Exec, System};

/// What the guest boots on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Plan {
    /// Every path is under this directory: `/` in the guest.
    pub root: PathBuf,
    /// The device of the writable layer, or none for the root as it is.
    pub overlay: Option<String>,
}

/// The plan of `args` (the arguments after the program's name).
///
/// # Errors
///
/// [`Error::Malformed`] when an argument is not `--overlay <device>` or `--root <dir>`, or is
/// given twice.
pub fn plan(args: &[String]) -> Result<Plan, Error> {
    let bad = |why: String| Error::Malformed {
        what: format!("js-vm-overlay-init {}", args.join(" ")),
        why,
    };
    let mut plan = Plan {
        root: PathBuf::from("/"),
        overlay: None,
    };
    let mut root = None;
    let mut rest = args.iter();
    while let Some(flag) = rest.next() {
        let slot = match flag.as_str() {
            "--overlay" => &mut plan.overlay,
            "--root" => &mut root,
            other => {
                return Err(bad(format!(
                    "{other:?} is not --overlay <device> or --root <dir>"
                )));
            }
        };
        let value = rest
            .next()
            .ok_or_else(|| bad(format!("{flag} needs a value")))?;
        if slot.replace(value.clone()).is_some() {
            return Err(bad(format!("{flag} is given twice")));
        }
    }
    if let Some(root) = root {
        plan.root = PathBuf::from(root);
    }
    Ok(plan)
}

/// `path` (absolute in the guest) under `root`.
fn under(root: &Path, path: &str) -> PathBuf {
    root.join(path.trim_start_matches('/'))
}

/// The commands that put the overlay on the device `device` over the root `root`, in order.
#[must_use]
pub fn mounts(root: &Path, device: &str) -> Vec<Cmd> {
    let at = |p: &str| under(root, p);
    let mount = at("/usr/bin/mount");
    let options = format!(
        "lowerdir={},upperdir={},workdir={}",
        root.display(),
        at("/overlay/root").display(),
        at("/overlay/work").display()
    );
    vec![
        Cmd::new(&mount)
            .arg("-t")
            .arg("ext4")
            .arg(device)
            .arg(at("/overlay")),
        Cmd::new(&mount)
            .arg("-t")
            .arg("overlay")
            .arg("-o")
            .arg(options)
            .arg("overlay")
            .arg(at("/mnt")),
        Cmd::new(at("/usr/sbin/pivot_root"))
            .arg(at("/mnt"))
            .arg(at("/mnt/rom")),
    ]
}

/// Puts the overlay in place when the plan has one, running the programs through `exec`, and
/// returns the program to start in this process's place (`/sbin/init`): the mount of the device,
/// the upper and work directories on it, the overlay's mount, then the pivot.
///
/// # Errors
///
/// [`Error::Failed`] or [`Error::Io`] naming the step that failed.
pub fn prepare(plan: &Plan, exec: &mut dyn Exec) -> Result<PathBuf, Error> {
    if let Some(device) = &plan.overlay {
        for (n, cmd) in mounts(&plan.root, device).iter().enumerate() {
            exec.run(cmd)?;
            if n == 0 {
                for dir in ["/overlay/root", "/overlay/work"] {
                    let dir = under(&plan.root, dir);
                    std::fs::create_dir_all(&dir)
                        .map_err(crate::io(format!("make {}", dir.display())))?;
                }
            }
        }
    }
    Ok(under(&plan.root, "/sbin/init"))
}

/// The program: [`plan`], [`prepare`], then `/sbin/init` in this process's place, in the root.
/// Returns only when a step failed, having said which on stderr.
#[must_use]
pub fn main(args: &[String]) -> ExitCode {
    let failed = plan(args).and_then(|plan| {
        let init = prepare(&plan, &mut System)?;
        let source = Command::new(&init).current_dir(&plan.root).exec();
        Ok(Error::Io {
            what: format!("start {}", init.display()),
            source,
        })
    });
    eprintln!("js-vm-overlay-init: {}", failed.unwrap_or_else(|e| e));
    ExitCode::FAILURE
}

#[cfg(test)]
mod tests {
    use js_testkit::dir::TestDir;

    use super::*;
    use crate::exec::Output;

    fn args(words: &[&str]) -> Vec<String> {
        words.iter().map(|w| (*w).to_owned()).collect()
    }

    /// Catches a plan that takes a word it does not know (a kernel argument meant for systemd)
    /// as a device, keeps the first of two values, or reads a flag without its value.
    #[test]
    fn plan_reads_the_two_flags_and_nothing_else() {
        assert_eq!(
            plan(&[]).expect("none"),
            Plan {
                root: "/".into(),
                overlay: None
            }
        );
        assert_eq!(
            plan(&args(&["--overlay", "/dev/vdb", "--root", "/r"])).expect("both"),
            Plan {
                root: "/r".into(),
                overlay: Some("/dev/vdb".into())
            }
        );
        for (words, want) in [
            (
                &["quiet"][..],
                "js-vm-overlay-init quiet: \"quiet\" is not --overlay <device> or --root <dir>",
            ),
            (
                &["--overlay"][..],
                "js-vm-overlay-init --overlay: --overlay needs a value",
            ),
            (
                &["--root", "/a", "--root", "/b"][..],
                "js-vm-overlay-init --root /a --root /b: --root is given twice",
            ),
        ] {
            assert_eq!(plan(&args(words)).expect_err(want).to_string(), want);
        }
    }

    /// Catches an overlay whose lower layer is not the root, whose upper layer is not on the
    /// device, or a pivot that leaves the read-only root nowhere.
    #[test]
    fn the_mounts_of_the_guest() {
        let cmds = mounts(Path::new("/"), "/dev/vdb");
        let lines: Vec<String> = cmds
            .iter()
            .map(|c| {
                let mut words = vec![c.program.display().to_string()];
                words.extend(c.args.iter().map(|a| a.to_string_lossy().into_owned()));
                words.join(" ")
            })
            .collect();
        assert_eq!(
            lines,
            [
                "/usr/bin/mount -t ext4 /dev/vdb /overlay",
                "/usr/bin/mount -t overlay -o lowerdir=/,upperdir=/overlay/root,workdir=/overlay/work overlay /mnt",
                "/usr/sbin/pivot_root /mnt /mnt/rom",
            ]
        );
    }

    /// Records the programs and fails the one named.
    struct Fake {
        ran: Vec<PathBuf>,
        fail: Option<&'static str>,
    }

    impl Exec for Fake {
        fn run(&mut self, cmd: &Cmd) -> Result<Output, Error> {
            self.ran.push(cmd.program.clone());
            if cmd.program.ends_with(self.fail.unwrap_or("-")) {
                return Err(Error::Failed {
                    program: cmd.program.display().to_string(),
                    status: "exit status: 32".into(),
                    detail: String::new(),
                });
            }
            Ok(Output::default())
        }
    }

    /// Catches a prepare that mounts the overlay before the device holding its layers, makes no
    /// upper or work directory, goes on after a failed mount, or starts another init.
    #[test]
    fn prepare_mounts_in_order_and_stops_at_a_failure() {
        let dir = TestDir::under(std::env::temp_dir(), "overlay-prepare");
        let p = Plan {
            root: dir.to_path_buf(),
            overlay: Some("/dev/vdb".into()),
        };
        let mut ok = Fake {
            ran: Vec::new(),
            fail: None,
        };
        assert_eq!(
            prepare(&p, &mut ok).expect("prepare"),
            dir.join("sbin/init")
        );
        assert_eq!(
            ok.ran,
            [
                dir.join("usr/bin/mount"),
                dir.join("usr/bin/mount"),
                dir.join("usr/sbin/pivot_root")
            ]
        );
        assert!(dir.join("overlay/root").is_dir());
        assert!(dir.join("overlay/work").is_dir());

        let mut first = Fake {
            ran: Vec::new(),
            fail: Some("mount"),
        };
        prepare(&p, &mut first).expect_err("mount");
        assert_eq!(first.ran.len(), 1);

        std::fs::remove_dir_all(dir.join("overlay")).expect("remove");
        std::fs::write(dir.join("overlay"), b"").expect("a file in the way");
        let err = prepare(
            &p,
            &mut Fake {
                ran: Vec::new(),
                fail: None,
            },
        )
        .expect_err("mkdir");
        assert!(err.to_string().starts_with("make "), "{err}");

        let none = Plan {
            root: dir.join("r"),
            overlay: None,
        };
        let mut idle = Fake {
            ran: Vec::new(),
            fail: None,
        };
        assert_eq!(
            prepare(&none, &mut idle).expect("none"),
            dir.join("r/sbin/init")
        );
        assert!(idle.ran.is_empty());
    }
}
