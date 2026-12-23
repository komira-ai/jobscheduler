//! The rules of `js-agent crun-scratch` (see the module above), over the ports of [`Host`].

use std::ffi::OsString;
use std::io;
use std::path::{Path, PathBuf};

use sha2::{Digest as _, Sha256};

use super::{MOUNT_POINT, MOUNT_UNIT, Volume, unit_path};
use crate::quota::mountinfo;

/// The mounts of this process's mount namespace.
pub(super) const MOUNTINFO: &str = "/proc/self/mountinfo";

/// Where a loop device's backing file is named: `<dir>/<loopN>/loop/backing_file`.
pub(super) const SYS_BLOCK: &str = "/sys/block";

/// The programs the verb runs, by their paths.
pub(super) const MOUNT: &str = "/usr/bin/mount";
/// See [`MOUNT`].
pub(super) const UMOUNT: &str = "/usr/bin/umount";
/// See [`MOUNT`]: xfsprogs' program, which makes the filesystem of a new image.
pub(super) const MKFS: &str = "/usr/sbin/mkfs.xfs";
/// See [`MOUNT`].
pub(super) const SYSTEMCTL: &str = "/usr/bin/systemctl";

/// The directory above [`MOUNT_POINT`], made (mode 0711, as the package's tmpfiles file has it)
/// when it is missing.
pub(super) const STATE_DIR: &str = "/var/lib/js-agent";

/// Where `systemctl enable` links a unit that `local-fs.target` wants.
pub(super) const WANTS_DIR: &str = "/etc/systemd/system/local-fs.target.wants";

/// The mount option of project quota, as XFS lists it when it enforces it.
const QUOTA: &str = "prjquota";

/// The other spelling of [`QUOTA`] a kernel may list.
const QUOTA_SHORT: &str = "pquota";

/// The options the verb mounts an image with.
const OPTIONS: &str = "loop,prjquota";

/// The text of a hand-made scratch mount unit, with `{image}` for its image: the unit the tests
/// of `crun_host_setup.sh` start from, once the script has added `prjquota` to its
/// `Options=loop` (the text the script leaves, `with_quota_option`).
pub const HAND_UNIT: &str = "[Unit]\nDescription=js-agent scratch\n\n[Mount]\nWhat={image}\nWhere=/var/lib/js-agent/scratch\nType=xfs\nOptions=loop,prjquota\n\n[Install]\nWantedBy=local-fs.target\n";

/// [`HAND_UNIT`] for the image `image`: the one text of a hand-made unit the verb removes.
#[must_use]
pub fn hand_unit(image: &Path) -> String {
    HAND_UNIT.replace("{image}", &image.to_string_lossy())
}

/// What is at a path, a link not followed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Entry {
    /// Nothing.
    Absent,
    /// A regular file of `len` bytes.
    File {
        /// Its size.
        len: u64,
    },
    /// A symbolic link to `target`.
    Link {
        /// What it names.
        target: PathBuf,
    },
    /// A directory, a device or anything else.
    Other,
}

/// What the verb reads and changes the host through.
pub(crate) trait Host {
    /// The scratch volume the agent's flags file `path` sets; `None` when there is no file.
    fn volume(&self, path: &Path) -> Result<Option<Volume>, String>;
    /// The bytes of a file.
    fn read(&self, path: &Path) -> io::Result<Vec<u8>>;
    /// What is at `path`.
    fn entry(&self, path: &Path) -> io::Result<Entry>;
    /// `path` with every link followed.
    fn canonical(&self, path: &Path) -> io::Result<PathBuf>;
    /// Renames `from` to `to`, never over a file at `to`.
    fn rename(&self, from: &Path, to: &Path) -> io::Result<()>;
    /// Removes the file or link `path`.
    fn remove(&self, path: &Path) -> io::Result<()>;
    /// Makes the new file `path`, sparse, of `len` bytes; never one that exists.
    fn create(&self, path: &Path, len: u64) -> io::Result<()>;
    /// Makes the directory `path`, mode 0711.
    fn make_dir(&self, path: &Path) -> io::Result<()>;
    /// Runs `program` with `args`: what it printed, or why it failed.
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String>;
}

/// The paths of the verb's command line.
pub(super) struct Places<'a> {
    /// The image of a hand-made scratch, moved to the configured image.
    pub hand_image: &'a Path,
    /// The agent unit's cgroup.
    pub agent_cgroup: &'a Path,
}

/// What is mounted at [`MOUNT_POINT`].
struct Mounted {
    fstype: String,
    source: String,
    quota: bool,
    /// The backing file of a loop device's mount.
    backing: Option<PathBuf>,
}

