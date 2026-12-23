//! The ports of `js-agent crun-scratch` on this machine: its files, and its programs through a
//! command runner.

use std::ffi::OsString;
use std::fs::{DirBuilder, OpenOptions};
use std::io;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::time::Duration;

use rustix::fs::{CWD, RenameFlags, renameat_with};

use super::Volume;
use super::volume::{Entry, Host};
use crate::cli::parse_agent_flags;
use crate::facts::{CommandRunner, PROBE_OUTPUT_CAP, SystemCommands};
use crate::flags_file;

/// How long one program may take: `mkfs.xfs` of a large image, or the unmount of a busy
/// filesystem that has to write back, takes longer than a probe.
const COMMAND_LIMIT: Duration = Duration::from_secs(600);

/// The runner of the verb's programs.
pub(super) fn commands() -> SystemCommands {
    SystemCommands::bounded(COMMAND_LIMIT, PROBE_OUTPUT_CAP)
}

/// This machine, its programs run by `runner`; `euid` is the user the verb runs as, who may own
/// the flags file besides root.
pub(super) struct System<'a> {
    runner: &'a dyn CommandRunner,
    euid: u32,
}

impl<'a> System<'a> {
    pub(super) fn new(runner: &'a dyn CommandRunner, euid: u32) -> Self {
        Self { runner, euid }
    }
}

impl Host for System<'_> {
    fn volume(&self, path: &Path) -> Result<Option<Volume>, String> {
        let there = self
            .entry(path)
            .map_err(|why| format!("{}: {why}", path.display()))?;
        if there == Entry::Absent {
            return Ok(None);
        }
        let args: Vec<OsString> = vec![
            "js-agent".into(),
            flags_file::FLAG.into(),
            path.as_os_str().to_owned(),
        ];
        let cli = parse_agent_flags(args, self.euid, &flags_file::read_system)
            .map_err(|why| format!("{}: {why}", path.display()))?;
        Ok(cli.os.scratch.volume())
    }

    fn read(&self, path: &Path) -> io::Result<Vec<u8>> {
        std::fs::read(path)
    }

    fn entry(&self, path: &Path) -> io::Result<Entry> {
        let meta = match std::fs::symlink_metadata(path) {
            Ok(meta) => meta,
            Err(why) if why.kind() == io::ErrorKind::NotFound => return Ok(Entry::Absent),
            Err(why) => return Err(why),
        };
        if meta.is_file() {
            Ok(Entry::File { len: meta.len() })
        } else if meta.is_symlink() {
            Ok(Entry::Link {
                target: std::fs::read_link(path)?,
            })
        } else {
            Ok(Entry::Other)
        }
    }

    fn canonical(&self, path: &Path) -> io::Result<PathBuf> {
        std::fs::canonicalize(path)
    }

    fn rename(&self, from: &Path, to: &Path) -> io::Result<()> {
        renameat_with(CWD, from, CWD, to, RenameFlags::NOREPLACE).map_err(io::Error::from)
    }

    fn remove(&self, path: &Path) -> io::Result<()> {
        std::fs::remove_file(path)
    }

    fn create(&self, path: &Path, len: u64) -> io::Result<()> {
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)?
            .set_len(len)
    }

    fn make_dir(&self, path: &Path) -> io::Result<()> {
        DirBuilder::new().mode(0o711).create(path)
    }

    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        self.runner.run(program, args)
    }
}

#[cfg(test)]
#[path = "machine_tests.rs"]
mod tests;
