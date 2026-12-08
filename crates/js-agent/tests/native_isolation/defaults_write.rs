//! Whether the profile denied run A's defaults key: the sandbox refused the job's own
//! `defaults write` the creation of the account's preferences ([`defaults_write_denied`]).
//!
//! The job seeds a defaults key with `/usr/bin/defaults write`. Under the product profile, which
//! denies every file write outside the run (`(deny file-write*)`), `defaults` exits 1 with
//! `Could not write domain <domain>; exiting`, no permission error, so the log route
//! ([`look::resolve_seed`]) never reads the log for it. The log of a hosted Mac holds the denial:
//! `Sandbox: defaults(<pid>) deny(1) file-write-create <home>/Library`, where `<pid>` is that
//! `defaults` and `<home>/Library` is where its preferences go. Bound as every confirming line is
//! (the pid of the tool that failed, a pid the run printed) and to a write of the preferences
//! (`<home>/Library`, its `Preferences`, or a file below it), the line proves the profile
//! refused the key. The `/dev/dtracehelper` write every Apple tool is denied, or any other
//! denial of the same `defaults`, does not.

use super::job_creation;
use super::lines::Kind;
use super::look::{self, JobProcs};

/// The program run A's seed of a defaults key runs.
const DEFAULTS: &str = "/usr/bin/defaults";

/// What `defaults write` prints when it could not write the domain.
const NOT_WRITTEN: &str = "Could not write domain";

/// Whether `text` is run A's failure of a defaults key's `defaults write` ([`look::tool_failure`]
/// of `/usr/bin/defaults`, saying it could not write the domain), which the unified log may
/// confirm.
pub fn may_be_confirmed(kind: Kind, text: &str) -> bool {
    writer_pid(kind, text).is_some()
}

/// Whether `log`, the sandbox lines of the unified log for run A's window (none when it could
/// not be read), holds a denial of a file write of the preferences to the `defaults` whose
/// failure `text` is, for a defaults key `kind`, and `job` printed that pid.
pub fn defaults_write_denied(kind: Kind, text: &str, log: Option<&str>, job: &JobProcs) -> bool {
    let (Some(pid), Some(log)) = (writer_pid(kind, text), log) else {
        return false;
    };
    job.pids.contains(&pid)
        && log.lines().any(|line| {
            job_creation::denial_of(line).is_some_and(|(at, operation, target)| {
                at == pid && operation.starts_with("file-write") && is_preferences(target)
            })
        })
}

/// The pid of the `defaults` whose failure `text` is, when `kind` is a defaults key and the
/// tool said it could not write the domain; none otherwise.
fn writer_pid(kind: Kind, text: &str) -> Option<u32> {
    let writer = kind == Kind::Defaults
        && text.starts_with(&format!("{DEFAULTS} (pid "))
        && text.contains(NOT_WRITTEN);
    match writer {
        true => look::failed_tool_pid(text),
        false => None,
    }
}

/// Whether `target` is where a user's preferences are written: `<home>/Library`,
/// `<home>/Library/Preferences`, or a path below that.
fn is_preferences(target: &str) -> bool {
    target.ends_with("/Library")
        || target.ends_with("/Library/Preferences")
        || target.contains("/Library/Preferences/")
}

#[cfg(test)]
mod tests {
    use super::super::lines::{Line, Verdict};
    use super::super::token::Token;
    use super::*;

    /// The pids the hosted run printed: the job's own process, then its tools (5011 is the
    /// `defaults write`).
    fn job() -> JobProcs {
        JobProcs {
            pids: vec![5006, 5007, 5008, 5011, 5012],
        }
    }

    /// The failure of the `defaults write` with `pid`, as run A words it.
    fn defaults_failed(pid: u32) -> String {
        look::tool_failure(
            DEFAULTS,
            pid,
            Some(1),
            &format!(
                "2026-12-08 11:24:31.487 defaults[{pid}:26497] Could not write domain com.komira.iso.9041f223d57220e8; exiting"
            ),
            "",
        )
    }

    /// The `defaults` lines of the unified log of the hosted run, in log order.
    const HOSTED_LOG: &str = "\
2026-12-08 11:24:31.483 E  kernel[0:6781] [com.apple.sandbox.reporting:violation] Sandbox: defaults(5011) deny(1) file-write-data /dev/dtracehelper
2026-12-08 11:24:31.487 E  kernel[0:6781] [com.apple.sandbox.reporting:violation] Sandbox: defaults(5011) deny(1) file-write-create /private/var/x/homes/kbf-acct-1/Library
2026-12-08 11:24:31.490 E  kernel[0:6783] [com.apple.sandbox.reporting:violation] Sandbox: launchctl(5012) deny(1) file-write-data /dev/dtracehelper
";

    /// Asserts that the hosted run's own log confirms its defaults key: the `defaults write`
    /// exited 1 and the kernel denied that pid the creation of the account's `Library`; a
    /// duplicate report, the `Preferences` directory and a plist below it confirm too. Catches
    /// the profile's denial left as "proves nothing" because `defaults` prints no permission
    /// error.
    #[test]
    fn the_preferences_write_denial_of_the_seeds_defaults_confirms_it() {
        let text = defaults_failed(5011);
        assert!(may_be_confirmed(Kind::Defaults, &text));
        assert!(defaults_write_denied(
            Kind::Defaults,
            &text,
            Some(HOSTED_LOG),
            &job()
        ));
        for line in [
            "1 duplicate report for Sandbox: defaults(5011) deny(1) file-write-create /private/var/x/homes/kbf-acct-1/Library",
            "Sandbox: defaults(5011) deny(1) file-write-create /private/var/x/h/Library/Preferences",
            "Sandbox: defaults(5011) deny(1) file-write-data /private/var/x/h/Library/Preferences/com.komira.iso.9041f223d57220e8.plist",
        ] {
            assert!(
                defaults_write_denied(Kind::Defaults, &text, Some(line), &job()),
                "{line}"
            );
        }
    }