/// What the mount unit at [`MOUNT_POINT`] in the unit directory is.
#[derive(Debug, PartialEq, Eq)]
enum Unit {
    Absent,
    /// The known text for the configured image.
    OfImage,
    /// The known text for the hand-made image.
    OfHandImage,
    /// Anything else, said as the words after its path.
    Unknown(String),
}

/// An image setting: the takeover, then the mount there taken, or the image made and mounted.
pub(super) fn image(
    host: &dyn Host,
    image: &Path,
    gib: u64,
    places: &Places<'_>,
    said: &mut Vec<String>,
) -> Result<(), String> {
    let bytes = gib << 30;
    take_over(host, image, bytes, places, said)?;
    let unit = unit_of(host, image, places.hand_image)?;
    if let Some(mount) = mounted(host)? {
        check(&mount)?;
        said.push(format!(
            "{MOUNT_POINT} is XFS of {} with {QUOTA}: taken as it is",
            mount.source
        ));
        match unit {
            Unit::OfImage => remove_unit(host, image, said)?,
            Unit::Unknown(what) => {
                said.push(format!("{} {what}: left as it is", unit_path().display()))
            }
            Unit::Absent | Unit::OfHandImage => {}
        }
        return Ok(());
    }
    match unit {
        Unit::OfImage => remove_unit(host, image, said)?,
        Unit::Unknown(what) => {
            return Err(format!(
                "nothing is mounted at {MOUNT_POINT}, and {} {what}: nothing is changed",
                unit_path().display()
            ));
        }
        Unit::Absent | Unit::OfHandImage => {}
    }
    match entry(host, image)? {
        Entry::Absent => make(host, image, gib, bytes, said)?,
        Entry::File { len } if len == bytes => {}
        Entry::File { len } => {
            return Err(format!(
                "{} is {len} bytes, and the setting is {gib} GiB ({bytes} bytes): an existing \
                 image is never resized; nothing is changed",
                image.display()
            ));
        }
        Entry::Link { .. } | Entry::Other => {
            return Err(format!(
                "{} is not a regular file: nothing is changed",
                image.display()
            ));
        }
    }
    mount_image(host, image, said)
}

/// A device setting: the mount at [`MOUNT_POINT`] must be of `device`, XFS with project quota.
pub(super) fn device(host: &dyn Host, device: &Path, said: &mut Vec<String>) -> Result<(), String> {
    let mount = mounted(host)?.ok_or_else(|| {
        format!(
            "nothing is mounted at {MOUNT_POINT}: the setting names {}, which the host mounts \
             itself (this unit never mounts or formats a partition)",
            device.display()
        )
    })?;
    let want = canonical(host, device)?;
    let have = canonical(host, Path::new(&mount.source))?;
    if want != have {
        return Err(format!(
            "{MOUNT_POINT} is a mount of {}, and the setting names {}: nothing is changed",
            mount.source,
            device.display()
        ));
    }
    check(&mount)?;
    said.push(format!(
        "{MOUNT_POINT} is XFS of {} with {QUOTA}: taken as it is",
        mount.source
    ));
    Ok(())
}

/// Rule 0: the hand-made scratch of `places.hand_image` moved to `image` (of `bytes` bytes),
/// when it is mounted there or its known unit is at the mount point.
fn take_over(
    host: &dyn Host,
    image: &Path,
    bytes: u64,
    places: &Places<'_>,
    said: &mut Vec<String>,
) -> Result<(), String> {
    let hand = places.hand_image;
    if hand == image {
        return Ok(());
    }
    let unit = unit_of(host, image, hand)?;
    let mount = mounted(host)?;
    let from_hand = mount
        .as_ref()
        .is_some_and(|mount| mount.backing.as_deref() == Some(hand));
    let unit_hand = unit == Unit::OfHandImage;
    if !from_hand && !unit_hand {
        return Ok(());
    }
    if let Unit::Unknown(what) = &unit {
        return Err(format!(
            "the scratch of {} is to be moved to {}, and {} {what}: nothing is changed",
            hand.display(),
            image.display(),
            unit_path().display()
        ));
    }
    let hand_entry = entry(host, hand)?;
    let moved = matches!(hand_entry, Entry::File { .. });
    match hand_entry {
        Entry::File { len } => {
            if entry(host, image)? != Entry::Absent {
                return Err(format!(
                    "the scratch of {} is to be moved to {}, and a file is there already: it is \
                     never replaced; nothing is changed",
                    hand.display(),
                    image.display()
                ));
            }
            if len != bytes {
                return Err(format!(
                    "the scratch of {} is {len} bytes, and the setting for {} is {bytes} bytes: an \
                     image is never resized; nothing is changed",
                    hand.display(),
                    image.display()
                ));
            }
        }
        Entry::Absent => {}
        Entry::Link { .. } | Entry::Other => {
            return Err(format!(
                "{}, the image of the hand-made scratch, is not a regular file: nothing is changed",
                hand.display()
            ));
        }
    }
    // The rename comes first: the loop device keeps the file open under its new name, so a
    // rename that fails leaves everything as it was, and one done before a stop is found again.
    if moved {
        host.rename(hand, image)
            .map_err(|why| format!("renaming {} to {}: {why}", hand.display(), image.display()))?;
        said.push(format!("renamed {} to {}", hand.display(), image.display()));
    }
    if unit_hand {
        remove_unit(host, hand, said)?;
    }
    if from_hand {
        if busy(host, places.agent_cgroup)? {
            said.push(format!(
                "{} holds processes, so {MOUNT_POINT} is not unmounted at this start: the image \
                 is mounted from {} at a later one",
                places.agent_cgroup.display(),
                image.display()
            ));
            return Ok(());
        }
        run(host, UMOUNT, &[MOUNT_POINT])?;
        said.push(format!("unmounted {MOUNT_POINT} ({})", hand.display()));
    }
    Ok(())
}

