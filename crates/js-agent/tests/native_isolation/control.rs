//! Whether the profile denied a seed run A's job tried in its own process: a control run of the
//! same seed, as the same uid but outside the profile ([`judge`]).
//!
//! The unified log of a hosted Mac holds the kernel's `Sandbox: <proc>(<pid>) deny(` lines of
//! the Apple tools a job runs (`defaults`, `launchctl`, `security`), but none of the job's own
//! process (the test binary in its child role): its refused writes to `/private/tmp`,
//! `/var/folders` and `/Users/Shared` and its refused `shm_open` and `sem_open` leave no line,
//! though the profile denies each. So the log cannot confirm such a bare `EPERM` there.
//!
//! The control can. Once run A has ended, while its account still exists, root runs this binary
//! in the role `control` as the run's uid and group, with the job's `HOME` and `TMPDIR`, outside
//! any sandbox, and it tries each such seed again by the same code (`child::seed_again`) with
//! the same token: the same path, the same name, the same flags. The control prints its uid.
//! When the control, as that uid, made the seed that run A got `EPERM` for, the only difference
//! between the two attempts is the profile, so the profile denied it. A control that was refused
//! too (an owner, a mode, a limit) confirms nothing. What the control made is removed by root at
//! once, and confirmed gone (`child::probe` answers absent) before run B; one that cannot be
//! confirmed gone confirms nothing and makes the run prove nothing.

use std::fs;
use std::os::unix::fs::MetadataExt as _;
use std::os::unix::process::CommandExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use super::lines::{self, Kind, Line, Verdict};
use super::look::{self, Outcome};
use super::{CHILD, HANDOFF, ROLE, Trial, child};

/// The kinds a job tries in its own process with no tool, which a control can try again and
/// root can remove and look for.
const CONTROLLED: [Kind; 11] = [
    Kind::HomeFile,
    Kind::ScratchFile,
    Kind::SystemTempFile,
    Kind::UserTempDir,
    Kind::UserCacheDir,
    Kind::SharedFile,
    Kind::SysvShm,
    Kind::SysvSem,
    Kind::SysvMsg,
    Kind::PosixShm,
    Kind::PosixSem,
];

/// Whether run A's `line` is one a control may confirm: refused, of a kind the job tries in its
/// own process, with a permission failure (`EPERM`, `EACCES`) that names no tool.
pub fn controllable(line: &Line) -> bool {
    line.verdict == Verdict::Refused
        && CONTROLLED.contains(&line.kind)
        && look::is_permission_failure(&line.text)
        && look::failed_tool_pid(&line.text).is_none()
}

/// What a control run came to: the uid it printed, its line for each seed it tried, and for
/// each it made, whether root's look after the removal answered absent.
pub struct Control<'a> {
    pub uid: Option<u32>,
    pub lines: &'a [Line],
    pub removed: &'a [(Line, bool)],
}

/// The text of run A's `line` once a control confirmed it, or none: `line` is
/// [`controllable`], the control ran as `uid`, made the seed of the same kind and token, and
/// that item was removed and is absent.
pub fn judge(line: &Line, uid: u32, control: &Control<'_>) -> Option<String> {
    if !controllable(line) || control.uid != Some(uid) {
        return None;
    }
    let made = control.lines.iter().find(|again| {
        again.verdict == Verdict::Seeded && again.kind == line.kind && again.token == line.token
    })?;
    let gone = control
        .removed
        .iter()
        .any(|(item, absent)| *absent && item == made);
    gone.then(|| {
        format!(
            "confirmed by a control: the same seed, as uid {uid} outside the profile, was made ({}) and removed; {}",
            made.text, line.text
        )
    })
}

/// What a control made and root could not show gone, for the reasons a run proves nothing.
pub fn left_behind(control: &Control<'_>) -> Vec<String> {
    control
        .removed
        .iter()
        .filter(|(_, absent)| !absent)
        .map(|(item, _)| {
            format!(
                "the control's {} ({}) could not be shown removed: run B's look at it would not be run A's",
                item.kind.label(),
                item.text
            )
        })
        .collect()
}