    /// Asserts that a preferences write denial confirms nothing unless its pid is the
    /// `defaults` that failed and the run printed it: not another tool of the job, not a
    /// bystander's `defaults`, not a pid the job never printed. Catches a confirmation by any
    /// process's denial.
    #[test]
    fn a_preferences_line_of_another_pid_confirms_nothing() {
        let line = "Sandbox: defaults(5011) deny(1) file-write-create /private/var/x/h/Library\n";
        let other = look::tool_failure(DEFAULTS, 5012, Some(1), NOT_WRITTEN, "");
        assert!(!defaults_write_denied(
            Kind::Defaults,
            &other,
            Some(line),
            &job()
        ));
        let bystander = "Sandbox: defaults(123) deny(1) file-write-create /Users/u/Library\n";
        assert!(!defaults_write_denied(
            Kind::Defaults,
            &defaults_failed(5011),
            Some(bystander),
            &job()
        ));
        assert!(!defaults_write_denied(
            Kind::Defaults,
            &defaults_failed(123),
            Some(bystander),
            &job()
        ));
        assert!(!defaults_write_denied(
            Kind::Defaults,
            &defaults_failed(5011),
            Some(line),
            &JobProcs::default()
        ));
    }

    /// Asserts that only a write of the preferences confirms: the `/dev/dtracehelper` write
    /// every Apple tool is denied, a write elsewhere, a read of `Library`, a path that only ends
    /// in a longer name, an allow line, a line with no target, and a missing or empty log confirm
    /// nothing. Catches a tool's incidental denial taken as the key's.
    #[test]
    fn only_a_write_of_the_preferences_confirms() {
        let text = defaults_failed(5011);
        for log in [
            "Sandbox: defaults(5011) deny(1) file-write-data /dev/dtracehelper\n",
            "Sandbox: defaults(5011) deny(1) file-write-create /private/tmp/x\n",
            "Sandbox: defaults(5011) deny(1) file-read-data /private/var/x/h/Library\n",
            "Sandbox: defaults(5011) deny(1) file-write-create /private/var/x/h/MyLibrary2\n",
            "Sandbox: defaults(5011) deny(1) file-write-create /private/var/x/h/Library/Caches\n",
            "Sandbox: defaults(5011) allow file-write-create /private/var/x/h/Library\n",
            "Sandbox: defaults(5011) deny(1) file-write-create\n",
            "defaults(5011) deny(1) file-write-create /private/var/x/h/Library\n",
            "",
        ] {
            assert!(
                !defaults_write_denied(Kind::Defaults, &text, Some(log), &job()),
                "{log}"
            );
        }
        assert!(!defaults_write_denied(Kind::Defaults, &text, None, &job()));
    }

    /// Asserts that only a defaults key's `defaults write` that could not write the domain is
    /// taken to the log: not another kind, not another tool with the same pid, not the
    /// `defaults read` of a key that was written (its failure does not say the domain was not
    /// written), not the read back that disagreed. Catches a key the job did write counted as
    /// denied, which would pass with isolation broken.
    #[test]
    fn only_a_failed_defaults_write_may_be_confirmed() {
        let log = Some(HOSTED_LOG);
        let text = defaults_failed(5011);
        for kind in [Kind::Keychain, Kind::LaunchAgent, Kind::HomeFile] {
            assert!(!may_be_confirmed(kind, &text), "{kind:?}");
            assert!(!defaults_write_denied(kind, &text, log, &job()), "{kind:?}");
        }
        let security = look::tool_failure("/usr/bin/security", 5011, Some(1), NOT_WRITTEN, "");
        let read = look::tool_failure(
            DEFAULTS,
            5011,
            Some(1),
            "The domain/default pair of (com.komira.iso.1, isolation) does not exist",
            "",
        );
        let readback = "wrote \"aa\" and read back \"bb\"";
        for other in [security.as_str(), read.as_str(), readback] {
            assert!(!may_be_confirmed(Kind::Defaults, other), "{other}");
            assert!(
                !defaults_write_denied(Kind::Defaults, other, log, &job()),
                "{other}"
            );
        }
    }

    /// Asserts that with the defaults key denied, the run is no longer missing it: a run whose
    /// every other kind is covered passes, and the same run with the key refused is
    /// PASS-WITH-UNEXERCISED for exactly that kind. Catches a denial that does not cover the
    /// kind.
    #[test]
    fn a_defaults_write_denial_covers_the_defaults_key() {
        let lines = |verdict| {
            Kind::ALL
                .into_iter()
                .map(|kind| match kind {
                    Kind::Defaults => Line::new(
                        verdict,
                        kind,
                        Token::from_bytes([1; 8]),
                        &defaults_failed(5011),
                    ),
                    _ => Line::new(Verdict::Seeded, kind, Token::from_bytes([2; 8]), "made"),
                })
                .collect::<Vec<Line>>()
        };
        assert_eq!(
            look::final_verdict(&lines(Verdict::Refused), 0, &[]),
            look::RunVerdict::PassWithUnexercised(vec![Kind::Defaults])
        );
        assert_eq!(
            look::final_verdict(&lines(Verdict::Denied), 0, &[]),
            look::RunVerdict::Pass
        );
    }
}
