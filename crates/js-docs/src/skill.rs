//! `js-docs-skill --scratch DIR EXAMPLE...` runs the examples of the skill (skills/jobscheduler/examples), each a transcript
//! written by hand, with `js` against a fake job service in memory ([`crate::fake::FakeJobs`]), and holds every command's output
//! to its transcript.
//!
//! A transcript is a text file of commands, each followed by what it prints:
//!
//! ```text
//! # Lines before the first command are comments or blank.
//! $ js job get --job-id demo-1
//! job.id: demo-1
//! 2> a line the command writes to stderr
//! [exit 3]
//! ```
//!
//! - A line `$ js WORDS` is a command: the words, split at spaces, a word in single quotes kept whole. A command that ends
//!   `<<< 'TEXT'` reads `TEXT` and a newline as its standard input (`--request -`).
//! - The lines up to the next command are its output: a line `2> TEXT` (or `2>` alone) is a line of stderr, a line `[exit N]` its
//!   exit status (0 when there is none), and every other line a line of stdout, blank ones too.
//!
//! The commands of one transcript run in order against one fake, so a job one submits is there for the next; each transcript
//! starts with a fake of its own. A command runs the client's own code (`js_cli::run_with`) with the two flags every call needs
//! put before its words: `--server http://localhost:7300` (the fake answers whatever host is dialed) and `--token-file` of a
//! token file the run writes under the scratch directory, mode 0600. A transcript leaves those two flags out.
//!
//! The run prints, to stderr, one block for each command whose stdout, stderr or exit status is not the transcript's,
//! `FILE:LINE: js WORDS: ...` with what the transcript says and what the command did, and exits 1 when there is one, 0 when every
//! command of every transcript printed what its transcript says, and 2 when it was given no transcript, a transcript it cannot
//! read or parse, or a scratch directory it cannot write the token in.

use std::fmt::Write as _;
use std::io::{Cursor, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use crate::fake::FakeJobs;

/// The server every command is given; the fake answers whatever host and port are dialed.
pub const SERVER: &str = "http://localhost:7300";

/// The token the run writes into its token file.
const TOKEN: &str = "skill-example-token";

/// The usage line, printed with exit status 2.
const USAGE: &str = "usage: js-docs-skill --scratch DIR EXAMPLE...";

/// One command of a transcript and what it prints.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Step {
    /// The line of the command in its transcript, counted from 1.
    pub line: usize,
    /// The words after `js`.
    pub words: Vec<String>,
    /// What the command reads as its standard input.
    pub stdin: String,
    /// What it writes to stdout.
    pub stdout: String,
    /// What it writes to stderr.
    pub stderr: String,
    /// Its exit status.
    pub status: u8,
}

/// What a command did: its stdout, its stderr and its exit status.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    /// What it wrote to stdout.
    pub stdout: String,
    /// What it wrote to stderr.
    pub stderr: String,
    /// Its exit status.
    pub status: u8,
}

/// Why a transcript could not be read as one.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum TranscriptError {
    /// A line before the first command that is neither blank nor a comment.
    #[error("line {0}: only comments and blank lines come before the first command")]
    BeforeFirst(usize),
    /// The transcript has no command.
    #[error("it has no command (a line `$ js ...`)")]
    NoCommand,
    /// A command that does not run `js`.
    #[error("line {0}: a command is `$ js` and its words")]
    NotJs(usize),
    /// A quote that is not closed, or standard input that is not one quoted text.
    #[error("line {0}: {1}")]
    Quote(usize, &'static str),
    /// An exit status that is not a number from 0 to 255.
    #[error("line {0}: an exit status is `[exit N]`, N from 0 to 255")]
    Exit(usize),
}

/// Reads `text` as a transcript (see the module docs).
///
/// # Errors
///
/// A [`TranscriptError`] that names the first line it could not read.
pub fn parse(text: &str) -> Result<Vec<Step>, TranscriptError> {
    let mut steps: Vec<Step> = Vec::new();
    for (at, line) in text.lines().enumerate() {
        let number = at + 1;
        match (line.strip_prefix("$ "), steps.last_mut()) {
            (Some(command), _) => steps.push(command_step(number, command)?),
            (None, Some(step)) => output_line(step, number, line)?,
            (None, None) => {
                if !(line.trim().is_empty() || line.starts_with('#')) {
                    return Err(TranscriptError::BeforeFirst(number));
                }
            }
        }
    }
    match steps.is_empty() {
        true => Err(TranscriptError::NoCommand),
        false => Ok(steps),
    }
}

/// The step of the command line `command` (without its `$ `), at line `number`.
fn command_step(number: usize, command: &str) -> Result<Step, TranscriptError> {
    let rest = command
        .strip_prefix("js ")
        .ok_or(TranscriptError::NotJs(number))?;
    let (rest, stdin) = match rest.split_once(" <<< ") {
        Some((rest, here)) => {
            let text = here
                .strip_prefix('\'')
                .and_then(|here| here.strip_suffix('\''))
                .ok_or(TranscriptError::Quote(
                    number,
                    "standard input is `<<< 'TEXT'`",
                ))?;
            (rest, format!("{text}\n"))
        }
        None => (rest, String::new()),
    };
    Ok(Step {
        line: number,
        words: words(number, rest)?,
        stdin,
        stdout: String::new(),
        stderr: String::new(),
        status: 0,
    })
}