/// Rules 1 and 2 of a mount that is there: XFS with project quota, or refused.
fn check(mount: &Mounted) -> Result<(), String> {
    if mount.fstype != "xfs" {
        return Err(format!(
            "{MOUNT_POINT} is a {} mount of {}, not XFS: this unit mounts nothing over it",
            mount.fstype, mount.source
        ));
    }
    if !mount.quota {
        return Err(format!(
            "{MOUNT_POINT} is XFS of {} without {QUOTA}: it is never mounted again while jobs may \
             run on it; add {QUOTA} to its mount and mount it again \
             (docs/runbooks/farm-node-enroll.md, \"No job starts\")",
            mount.source
        ));
    }
    Ok(())
}

/// What is mounted at [`MOUNT_POINT`] (the top of the mounts there), `None` when nothing is.
fn mounted(host: &dyn Host) -> Result<Option<Mounted>, String> {
    let text = read_text(host, Path::new(MOUNTINFO))?;
    let point = Path::new(MOUNT_POINT);
    let Some(mount) = mountinfo::find(&text, point).filter(|mount| mount.point == point) else {
        return Ok(None);
    };
    let quota = mount
        .options
        .split(',')
        .any(|option| option == QUOTA || option == QUOTA_SHORT);
    let backing = loop_backing(host, &mount.source)?;
    Ok(Some(Mounted {
        fstype: mount.fstype,
        source: mount.source,
        quota,
        backing,
    }))
}

/// The backing file of the loop device `source` (`/dev/loopN`), `None` for any other source.
fn loop_backing(host: &dyn Host, source: &str) -> Result<Option<PathBuf>, String> {
    let Some(name) = source
        .strip_prefix("/dev/")
        .filter(|name| name.starts_with("loop"))
    else {
        return Ok(None);
    };
    let file = Path::new(SYS_BLOCK).join(name).join("loop/backing_file");
    let text = read_text(host, &file)?;
    Ok(Some(PathBuf::from(text.trim_end_matches('\n'))))
}

/// What the unit file at the mount point is.
fn unit_of(host: &dyn Host, image: &Path, hand: &Path) -> Result<Unit, String> {
    let path = unit_path();
    match entry(host, &path)? {
        Entry::Absent => Ok(Unit::Absent),
        Entry::File { .. } => {
            let bytes = host
                .read(&path)
                .map_err(|why| format!("{}: {why}", path.display()))?;
            if bytes == hand_unit(image).as_bytes() {
                Ok(Unit::OfImage)
            } else if bytes == hand_unit(hand).as_bytes() {
                Ok(Unit::OfHandImage)
            } else {
                Ok(Unit::Unknown(format!(
                    "holds bytes of no known hand-made mount unit (sha256 {})",
                    hex::encode(Sha256::digest(&bytes))
                )))
            }
        }
        Entry::Link { .. } | Entry::Other => Ok(Unit::Unknown("is not a regular file".to_owned())),
    }
}

