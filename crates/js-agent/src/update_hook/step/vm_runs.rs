//! The VM runs of a Linux host whose flags turn the VM backend on (`Env::vms`), for `prepare`'s
//! choice between a hand-over and a drain.
//!
//! An agent never adopts a VM run: it destroys what it finds of one at its start. So a hand-over
//! has to end every VM run first, and what an update can do depends on the agent it stops, the
//! previous release's, and on whether a VM run runs:
//!
//! - no VM run runs: nothing is in the way, whatever that agent is;
//! - the agent lists `vm-stop` on its `stops:` line: `cutover` asks it to stop its VM runs (the
//!   server runs them again) and it hands the container runs over;
//! - a VM run runs, or whether one does cannot be told, and the agent does not list the word: it
//!   would wait for the VM run for as long as that runs, or (an agent from before `vm-handover`)
//!   leave it to be destroyed. The update drains the host.
//!
//! A VM run is found by its lease cgroup, `vm-<run id>`, which the agent makes in the `actions`
//! cgroup of its unit before the VM starts and removes once the VM is destroyed
//! (`docs/design/vm-leases-linux.md`, 2.3). The look is made once, when `prepare` decides: a VM
//! run that starts after it on an agent without `vm-stop` is waited for by that agent, within the
//! bound of `cutover`'s stop, and no container run is stopped for it.

use std::fs::DirEntry;
use std::io::{self, ErrorKind};

use crate::update_hook::SYSTEMCTL;
use crate::vm::lease::LEASE_PREFIX;

use super::Env;

/// The word of an agent that stops its VM runs, and no other, at a hand-over whose request asks
/// for it (see [`crate::lifecycle::handover`]).
const VM_STOP_WORD: &str = "vm-stop";

/// Where the cgroup version 2 file system is mounted, below `Env::host_root`.
const CGROUP_MOUNT: &str = "sys/fs/cgroup";

/// The cgroup of the agent's unit that holds the lease of every run
/// (`js_contain::delegate::ACTIONS`, which only the Linux build has).
const ACTIONS: &str = "actions";

/// Why an update drains the host for a VM run.
pub(super) const DRAINS: &str = "the host's flags turn the VM backend on (`--vm-driver`), or its \
     flags file cannot be read, and a VM run runs on it (or whether one does cannot be told), \
     which an agent never adopts and which the previous release's agent does not stop at a \
     hand-over (no `vm-stop` on its `stops:` line)";

/// Whether a VM run keeps the host of `unit` from handing its runs over: the VM backend is on, the
/// previous agent, whose `stops:` words are `previous`, does not stop its VM runs at a hand-over,
/// and one may run.
pub(super) fn in_the_way(env: &Env<'_>, unit: &str, previous: &[String]) -> bool {
    let stops = previous.iter().any(|word| word == VM_STOP_WORD);
    env.vms && !stops && may_run(env, unit)
}

/// Whether a VM run may run in the agent's `unit`: a lease of one is there, or whether one is
/// cannot be told. A unit with no cgroup runs no agent, and one with no `actions` cgroup holds no
/// lease.
fn may_run(env: &Env<'_>, unit: &str) -> bool {
    let asked = ["show", "--property=ControlGroup", "--value", unit];
    let Ok(printed) = env.runner.run(SYSTEMCTL, &asked) else {
        return true;
    };
    let cgroup = printed.trim();
    if cgroup.is_empty() {
        return false;
    }
    let Some(below) = cgroup.strip_prefix('/') else {
        return true;
    };
    let mount = env.host_root.join(CGROUP_MOUNT);
    match mount.join(below).join(ACTIONS).read_dir() {
        Ok(mut entries) => entries.any(is_vm_lease),
        Err(why) => why.kind() != ErrorKind::NotFound,
    }
}

/// Whether `entry` of the `actions` cgroup is the lease of a VM run, or cannot be read.
fn is_vm_lease(entry: io::Result<DirEntry>) -> bool {
    entry.map_or(true, |entry| {
        let name = entry.file_name();
        name.as_encoded_bytes().starts_with(LEASE_PREFIX.as_bytes()) && entry.path().is_dir()
    })
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    /// Asserts that the hook looks for the leases in the cgroup the agent makes them in. Catches
    /// a rename of the one that would hide every VM run from the hook.
    #[test]
    fn the_leases_are_looked_for_where_the_agent_makes_them() {
        assert_eq!(super::ACTIONS, js_contain::delegate::ACTIONS);
    }
}
