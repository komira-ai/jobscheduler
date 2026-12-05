//! The profile text and the `sandbox-exec` argument vector.

use std::collections::BTreeSet;
use std::ffi::OsString;

use super::allow;
use super::apply::{InitError, SandboxInit};
use super::net::Net;
use super::policy::{Policy, ReadModel};

/// The program that applies a profile.
pub const SANDBOX_EXEC: &str = "/usr/bin/sandbox-exec";

/// Lines before every grant: allow everything, then take away what a run gets back only
/// narrowly. `job-creation` and `lsopen` are also in the floor: launchd refuses a job from
/// a sandboxed process regardless, and Launch Services would start an application outside
/// the sandbox.
///
/// System V IPC is not denied: on a hosted runner `(deny ipc-sysv-shm)` did not stop
/// `shmget`, so no rule is claimed, and the helper's reset removes a uid's System V
/// objects. Creating POSIX shared memory is denied in the floor, and so is creating a POSIX
/// named semaphore under any name but `multiprocessing`'s (see [`FLOOR`]).
const HEAD: [&str; 6] = [
    "(version 1)",
    "(allow default)",
    "(deny file-write*)",
    "(deny job-creation)",
    "(deny lsopen)",
    "(deny user-preference-write)",
];

/// Process visibility. Measured on a hosted runner: with this rule, with narrower ones
/// and with none, `pgrep` listed the same processes. These lines do not hide other
/// users' processes; the user boundary does that work, and a test of it needs two users.
const PROCESS_INFO: [&str; 2] = [
    "(deny process-info* (target others))",
    "(allow process-info* (target self) (target same-sandbox))",
];

/// Only the system log by path, never the unix-socket class: a class-wide allow reaches
/// the agent's own sockets.
const OFF_RULES: [&str; 2] = [
    "(deny network*)",
    "(allow network-outbound (literal \"/private/var/run/syslog\"))",
];

/// Any loopback connect, and listeners on loopback only.
const LOOPBACK_RULES: [&str; 2] = [
    "(allow network-inbound (local ip \"localhost:*\"))",
    "(allow network* (remote ip \"localhost:*\"))",
];

/// Name lookups: the resolver's socket by path. `mach-lookup` is not denied, so the
/// resolver's Mach service needs no rule.
const RESOLVER: &str = "(allow network-outbound (literal \"/private/var/run/mDNSResponder\"))";

/// Unix sockets below the run's own directory (the parameter `RUN`): binding one, accepting
/// on it and connecting to one. Emitted at [`Net::LoopbackUnix`] and [`Net::Remote`], after
/// the loopback rules and before the read denies' socket denies, so those still win below
/// `RUN`. The class is never allowed as a whole, only these paths.
const UNIX_RULES: [&str; 3] = [
    "(allow network-bind (local unix-socket (subpath (param \"RUN\"))))",
    "(allow network-inbound (local unix-socket (subpath (param \"RUN\"))))",
    "(allow network-outbound (remote unix-socket (subpath (param \"RUN\"))))",
];

/// Denied for every policy, emitted right before [`PROCESS_INFO`] and after the network
/// rules: mounting a file system anywhere. A policy with local mounts
/// ([`Policy::with_local_mounts`]) follows it with the grants of [`local_mount_rules`], so
/// a mount is allowed only where those name.
const MOUNT_DENY: &str = "(deny file-mount)";