/// The words of `text`: split at spaces, a word in single quotes kept whole.
fn words(number: usize, text: &str) -> Result<Vec<String>, TranscriptError> {
    let mut words = Vec::new();
    let mut rest = text.trim_start();
    while !rest.is_empty() {
        let (word, after) = match rest.strip_prefix('\'') {
            Some(quoted) => quoted
                .split_once('\'')
                .ok_or(TranscriptError::Quote(number, "a quote is not closed"))?,
            None => rest.split_once(' ').unwrap_or((rest, "")),
        };
        words.push(word.to_owned());
        rest = after.trim_start();
    }
    Ok(words)
}

/// Adds the output line `line`, at line `number`, to `step`.
fn output_line(step: &mut Step, number: usize, line: &str) -> Result<(), TranscriptError> {
    if let Some(status) = line.strip_prefix("[exit ") {
        let status = status.strip_suffix(']').and_then(|n| n.parse().ok());
        step.status = status.ok_or(TranscriptError::Exit(number))?;
        return Ok(());
    }
    match line.strip_prefix("2>") {
        Some(text) => {
            step.stderr.push_str(text.strip_prefix(' ').unwrap_or(text));
            step.stderr.push('\n');
        }
        None => {
            step.stdout.push_str(line);
            step.stdout.push('\n');
        }
    }
    Ok(())
}

/// Runs `js` with `words` against `jobs`, with `--server` [`SERVER`] and `--token-file` `token`, and `stdin` as its standard
/// input.
#[must_use]
pub fn run_js(jobs: &FakeJobs, token: &Path, words: &[String], stdin: &str) -> Outcome {
    let mut args: Vec<std::ffi::OsString> = vec![
        "js".into(),
        "--server".into(),
        SERVER.into(),
        "--token-file".into(),
        token.into(),
    ];
    args.extend(words.iter().map(Into::into));
    let services = js_cli::Services::new(Box::new(|_| Ok(())))
        .with_dialer(jobs.dialer())
        .with_stdin(Box::new(Cursor::new(stdin.as_bytes().to_vec())));
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let status = js_cli::run_with(args, &mut stdout, &mut stderr, services);
    Outcome {
        stdout: String::from_utf8_lossy(&stdout).into_owned(),
        stderr: String::from_utf8_lossy(&stderr).into_owned(),
        status,
    }
}

/// Runs the steps of one transcript in order against a fake of their own, and gives a block for each step whose outcome is not
/// the transcript's, each starting `NAME:LINE: js WORDS: `.
#[must_use]
pub fn check(name: &str, steps: &[Step], token: &Path) -> Vec<String> {
    let jobs = FakeJobs::new();
    let mut blocks = Vec::new();
    for step in steps {
        let got = run_js(&jobs, token, &step.words, &step.stdin);
        let want = Outcome {
            stdout: step.stdout.clone(),
            stderr: step.stderr.clone(),
            status: step.status,
        };
        if got != want {
            blocks.push(differs(name, step, &want, &got));
        }
    }
    blocks
}

/// The block that says how `got` differs from `want` for `step` of transcript `name`.
fn differs(name: &str, step: &Step, want: &Outcome, got: &Outcome) -> String {
    let mut block = format!("{name}:{}: js {}:", step.line, step.words.join(" "));
    for (what, want, got) in [
        ("stdout", &want.stdout, &got.stdout),
        ("stderr", &want.stderr, &got.stderr),
    ] {
        if want != got {
            let _ = write!(
                block,
                "\n  {what} differs\n  --- transcript\n{want}  --- js\n{got}"
            );
        }
    }
    if want.status != got.status {
        let _ = write!(
            block,
            "\n  exit status {}, the transcript says {}",
            got.status, want.status
        );
    }
    block
}

/// Writes the token file the commands are given, under `scratch`, made mode 0600 (a file already there keeps its mode), and
/// gives its path.
///
/// # Errors
///
/// The error of making the directory or writing the file.
pub fn token_file(scratch: &Path) -> std::io::Result<PathBuf> {
    std::fs::create_dir_all(scratch)?;
    let path = scratch.join("token");
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)?;
    file.write_all(TOKEN.as_bytes())?;
    Ok(path)
}

/// `js-docs-skill` with the process's arguments and stderr (see the module docs).
#[must_use]
pub fn skill_main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    ExitCode::from(skill_run(&args, &mut std::io::stderr()))
}

/// The run of `js-docs-skill` on `args` (without the program's name), its lines written to `err`: the exit status.
pub fn skill_run(args: &[String], err: &mut dyn Write) -> u8 {
    let (scratch, examples) = match args {
        [flag, scratch, examples @ ..] if flag == "--scratch" && !examples.is_empty() => {
            (scratch, examples)
        }
        _ => {
            let _ = writeln!(err, "{USAGE}");
            return 2;
        }
    };
    let token = match token_file(Path::new(scratch)) {
        Ok(token) => token,
        Err(e) => {
            let _ = writeln!(err, "{scratch}: cannot write the token file: {e}");
            return 2;
        }
    };
    let mut status = 0;
    for example in examples {
        let steps = std::fs::read_to_string(example)
            .map_err(|e| format!("cannot read it: {e}"))
            .and_then(|text| parse(&text).map_err(|e| e.to_string()));
        match steps {
            Err(why) => {
                let _ = writeln!(err, "{example}: {why}");
                return 2;
            }
            Ok(steps) => {
                for block in check(example, &steps, &token) {
                    let _ = writeln!(err, "{block}");
                    status = 1;
                }
            }
        }
    }
    status
}
