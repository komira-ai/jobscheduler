//! The first install's package setup, part of `prepare`: on a systemd host with the crun runtime,
//! a first install (no `updater.previous_version`) of a native package release (the staged
//! `.deb` tree, `tree/`) makes what the package's postinst makes, then waits for what the host
//! must provide besides the package.
//!
//! 1. The accounts `jsjob` and `jsvm`: `systemd-sysusers` run on the package's sysusers file
//!    in the staged tree (`tree/usr/lib/sysusers.d/js-agent.conf`, the file the `.deb`
//!    installs as `/usr/lib/sysusers.d/js-agent.conf` and its postinst names), with
//!    `--root` when the host root is not `/`. It keeps an account that exists already. A
//!    staged tree without the file fails the step (`bad_artifact`).
//! 2. `jsjob`'s subordinate id ranges, by the postinst's rules ([`give_ranges`]): a range in
//!    each of `/etc/subuid` and `/etc/subgid` that has none, the same block in both; a range
//!    the host has is kept.
//! 3. What comes from outside the package, the first missing piece named, in this order: the
//!    distribution's `crun` at `/usr/bin/crun`, [`MIN_CRUN`](crun_host::MIN_CRUN) or newer
//!    (package `crun`); then `newuidmap` and `newgidmap` (package `uidmap`), each as the agent's
//!    start check of the crun runtime judges them for `jsjob` ([`crun_host::programs`]); then
//!    the paths and users of the host's neighbours the flags file names (the mount roots and
//!    mount providers, tierstore's mount on the farm, as `Env::neighbours` has the start's own
//!    refusal). The rest of the start check is not looked at (the scratch filesystem, the
//!    cgroup delegation of the package's unit, the AppArmor profile): it comes with or after
//!    the package's own install.
//!
//! A part that cannot be made, and a missing piece, defer the step (75, `host_setup_missing`,
//! class environment, the retry hint), naming it: no record is written and the host is not
//! cordoned, and hostkeeper orders the host again. What 1 and 2 made stays (it is the host's,
//! as the postinst's is: no step and no removal undoes it), and the next run finds it and
//! changes nothing. Each change passes a kill point first.
//!
//! The order is what breaks the cycle of a new host: tierstore's first install reads `jsjob`'s
//! ranges, and the agent cannot start before tierstore serves its mount root. So the accounts
//! and the ranges are made before any piece the host provides can defer this install: before
//! the neighbours check ([`neighbours_first`] leaves it to 3 here) and the host certificate's.
//! An update, and a first install the setup is not for, still defer on the neighbours before
//! anything is read or written.
//!
//! The setup is the host's in the coordinates of [`Env::host_root`](super::Env::host_root):
//! `/` on a machine; every path above is below it.

use std::path::{Path, PathBuf};

#[cfg(target_os = "linux")]
use js_contain::subids::IdFiles;

#[cfg(target_os = "linux")]
use crate::crun_host::{self, CrunHost, DISTRO_CRUN};
use crate::facts::CommandRunner;
use crate::update_hook::unit_files::sysusers_in;
use crate::update_hook::{Done, Manager, Params, Reason};

use super::prepare::deferred;
use super::subids::{JOB_USER, give_ranges};
use super::{Env, failure};

/// The program that makes the package's accounts from its sysusers file, as the postinst runs
/// it.
const SYSUSERS: &str = "systemd-sysusers";

/// The package's sysusers file in the staged release, when this step's first install sets the
/// package up (see the module header): `None` for an update, a launchd host, another runtime,
/// and an archive release.
pub(super) fn package(env: &Env<'_>, params: &Params) -> Option<PathBuf> {
    let first_crun = params.previous_version.is_none()
        && env.manager == Manager::Systemd
        && params.settings.runtime == "crun";
    first_crun
        .then(|| sysusers_in(&params.staged_release))
        .flatten()
}

/// The neighbours check, first, for an install the package setup is not for: the agent the
/// cutover would start refuses to start without them, so the step defers before anything is
/// read or written (see `prepare`, item 0).
pub(super) fn neighbours_first(env: &Env<'_>, params: &Params) -> Result<(), Done> {
    match env.neighbours {
        Some(problem) => Err(neighbours_missing(params, problem)),
        None => Ok(()),
    }
}

/// Makes the accounts and the ranges, then looks for what the host provides (see the module
/// header); `sysusers` is the staged package's sysusers file ([`package`]).
pub(super) fn set_up(env: &Env<'_>, params: &Params, sysusers: &Path) -> Result<(), Done> {
    if !sysusers.is_file() {
        return Err(failure(
            Reason::BadArtifact,
            format!(
                "{}: the staged package carries no sysusers file",
                sysusers.display()
            ),
        ));
    }
    let args = sysusers_args(env.host_root, sysusers);
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    env.ports.point();
    env.runner.run(SYSUSERS, &args).map_err(|why| {
        missing(
            params,
            format!(
                "{SYSUSERS} {}: {why}: the package's accounts are not made",
                args.join(" ")
            ),
        )
    })?;
    give_ranges(env.host_root, &|| env.ports.point())
        .map_err(|why| missing(params, why.to_string()))?;
    if let Some(piece) = first_lacking(env.host_root, env.runner) {
        return Err(waits(params, &piece));
    }
    match env.neighbours {
        Some(problem) => Err(waits(params, problem)),
        None => Ok(()),
    }
}

