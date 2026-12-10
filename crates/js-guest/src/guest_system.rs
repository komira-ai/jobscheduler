//! What the Linux guest does to its own system: mount the run's disks, format the outputs
//! disk, make the run's mounts and their directories, and unmount, sync and reboot when the
//! run is over.
//!
//! Every action is a command of the guest image (`mount`, `mkfs.ext4`, `umount`, `sync`,
//! `systemctl`) run through [`Tools`], or, for making directories, a plain `std::fs` call, so
//! that the agent's order of actions is tested
//! against a recording [`GuestSystem`] and the command lines against a recording [`Tools`],
//! and no test touches a real disk. No command line holds the token: the only paths in
//! them are the disks and the mount points.

use std::ffi::OsStr;
use std::path::Path;
use std::process::{Command, Stdio};

/// The system calls of the Linux guest agent.
pub(crate) trait GuestSystem {
    /// Mounts the ext4 file system on `device` at `target`, read-only when `read_only`.
    fn mount(&self, device: &Path, target: &Path, read_only: bool) -> Result<(), String>;
    /// Mounts the ext4 file system on `device` read-only at `target` with `nosuid` and
    /// `nodev`, and `noexec` when `no_exec`.
    fn mount_read_only(&self, device: &Path, target: &Path, no_exec: bool) -> Result<(), String>;
    /// Binds the directory `source` at `target`, read-write.
    fn bind(&self, source: &Path, target: &Path) -> Result<(), String>;
    /// Makes `path` and the directories above it that are absent.
    fn make_dirs(&self, path: &Path) -> Result<(), String>;
    /// Makes an ext4 file system on `device`, whatever it held.
    fn mkfs_ext4(&self, device: &Path) -> Result<(), String>;
    /// Unmounts the file system at `target`.
    fn umount(&self, target: &Path) -> Result<(), String>;
    /// Writes every cached write to its disk.
    fn sync(&self) -> Result<(), String>;
    /// Reboots the guest.
    fn reboot(&self) -> Result<(), String>;
}

/// Runs one program to completion.
pub(crate) trait Tools {
    /// Runs `program` with `args`.
    fn run(&self, program: &str, args: &[&OsStr]) -> Result<(), String>;
}

/// [`Tools`] that start the programs of the guest, with the program's stderr left on the
/// agent's.
pub(crate) struct Processes;

impl Tools for Processes {
    fn run(&self, program: &str, args: &[&OsStr]) -> Result<(), String> {
        let status = Command::new(program)
            .args(args)
            .stdin(Stdio::null())
            .status()
            .map_err(|e| format!("starting {program}: {e}"))?;
        if status.success() {
            Ok(())
        } else {
            Err(format!("{program} exited with {status}"))
        }
    }
}

/// The guest's system calls as commands run through `T`.
pub(crate) struct CommandSystem<T: Tools>(pub(crate) T);

impl<T: Tools> GuestSystem for CommandSystem<T> {
    fn mount(&self, device: &Path, target: &Path, read_only: bool) -> Result<(), String> {
        let mut args: Vec<&OsStr> = vec![OsStr::new("-t"), OsStr::new("ext4")];
        if read_only {
            args.extend([OsStr::new("-o"), OsStr::new("ro")]);
        }
        args.extend([device.as_os_str(), target.as_os_str()]);
        self.0.run("mount", &args)
    }

    fn mount_read_only(&self, device: &Path, target: &Path, no_exec: bool) -> Result<(), String> {
        let options = if no_exec {
            "ro,nosuid,nodev,noexec"
        } else {
            "ro,nosuid,nodev"
        };
        self.0.run(
            "mount",
            &[
                OsStr::new("-t"),
                OsStr::new("ext4"),
                OsStr::new("-o"),
                OsStr::new(options),
                device.as_os_str(),
                target.as_os_str(),
            ],
        )
    }

    fn bind(&self, source: &Path, target: &Path) -> Result<(), String> {
        self.0.run(
            "mount",
            &[OsStr::new("--bind"), source.as_os_str(), target.as_os_str()],
        )
    }

    fn make_dirs(&self, path: &Path) -> Result<(), String> {
        std::fs::create_dir_all(path).map_err(|e| format!("making {}: {e}", path.display()))
    }

    fn mkfs_ext4(&self, device: &Path) -> Result<(), String> {
        self.0.run(
            "mkfs.ext4",
            &[OsStr::new("-F"), OsStr::new("-q"), device.as_os_str()],
        )
    }

    fn umount(&self, target: &Path) -> Result<(), String> {
        self.0.run("umount", &[target.as_os_str()])
    }

    fn sync(&self) -> Result<(), String> {
        self.0.run("sync", &[])
    }

    fn reboot(&self) -> Result<(), String> {
        self.0.run("systemctl", &[OsStr::new("reboot")])
    }
}

#[cfg(test)]
#[path = "guest_system_tests.rs"]
mod tests;
