//! The handover file: a request, made by the update hook's `cutover` and `rollback` just before
//! they stop the agent's unit, that the agent's stop hand its runs over to the next process of
//! the agent instead of draining the host.
//!
//! # What it changes
//!
//! A stop request (SIGTERM) normally drains (see the crate's `run` module): the agent lets its
//! runs finish for `--drain-wait`, then stops them. When the stop request finds
//! [`HANDOVER_FILE`] in the state root (`--state-root`), and the agent's runs can be adopted
//! by its next process, it hands over instead: it takes no new job, announces `draining`, waits
//! until no start, stop or post-job check is under way (a start the process left half made
//! would cost the job, a stop would be left unfinished, and a check left owed is run again by
//! the next process at its start, or taints the host when that process cannot run it), and exits with status 0 leaving every run as it is, but for the host-port
//! connections the agent itself carries for a run (`--host-port`), which end with it: the next
//! process offers the ports again. The next process adopts the runs, lists them in its
//! first heartbeat and reports their results.
//!
//! A VM run is the exception: the next process does not adopt a VM, it destroys what it finds
//! of one at its start ([`Runtime::adopted_by_next`](super::Runtime::adopted_by_next)). So a
//! hand-over also waits until no VM run runs, however long that takes (past `--drain-wait`;
//! each run ends by itself or at its wall-time limit), heartbeating meanwhile so each one's
//! result reaches the server: such a hand-over never ends a VM job. Only a second stop request
//! ends the wait, and the VM runs then go as at a crash.
//!
//! A request can ask for the VM runs to be stopped instead ([`write_stopping_vms`], which the
//! update of the agent's own package makes on a host with the VM backend on). The agent then
//! stops each VM run once it runs, and no other run: its result is `killed` with the detail
//! `host-stop`, which the server runs again, and it is destroyed and cleaned up by this process.
//! The other runs are handed over as ever. `--drain-wait` bounds the whole of it, a VM run that
//! cannot be stopped included.
//!
//! Under an egress ceiling (`--egress allow-list` or `open`) the runs keep their network as it
//! is: the wiring (each run's veth pair, its member of the firewall's set and its forwards) is
//! the kernel's and goes on enforcing the same rules with no agent running; the process that
//! hands over leaves it, together with the run's record in the egress store (the directory
//! `egress` of the state root, written when the run was wired). The next process reads the
//! records at its start and loads its firewall in one transaction that puts back each recorded
//! run's member and forwards, takes over each adopted run's wiring from its record, and
//! removes the wiring and records no run claimed (see the crate's `egress` module).
//!
//! The same file also asks for a handover in place: SIGHUP to the main process, which the update
//! hook sends when both agents list `in-place`, hands the runs over as a stop does and then runs
//! the program again in the same process instead of exiting (see the crate's `run` module), so the
//! unit is never stopped. The process that starts that way removes the file at its start, which
//! is how the hook learns that the request was taken.
//!
//! The file is looked at once, when the stop request is taken; one written later changes
//! nothing for that stop. The agent removes one it finds at its start, after the adoption: a
//! request is for the process that is running when it is made, never for a later one.
//!
//! # Its form
//!
//! Its presence is the request, and [`HANDOVER_TEXT`] is there for a person. One line of it is
//! the agent's: [`STOP_VMS_LINE`], anywhere in the file, asks for the VM runs to be stopped. Any
//! other text, or a text that cannot be read, asks for nothing more than a hand-over, and an agent
//! from before the line reads the file as one (it waits for its VM runs). It is written as the hold
//! file is, through [`HANDOVER_TEMP_FILE`] with mode 0600, synced, renamed and the directory
//! synced. It must be a regular file of the agent's user, not a link, that group and others have no
//! permission on; a file that breaks this is not a request (the stop drains, the safe end), and the
//! agent says why.
//!
//! # The process id it leaves
//!
//! A process with jobs that ends at a stop request, by a hand-over or a drain, leaves its agent
//! process id (the one every hello of it names, `js_agent_wire::Hello::agent_process`) and the
//! grace of its session in `PROCESS_FILE` (`handover-process`) beside the handover file
//! (`leave_process`). The next process takes the file at its start (`take_process`: read once
//! and removed) and, when it was left no longer ago than that grace, says hello as that process.
//! The server holds the host live in the session of that id until its grace runs out, and takes
//! a hello naming the same process at once instead of refusing it `host-live`; so a host whose
//! agent is restarted (an update, a new flags file) is not seen lost when the next process says
//! hello within the grace of the last heartbeat. Nothing else is held: the server hears the host
//! only from the heartbeats and hellos it is sent, and a host whose next process never says hello
//! is lost once the grace after the last heartbeat has passed, as any silent host is. A file
//! older than the grace is of no use (the server holds no live session of the id by then) and is
//! not used, so a state root copied or kept for longer never takes a live host over.
//!
//! The file is written as the handover file is (through `PROCESS_TEMP_FILE`, mode 0600) and
//! holds the id and the grace in milliseconds, each on a line of its own. Its form is the
//! handover file's: a file that is a link, of another user or open to group or others, or one
//! that cannot be read or removed, is not used, and the next process draws an id of its own and
//! waits out the grace as before. An agent from before the file neither writes nor reads it.
//!
//! # The version it leaves
//!
//! Beside the process file the same process leaves the version of its program in `VERSION_FILE`
//! (`handover-version`): the `agent_version` of its hello and a newline, written as the handover
//! file is (through `VERSION_TEMP_FILE`, mode 0600). It is a file of its own and not a line of
//! the process file, which the release before it reads for a number on its second line. The next
//! process takes it at its start (`take_version`, of the process file's form, read once and
//! removed whether or not it is used) and names the version in the line it prints at its start
//! (see the crate's `running` module). It is best effort: a file that cannot be written is not an
//! error, and a start that finds none says the agent before it named no version.