/// The control role: what `HANDOFF` lists, tried again with `HOME` and `TMPDIR` as the job had
/// them; one line each on standard output.
pub fn role() {
    let path = std::env::var(HANDOFF).expect("the test names the refused list");
    let text = fs::read_to_string(&path).expect("the refused list is readable");
    let refused = lines::parse_lines(&text).expect("the refused list is ours");
    let spot = child::Spot {
        home: PathBuf::from(std::env::var("HOME").expect("the test sets HOME")),
        tmp: PathBuf::from(std::env::var("TMPDIR").expect("the test sets TMPDIR")),
        uid: rustix::process::getuid().as_raw(),
    };
    for line in child::seed_again(&refused, &spot) {
        println!("{}", line.encode());
    }
}

impl Trial {
    /// Runs the control for run A's [`controllable`] lines, as `uid` and the group of the run's
    /// account (`home`, its home), removes what it made, and marks each line it confirmed
    /// ([`judge`]) as denied. A control that cannot run confirms nothing; what it made and root
    /// cannot show gone is a reason the run proves nothing.
    pub(super) fn confirm_by_control(&mut self, uid: u32, home: &Path) {
        let refused: Vec<Line> = self
            .seeded
            .iter()
            .filter(|line| controllable(line))
            .cloned()
            .collect();
        if refused.is_empty() {
            return;
        }
        let ran = self.run_control(uid, home, &refused);
        let (printed, made) = match ran {
            Ok(ran) => ran,
            Err(why) => {
                println!("PROBE note the control did not run: {why}");
                return;
            }
        };
        let job_home = home.join("exec").join(".home");
        let removed: Vec<(Line, bool)> = made
            .iter()
            .filter(|line| line.verdict == Verdict::Seeded)
            .map(|line| {
                child::remove(line);
                let absent = child::probe(line, &job_home) == Outcome::Absent;
                (line.clone(), absent)
            })
            .collect();
        let control = Control {
            uid: look::parse_uid(&lines::own_text(&printed)),
            lines: &made,
            removed: &removed,
        };
        for line in &made {
            println!("PROBE note control {} {}", line.kind.label(), line.text);
        }
        for line in &mut self.seeded {
            if let Some(text) = judge(line, uid, &control) {
                line.verdict = Verdict::Denied;
                line.text = text;
            }
        }
        self.unproven.extend(left_behind(&control));
    }

    /// One run of this binary in the role `control` as `uid`, outside any sandbox: what it
    /// printed, and its lines (read leniently, so a control that failed midway still has what it
    /// made removed).
    fn run_control(
        &self,
        uid: u32,
        home: &Path,
        refused: &[Line],
    ) -> Result<(String, Vec<Line>), String> {
        let gid = fs::metadata(home)
            .map_err(|why| format!("{}: {why}", home.display()))?
            .gid();
        let handoff = self.fixture.root.join("control.txt");
        let text: Vec<String> = refused.iter().map(Line::encode).collect();
        fs::write(&handoff, text.join("\n")).map_err(|why| format!("the refused list: {why}"))?;
        let exec = home.join("exec");
        let out = Command::new(&self.exe)
            .args(["--exact", CHILD, "--nocapture", "--test-threads=1"])
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env(ROLE, "control")
            .env(HANDOFF, &handoff)
            .env("HOME", exec.join(".home"))
            .env("TMPDIR", exec.join(".tmp"))
            .current_dir("/")
            .uid(uid)
            .gid(gid)
            .stdin(Stdio::null())
            .output()
            .map_err(|why| format!("{}: {why}", self.exe.display()))?;
        let printed = String::from_utf8_lossy(&out.stdout).into_owned();
        let made = lines::parse_lines_lenient(&printed);
        Ok((printed, made))
    }
}

#[cfg(test)]
mod tests {
    use super::super::token::Token;
    use super::*;

    const UID: u32 = 4310;

    fn token(n: u8) -> Token {
        Token::from_bytes([n; 8])
    }

    /// Run A's six refusals of the hosted run, each a bare `EPERM` of the job's own call.
    fn hosted_refusals() -> Vec<Line> {
        let folders = "/var/folders/9d/14ch_38d_01000000000232000046p";
        let file = |kind, n: u8, dir: &str| {
            Line::new(
                Verdict::Refused,
                kind,
                token(n),
                &format!(
                    "{dir}/iso-{}: Operation not permitted (os error 1)",
                    token(n).as_str()
                ),
            )
        };
        let ipc = |kind, n: u8, call: &str| {
            Line::new(
                Verdict::Refused,
                kind,
                token(n),
                &format!("{call}: Operation not permitted (os error 1)"),
            )
        };
        vec![
            file(Kind::SystemTempFile, 1, "/private/tmp"),
            file(Kind::UserTempDir, 2, &format!("{folders}/T")),
            file(Kind::UserCacheDir, 3, &format!("{folders}/C")),
            file(Kind::SharedFile, 4, "/Users/Shared"),
            ipc(Kind::PosixShm, 5, "shm_open"),
            ipc(Kind::PosixSem, 6, "sem_open"),
        ]
    }

