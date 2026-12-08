//! Whether the profile denied run A's launch agent: the sandbox refused the job's own
//! `launchctl` the operation `job-creation` ([`job_creation_denied`]).
//!
//! The product profile has `(deny job-creation)`. launchd does not answer that denial with a
//! permission error: the job's `launchctl bootstrap` exits 5, `Bootstrap failed: 5:
//! Input/output error`, the generic failure it also gives for a plist it cannot load. That text
//! alone proves nothing, and [`look::resolve_seed`], which takes only `EPERM` and `EACCES` to
//! the log, leaves the seed refused. The kernel's line for the denial does prove it when it is
//! bound as every confirming line is: a sandbox `deny(` line whose pid is the `launchctl` that
//! failed, a pid the run printed, and whose operation is exactly `job-creation`. The job could
//! not create the agent, so the kind is covered as denied.

use super::lines::Kind;
use super::look::{self, JobProcs};

/// The program run A's seed of a launch agent runs.
const LAUNCHCTL: &str = "/bin/launchctl";

/// The sandbox operation of submitting a job to launchd.
const OPERATION: &str = "job-creation";

/// Whether `text`, run A's failure of a seed of `kind`, could be a denial the unified log
/// confirms: a permission failure ([`look::is_permission_failure`]), or a launch agent's
/// `launchctl` that failed, whatever it printed.
pub fn may_be_confirmed(kind: Kind, text: &str) -> bool {
    look::is_permission_failure(text) || launchctl_pid(kind, text).is_some()
}

/// Whether `log`, the sandbox lines of the unified log for run A's window (none when it could
/// not be read), holds the denial of `job-creation` to the `launchctl` whose failure `text`
/// is, for a launch agent `kind`, and `job` printed that pid.
pub fn job_creation_denied(kind: Kind, text: &str, log: Option<&str>, job: &JobProcs) -> bool {
    let (Some(pid), Some(log)) = (launchctl_pid(kind, text), log) else {
        return false;
    };
    job.pids.contains(&pid)
        && log.lines().any(|line| {
            denial_of(line).map(|(pid, operation, _)| (pid, operation)) == Some((pid, OPERATION))
        })
}

/// The pid of the `launchctl` whose failure `text` is ([`look::tool_failure`]), when `kind` is
/// a launch agent; none for any other kind or tool, or a failure in the job's own process.
fn launchctl_pid(kind: Kind, text: &str) -> Option<u32> {
    let agent = matches!(kind, Kind::LaunchAgent | Kind::GuiLaunchAgent);
    match agent && text.starts_with(&format!("{LAUNCHCTL} (pid ")) {
        true => look::failed_tool_pid(text),
        false => None,
    }
}

/// `(pid, operation, target)` of a kernel sandbox line, `Sandbox: <name>(<pid>) deny(<n>)
/// <operation> <target>`, the target trimmed and empty when the line names none; none for any
/// other line.
pub fn denial_of(line: &str) -> Option<(u32, &str, &str)> {
    let (name, pid) = look::parse_sandbox_line(line)?;
    let head = format!("Sandbox: {name}({pid}) deny(");
    let rest = &line[line.find(&head)? + head.len()..];
    let (_, rest) = rest.split_once(") ")?;
    let rest = rest.trim_start();
    let operation = rest.split_whitespace().next()?;
    Some((pid, operation, rest[operation.len()..].trim()))
}

#[cfg(test)]
mod tests {
    use super::super::lines::{Line, Verdict};
    use super::super::token::Token;
    use super::*;

    /// The pids the failed run printed: the job's own process, then the tools it ran (7840 is
    /// the `launchctl` of the `user/<uid>` agent, 7843 that of the `gui/<uid>` agent).
    fn job() -> JobProcs {
        JobProcs {
            pids: vec![7834, 7835, 7839, 7840, 7843],
        }
    }

    /// The failure of the `launchctl` with `pid`, as run A words it.
    fn launchctl_failed(pid: u32) -> String {
        look::tool_failure(
            LAUNCHCTL,
            pid,
            Some(5),
            "Bootstrap failed: 5: Input/output error\nTry re-running the command as root for richer errors.",
            "",
        )
    }

    /// The sandbox lines of the unified log of a release run on a hosted Mac, in log order.
    const HOSTED_LOG: &str = "\
2026-12-08 09:41:57.742 E  kernel[0:83a0] [com.apple.sandbox.reporting:violation] Sandbox: defaults(7839) deny(1) file-write-create /private/var/x/homes/kbf-acct-1/Library
2026-12-08 09:41:57.749 E  kernel[0:83a3] [com.apple.sandbox.reporting:violation] Sandbox: launchctl(7840) deny(1) file-write-data /dev/dtracehelper
2026-12-08 09:41:57.782 E  kernel[0:7919] [com.apple.sandbox.reporting:violation] Sandbox: launchctl(7840) deny(1) job-creation
2026-12-08 09:41:57.826 E  kernel[0:83a8] [com.apple.sandbox.reporting:violation] Sandbox: launchctl(7843) deny(1) file-write-data /dev/dtracehelper
";

    /// Asserts that the hosted run's own log confirms the `user/<uid>` agent's seed: its
    /// `launchctl` exited 5 and the kernel denied that pid `job-creation`. Catches the profile's
    /// own denial left as "proves nothing" because launchd words it as an I/O error.
    #[test]
    fn the_job_creation_denial_of_the_seeds_launchctl_confirms_it() {
        let text = launchctl_failed(7840);
        assert!(may_be_confirmed(Kind::LaunchAgent, &text));
        assert!(job_creation_denied(
            Kind::LaunchAgent,
            &text,
            Some(HOSTED_LOG),
            &job()
        ));
        let line = "Sandbox: launchctl(7840) deny(1) job-creation\n";
        assert!(job_creation_denied(
            Kind::GuiLaunchAgent,
            &text,
            Some(line),
            &job()
        ));
        // A duplicate report still names the process and the operation.
        let duplicate = "1 duplicate report for Sandbox: launchctl(7840) deny(1) job-creation\n";
        assert!(job_creation_denied(
            Kind::LaunchAgent,
            &text,
            Some(duplicate),
            &job()
        ));
    }

