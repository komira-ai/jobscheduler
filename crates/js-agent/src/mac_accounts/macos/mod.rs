//! The macOS implementation of [`AccountHost`]: user records through OpenDirectory's local
//! node, launchd through `launchctl`, processes through `libproc` and `kill`, and the few
//! calls on files that only macOS has (the user flags and the ACLs that block a removal, a
//! rename that does not replace, the mount table and `unmount`), and the start of a program
//! as an account for `js-agent __account-cycle`.
//!
//! Nothing here is reached by the Linux test jobs; the pure decisions it serves are tested
//! there over a fake host.

mod as_account;
mod directory;
mod mounts;
pub(crate) mod procs;
#[cfg(test)]
mod root_tests;
mod sys;

use std::io;
use std::path::{Path, PathBuf};

pub(super) use as_account::AsAccount;
pub(crate) use mounts::mounted;
pub(super) use mounts::unmount;
pub(crate) use sys::{account, barrier_sync};
pub(super) use sys::{clear_user_flags, rename_excl, strip_acl};

use super::Account;
use super::cycle::Runner as _;
use super::host::{
    AccountHost, CommandOutput, LiveProcess, NewUser, PrintAnswer, UserRecord, merge_record,
    present_in_any,
};

/// The per-user temporary and cache folders of `account` (`DARWIN_USER_TEMP_DIR`, then
/// `DARWIN_USER_CACHE_DIR`), asked of the system as the account by `getconf` (which makes
/// them when the slot has none yet) and checked: each a directory below
/// `/private/var/folders` that the account's uid owns ([`super::user_dirs::checked`]).
///
/// # Errors
/// `getconf` could not run as the account or failed, or an answer is not the account's own
/// folder.
pub fn own_folders(account: &Account, home: &Path) -> io::Result<Vec<PathBuf>> {
    super::user_dirs::folders_via(account, Path::new(FOLDERS), &mut |command| {
        AsAccount.run(account, home, command)
    })
}

/// The root of the per-user folders.
const FOLDERS: &str = "/private/var/folders";

/// [`own_folders`] of `account`, asked only when `known` keeps none of its slot that still
/// passes the check ([`super::user_dirs::KnownFolders`]): an account of a slot asked before
/// runs no `getconf`.
///
/// # Errors
/// As [`own_folders`], when it is asked.
pub(crate) fn own_folders_known(
    known: &super::user_dirs::KnownFolders,
    account: &Account,
    home: &Path,
) -> io::Result<Vec<PathBuf>> {
    known.of(account, Path::new(FOLDERS), &mut || {
        own_folders(account, home)
    })
}

/// The macOS host.
#[derive(Clone, Copy, Debug, Default)]
pub struct MacHost;

impl AccountHost for MacHost {
    fn full_disk_access(&self) -> io::Result<()> {
        sys::full_disk_access()
    }

    fn account(&self, name: &str) -> io::Result<Option<UserRecord>> {
        merge_record(directory::exists(name), sys::account(name))
    }

    fn uid_taken(&self, uid: u32) -> io::Result<bool> {
        present_in_any(directory::uid_exists(uid), sys::uid_taken(uid))
    }

    fn in_directory(&self, name: &str) -> io::Result<bool> {
        directory::exists(name)
    }

    fn uid_in_directory(&self, uid: u32) -> io::Result<bool> {
        directory::uid_exists(uid)
    }

    fn guid_taken(&self, guid: &str) -> io::Result<bool> {
        directory::guid_exists(guid)
    }

    fn record_guid(&self, name: &str) -> io::Result<Option<String>> {
        directory::guid_of(name)
    }

    fn list_accounts(&self, prefix: &str) -> io::Result<Vec<(String, u32)>> {
        directory::list(prefix)
    }

    fn make_home(&self, homes: &Path, name: &str, uid: u32, gid: u32) -> io::Result<()> {
        super::make_home(homes, name, uid, gid)
    }

    fn create_account(&self, user: &NewUser) -> io::Result<()> {
        directory::create(user)
    }

    fn delete_account(&self, name: &str) -> io::Result<bool> {
        directory::delete(name)
    }

    fn processes(&self, uid: u32) -> io::Result<Vec<LiveProcess>> {
        procs::live_processes(uid)
    }

    fn kill_all(&self, uid: u32) -> io::Result<()> {
        procs::kill_all(uid)
    }

    fn launchctl_print(&self, domain: &str) -> io::Result<PrintAnswer> {
        sys::launchctl_print(domain)
    }

    fn bootout(&self, domain: &str) -> io::Result<()> {
        sys::bootout(domain)
    }

    fn command(&self, program: &str, args: &[&str]) -> io::Result<CommandOutput> {
        sys::run(program, args)
    }

    fn pause(&self) {
        std::thread::sleep(std::time::Duration::from_millis(100));
    }

    fn now_ms(&self) -> u64 {
        sys::now_ms()
    }
}
