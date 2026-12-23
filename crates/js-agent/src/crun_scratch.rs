//! `js-agent crun-scratch`: the scratch filesystem of the crun runtime, made and mounted, or taken
//! as the host has it, before the agent's unit starts.
//!
//! ```text
//! js-agent crun-scratch --flags-file FILE --hand-image PATH --agent-cgroup DIR
//! ```
//!
//! The package's oneshot `js-agent-crun-scratch.service` runs it, and `js-agent-crun.service`
//! requires it and starts after it, so it runs once per boot (`RemainAfterExit=yes`), and at the
//! first start of the agent's unit after an install, whatever installed the package.
//!
//! **The setting.** The scratch volume is the host's agent flags (`--flags-file`, the
//! `/etc/js-agent/flags` the group's config package places), read as the agent reads them:
//! either an image, `--scratch-image PATH --scratch-image-gib N` (both or neither), or a mount the
//! host has of its own, `--scratch-device PATH` (the partition the host mounts at
//! [`MOUNT_POINT`] itself, by its fstab). The config hook refuses a flags file the agent cannot
//! parse, so a setting without its size never reaches a host. The agent takes the flags and does
//! nothing with them (an agent with `--no-jobs` refuses them). A host whose flags file is absent or names no volume is left as it is:
//! the verb changes nothing and the agent's unit starts only on a mount at [`MOUNT_POINT`].
//!
//! **At every start, in this order** (an image setting, see [`volume`]):
//!
//! 0. the takeover of a hand-made scratch: when the scratch is mounted from `--hand-image`, or
//!    the mount unit at [`MOUNT_POINT`] in `/etc/systemd/system` holds the known text of a hand
//!    unit for that image ([`hand_unit`]), the hand scratch is moved to the configured image: its
//!    image is renamed to the configured path (never over a file there; the loop device keeps
//!    it open), the hand unit removed with its `local-fs.target.wants` link, systemd reloaded,
//!    and the scratch unmounted. A hand unit of other bytes fails the start, naming the file and
//!    its SHA-256, with nothing changed. When the agent's unit still holds processes
//!    (`--agent-cgroup` is populated: runs left after a crash), nothing is unmounted, and a
//!    later start unmounts it;
//! 1. a mount at [`MOUNT_POINT`] that is XFS with project quota (`prjquota`) is taken as it is;
//!    an XFS mount without it, or a mount that is not XFS, fails the start (nothing is mounted
//!    again under running jobs). A hand unit at the mount point that holds the known text for the
//!    configured image is then removed (the mount stays); one of other bytes is left and named;
//! 2. with nothing mounted, the configured image is made when no file is at its path (a sparse
//!    file of the size, made at `<path>.new` and formatted with `mkfs.xfs` before it is renamed
//!    into place; a `mkfs.xfs` that fails removes that start's `<path>.new`), and mounted
//!    `loop,prjquota`. An existing image of another size fails the start: an existing file is
//!    never resized, formatted again or removed.
//!
//! For `--scratch-device` the mount at [`MOUNT_POINT`] must be of that device, and is taken as in
//! 1; the verb never mounts or formats a partition.
//!
//! Each thing found or done is one line on standard output; a refusal is one line on standard
//! error and exit status 1. A command line the verb does not take is exit status 2.

#[cfg(test)]
mod fake;
mod machine;
mod volume;

use std::ffi::OsString;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use clap::Parser;

pub use volume::{HAND_UNIT, hand_unit};

/// The verb: `js-agent crun-scratch`.
pub const VERB: &str = "crun-scratch";

/// Where the scratch filesystem is mounted: the directory above the crun unit's
/// `--scratch-root`.
pub const MOUNT_POINT: &str = "/var/lib/js-agent/scratch";

/// The name of the mount unit of [`MOUNT_POINT`] (systemd's escape of the path).
pub const MOUNT_UNIT: &str = "var-lib-js\\x2dagent-scratch.mount";

/// The directory of a hand-made [`MOUNT_UNIT`].
pub const UNIT_DIR: &str = "/etc/systemd/system";

/// The line every message starts with.
const PREFIX: &str = "crun-scratch: ";

/// The most GiB `--scratch-image-gib` takes: the bytes of the image fit 64 bits.
const MAX_GIB: u64 = u64::MAX >> 30;

