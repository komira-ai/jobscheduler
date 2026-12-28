//! The image's test, a build action of `//images/vm-guest:test`. It reads the built image and
//! passes only when all of these hold, naming every one that does not:
//!
//! 1. The built kernel's `.config` sets every option of the fragment to the fragment's value
//!    ([`crate::kconfig::unmet`]).
//! 2. The built kernel has built in what the job agent's egress ruleset uses
//!    ([`crate::nft::unmet`]).
//! 3. The image directory holds exactly `vmlinux`, `rootfs.ext4` and `manifest.json`, and the
//!    manifest names the two files by their SHA-256 and size ([`crate::manifest::verify`]).
//! 4. The reference the image target gives (`<name>@sha256:<hex>`) is the manifest's name and
//!    the SHA-256 of the manifest's bytes.
//! 5. The guest agent's unit, read out of `rootfs.ext4` with `debugfs`, starts the agent with
//!    the flag the Linux guest needs (`--root-guest`).
//!
//! On a pass it writes its marker file; a failed test writes none, so the action is red.

use std::fs;
use std::path::PathBuf;

use crate::exec::Exec;
use crate::manifest::{self, ROOTFS};
use crate::rootfs::{debugfs_errors, debugfs_request};
use crate::{Error, io, kconfig, nft};

/// One run of the test.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Spec {
    /// The image directory.
    pub image: PathBuf,
    /// The file holding the image's reference.
    pub reference: PathBuf,
    /// The built kernel's `.config`.
    pub config: PathBuf,
    /// The image's fragment.
    pub fragment: PathBuf,
    /// The job agent's egress ruleset, as nftables text.
    pub ruleset: PathBuf,
    /// The directory holding e2fsprogs's files (a `deb-tree`).
    pub e2fsprogs: PathBuf,
    /// The path of the guest agent's unit in the root file system.
    pub unit: String,
    /// The flag its `ExecStart=` must pass.
    pub flag: String,
    /// The marker written on a pass.
    pub marker: PathBuf,
}

/// Whether a unit file's text passes `flag` to its program: an `ExecStart=` line holds it as a
/// word of its own.
#[must_use]
pub fn starts_with_flag(unit: &str, flag: &str) -> bool {
    unit.lines()
        .filter_map(|l| l.trim().strip_prefix("ExecStart="))
        .any(|line| line.split_whitespace().any(|word| word == flag))
}

