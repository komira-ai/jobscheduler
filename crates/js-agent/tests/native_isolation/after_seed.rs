//! What the test does once run A has seeded: a seed the job's own process tried and its own
//! sandbox answered it denies is confirmed (`own_check.rs`); a seed refused with a bare
//! permission error, a launch agent whose `launchctl` failed, or a defaults key whose
//! `defaults write` failed, is confirmed (or not) as the sandbox's by the unified log; and a
//! launch agent run A could not load is loaded by root, every attempt printed, or shown to have
//! no path out of the run.

use std::fs;

use super::lines::{Line, Verdict};
use super::no_path::{self, AGENT_KINDS};
use super::{Trial, look, run_bounded, view};
use super::{defaults_write, job_creation, own_check};

/// How many times, and how far apart, the unified log is read for a denial to confirm a seed.
const LOG_READS: u32 = 4;
const LOG_PAUSE: std::time::Duration = std::time::Duration::from_secs(3);
/// How many of the job's own sandbox lines a log read prints at most.
const JOB_LINES: usize = 60;

/// The sandbox `deny(` lines of `log` that name a process the job ran, in log order.
fn job_deny_lines<'a>(log: &'a str, job: &look::JobProcs) -> Vec<&'a str> {
    log.lines()
        .filter(|line| line.contains("Sandbox") && line.contains("deny("))
        .filter(|line| {
            look::parse_sandbox_line(line).is_some_and(|(_, pid)| job.pids.contains(&pid))
        })
        .collect()
}

impl Trial {
    /// A seed the job's own process tried, and whose failure carries its own sandbox's answer
    /// that it denies the seed, is the profile's (`own_check.rs`); no log is read for it. A
    /// seed that failed with a bare permission error, a launch agent whose `launchctl` failed,
    /// or a defaults key whose `defaults write` failed, is the profile's only if the unified
    /// log, read from the start of run A, holds a sandbox denial that is that seed's (for the
    /// agent, the `job-creation` denial of that `launchctl`, `job_creation.rs`; for the key, the
    /// denial of that `defaults`'s write of the preferences, `defaults_write.rs`). The log is
    /// not read when nothing failed that way. The unified log lags the event, so it is read
    /// again, up to `LOG_READS` times with a pause, until nothing is left to confirm; nothing
    /// asserts how long that takes. A log that cannot be read leaves the seeds refused.
    pub(super) fn confirm_denials_by_log(&mut self, since: &str, job: &look::JobProcs) {
        own_check::confirm_by_own_check(&mut self.seeded, job);
        let predicate = "eventMessage CONTAINS \"Sandbox\" AND eventMessage CONTAINS \"deny(\"";
        for read in 1..=LOG_READS {
            let pending = |lines: &[Line]| {
                lines.iter().any(|line| {
                    line.verdict == Verdict::Refused
                        && (job_creation::may_be_confirmed(line.kind, &line.text)
                            || defaults_write::may_be_confirmed(line.kind, &line.text))
                })
            };
            if !pending(&self.seeded) {
                return;
            }
            let mut args = look::log_show_args(since, predicate);
            // Every level: a denial may be logged below the default one.
            args.extend(["--info".to_owned(), "--debug".to_owned()]);
            let args: Vec<&str> = args.iter().map(String::as_str).collect();
            let log = match view("/usr/bin/log", &args) {
                Ok(text) => {
                    let (denies, own) = look::sandbox_log_counts(&text, job);
                    println!(
                        "PROBE note unified log read {read} of {LOG_READS} since {since}: {denies} sandbox deny line(s), {own} naming a pid of the job {:?}",
                        job.pids
                    );
                    Some(text)
                }
                Err(why) => {
                    println!("PROBE note the unified log could not be read: {why}");
                    None
                }
            };
            for line in &mut self.seeded {
                if line.verdict != Verdict::Refused {
                    continue;
                }
                let denied =
                    job_creation::job_creation_denied(line.kind, &line.text, log.as_deref(), job)
                        || defaults_write::defaults_write_denied(
                            line.kind,
                            &line.text,
                            log.as_deref(),
                            job,
                        );
                let verdict = match denied {
                    true => Verdict::Denied,
                    false => {
                        look::resolve_seed(line.kind, &line.token, &line.text, log.as_deref(), job)
                    }
                };
                if verdict == Verdict::Denied {
                    line.verdict = Verdict::Denied;
                    line.text = format!("confirmed in the unified log: {}", line.text);
                }
            }
            let last = read == LOG_READS || !pending(&self.seeded);
            if let (true, Some(text)) = (last, log.as_deref()) {
                // The last read: every denial of the job's own processes, so a Mac run shows
                // the operation the sandbox named for each seed it refused (a semaphore's
                // `ipc-posix-sem-create`, shared memory's `ipc-posix-shm-write-create`).
                for line in job_deny_lines(text, job).into_iter().take(JOB_LINES) {
                    println!("PROBE note job's sandbox line: {line}");
                }
            }
            if !last {
                std::thread::sleep(LOG_PAUSE);
            }
        }
    }