    /// Asserts that a `job-creation` line confirms nothing unless its pid is the `launchctl`
    /// that failed and the run printed it: not the other agent's `launchctl`, not a bystander,
    /// not a pid the job never printed. Catches a confirmation by any process's denial.
    #[test]
    fn a_job_creation_line_of_another_pid_confirms_nothing() {
        let gui = launchctl_failed(7843);
        assert!(!job_creation_denied(
            Kind::GuiLaunchAgent,
            &gui,
            Some(HOSTED_LOG),
            &job()
        ));
        let bystander = "Sandbox: launchctl(123) deny(1) job-creation\n";
        assert!(!job_creation_denied(
            Kind::LaunchAgent,
            &launchctl_failed(7840),
            Some(bystander),
            &job()
        ));
        let unprinted = launchctl_failed(123);
        assert!(!job_creation_denied(
            Kind::LaunchAgent,
            &unprinted,
            Some(bystander),
            &job()
        ));
        assert!(!job_creation_denied(
            Kind::LaunchAgent,
            &launchctl_failed(7840),
            Some("Sandbox: launchctl(7840) deny(1) job-creation\n"),
            &JobProcs::default()
        ));
    }

    /// Asserts that only the operation `job-creation` confirms: another denial of the same
    /// `launchctl` (its `/dev/dtracehelper` write, a `launchd` lookup), a longer name that starts
    /// with it, an allow line, and a missing or empty log confirm nothing. Catches a launchctl's
    /// incidental denial taken as the agent's.
    #[test]
    fn only_the_job_creation_operation_confirms() {
        let text = launchctl_failed(7840);
        for log in [
            "Sandbox: launchctl(7840) deny(1) file-write-data /dev/dtracehelper\n",
            "Sandbox: launchctl(7840) deny(1) mach-lookup com.apple.xpc.launchd.domain.user\n",
            "Sandbox: launchctl(7840) deny(1) job-creation-other\n",
            "Sandbox: launchctl(7840) allow job-creation\n",
            "Sandbox: launchctl(7840) deny(1)\n",
            "launchctl(7840) deny(1) job-creation\n",
            "",
        ] {
            assert!(
                !job_creation_denied(Kind::LaunchAgent, &text, Some(log), &job()),
                "{log}"
            );
        }
        assert!(!job_creation_denied(Kind::LaunchAgent, &text, None, &job()));
    }

    /// Asserts that only a launch agent's failed `launchctl` is taken to the `job-creation`
    /// line: not another kind (a keychain item, a defaults key), not another tool with the same
    /// pid, not the job's own plist write (no tool named). Catches the I/O error of any seed
    /// made confirmable by the log.
    #[test]
    fn only_a_launch_agents_launchctl_may_be_confirmed_by_job_creation() {
        let line = Some("Sandbox: launchctl(7840) deny(1) job-creation\n");
        let text = launchctl_failed(7840);
        for kind in [
            Kind::Keychain,
            Kind::Defaults,
            Kind::Process,
            Kind::HomeFile,
        ] {
            assert!(!may_be_confirmed(kind, &text), "{kind:?}");
            assert!(!job_creation_denied(kind, &text, line, &job()), "{kind:?}");
        }
        let security = look::tool_failure("/usr/bin/security", 7840, Some(5), "I/O", "");
        assert!(!may_be_confirmed(Kind::LaunchAgent, &security));
        assert!(!job_creation_denied(
            Kind::LaunchAgent,
            &security,
            line,
            &job()
        ));
        let write = "/h/iso-1-user.plist: Read-only file system (os error 30)";
        assert!(!may_be_confirmed(Kind::LaunchAgent, write));
        assert!(!job_creation_denied(Kind::LaunchAgent, write, line, &job()));
        // A permission failure stays confirmable as before, for every kind.
        assert!(may_be_confirmed(
            Kind::HomeFile,
            "/x: Operation not permitted (os error 1)"
        ));
    }

    /// Asserts that with the `user/<uid>` agent denied, run A's lines of the hosted run meet the
    /// minimum set, which they missed with the agent refused. Catches a denial that does not
    /// cover the kind.
    #[test]
    fn a_job_creation_denial_covers_the_launch_agent_in_the_minimum_set() {
        let token = |n| Token::from_bytes([n; 8]);
        let mut lines = vec![
            Line::new(Verdict::Seeded, Kind::HomeFile, token(1), "/h/iso"),
            Line::new(Verdict::Seeded, Kind::Process, token(2), "pid=7835"),
            Line::new(Verdict::Seeded, Kind::Keychain, token(3), "/h/k"),
            Line::new(
                Verdict::Refused,
                Kind::LaunchAgent,
                token(4),
                &launchctl_failed(7840),
            ),
            Line::new(Verdict::Seeded, Kind::SysvShm, token(5), "key=1"),
        ];
        assert_eq!(look::missing_minimum(&lines), ["launch-agent"]);
        assert!(job_creation_denied(
            lines[3].kind,
            &lines[3].text,
            Some(HOSTED_LOG),
            &job()
        ));
        lines[3].verdict = Verdict::Denied;
        assert!(look::missing_minimum(&lines).is_empty());
    }
}