/// The scratch volume of the host's agent flags, flattened into the Linux build's flags. The
/// agent takes them and does nothing with them (with `--no-jobs` it refuses them, as every
/// runtime flag): `js-agent crun-scratch` reads them from the flags file.
#[derive(Debug, Clone, Default, clap::Args)]
pub struct VolumeFlags {
    /// The image file of the crun runtime's scratch filesystem, which `js-agent crun-scratch`
    /// (the package's `js-agent-crun-scratch.service`, before the agent starts) makes when no
    /// file is there (sparse, XFS) and mounts at /var/lib/js-agent/scratch with `loop,prjquota`.
    /// An existing image of another size than `--scratch-image-gib` is refused, never resized.
    /// Needs `--scratch-image-gib`; not with `--scratch-device`. An absolute path of plain
    /// components.
    #[arg(
        long,
        value_name = "PATH",
        value_parser = plain_path,
        requires = "scratch_image_gib",
        conflicts_with = "scratch_device"
    )]
    pub scratch_image: Option<PathBuf>,
    /// The size of `--scratch-image` in GiB (2^30 bytes), from 1. Needs `--scratch-image`.
    #[arg(
        long,
        value_name = "GIB",
        value_parser = clap::value_parser!(u64).range(1..=MAX_GIB),
        requires = "scratch_image"
    )]
    pub scratch_image_gib: Option<u64>,
    /// The partition the host mounts at /var/lib/js-agent/scratch itself (its fstab), XFS with
    /// `prjquota`: `js-agent crun-scratch` checks that the mount there is of it and has project
    /// quota, and never mounts or formats it. An absolute path of plain components.
    #[arg(long, value_name = "PATH", value_parser = plain_path)]
    pub scratch_device: Option<PathBuf>,
}

/// What the flags set the scratch volume to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Volume {
    /// An image file, made and mounted by the verb.
    Image {
        /// Its path.
        path: PathBuf,
        /// Its size in GiB.
        gib: u64,
    },
    /// A partition the host mounts itself.
    Device(PathBuf),
}

impl VolumeFlags {
    /// The volume the flags set, `None` when they set none.
    #[must_use]
    pub fn volume(&self) -> Option<Volume> {
        match (
            &self.scratch_image,
            self.scratch_image_gib,
            &self.scratch_device,
        ) {
            (Some(path), Some(gib), None) => Some(Volume::Image {
                path: path.clone(),
                gib,
            }),
            (None, None, Some(device)) => Some(Volume::Device(device.clone())),
            _ => None,
        }
    }
}

/// A path that is absolute and spelt plainly (no `.`, `..`, doubled or trailing slash).
fn plain_path(text: &str) -> Result<PathBuf, String> {
    let path = PathBuf::from(text);
    if js_update_hook::is_plain(&path) {
        Ok(path)
    } else {
        Err(format!(
            "{text:?} is not an absolute path of plain components"
        ))
    }
}

/// The verb's flags.
#[derive(Debug, Parser)]
#[command(name = "js-agent crun-scratch")]
pub struct Args {
    /// The host's agent flags, where the scratch volume is set.
    #[arg(long, value_name = "FILE")]
    pub flags_file: PathBuf,
    /// The image of a hand-made scratch that is moved to the configured image.
    #[arg(long, value_name = "PATH")]
    pub hand_image: PathBuf,
    /// The agent unit's cgroup: while it holds a process, nothing is unmounted.
    #[arg(long, value_name = "DIR")]
    pub agent_cgroup: PathBuf,
}

/// The verb's flags in the command line `args` (the program name, then the verb), or the usage
/// message of a command line the verb does not take.
///
/// # Errors
/// A flag is missing, or one the verb does not take is given.
pub fn parse(args: &[OsString]) -> Result<Args, String> {
    Args::try_parse_from(args.iter().skip(1)).map_err(|why| why.to_string())
}

/// Runs the verb when `args` (the program name, then the verb) name it; `None` for any other
/// verb.
pub(crate) fn dispatch(
    args: &[OsString],
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> Option<ExitCode> {
    let named = args.get(1).is_some_and(|verb| verb.to_str() == Some(VERB));
    named.then(|| {
        let commands = machine::commands();
        let host = machine::System::new(&commands, rustix::process::geteuid().as_raw());
        run(args, out, err, &host)
    })
}

/// Runs the verb on `args` (the program name, then the verb) over `host`.
fn run(
    args: &[OsString],
    out: &mut dyn Write,
    err: &mut dyn Write,
    host: &dyn volume::Host,
) -> ExitCode {
    let args = match parse(args) {
        Ok(args) => args,
        Err(why) => {
            let _ = write!(err, "{why}");
            return ExitCode::from(2);
        }
    };
    let mut said = Vec::new();
    let done = match host.volume(&args.flags_file) {
        Err(why) => Err(why),
        Ok(None) => {
            said.push(format!(
                "{} sets no scratch volume: nothing is changed",
                args.flags_file.display()
            ));
            Ok(())
        }
        Ok(Some(Volume::Image { path, gib })) => {
            let places = volume::Places {
                hand_image: &args.hand_image,
                agent_cgroup: &args.agent_cgroup,
            };
            volume::image(host, &path, gib, &places, &mut said)
        }
        Ok(Some(Volume::Device(device))) => volume::device(host, &device, &mut said),
    };
    for line in said {
        let _ = writeln!(out, "{PREFIX}{line}");
    }
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            let _ = writeln!(err, "{PREFIX}{why}");
            ExitCode::from(1)
        }
    }
}

/// The hand-made mount unit's path.
fn unit_path() -> PathBuf {
    Path::new(UNIT_DIR).join(MOUNT_UNIT)
}

#[cfg(test)]
#[path = "crun_scratch_tests.rs"]
mod tests;
