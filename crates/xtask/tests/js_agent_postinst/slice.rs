//! The postinst's step for the jobs' slice: on a host booted with systemd, `configure` has
//! systemd read the units again, so the slice's drop-in, which sets no memory limit, is what it
//! holds, and clears at runtime the `MemoryMax=` an older package's drop-in gave the running
//! slice. Run with the stand-in `systemctl` on the postinst's `PATH`, which logs each call.

use std::path::Path;

use super::crun_host::{SHIM, install_program, rule};
use super::{Rig, Run};

/// The call that has systemd read the units again.
const RELOAD: &str = "systemctl daemon-reload";
/// The call that clears the running slice's memory limit until the host restarts.
const CLEAR: &str = "systemctl set-property --runtime jobscheduler.slice MemoryMax=infinity";

impl Rig {
    /// The root as a host booted with systemd has it: `run/systemd/system`, which systemd makes
    /// at boot.
    fn booted(&self) {
        std::fs::create_dir_all(self.root.join("run/systemd/system")).expect("booted");
    }

    /// The stand-in `systemctl` on the postinst's `PATH`, answering `daemon-reload` with
    /// `reload` and the slice's `set-property` with `clear`.
    fn with_systemctl(&self, reload: u8, clear: u8) {
        install_program(Path::new(SHIM), &self.shim.join("systemctl"));
        let answers = std::fs::read_to_string(self.shim.join("answers")).expect("answers");
        let set = CLEAR.strip_prefix("systemctl ").expect("a systemctl call");
        let rules = [
            rule("systemctl", "daemon-reload", reload, "", &[]),
            rule("systemctl", set, clear, "", &[]),
        ];
        std::fs::write(
            self.shim.join("answers"),
            format!("{answers}{}\n", rules.join("\n")),
        )
        .expect("answers");
    }

    /// A configure on a booted host that says `stderr`, with the slice's two calls after the
    /// account's.
    fn cleared(&self, stderr: &str) -> Run {
        Run {
            code: 0,
            stderr: stderr.to_owned(),
            calls: vec![self.sysusers_call(), RELOAD.to_owned(), CLEAR.to_owned()],
        }
    }
}

/// Asserts that `configure` on a host booted with systemd reloads systemd's units and then
/// clears the running slice's `MemoryMax=` at runtime, in that order, says nothing and exits 0;
/// and that a second configure (a reinstall, the next upgrade) does both again, which changes
/// nothing on a slice that has no limit.
///
/// Catches an upgrade that installs the drop-in without a limit but leaves the 85% an older
/// package's drop-in wrote in the running slice's `memory.max`, where the kernel would go on
/// ending jobs at it until the host restarts.
#[test]
fn configure_on_a_booted_host_reloads_systemd_and_clears_the_slices_limit() {
    let rig = Rig::clean("slice-cleared");
    rig.booted();
    rig.with_systemctl(0, 0);
    assert_eq!(rig.run("configure"), rig.cleared(""));
    let _ = std::fs::remove_file(rig.shim.join("calls"));
    assert_eq!(rig.run("configure"), rig.cleared(""));
}

/// Asserts that a reload that fails, and a `set-property` that fails, each leave the install
/// going on: the other call is still made, standard error says what was not done, and the
/// postinst exits 0; and that a booted host without `systemctl` says so and exits 0.
///
/// Catches an install that fails over the slice (the agent's package then stays unconfigured on
/// a host whose limit a restart clears anyway), and a failed reload that skips the clear.
#[test]
fn a_failed_reload_clear_or_absent_systemctl_leaves_the_install_going_on() {
    let reload_failed = "js-agent: systemctl daemon-reload failed; systemd reads the units again at its next reload\n";
    let clear_failed = "js-agent: systemctl set-property --runtime jobscheduler.slice MemoryMax=infinity failed; the running slice keeps the memory limit an older package gave it until the host restarts\n";
    for (name, reload, clear, stderr) in [
        ("slice-reload-fails", 1, 0, reload_failed.to_owned()),
        ("slice-clear-fails", 0, 1, clear_failed.to_owned()),
        (
            "slice-both-fail",
            1,
            1,
            format!("{reload_failed}{clear_failed}"),
        ),
    ] {
        let rig = Rig::clean(name);
        rig.booted();
        rig.with_systemctl(reload, clear);
        assert_eq!(rig.run("configure"), rig.cleared(&stderr), "{name}");
    }

    let rig = Rig::clean("slice-no-systemctl");
    rig.booted();
    assert_eq!(
        rig.run("configure"),
        Run {
            code: 0,
            stderr: "js-agent: no systemctl to clear the memory limit of jobscheduler.slice\n"
                .to_owned(),
            calls: vec![rig.sysusers_call()],
        }
    );
}

/// Asserts that a root not booted with systemd (no `run/systemd/system`: an image being built, a
/// container, a `DPKG_ROOT` that is not the running host) gets no `systemctl` call, and that the
/// abort steps, which put a configured package back, make none either: only `configure` acts.
///
/// Catches a postinst that asks a systemd that does not run that root to change a slice, and one
/// that changes the running slice while dpkg undoes a failed upgrade.
#[test]
fn only_configure_on_a_booted_host_touches_the_slice() {
    let rig = Rig::clean("slice-not-booted");
    rig.with_systemctl(0, 0);
    assert_eq!(rig.run("configure"), rig.ok());
    for arg in ["abort-upgrade", "abort-deconfigure", "abort-remove"] {
        let rig = Rig::clean(&format!("slice-{arg}"));
        rig.booted();
        rig.with_systemctl(0, 0);
        assert_eq!(rig.run(arg), rig.ok(), "{arg}");
    }
}