use std::fs::{self, File, OpenOptions, Permissions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::time::{Duration, SystemTime};

/// The name of the handover file in the state root.
pub const HANDOVER_FILE: &str = "handover";

/// The temporary file the handover file is written through, renamed over [`HANDOVER_FILE`].
pub const HANDOVER_TEMP_FILE: &str = "handover.tmp";

/// The text [`write`] puts in the handover file, for a person who finds it.
pub const HANDOVER_TEXT: &str = "the next stop of js-agent leaves its runs to the next process of \
     the agent instead of draining the host; the update hook writes this file and removes it\n";

/// The line of the handover file that asks the agent to stop its VM runs at the hand-over
/// instead of waiting for them to end.
pub const STOP_VMS_LINE: &str = "vm-runs: stop";

/// The name of the file in the state root a process that hands its runs over leaves its agent
/// process id in, for the next process to say hello as.
pub(crate) const PROCESS_FILE: &str = "handover-process";

/// The temporary file the process file is written through, renamed over [`PROCESS_FILE`].
pub(crate) const PROCESS_TEMP_FILE: &str = "handover-process.tmp";

/// The name of the file in the state root a process that hands its runs over leaves the version
/// of its program in, for the next process to name in the line it prints at its start.
pub(crate) const VERSION_FILE: &str = "handover-version";

/// The temporary file the version file is written through, renamed over [`VERSION_FILE`].
pub(crate) const VERSION_TEMP_FILE: &str = "handover-version.tmp";

/// The permission bits of group and others a handover file may not carry.
const FORBIDDEN_MODE: u32 = 0o077;

/// What the state root says of a handover.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Handover {
    /// There is no handover file: a stop drains.
    Absent,
    /// The file is there and of its form: a stop hands over.
    Asked,
    /// As [`Handover::Asked`], and the file holds [`STOP_VMS_LINE`]: the hand-over stops the VM
    /// runs, which the next process does not adopt, instead of waiting for them to end.
    AskedStoppingVms,
    /// A file is there under the name that breaks the rule of its form, or that cannot be
    /// looked at; the text says why. A stop drains.
    Refused(String),
}