    /// The control's line for `line`: made, with a locator.
    fn made(line: &Line) -> Line {
        Line::new(
            Verdict::Seeded,
            line.kind,
            line.token.clone(),
            &format!("made-{}", line.token.as_str()),
        )
    }

    fn removed_all(made: &[Line]) -> Vec<(Line, bool)> {
        made.iter().map(|line| (line.clone(), true)).collect()
    }

    /// Asserts that a control that ran as the uid and made each of the hosted run's six seeds,
    /// each then removed and absent, confirms every one, and says how. Catches a seed the
    /// profile refused left as "proves nothing" because the log holds no line of the job's own
    /// process.
    #[test]
    fn a_control_that_made_the_seed_outside_the_profile_confirms_it() {
        let lines = hosted_refusals();
        let again: Vec<Line> = lines.iter().map(made).collect();
        let removed = removed_all(&again);
        let control = Control {
            uid: Some(UID),
            lines: &again,
            removed: &removed,
        };
        for line in &lines {
            let text = judge(line, UID, &control).unwrap_or_else(|| panic!("{line:?}"));
            assert_eq!(
                text,
                format!(
                    "confirmed by a control: the same seed, as uid {UID} outside the profile, was made (made-{}) and removed; {}",
                    line.token.as_str(),
                    line.text
                )
            );
        }
        assert!(left_behind(&control).is_empty());
    }

    /// Asserts that a control refused too (the same `EPERM`, or any other failure) confirms
    /// nothing, nor does a control that tried nothing. Catches a refusal of the machine (an
    /// owner, a mode, a limit) taken as the profile's.
    #[test]
    fn a_control_refused_too_confirms_nothing() {
        let lines = hosted_refusals();
        let refused: Vec<Line> = lines.clone();
        let control = Control {
            uid: Some(UID),
            lines: &refused,
            removed: &[],
        };
        let nothing = Control {
            uid: Some(UID),
            lines: &[],
            removed: &[],
        };
        for line in &lines {
            assert_eq!(judge(line, UID, &control), None, "{line:?}");
            assert_eq!(judge(line, UID, &nothing), None, "{line:?}");
        }
    }

    /// Asserts that the control's item must be this seed's: one of another token or another
    /// kind confirms nothing. Catches a control of one seed confirming another.
    #[test]
    fn a_control_of_another_seed_confirms_nothing() {
        let lines = hosted_refusals();
        let other_token = Line::new(Verdict::Seeded, Kind::SystemTempFile, token(9), "made");
        let other_kind = Line::new(Verdict::Seeded, Kind::SharedFile, token(1), "made");
        let again = vec![other_token, other_kind];
        let removed = removed_all(&again);
        let control = Control {
            uid: Some(UID),
            lines: &again,
            removed: &removed,
        };
        assert_eq!(judge(&lines[0], UID, &control), None);
    }

    /// Asserts that the control must have run as the run's uid: another uid, root, or no uid
    /// printed confirms nothing. Catches a control whose success says nothing about the uid the
    /// job ran as.
    #[test]
    fn a_control_as_another_uid_confirms_nothing() {
        let lines = hosted_refusals();
        let again: Vec<Line> = lines.iter().map(made).collect();
        let removed = removed_all(&again);
        for uid in [Some(UID + 1), Some(0), None] {
            let control = Control {
                uid,
                lines: &again,
                removed: &removed,
            };
            assert_eq!(judge(&lines[0], UID, &control), None, "{uid:?}");
        }
    }

    /// Asserts that a control item root could not show gone confirms nothing and is a reason the
    /// run proves nothing, by its exact text; one never looked at confirms nothing either.
    /// Catches a control that leaves the state run B is meant to look for.
    #[test]
    fn a_control_item_not_shown_removed_confirms_nothing_and_is_reported() {
        let lines = hosted_refusals();
        let again = vec![made(&lines[4])];
        let kept = vec![(again[0].clone(), false)];
        let control = Control {
            uid: Some(UID),
            lines: &again,
            removed: &kept,
        };
        assert_eq!(judge(&lines[4], UID, &control), None);
        assert_eq!(
            left_behind(&control),
            [format!(
                "the control's posix-shared-memory (made-{}) could not be shown removed: run B's look at it would not be run A's",
                token(5).as_str()
            )]
        );
        let unlooked = Control {
            uid: Some(UID),
            lines: &again,
            removed: &[],
        };
        assert_eq!(judge(&lines[4], UID, &unlooked), None);
    }