/// The arguments of [`SYSUSERS`]: `--root` when `root` is not `/` (as the postinst passes
/// `DPKG_ROOT`), then the sysusers file.
fn sysusers_args(root: &Path, sysusers: &Path) -> Vec<String> {
    let root_arg = (root != Path::new("/")).then(|| format!("--root={}", root.display()));
    root_arg
        .into_iter()
        .chain([sysusers.display().to_string()])
        .collect()
}

/// The first of `crun` and the id tools that the host below `root` lacks for the agent's start,
/// in the words of the start's own check (`crun_host::programs`), run for the job user.
#[cfg(target_os = "linux")]
fn first_lacking(root: &Path, runner: &dyn CommandRunner) -> Option<String> {
    let crun = under(root, Path::new(DISTRO_CRUN));
    let report = crun_host::programs(&crun, JOB_USER, &ids_and_tools(root), runner);
    report.missing.first().map(ToString::to_string)
}

/// Off Linux there is no crun runtime: the host lacks it. (A systemd host is a Linux host, so
/// the setup does not run here.)
#[cfg(not(target_os = "linux"))]
fn first_lacking(_: &Path, _: &dyn CommandRunner) -> Option<String> {
    Some("crun: the crun runtime runs on Linux alone".to_owned())
}

/// `path`, an absolute path of the host, below `root`.
#[cfg(target_os = "linux")]
fn under(root: &Path, path: &Path) -> PathBuf {
    root.join(path.strip_prefix("/").unwrap_or(path))
}

/// Where the crun check looks below `root`: its passwd and subordinate id files, and the system
/// program directories for the id tools.
#[cfg(target_os = "linux")]
fn ids_and_tools(root: &Path) -> CrunHost {
    let system = CrunHost::system();
    CrunHost {
        ids: IdFiles::in_dir(&under(root, Path::new("/etc"))),
        id_tool_dirs: system
            .id_tool_dirs
            .iter()
            .map(|dir| under(root, dir))
            .collect(),
        ..system
    }
}

/// The deferral of a part of the setup that cannot be made, `detail` naming it.
fn missing(params: &Params, detail: String) -> Done {
    deferred(params, Reason::HostSetupMissing, detail)
}

/// The deferral for `piece`, a piece the host must provide besides the package.
fn waits(params: &Params, piece: &str) -> Done {
    missing(
        params,
        format!(
            "{piece}: the agent's start refuses the host without it, so the first install waits \
             for it, with the package's accounts and {JOB_USER}'s subordinate ids made"
        ),
    )
}

/// The deferral of a `prepare` on a host that lacks a path or a user of its neighbours that the
/// host's flags name (`problem`, the refusal of the agent's own start check,
/// [`crate::platform::neighbours`]): exit 75, `host_setup_missing`, an environment matter, with
/// the retry hint. Nothing is read or written before it (see [`neighbours_first`]): the agent
/// this update would start would refuse to start, and so would the agent of the release it
/// replaces, on the same flags, which a `cutover` would have stopped. hostkeeper rolls the
/// deferral back (a rollback with no record has nothing to undo) and orders the host again, and
/// the update goes on once the neighbour is there.
fn neighbours_missing(params: &Params, problem: &str) -> Done {
    deferred(
        params,
        Reason::HostSetupMissing,
        format!(
            "{problem}: the agent does not start on the flags of {} without it, so the update \
             waits for it and nothing is stopped",
            params.flags_file.display()
        ),
    )
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::sysusers_args;
    #[cfg(target_os = "linux")]
    use super::under;

    /// Asserts the arguments of `systemd-sysusers`: the file alone on the host's own root, as
    /// the postinst runs it without `DPKG_ROOT`, and `--root` first below any other root.
    /// Catches a hook that passes a test's root on a machine, or none below a test's root.
    #[test]
    fn sysusers_is_given_a_root_only_when_it_is_not_slash() {
        let file = Path::new("/r/tree/usr/lib/sysusers.d/js-agent.conf");
        assert_eq!(
            sysusers_args(Path::new("/"), file),
            ["/r/tree/usr/lib/sysusers.d/js-agent.conf"]
        );
        assert_eq!(
            sysusers_args(Path::new("/scratch/host"), file),
            [
                "--root=/scratch/host",
                "/r/tree/usr/lib/sysusers.d/js-agent.conf"
            ]
        );
    }

    /// Asserts that a host path is taken below the root it is set up under, and is itself on
    /// the host's own root. Catches a crun check that looks at the machine's `/usr/bin/crun`
    /// below a test's root.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_host_path_is_taken_below_the_root() {
        assert_eq!(
            under(Path::new("/scratch/host"), Path::new("/usr/bin/crun")),
            Path::new("/scratch/host/usr/bin/crun")
        );
        assert_eq!(
            under(Path::new("/"), Path::new("/usr/bin/crun")),
            Path::new("/usr/bin/crun")
        );
    }
}