/// The handover of the state root `root`, whose files belong to the user `owner`: the file
/// looked at without following a link, and then, when it is of its form, its text.
#[must_use]
pub fn read(root: &Path, owner: u32) -> Handover {
    let file = root.join(HANDOVER_FILE);
    match fs::symlink_metadata(&file) {
        Ok(meta) => match of_form(&meta, owner) {
            Ok(()) => asked(&fs::read_to_string(&file).unwrap_or_default()),
            Err(why) => Handover::Refused(why),
        },
        Err(why) if why.kind() == io::ErrorKind::NotFound => Handover::Absent,
        Err(why) => Handover::Refused(format!("it cannot be looked at: {why}")),
    }
}

/// What a handover file of its form that holds `text` asks for.
fn asked(text: &str) -> Handover {
    match text.lines().any(|line| line == STOP_VMS_LINE) {
        true => Handover::AskedStoppingVms,
        false => Handover::Asked,
    }
}

/// Whether `meta`, of a file looked at without following a link, is of the form of the files
/// the update writes in a state root of the user `owner`; the error says why not.
pub(super) fn of_form(meta: &fs::Metadata, owner: u32) -> Result<(), String> {
    if !meta.file_type().is_file() {
        return Err("it is not a regular file (a link is not accepted)".to_owned());
    }
    if meta.uid() != owner {
        return Err(format!(
            "it is owned by user {}, not by the user running the agent ({owner})",
            meta.uid()
        ));
    }
    let mode = meta.mode() & 0o7777;
    if mode & FORBIDDEN_MODE != 0 {
        return Err(format!(
            "group or others have permission on it (mode {mode:04o})"
        ));
    }
    Ok(())
}

/// Writes the handover file of `root`: [`HANDOVER_TEXT`] to [`HANDOVER_TEMP_FILE`] with mode
/// 0600 (set again on a temporary file a crash left), synced, renamed over [`HANDOVER_FILE`],
/// and the directory synced. A file that is there already is written again.
///
/// # Errors
///
/// Any step failed. The file is then what it was before, or the new one: never a part of it.
pub fn write(root: &Path) -> io::Result<()> {
    write_through(root, (HANDOVER_TEMP_FILE, HANDOVER_FILE), HANDOVER_TEXT)
}

/// Writes the handover file of `root` as [`write`] does, with [`STOP_VMS_LINE`] after its text:
/// the agent that takes the request stops its VM runs and hands the others over.
///
/// # Errors
///
/// As [`write`].
pub fn write_stopping_vms(root: &Path) -> io::Result<()> {
    let text = format!("{HANDOVER_TEXT}{STOP_VMS_LINE}\n");
    write_through(root, (HANDOVER_TEMP_FILE, HANDOVER_FILE), &text)
}

/// Leaves the agent process id `id` and the grace of its session in the process file of `root`
/// for the next process (see the module documentation), written as [`write`] writes the
/// handover file, and then the `version` of this program and the same `id` in the version file
/// beside it, each on a line of its own (the id ties the version to this process file, so a
/// process file a release before the version file rewrote is not taken for this one's). The
/// version file is best effort: when it cannot be written the next process names no version,
/// and the process file, which is what the hello needs, is not held against it.
///
/// # Errors
///
/// A step of the process file failed. The file is then what it was before, or the new one:
/// never a part of it.
pub(crate) fn leave_process(
    root: &Path,
    id: &str,
    grace: Duration,
    version: &str,
) -> io::Result<()> {
    let text = format!("{id}\n{}\n", grace.as_millis());
    write_through(root, (PROCESS_TEMP_FILE, PROCESS_FILE), &text)?;
    let _ = write_through(
        root,
        (VERSION_TEMP_FILE, VERSION_FILE),
        &format!("{version}\n{id}\n"),
    );
    Ok(())
}