/// Runs the test, reading the unit through `exec`.
///
/// # Errors
///
/// [`Error::Check`] naming every condition that does not hold; [`Error::Io`] when an input
/// cannot be read or the marker written; [`Error::Failed`] when debugfs fails.
pub fn run(spec: &Spec, exec: &mut dyn Exec) -> Result<(), Error> {
    let read =
        |path: &PathBuf| fs::read_to_string(path).map_err(io(format!("read {}", path.display())));
    let mut wrong = Vec::new();

    let fragment = kconfig::fragment(&spec.fragment.display().to_string(), &read(&spec.fragment)?)?;
    let config = read(&spec.config)?;
    let unmet = kconfig::unmet(&fragment, &config);
    if !unmet.is_empty() {
        wrong.push(format!(
            "the built kernel config does not set: {}",
            unmet.join(", ")
        ));
    }

    let needs = nft::needs(&spec.ruleset.display().to_string(), &read(&spec.ruleset)?)?;
    let unmet = nft::unmet(&needs, &config);
    if !unmet.is_empty() {
        wrong.push(format!(
            "the built kernel cannot load the egress ruleset: {}",
            unmet.join("; ")
        ));
    }

    match manifest::verify(&spec.image) {
        Ok((_, reference)) => {
            let given = read(&spec.reference)?;
            if given.trim_end() != reference {
                wrong.push(format!(
                    "the image target names {:?}, but its manifest makes it {reference:?}",
                    given.trim_end()
                ));
            }
        }
        Err(Error::Check(why)) => wrong.push(why),
        Err(other) => return Err(other),
    }

    let request = format!("cat {}", spec.unit);
    let out = exec.run(&debugfs_request(
        &spec.e2fsprogs,
        &request,
        &spec.image.join(ROOTFS),
    ))?;
    let failed = debugfs_errors(&out.stderr);
    if !failed.is_empty() {
        wrong.push(format!(
            "{ROOTFS} has no readable {}: {}",
            spec.unit,
            failed.join("; ")
        ));
    } else if !starts_with_flag(&String::from_utf8_lossy(&out.stdout), &spec.flag) {
        wrong.push(format!(
            "{} in {ROOTFS} does not start the agent with {}",
            spec.unit, spec.flag
        ));
    }

    if !wrong.is_empty() {
        return Err(Error::Check(wrong.join("\n")));
    }
    fs::write(&spec.marker, "passed\n").map_err(io(format!("write {}", spec.marker.display())))
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use js_testkit::dir::TestDir;

    use super::*;
    use crate::exec::{Cmd, Output};

    /// Answers `debugfs -R "cat <unit>"` with `stdout` and `stderr`, checking it reads the image's
    /// root file system and asks for the unit.
    struct Debugfs {
        stdout: &'static str,
        stderr: &'static str,
        image: PathBuf,
    }

    impl Exec for Debugfs {
        fn run(&mut self, cmd: &Cmd) -> Result<Output, Error> {
            assert_eq!(cmd.args[1], "cat /etc/systemd/system/kbf-guest.service");
            assert_eq!(Path::new(&cmd.args[2]), self.image.join(ROOTFS));
            Ok(Output {
                stdout: self.stdout.as_bytes().to_vec(),
                stderr: self.stderr.as_bytes().to_vec(),
            })
        }
    }

    const UNIT: &str =
        "[Service]\nExecStart=/usr/local/bin/kbf-guest serve --root-guest --inputs /inputs\n";

    /// A built config with what the ruleset of [`setup`] uses, and one of the fragment's options.
    const BUILT: &str = "CONFIG_A=y\nCONFIG_NF_TABLES=y\nCONFIG_NF_TABLES_INET=y\n";

    fn setup(dir: &Path) -> Spec {
        let kernel = dir.join("k");
        let rootfs = dir.join("r");
        fs::write(&kernel, b"ELF").expect("kernel");
        fs::write(&rootfs, b"ext4").expect("rootfs");
        let image = dir.join("image");
        let reference = manifest::write("blackbox", &kernel, &rootfs, &image).expect("image");
        fs::write(dir.join("ref"), format!("{reference}\n")).expect("ref");
        fs::write(dir.join("fragment"), "CONFIG_A=y\nCONFIG_B=y\n").expect("fragment");
        fs::write(dir.join("ruleset"), "add table inet t\n").expect("ruleset");
        fs::write(dir.join("config"), format!("CONFIG_B=y\n{BUILT}")).expect("config");
        Spec {
            image,
            reference: dir.join("ref"),
            config: dir.join("config"),
            fragment: dir.join("fragment"),
            ruleset: dir.join("ruleset"),
            e2fsprogs: dir.join("e2fs"),
            unit: "/etc/systemd/system/kbf-guest.service".into(),
            flag: "--root-guest".into(),
            marker: dir.join("passed"),
        }
    }

    fn debugfs(spec: &Spec, stdout: &'static str, stderr: &'static str) -> Debugfs {
        Debugfs {
            stdout,
            stderr,
            image: spec.image.clone(),
        }
    }

    /// Catches a flag found inside another word, after `#`, or outside `ExecStart=`.
    #[test]
    fn the_flag_is_a_word_of_an_exec_start_line() {
        assert!(starts_with_flag(UNIT, "--root-guest"));
        assert!(starts_with_flag(
            "  ExecStart=/x --root-guest\n",
            "--root-guest"
        ));
        for unit in [
            "ExecStart=/x --root-guest-not\n",
            "# ExecStart=/x --root-guest\n",
            "ExecStartPre=/x --root-guest\n",
            "Description=--root-guest\n",
        ] {
            assert!(!starts_with_flag(unit, "--root-guest"), "{unit}");
        }
    }

    /// Catches a test that fails a good image or forgets its marker.
    #[test]
    fn a_good_image_passes_and_writes_the_marker() {
        let dir = TestDir::under(std::env::temp_dir(), "check-pass");
        let s = setup(&dir);
        run(&s, &mut debugfs(&s, UNIT, "debugfs 1.47.0\n")).expect("pass");
        assert_eq!(fs::read_to_string(&s.marker).expect("marker"), "passed\n");
    }

    /// Catches a test that stops at the first failure (each would need a run of its own to be
    /// seen), and one that passes a kernel without a fragment option or without what the egress
    /// ruleset uses, a changed root file system, a reference that is not the manifest's digest,
    /// or a unit without the flag.
    #[test]
    fn every_failure_is_named_and_no_marker_is_written() {
        let dir = TestDir::under(std::env::temp_dir(), "check-fail");
        let s = setup(&dir);
        fs::write(&s.config, format!("CONFIG_B=m\n{BUILT}")).expect("config");
        fs::write(
            &s.ruleset,
            "add table inet t\nadd rule inet t c masquerade\n",
        )
        .expect("ruleset");
        fs::write(s.image.join(ROOTFS), b"changed").expect("rootfs");
        let err = run(
            &s,
            &mut debugfs(
                &s,
                "[Service]\nExecStart=/usr/local/bin/kbf-guest serve\n",
                "",
            ),
        )
        .expect_err("fails");
        let text = err.to_string();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 4, "{text}");
        assert_eq!(
            lines[0],
            "the built kernel config does not set: CONFIG_B: wanted y, built m"
        );
        assert_eq!(
            lines[1],
            "the built kernel cannot load the egress ruleset: CONFIG_NFT_MASQ: wanted y, built absent, for `add rule inet t c masquerade`"
        );
        assert!(
            lines[2].starts_with("rootfs.ext4: manifest.json says sha256 "),
            "{text}"
        );
        assert_eq!(
            lines[3],
            "/etc/systemd/system/kbf-guest.service in rootfs.ext4 does not start the agent with --root-guest"
        );
        assert!(!s.marker.exists());

        let dir = TestDir::under(std::env::temp_dir(), "check-ref");
        let s = setup(&dir);
        fs::write(&s.reference, "blackbox@sha256:00\n").expect("ref");
        let err = run(&s, &mut debugfs(&s, "", "debugfs 1.47.0\n/etc/systemd/system/kbf-guest.service: File not found by ext2_lookup\n")).expect_err("ref");
        let text = err.to_string();
        assert!(text.starts_with("the image target names \"blackbox@sha256:00\", but its manifest makes it \"blackbox@sha256:"), "{text}");
        assert!(
            text.ends_with("\nrootfs.ext4 has no readable /etc/systemd/system/kbf-guest.service: /etc/systemd/system/kbf-guest.service: File not found by ext2_lookup"),
            "{text}"
        );
    }

    /// Catches a test that goes on without an input, or reports a passing run whose marker
    /// could not be written.
    #[test]
    fn missing_inputs_and_an_unwritable_marker_are_errors() {
        let dir = TestDir::under(std::env::temp_dir(), "check-io");
        let mut s = setup(&dir);
        s.marker = dir.join("absent/passed");
        let err = run(&s, &mut debugfs(&s, UNIT, "")).expect_err("marker");
        assert!(err.to_string().starts_with("write "), "{err}");
        fs::remove_file(&s.reference).expect("remove");
        let err = run(&s, &mut debugfs(&s, UNIT, "")).expect_err("reference");
        assert!(err.to_string().starts_with("read "), "{err}");
        fs::remove_file(s.image.join(manifest::MANIFEST)).expect("remove");
        let err = run(&s, &mut debugfs(&s, UNIT, "")).expect_err("manifest");
        assert!(err.to_string().starts_with("read "), "{err}");
        fs::write(&s.ruleset, "").expect("ruleset");
        let err = run(&s, &mut debugfs(&s, UNIT, "")).expect_err("no table");
        assert_eq!(
            err.to_string(),
            format!("{}: it has no table", s.ruleset.display())
        );
        fs::remove_file(&s.ruleset).expect("remove");
        let err = run(&s, &mut debugfs(&s, UNIT, "")).expect_err("ruleset");
        assert!(err.to_string().starts_with("read "), "{err}");
        fs::remove_file(&s.config).expect("remove");
        let err = run(&s, &mut debugfs(&s, UNIT, "")).expect_err("config");
        assert!(err.to_string().starts_with("read "), "{err}");
    }
}