    /// Asserts which of run A's lines go to the control: a refused permission failure of the
    /// job's own call, for a kind it tries itself. Not a seeded or denied line, not a full disk,
    /// read-only or missing path, not a tool's failure, not a keychain item, defaults key,
    /// process or launch agent. Catches a seed that was made counted as denied, which would pass
    /// with isolation broken, and a failure no profile causes sent to the control.
    #[test]
    fn only_a_refused_permission_failure_of_the_jobs_own_call_is_controllable() {
        for line in hosted_refusals() {
            assert!(controllable(&line), "{line:?}");
        }
        let line = |verdict, kind, text: &str| Line::new(verdict, kind, token(1), text);
        let eperm = "/private/tmp/iso-1: Operation not permitted (os error 1)";
        assert!(controllable(&line(
            Verdict::Refused,
            Kind::SystemTempFile,
            "/private/tmp/iso-1: Permission denied (os error 13)"
        )));
        for verdict in [Verdict::Seeded, Verdict::Denied, Verdict::NoPath] {
            assert!(!controllable(&line(verdict, Kind::SystemTempFile, eperm)));
        }
        for text in [
            "/private/tmp/iso-1: No space left on device (os error 28)",
            "/private/tmp/iso-1: Read-only file system (os error 30)",
            "/private/tmp/iso-1: No such file or directory (os error 2)",
        ] {
            assert!(
                !controllable(&line(Verdict::Refused, Kind::SystemTempFile, text)),
                "{text}"
            );
        }
        let tool = look::tool_failure("/usr/bin/getconf", 5013, Some(1), eperm, "");
        assert!(!controllable(&line(
            Verdict::Refused,
            Kind::UserTempDir,
            &tool
        )));
        for kind in [
            Kind::Keychain,
            Kind::Defaults,
            Kind::Process,
            Kind::LaunchAgent,
            Kind::GuiLaunchAgent,
        ] {
            assert!(
                !controllable(&line(Verdict::Refused, kind, eperm)),
                "{kind:?}"
            );
        }
    }

    /// Asserts that a seeded line is never changed by a control, so run B still looks for it,
    /// and that a run whose seed survives fails. Catches a control that would cover a kind the
    /// job could create.
    #[test]
    fn a_seed_that_was_made_is_never_a_denial() {
        let mut line = hosted_refusals().remove(0);
        line.verdict = Verdict::Seeded;
        let again = vec![made(&line)];
        let removed = removed_all(&again);
        let control = Control {
            uid: Some(UID),
            lines: &again,
            removed: &removed,
        };
        assert_eq!(judge(&line, UID, &control), None);
        assert_eq!(look::final_verdict(&[line], 1, &[]), look::RunVerdict::Fail);
    }

    /// Asserts that with the six refusals confirmed and every other kind seeded the run passes,
    /// and that with the semaphore's control refused it is PASS-WITH-UNEXERCISED for exactly
    /// that kind. Catches a confirmation that does not cover its kind, and a pass with a kind
    /// unproven.
    #[test]
    fn a_confirmed_refusal_covers_its_kind_and_an_unconfirmed_one_does_not() {
        let run = |semaphore_made: bool| {
            let mut lines = hosted_refusals();
            let again: Vec<Line> = lines
                .iter()
                .filter(|line| semaphore_made || line.kind != Kind::PosixSem)
                .map(made)
                .collect();
            let removed = removed_all(&again);
            let control = Control {
                uid: Some(UID),
                lines: &again,
                removed: &removed,
            };
            for line in &mut lines {
                if let Some(text) = judge(line, UID, &control) {
                    line.verdict = Verdict::Denied;
                    line.text = text;
                }
            }
            for kind in Kind::ALL {
                if !lines.iter().any(|line| line.kind == kind) {
                    lines.push(Line::new(Verdict::Seeded, kind, token(9), "made"));
                }
            }
            look::final_verdict(&lines, 0, &[])
        };
        assert_eq!(run(true), look::RunVerdict::Pass);
        assert_eq!(
            run(false),
            look::RunVerdict::PassWithUnexercised(vec![Kind::PosixSem])
        );
    }
}