/// What the state root holds of a file the last hand-over left (the process id, the version).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Left {
    /// There is no such file.
    Absent,
    /// The file was of its form and read, and is removed.
    Kept {
        /// Its text, the newline that ends it taken off.
        text: String,
        /// When it was last written, as its modification time says; `None` when that cannot
        /// be read.
        written: Option<SystemTime>,
    },
    /// A file was there under the name and is not used; the text says why.
    Refused(String),
}

/// Takes the process file of `root`, whose files belong to the user `owner`: looked at without
/// following a link, read when it is of its form, and removed whatever it held (a link itself,
/// not what it names), so that it is used once. A file that cannot be removed is not used.
pub(crate) fn take_process(root: &Path, owner: u32) -> Left {
    take(root, PROCESS_FILE, owner)
}

/// The agent process id on the first line of the process file of `root`, read and left where it
/// is (the next process's hello takes the file later); `None` when it cannot be read.
pub(crate) fn process_id(root: &Path) -> Option<String> {
    let text = fs::read_to_string(root.join(PROCESS_FILE)).ok()?;
    text.lines().next().map(str::to_owned)
}

/// Takes the version file of `root` as [`take_process`] takes the process file.
pub(crate) fn take_version(root: &Path, owner: u32) -> Left {
    take(root, VERSION_FILE, owner)
}

/// Takes the file `name` of `root`, whose files belong to the user `owner`, as
/// [`take_process`] says.
fn take(root: &Path, name: &str, owner: u32) -> Left {
    let path = root.join(name);
    let found = match fs::symlink_metadata(&path) {
        Err(why) if why.kind() == io::ErrorKind::NotFound => return Left::Absent,
        found => found,
    };
    let judged = found
        .map_err(|why| format!("it cannot be looked at: {why}"))
        .and_then(|meta| of_form(&meta, owner).map(|()| meta.modified().ok()))
        .and_then(|written| {
            let read = fs::read_to_string(&path).map(|text| (text, written));
            read.map_err(|why| format!("it cannot be read: {why}"))
        });
    let removed = fs::remove_file(&path).and_then(|()| sync(root));
    match (judged, removed) {
        (_, Err(why)) => Left::Refused(format!("it cannot be removed: {why}")),
        (Err(why), Ok(())) => Left::Refused(why),
        (Ok((text, written)), Ok(())) => Left::Kept {
            text: text.trim_end_matches('\n').to_owned(),
            written,
        },
    }
}

/// Writes `text` to the file named `names.1` in `root` through the temporary file `names.0`:
/// mode 0600 (set again on a temporary file a crash left), synced, renamed, and the directory
/// synced.
pub(super) fn write_through(root: &Path, names: (&str, &str), text: &str) -> io::Result<()> {
    let (temp, name) = (root.join(names.0), root.join(names.1));
    OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&temp)
        .and_then(|mut file| {
            file.set_permissions(Permissions::from_mode(0o600))
                .and_then(|()| file.write_all(text.as_bytes()))
                .and_then(|()| file.sync_all())
        })
        .and_then(|()| fs::rename(&temp, name))
        .and_then(|()| sync(root))
}

/// Removes the handover file of `root` and syncs the directory; `true` when there was one.
///
/// # Errors
///
/// The file is there and cannot be removed, or the sync failed.
pub fn remove(root: &Path) -> io::Result<bool> {
    match fs::remove_file(root.join(HANDOVER_FILE)) {
        Err(why) if why.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(why) => Err(why),
        Ok(()) => sync(root).map(|()| true),
    }
}

/// Syncs the directory `root`, so a rename or a removal in it survives a power cut.
pub(super) fn sync(root: &Path) -> io::Result<()> {
    File::open(root).and_then(|dir| dir.sync_all())
}

#[cfg(test)]
#[path = "handover_tests.rs"]
mod tests;
