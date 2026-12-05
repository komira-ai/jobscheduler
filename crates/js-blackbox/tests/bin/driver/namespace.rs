//! The driver's own user and mount namespaces, and the hosts file it puts over the job's
//! /etc/hosts in them.
//!
//! The farm's job is an ordinary user whose /etc/hosts and /etc/resolv.conf are read-only. A
//! driver that must give the agent a name it can take away again (the server's name not found
//! after the agent's first contact), or that runs the update hook, which holds its state
//! directory to be root's, first makes a user namespace in which the job's user is root (its user
//! and group mapped to 0, as buildrules' FUSE test does it) and a mount namespace of its own, and
//! then binds a hosts file of its own over /etc/hosts there. Every process it starts after that
//! (the agent, the hook) is in both, and nothing outside sees either.
//!
//! [`enter`] must run while the driver has one thread: the kernel refuses a new user namespace
//! to a process with more.

use std::fs;
use std::path::{Path, PathBuf};

use nix::mount::{MsFlags, mount};
use nix::sched::{CloneFlags, unshare};

/// The file the hosts file is bound over.
const ETC_HOSTS: &str = "/etc/hosts";

/// The first id of the `Uid:` or `Gid:` line (`field`) of /proc/self/status: the real id.
fn own_id(field: &str) -> u32 {
    let status = fs::read_to_string("/proc/self/status")
        .unwrap_or_else(|e| panic!("read /proc/self/status: {e}"));
    status
        .lines()
        .find_map(|line| line.strip_prefix(field))
        .and_then(|rest| rest.split_whitespace().next())
        .and_then(|id| id.parse().ok())
        .unwrap_or_else(|| panic!("no {field} line in /proc/self/status"))
}

/// Makes the driver's user namespace, the job's user and group mapped to 0 in it, and its mount
/// namespace. Says so on the test's output.
///
/// # Panics
///
/// When the kernel refuses either namespace or a map: the test cannot run without them.
pub fn enter() {
    let (uid, gid) = (own_id("Uid:"), own_id("Gid:"));
    unshare(CloneFlags::CLONE_NEWUSER | CloneFlags::CLONE_NEWNS)
        .unwrap_or_else(|e| panic!("a user and a mount namespace of the driver's own: {e}"));
    for (file, text) in [
        ("/proc/self/setgroups", "deny\n".to_owned()),
        ("/proc/self/uid_map", format!("0 {uid} 1\n")),
        ("/proc/self/gid_map", format!("0 {gid} 1\n")),
    ] {
        fs::write(file, text).unwrap_or_else(|e| panic!("write {file}: {e}"));
    }
    println!("driver: in a user namespace of its own, the job's user and group as 0:0 there");
}

/// The hosts file the driver binds over /etc/hosts: the image's own, and a line that names
/// `name` at 127.0.0.1 while the name is given.
pub struct Hosts {
    file: PathBuf,
    name: String,
    with: String,
    without: String,
}

impl Hosts {
    /// Writes the hosts file in `dir`, naming `name`, and binds it over /etc/hosts.
    ///
    /// # Panics
    ///
    /// When the file cannot be written or bound.
    pub fn bind(dir: &Path, name: &str) -> Hosts {
        let without = fs::read_to_string(ETC_HOSTS).unwrap_or_default();
        let joint = if without.is_empty() || without.ends_with('\n') {
            ""
        } else {
            "\n"
        };
        let with = format!("{without}{joint}127.0.0.1 {name}\n");
        let file = dir.join("hosts");
        fs::write(&file, &with).unwrap_or_else(|e| panic!("write {}: {e}", file.display()));
        // The system call, not the mount program: the farm's image has none.
        mount(
            Some(file.as_path()),
            ETC_HOSTS,
            None::<&str>,
            MsFlags::MS_BIND,
            None::<&str>,
        )
        .unwrap_or_else(|e| panic!("bind {} over {ETC_HOSTS}: {e}", file.display()));
        let hosts = Hosts {
            file,
            name: name.to_owned(),
            with,
            without,
        };
        assert!(
            hosts.resolves(),
            "{name} does not resolve with the driver's hosts file bound over /etc/hosts"
        );
        hosts
    }

    /// Takes the name away: the file is rewritten in place (the bind holds the file, not its
    /// name) without the line. Holds that the name no longer resolves.
    ///
    /// # Errors
    ///
    /// When the name still resolves: the fault is not in place.
    pub fn forget(&self) -> Result<(), String> {
        self.write(&self.without);
        match self.resolves() {
            false => Ok(()),
            true => Err(format!(
                "{} still resolves with its line taken out of the hosts file",
                self.name
            )),
        }
    }

    /// Gives the name back.
    pub fn learn(&self) {
        self.write(&self.with);
    }

    fn write(&self, text: &str) {
        fs::write(&self.file, text)
            .unwrap_or_else(|e| panic!("write {}: {e}", self.file.display()));
    }

    /// Whether the name resolves in the driver's namespaces, the agent's too.
    fn resolves(&self) -> bool {
        std::net::ToSocketAddrs::to_socket_addrs(&(self.name.as_str(), 443))
            .is_ok_and(|mut found| found.next().is_some())
    }
}