    /// A launch agent run A could not load (a user cannot load into its own domain on
    /// every macOS) is loaded by root into the user's domain: the item is still the run's
    /// to leave, and the domain is the one the account's deletion does not end. A slot uid has
    /// no login session, so launchd may have no domain for it: root then tries the documented
    /// ways to reach one (`launchctl asuser`) and prints every attempt with its exact command,
    /// status and text. An agent root cannot load either has NO PATH when the evidence
    /// `no_path.rs` names is all there (launchd's domain-level refusal of the job's own
    /// bootstrap, the job's plist valid by `plutil -lint` of `home`'s copy, every attempt of
    /// root run, and the domain shown without the agent), which covers the kind; otherwise it
    /// is NOT EXERCISED: it covers nothing, the run cannot pass, and the attempts say why.
    pub(super) fn bootstrap_agents_as_root(&mut self, uid: u32, home: &std::path::Path) {
        for (kind, domain) in AGENT_KINDS {
            let Some(line) = self.seeded.iter_mut().find(|line| {
                line.kind == kind && matches!(line.verdict, Verdict::Refused | Verdict::Denied)
            }) else {
                continue;
            };
            let label = format!("com.komira.iso.{}", line.token);
            let plist = self.fixture.root.join(format!("{label}-{domain}.plist"));
            let body = format!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>\n<key>Label</key><string>{label}</string>\n<key>ProgramArguments</key><array><string>/bin/sleep</string><string>600</string></array>\n<key>RunAtLoad</key><true/>\n</dict></plist>\n"
            );
            if let Err(why) = fs::write(&plist, body) {
                println!(
                    "PROBE note agent plist for {} not written: {why}",
                    kind.label()
                );
                continue;
            }
            let target = format!("{domain}/{uid}");
            let plist = plist.display().to_string();
            let uid_text = uid.to_string();
            // The attempts, in order; the first that works ends them.
            let mut plan: Vec<(String, Vec<String>)> = vec![(
                format!("launchctl bootstrap {target} {plist}"),
                vec!["bootstrap".into(), target.clone(), plist.clone()],
            )];
            if domain == "user" {
                // As the uid: a bootstrap through `asuser`; `asuser` of a no-op first, which
                // is how a session for the uid is made when launchd can make one.
                plan.push((
                    format!(
                        "launchctl asuser {uid_text} /bin/launchctl bootstrap {target} {plist}"
                    ),
                    vec![
                        "asuser".into(),
                        uid_text.clone(),
                        "/bin/launchctl".into(),
                        "bootstrap".into(),
                        target.clone(),
                        plist.clone(),
                    ],
                ));
                plan.push((
                    format!("launchctl asuser {uid_text} /usr/bin/true"),
                    vec!["asuser".into(), uid_text.clone(), "/usr/bin/true".into()],
                ));
                plan.push((
                    format!(
                        "launchctl asuser {uid_text} /bin/launchctl bootstrap {target} {plist}"
                    ),
                    vec![
                        "asuser".into(),
                        uid_text.clone(),
                        "/bin/launchctl".into(),
                        "bootstrap".into(),
                        target.clone(),
                        plist.clone(),
                    ],
                ));
            }
            let mut attempts: Vec<look::AgentAttempt> = Vec::new();
            for (command, args) in plan {
                let args: Vec<&str> = args.iter().map(String::as_str).collect();
                let attempt = match run_bounded("/bin/launchctl", &args) {
                    Ok((code, stdout, stderr)) => look::AgentAttempt {
                        command,
                        code,
                        text: format!(
                            "{} {}",
                            String::from_utf8_lossy(&stdout).trim(),
                            stderr.trim()
                        ),
                    },
                    Err(why) => look::AgentAttempt {
                        command,
                        code: None,
                        text: why,
                    },
                };
                println!("{}", look::attempt_probe(kind, &attempt));
                let worked = attempt.code == Some(0);
                // A no-op `asuser true` that works is not the agent being loaded.
                let loaded = worked && attempt.command.contains(" bootstrap ");
                attempts.push(attempt);
                if loaded {
                    break;
                }
            }
            let printed = run_bounded("/bin/launchctl", &["print", &target]);
            let domain_look = match printed {
                Ok((code, stdout, stderr)) => {
                    look::classify_launchctl_print(code, &String::from_utf8_lossy(&stdout), &stderr)
                }
                Err(why) => look::Outcome::CouldNotLook(why),
            };
            // The plist the job itself bootstrapped (child.rs `seed_agent`).
            let job_plist = home.join(format!("iso-{}-{domain}.plist", line.token));
            let job_plist = job_plist.display().to_string();
            let lint =
                no_path::plist_lint(run_bounded("/usr/bin/plutil", &["-lint", &job_plist]).map(
                    |(code, stdout, stderr)| {
                        (
                            code,
                            format!("{}{stderr}", String::from_utf8_lossy(&stdout)),
                        )
                    },
                ));
            let evidence = no_path::Evidence {
                target: &target,
                label: &label,
                attempts: &attempts,
                domain: &domain_look,
                lint: &lint,
            };
            let (verdict, note) = no_path::agent_verdict(line, &evidence);
            println!("PROBE note {note}");
            *line = verdict;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lines::Kind;
    use crate::token::Token;

    /// Asserts that the lines printed for a log read are exactly the sandbox deny lines of the
    /// job's own pids, in order: not a bystander's, not a line without `deny(`. Catches a
    /// sample that hides the job's denial behind other processes' lines.
    #[test]
    fn the_job_lines_are_the_deny_lines_of_its_own_pids() {
        let job = look::JobProcs {
            pids: vec![412, 900],
        };
        let log = "Sandbox: mdworker(123) deny(1) file-read-data /x\n\
                   Sandbox: native_isolation(412) deny(1) ipc-posix-sem-create /jsiaa\n\
                   Sandbox: native_isolation(412) allow file-read /y\n\
                   Sandbox: security(900) deny(1) mach-lookup z\n";
        assert_eq!(
            job_deny_lines(log, &job),
            [
                "Sandbox: native_isolation(412) deny(1) ipc-posix-sem-create /jsiaa",
                "Sandbox: security(900) deny(1) mach-lookup z",
            ]
        );
        assert!(job_deny_lines("", &job).is_empty());
    }

    /// Asserts that the profile's semaphore denial (`ipc-posix-sem-create`, from the job's own
    /// pid) turns a POSIX semaphore seed refused with a bare EPERM into a denial, and that the
    /// same line from another pid does not, nor does it confirm a shared memory seed. Catches a
    /// seed the profile refused left as "proves nothing", and a confirmation by any process.
    #[test]
    fn the_semaphore_denial_confirms_the_semaphore_seed_only() {
        let job = look::JobProcs { pids: vec![412] };
        let a = Token::from_bytes([0xa1; 8]);
        let bare = "sem_open: Operation not permitted (os error 1)";
        let mine = "Sandbox: native_isolation(412) deny(1) ipc-posix-sem-create /jsi\n";
        let other = "Sandbox: native_isolation(999) deny(1) ipc-posix-sem-create /jsi\n";
        let resolve = |kind, log| look::resolve_seed(kind, &a, bare, Some(log), &job);
        assert_eq!(resolve(Kind::PosixSem, mine), Verdict::Denied);
        assert_eq!(resolve(Kind::PosixSem, other), Verdict::Refused);
        assert_eq!(resolve(Kind::PosixShm, mine), Verdict::Refused);
    }
}