/// The floor, emitted last and not removable: nothing in a policy reaches this constant.
/// Denied services: registering a mach name, creating a POSIX shared memory
/// object, creating a POSIX named semaphore under any name but `/mp-`,
/// creating a launchd job, opening an application through Launch Services, the
/// OS-owned protected stores, and what reaches an attached device (CoreDevice, `remoted`,
/// the `usbmuxd` socket). Mounting is denied just before the process-info rules
/// ([`MOUNT_DENY`]), not here, so that a policy with local mounts can allow it below its run
/// directory.
///
/// A POSIX shared memory object outlives every process of its user until it is unlinked
/// or the Mac restarts, and no interface of macOS lists the names, so the helper's reset
/// cannot find one to remove; the helper reuses uids, so the next run of the same uid
/// could open what a run left. A run therefore cannot create one: `shm_open` with
/// `O_CREAT` fails with `EPERM`. Opening an object that exists (the system's own, which
/// the notification centre's clients read) is still allowed.
///
/// A POSIX named semaphore outlives its processes the same way and is listed nowhere either,
/// so one a run left could be opened by the next run of the uid, by its name, until the Mac
/// restarts: a count and a name that cross from one run to the next. A run therefore creates
/// one only under the prefix `/mp-`; `sem_open` with `O_CREAT` of any other name fails with
/// `EPERM`. The prefix is CPython's: `multiprocessing` names each lock, semaphore, condition
/// and event it makes `/mp-` and eight random characters (`SemLock._make_name` in
/// `multiprocessing/synchronize.py`, from the `semprefix` `/mp` of
/// `multiprocessing/process.py`), and `concurrent.futures`' process pools make theirs through
/// it. Only the create is denied: opening a semaphore that exists, waiting on it, posting to
/// it and unlinking it stay allowed, so a process opens one its parent made, as a
/// `multiprocessing` child started by `spawn` (the default on macOS) does with its parent's
/// locks, and the resource tracker unlinks them.
///
/// What is left: a run that names its semaphore under the prefix can still leave one that the
/// next run of the uid opens by its name (a count, not data; in Python's own use the name has
/// eight random characters after the prefix and is unlinked when the lock is collected or the
/// program ends). Closing that too needs a uid no earlier run had (an account and a uid per run,
/// never reused), which the slot's fixed uid does not give. What breaks: a program that creates
/// a named semaphore under another name gets `EPERM` from `sem_open`, for example one using the
/// `posix_ipc` Python package, Boost.Interprocess's `named_semaphore`, or C, C++ or Rust code
/// that calls `sem_open` with a name of its own.
const FLOOR: [&str; 10] = [
    "(deny mach-register)",
    "(deny ipc-posix-shm-write-create)",
    "(deny ipc-posix-sem-create)",
    "(allow ipc-posix-sem-create (ipc-posix-name-prefix \"/mp-\"))",
    "(deny job-creation)",
    "(deny lsopen)",
    "(deny file-read* file-write* (subpath \"/private/var/protected/sfanalytics\") (subpath \"/private/var/protected/trustd/private\"))",
    "(deny mach-lookup (global-name-prefix \"com.apple.CoreDevice.\"))",
    "(deny mach-lookup (global-name-prefix \"com.apple.remoted\"))",
    "(deny network-outbound (literal \"/private/var/run/usbmuxd\"))",
];

/// The two operations that give a file a second name or a copy without reading it through
/// its own path: a hard link (`link`, `linkat`) and an APFS clone (`clonefile`). A read deny
/// matches paths, so a run that could link or clone a denied file into its run directory
/// would read it there under a path no deny names; every read-denied place (a read deny, a
/// homes root) therefore also denies these two. A link or a clone cannot cross volumes, so
/// the trees' mount, a volume of its own, needs no such rule.
const LINK_OPS: &str = "file-link file-clone";

/// Why a policy has no profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum BuildError {
    /// The policy asks for the allow read model and has no grants
    /// ([`Policy::allowing`]), so no macOS version's base set: it is refused rather than
    /// run under the open model.
    #[error("the allow read model needs its grants (Policy::allowing)")]
    AllowWithoutGrants,
}

/// A profile and the `-D` parameters it refers to. Every path of the policy is a
/// parameter, named by the builder and referenced as `(param "NAME")`; no path text is
/// part of the profile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Profile {
    text: String,
    params: Vec<(String, String)>,
}

