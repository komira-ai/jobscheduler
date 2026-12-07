//! The programs a build step runs (make, mkfs.ext4, debugfs, e2fsck), behind one seam: a step
//! says what to run as a [`Cmd`] and an [`Exec`] runs it. [`System`] starts the program; the
//! tests give a step a fake that records each `Cmd` and does what the program would have done.

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::{Command, Stdio};

use crate::Error;

/// How much of a failed program's output an error keeps: its last bytes.
pub const TAIL: usize = 4096;

/// One run of a program.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cmd {
    /// The program, by path.
    pub program: PathBuf,
    /// Its arguments.
    pub args: Vec<OsString>,
    /// Its whole environment: nothing of the caller's is passed on.
    pub env: Vec<(OsString, OsString)>,
    /// Whether its stdout and stderr are kept and returned ([`Output`]) rather than passed on to
    /// the caller's.
    pub capture: bool,
}

impl Cmd {
    /// `program` with no arguments, an empty environment and its output passed on.
    #[must_use]
    pub fn new(program: impl Into<PathBuf>) -> Self {
        Self {
            program: program.into(),
            args: Vec::new(),
            env: Vec::new(),
            capture: false,
        }
    }

    /// The same with `arg` added.
    #[must_use]
    pub fn arg(mut self, arg: impl Into<OsString>) -> Self {
        self.args.push(arg.into());
        self
    }

    /// The same with `name=value` in its environment.
    #[must_use]
    pub fn env(mut self, name: impl Into<OsString>, value: impl Into<OsString>) -> Self {
        self.env.push((name.into(), value.into()));
        self
    }

    /// The same with its stdout and stderr kept.
    #[must_use]
    pub fn captured(mut self) -> Self {
        self.capture = true;
        self
    }

    /// The program's path, for an error.
    fn name(&self) -> String {
        self.program.display().to_string()
    }
}

/// What a run whose output was kept wrote (both empty when it was passed on).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Output {
    /// Its stdout.
    pub stdout: Vec<u8>,
    /// Its stderr.
    pub stderr: Vec<u8>,
}

/// Runs a [`Cmd`] to its end.
pub trait Exec {
    /// Runs `cmd` and waits for it.
    ///
    /// # Errors
    ///
    /// [`Error::Io`] when it cannot be started; [`Error::Failed`] when it did not exit 0, with
    /// the last [`TAIL`] bytes of its stderr when they were kept.
    fn run(&mut self, cmd: &Cmd) -> Result<Output, Error>;
}

/// Starts the program.
#[derive(Debug, Default)]
pub struct System;

impl Exec for System {
    fn run(&mut self, cmd: &Cmd) -> Result<Output, Error> {
        let mut command = Command::new(&cmd.program);
        command
            .args(&cmd.args)
            .env_clear()
            .envs(cmd.env.iter().map(|(k, v)| (k, v)));
        command.stdin(Stdio::null());
        let output = if cmd.capture {
            command.output()
        } else {
            command.status().map(|status| std::process::Output {
                status,
                stdout: Vec::new(),
                stderr: Vec::new(),
            })
        }
        .map_err(|source| Error::Io {
            what: format!("start {}", cmd.name()),
            source,
        })?;
        if output.status.success() {
            return Ok(Output {
                stdout: output.stdout,
                stderr: output.stderr,
            });
        }
        let detail = if cmd.capture {
            tail(&output.stderr)
        } else {
            "its output is above".to_owned()
        };
        Err(Error::Failed {
            program: cmd.name(),
            status: output.status.to_string(),
            detail,
        })
    }
}

/// The last [`TAIL`] bytes of `bytes`, as text.
#[must_use]
pub fn tail(bytes: &[u8]) -> String {
    let start = bytes.len().saturating_sub(TAIL);
    String::from_utf8_lossy(&bytes[start..])
        .trim_end()
        .to_owned()
}

#[cfg(test)]
mod tests {
    use js_testkit::act;
    use js_testkit::dir::TestDir;

    use super::*;

    js_testkit::act_test_hook!();

    /// This test binary, linked as `kbf-act` in `dir`.
    fn act_in(dir: &TestDir) -> PathBuf {
        let path = dir.join(act::NAME);
        act::link_self(&path).expect("link");
        path
    }

    /// Catches a run that passes on the caller's environment, loses an argument, or does not
    /// return what the program wrote.
    #[test]
    fn a_kept_run_returns_its_output_and_sees_only_its_own_environment() {
        let dir = TestDir::under(std::env::temp_dir(), "exec-kept");
        let cmd = Cmd::new(act_in(&dir))
            .arg("env")
            .arg("ONLY")
            .arg(";")
            .arg("env")
            .arg("HOME")
            .arg("unset")
            .arg(";")
            .arg("echo")
            .arg("--stderr")
            .arg("two words")
            .env("ONLY", "this")
            .captured();
        let out = System.run(&cmd).expect("run");
        assert_eq!(out.stdout, b"this\nunset\n");
        assert_eq!(out.stderr, b"two words\n");
    }

    /// Catches a failure that hides the program's status or its last words, and a run whose
    /// output is passed on that claims to have kept it.
    #[test]
    fn a_failed_run_names_its_status_and_the_tail_of_its_stderr() {
        let dir = TestDir::under(std::env::temp_dir(), "exec-failed");
        let act = act_in(&dir);
        let cmd = Cmd::new(&act)
            .arg("echo")
            .arg("--stderr")
            .arg("why")
            .arg(";")
            .arg("exit")
            .arg("3");
        let err = System.run(&cmd.clone().captured()).expect_err("exit 3");
        assert_eq!(
            err.to_string(),
            format!("{}: exit status: 3: why", act.display())
        );
        let err = System.run(&cmd).expect_err("exit 3");
        assert_eq!(
            err.to_string(),
            format!("{}: exit status: 3: its output is above", act.display())
        );
        let out = System
            .run(&Cmd::new(&act).arg("echo").arg("shown"))
            .expect("passed on");
        assert_eq!(out, Output::default());
    }

    /// Catches a missing program reported as a failed run rather than one that never started.
    #[test]
    fn a_program_that_cannot_start_is_an_io_error() {
        let dir = TestDir::under(std::env::temp_dir(), "exec-missing");
        let err = System
            .run(&Cmd::new(dir.join("absent")))
            .expect_err("absent");
        assert!(matches!(err, Error::Io { .. }), "{err}");
        assert!(
            err.to_string()
                .starts_with(&format!("start {}: ", dir.join("absent").display())),
            "{err}"
        );
    }

    /// Catches a tail that keeps the head of a long stderr instead of its end.
    #[test]
    fn tail_keeps_the_last_bytes() {
        let mut long = vec![b'a'; TAIL];
        long.extend_from_slice(b"end\n");
        let got = tail(&long);
        assert_eq!(got.len(), TAIL - 1);
        assert!(got.ends_with("aend"), "{got}");
        assert_eq!(tail(b"short\n"), "short");
    }
}