/// Removes the hand-made unit that holds the known text for `image`, and its
/// `local-fs.target.wants` link, then reloads systemd. The mount it made, if any, stays.
fn remove_unit(host: &dyn Host, image: &Path, said: &mut Vec<String>) -> Result<(), String> {
    let path = unit_path();
    let link = Path::new(WANTS_DIR).join(MOUNT_UNIT);
    if entry(host, &link)?
        == (Entry::Link {
            target: path.clone(),
        })
    {
        remove(host, &link)?;
    }
    remove(host, &path)?;
    run(host, SYSTEMCTL, &["daemon-reload"])?;
    said.push(format!(
        "removed {}: it held the known text of a hand-made mount unit for {}",
        path.display(),
        image.display()
    ));
    Ok(())
}

/// Makes the image `image`: a new sparse file of `bytes` bytes at `<image>.new`, formatted with
/// `mkfs.xfs`, then renamed into place.
fn make(
    host: &dyn Host,
    image: &Path,
    gib: u64,
    bytes: u64,
    said: &mut Vec<String>,
) -> Result<(), String> {
    if entry(host, Path::new(MKFS))? == Entry::Absent {
        return Err(format!(
            "{} must be made, and {MKFS} is not there (xfsprogs): nothing is changed",
            image.display()
        ));
    }
    let mut partial = OsString::from(image.as_os_str());
    partial.push(".new");
    let partial = PathBuf::from(partial);
    if entry(host, &partial)? != Entry::Absent {
        return Err(format!(
            "{} is there, left by a start that did not finish: it is never removed by this unit; \
             remove it, and start the unit again",
            partial.display()
        ));
    }
    host.create(&partial, bytes)
        .map_err(|why| format!("making {}: {why}", partial.display()))?;
    let path = partial.to_string_lossy();
    if let Err(why) = run(host, MKFS, &["-q", &path]) {
        // The file is this start's own, made above and holding nothing: it goes, so the next
        // start makes it again.
        remove(host, &partial)?;
        return Err(format!("{why}; {} is removed", partial.display()));
    }
    host.rename(&partial, image).map_err(|why| {
        format!(
            "renaming {} to {}: {why}",
            partial.display(),
            image.display()
        )
    })?;
    said.push(format!("made {}: {gib} GiB, sparse, XFS", image.display()));
    Ok(())
}

/// Mounts `image` at [`MOUNT_POINT`] with `loop,prjquota`, making the mount point when it is
/// missing, and checks the mount the kernel then shows.
fn mount_image(host: &dyn Host, image: &Path, said: &mut Vec<String>) -> Result<(), String> {
    for dir in [STATE_DIR, MOUNT_POINT] {
        let dir = Path::new(dir);
        if entry(host, dir)? == Entry::Absent {
            host.make_dir(dir)
                .map_err(|why| format!("making {}: {why}", dir.display()))?;
        }
    }
    let path = image.to_string_lossy();
    run(
        host,
        MOUNT,
        &["-t", "xfs", "-o", OPTIONS, &path, MOUNT_POINT],
    )?;
    let mount = mounted(host)?
        .ok_or_else(|| format!("{MOUNT_POINT}: nothing is mounted there after the mount"))?;
    check(&mount)?;
    said.push(format!(
        "mounted {} at {MOUNT_POINT} with {OPTIONS}",
        image.display()
    ));
    Ok(())
}

/// Whether the cgroup `dir` holds a process; one that is not there holds none.
fn busy(host: &dyn Host, dir: &Path) -> Result<bool, String> {
    let events = dir.join("cgroup.events");
    match host.read(&events) {
        Ok(text) => Ok(String::from_utf8_lossy(&text)
            .lines()
            .any(|line| line.trim() == "populated 1")),
        Err(why) if why.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(why) => Err(format!("{}: {why}", events.display())),
    }
}

fn read_text(host: &dyn Host, path: &Path) -> Result<String, String> {
    host.read(path)
        .map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
        .map_err(|why| format!("{}: {why}", path.display()))
}

fn entry(host: &dyn Host, path: &Path) -> Result<Entry, String> {
    host.entry(path)
        .map_err(|why| format!("{}: {why}", path.display()))
}

fn canonical(host: &dyn Host, path: &Path) -> Result<PathBuf, String> {
    host.canonical(path)
        .map_err(|why| format!("{}: {why}", path.display()))
}

fn remove(host: &dyn Host, path: &Path) -> Result<(), String> {
    host.remove(path)
        .map_err(|why| format!("removing {}: {why}", path.display()))
}

fn run(host: &dyn Host, program: &str, args: &[&str]) -> Result<(), String> {
    host.run(program, args)
        .map(drop)
        .map_err(|why| format!("{program} {}: {why}", args.join(" ")))
}

#[cfg(test)]
#[path = "volume_tests.rs"]
mod tests;