impl Profile {
    /// The profile of `policy`, in a fixed order: version and `(allow default)`; the
    /// write denies; the write grants (the run directory, the user's folder entry,
    /// `/dev/null` and `/dev/fd`); when the policy has homes roots
    /// ([`Narrowing::deny_homes`](super::Narrowing::deny_homes)), a read deny of each root,
    /// then a read grant of the run's own home (the directory just below the deepest root
    /// that holds the run directory) and a metadata grant on it and its ancestors (so the
    /// run's own home stays readable and a path walk reaches it); the
    /// trees on a mount (an exec deny, an executable-mapping
    /// deny and a read deny of the mount's root, then for each tree a read grant and a
    /// metadata grant on the tree and its ancestors, so a path walk reaches it); when the
    /// policy has homes roots, a deny of hard links and clones (`file-link file-clone`) from
    /// each root and a grant of both in the run's own home; the read denies, each with a
    /// write deny and a hard-link and clone deny of the same path (a read-denied path inside
    /// a granted directory is not writable either, and a run cannot give a denied file a
    /// name or a copy no deny matches); the
    /// write protection of inputs; the mount grants (for each mount a read grant of its
    /// path, a metadata grant on the path and its ancestors, for a read-write mount
    /// a write grant, and a hard-link and clone grant), then the exec denies of the mounts that are `no_exec`, after every
    /// grant so no grant reopens them; the network (with the run's host ports at `Off` and
    /// `Ports`, [`Policy::with_host_ports`]); a deny of unix-socket connect and bind
    /// under each read-denied path (after the network rules, so no network allow
    /// reaches the agent's sockets); the mount deny, and for a policy with local mounts
    /// ([`Policy::with_local_mounts`]) the mount grant below the run directory followed by
    /// the mount denies at the run directory itself, at each read deny and at each input;
    /// process info; the floor.
    ///
    /// The network rules of [`Net::LoopbackUnix`] and [`Net::Remote`] include the run's
    /// Unix-socket rules, right after the loopback rules, so the read denies' socket denies
    /// that follow still close a denied path below the run directory.
    ///
    /// A later rule wins, so the floor beats everything before it.
    ///
    /// Under [`ReadModel::Allow`] the reads are an allow-list: after the write grants (and
    /// the homes' rules) come the default read deny, the names of the ancestors of every granted place, the base
    /// set of the macOS version, the run's places, the pinned trees, the Xcode and the
    /// kinds, then a deny of each setuid file; the homes' link and clone rules, the read denies and everything after
    /// them are as in the open model.
    ///
    /// # Errors
    /// [`BuildError::AllowWithoutGrants`] for an allow-model policy that was not given
    /// its grants.
    pub fn for_policy(policy: &Policy) -> Result<Self, BuildError> {
        if policy.read_model() == ReadModel::Allow && policy.allow().is_none() {
            return Err(BuildError::AllowWithoutGrants);
        }
        Ok(Self::render(policy))
    }

    /// The profile of `policy`, which the caller has checked: a policy of the allow model
    /// has its grants.
    pub(super) fn render(policy: &Policy) -> Self {
        let mut lines: Vec<String> = Vec::new();
        let mut params: Vec<(String, String)> = Vec::new();
        push_all(&mut lines, &HEAD);

        let mut grant = String::from("(allow file-write* (subpath (param \"RUN\"))");
        params.push(("RUN".to_owned(), policy.run().as_str().to_owned()));
        if let Some(entry) = policy.uid_entry() {
            grant.push_str(" (subpath (param \"UENTRY\"))");
            params.push(("UENTRY".to_owned(), entry.as_str().to_owned()));
        }
        grant.push_str(" (literal \"/dev/null\") (subpath \"/dev/fd\"))");
        lines.push(grant);
        home_rules(policy, &mut lines, &mut params);
        if let Some(allow) = policy.allow() {
            allow::reads(allow, policy.uid_entry(), &mut lines, &mut params);
        }
        tree_rules(policy, &mut lines, &mut params);
        home_link_rules(policy, &mut lines);

        for (i, path) in policy.read_denies().iter().enumerate() {
            lines.push(format!("(deny file-read* (subpath (param \"RD_{i}\")))"));
            lines.push(format!("(deny file-write* (subpath (param \"RD_{i}\")))"));
            lines.push(format!("(deny {LINK_OPS} (subpath (param \"RD_{i}\")))"));
            params.push((format!("RD_{i}"), path.as_str().to_owned()));
        }
        for (i, path) in policy.inputs().iter().enumerate() {
            lines.push(format!("(deny file-write* (subpath (param \"IN_{i}\")))"));
            params.push((format!("IN_{i}"), path.as_str().to_owned()));
        }

        mount_rules(policy, &mut lines, &mut params);

        net_rules(policy, &mut lines);
        for i in 0..policy.read_denies().len() {
            lines.push(format!(
                "(deny network-outbound (remote unix-socket (subpath (param \"RD_{i}\"))))"
            ));
            lines.push(format!(
                "(deny network-bind (local unix-socket (subpath (param \"RD_{i}\"))))"
            ));
        }
        lines.push(MOUNT_DENY.to_owned());
        if policy.local_mounts() {
            local_mount_rules(policy, &mut lines);
        }
        push_all(&mut lines, &PROCESS_INFO);
        push_all(&mut lines, &FLOOR);

        let mut text = lines.join("\n");
        text.push('\n');
        Self { text, params }
    }

    /// The profile text.
    #[must_use]
    pub fn text(&self) -> &str {
        &self.text
    }

    /// The `-D` parameters, name and value, in the order they are passed.
    #[must_use]
    pub fn params(&self) -> &[(String, String)] {
        &self.params
    }

    /// The text and the parameters as the C strings an in-process apply takes.
    ///
    /// # Errors
    /// An [`InitError`] for a NUL byte; a profile of this builder holds none (its text is
    /// constants and parameter names, and an [`AbsPath`](super::AbsPath) refuses NUL), so
    /// the error is the check, not an expected outcome.
    pub fn sandbox_init(&self) -> Result<SandboxInit, InitError> {
        SandboxInit::new(&self.text, &self.params)
    }

    /// The full command: `sandbox-exec`, a `-D NAME=value` pair per parameter, `-p` and
    /// the profile, then `program` and its `args`. `program` is absolute (an [`AbsPath`](super::AbsPath)
    /// or a [`ToolPath`](super::ToolPath)'s path), so `sandbox-exec` does not search `PATH`.
    #[must_use]
    pub fn argv(&self, program: impl AsRef<str>, args: &[OsString]) -> Vec<OsString> {
        let mut argv = vec![OsString::from(SANDBOX_EXEC)];
        for (name, value) in &self.params {
            argv.push(OsString::from("-D"));
            argv.push(OsString::from(format!("{name}={value}")));
        }
        argv.push(OsString::from("-p"));
        argv.push(OsString::from(self.text.as_str()));
        argv.push(OsString::from(program.as_ref()));
        argv.extend(args.iter().cloned());
        argv
    }
}

fn push_all(lines: &mut Vec<String>, rules: &[&str]) {
    for rule in rules {
        lines.push((*rule).to_owned());
    }
}

/// The homes' read denies, then the reads of the run's own home and the metadata of its
/// ancestors, granted back (the own home is a parameter, `OWN`): they precede every other read rule, so each later grant opens what it names
/// and each read deny closes what it names. Nothing for a policy without homes roots.
fn home_rules(policy: &Policy, lines: &mut Vec<String>, params: &mut Vec<(String, String)>) {
    if policy.homes().is_empty() {
        return;
    }
    for (i, home) in policy.homes().iter().enumerate() {
        params.push((format!("HM_{i}"), home.as_str().to_owned()));
        lines.push(format!("(deny file-read* (subpath (param \"HM_{i}\")))"));
    }
    params.push(("OWN".to_owned(), policy.own_home().to_owned()));
    lines.push("(allow file-read* (subpath (param \"OWN\")))".to_owned());
    lines.push("(allow file-read-metadata (path-ancestors (param \"OWN\")))".to_owned());
}

/// The homes' link and clone denies, then the own home's grant of both (so a run still links
/// and clones within its own run directory): see [`LINK_OPS`]. Nothing for a policy without
/// homes roots. They follow every read rule of the homes and the trees and precede the read
/// denies, whose own link and clone denies close a denied place inside the own home again.
fn home_link_rules(policy: &Policy, lines: &mut Vec<String>) {
    if policy.homes().is_empty() {
        return;
    }
    for i in 0..policy.homes().len() {
        lines.push(format!("(deny {LINK_OPS} (subpath (param \"HM_{i}\")))"));
    }
    lines.push(format!("(allow {LINK_OPS} (subpath (param \"OWN\")))"));
}

/// The trees on the shared mount: nothing below the root is run or mapped executable (a
/// tree is read, never executed: the read grants below would otherwise let a run execute
/// what it reads, since the profile allows by default), no read below the root, then each
/// tree's reads and the metadata of the tree and its ancestors (the root's included, so a
/// walk can pass it but not list it).
fn tree_rules(policy: &Policy, lines: &mut Vec<String>, params: &mut Vec<(String, String)>) {
    let Some(trees) = policy.trees() else {
        return;
    };
    params.push(("MOUNT".to_owned(), trees.root().as_str().to_owned()));
    lines.push("(deny process-exec* (subpath (param \"MOUNT\")))".to_owned());
    lines.push("(deny file-map-executable (subpath (param \"MOUNT\")))".to_owned());
    lines.push("(deny file-read* (subpath (param \"MOUNT\")))".to_owned());
    for (i, tree) in trees.trees().iter().enumerate() {
        params.push((format!("MT_{i}"), tree.as_str().to_owned()));
        lines.push(format!("(allow file-read* (subpath (param \"MT_{i}\")))"));
        lines.push(format!(
            "(allow file-read-metadata (path-ancestors (param \"MT_{i}\")))"
        ));
    }
}

/// The grants of the run's mounts, then the exec denies of the `no_exec` ones. The metadata
/// grant names the path and every ancestor (a denied mount root above it stays unreadable
/// and unlistable, but `realpath` and `getcwd` can walk through it). Each mount also gets
/// hard links and clones back ([`LINK_OPS`]): a mount below a read-denied root (the runtime
/// denies the mount roots) would otherwise lose them, and a grant reopens only what it
/// already lets the run read.
fn mount_rules(policy: &Policy, lines: &mut Vec<String>, params: &mut Vec<(String, String)>) {
    for (i, mount) in policy.mounts().iter().enumerate() {
        params.push((format!("GR_{i}"), mount.path.as_str().to_owned()));
        lines.push(format!("(allow file-read* (subpath (param \"GR_{i}\")))"));
        lines.push(format!(
            "(allow file-read-metadata (path-ancestors (param \"GR_{i}\")))"
        ));
        if mount.write {
            lines.push(format!("(allow file-write* (subpath (param \"GR_{i}\")))"));
        }
        lines.push(format!("(allow {LINK_OPS} (subpath (param \"GR_{i}\")))"));
    }
    for (i, mount) in policy.mounts().iter().enumerate() {
        if mount.no_exec {
            lines.push(format!("(deny process-exec* (subpath (param \"GR_{i}\")))"));
            lines.push(format!(
                "(deny file-map-executable (subpath (param \"GR_{i}\")))"
            ));
        }
    }
}

/// The network rules of the policy's level, with its host ports ([`Policy::with_host_ports`])
/// where the level filters loopback (`Off` and `Ports`): a single loopback port each, the
/// level's and the host ports together, lowest first and each once.
fn net_rules(policy: &Policy, lines: &mut Vec<String>) {
    let host_ports = policy
        .host_ports()
        .into_iter()
        .flat_map(|ports| ports.iter());
    match policy.net() {
        Net::On => {}
        Net::Off => {
            push_all(lines, &OFF_RULES);
            loopback_ports(host_ports, lines);
        }
        Net::Ports(ports) => {
            push_all(lines, &OFF_RULES);
            loopback_ports(ports.iter().chain(host_ports), lines);
        }
        Net::Loopback => {
            push_all(lines, &OFF_RULES);
            push_all(lines, &LOOPBACK_RULES);
        }
        Net::LoopbackUnix => {
            push_all(lines, &OFF_RULES);
            push_all(lines, &LOOPBACK_RULES);
            push_all(lines, &UNIX_RULES);
        }
        Net::Remote(ports) => {
            push_all(lines, &OFF_RULES);
            push_all(lines, &LOOPBACK_RULES);
            push_all(lines, &UNIX_RULES);
            for port in ports.iter() {
                lines.push(format!(
                    "(allow network-outbound (remote tcp \"*:{port}\"))"
                ));
            }
            lines.push(RESOLVER.to_owned());
        }
    }
}

/// The mount rules of a policy with local mounts, after [`MOUNT_DENY`]: a grant for
/// everything below the run directory, then a deny for the run directory itself (so a
/// mount is strictly below it), for each read-denied path and for each input (so a mount
/// reopens no place a deny closes). A later rule wins, so each deny beats the grant. Which
/// file system is mounted is not a matter of the profile; macOS lets a non-root user mount
/// only on a directory it owns.
fn local_mount_rules(policy: &Policy, lines: &mut Vec<String>) {
    lines.push("(allow file-mount (subpath (param \"RUN\")))".to_owned());
    lines.push("(deny file-mount (literal (param \"RUN\")))".to_owned());
    for i in 0..policy.read_denies().len() {
        lines.push(format!("(deny file-mount (subpath (param \"RD_{i}\")))"));
    }
    for i in 0..policy.inputs().len() {
        lines.push(format!("(deny file-mount (subpath (param \"IN_{i}\")))"));
    }
}

/// One rule per loopback port of `ports`, lowest first and each once.
fn loopback_ports(ports: impl Iterator<Item = u16>, lines: &mut Vec<String>) {
    for port in ports.collect::<BTreeSet<u16>>() {
        lines.push(format!("(allow network* (remote ip \"localhost:{port}\"))"));
    }
}
