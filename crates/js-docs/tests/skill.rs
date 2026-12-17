//! The run of the skill's examples (`js-docs-skill`, `js_docs::skill`): the transcripts of skills/jobscheduler/examples run
//! against the fake job service and print what they say, a transcript a command does not match fails naming it, and the
//! transcript format reads as its docs say.

use std::path::{Path, PathBuf};
use std::process::Command;

use js_docs::skill::{Step, TranscriptError, check, parse, skill_run, token_file};

/// A scratch directory of its own for the test `name`, empty.
fn scratch(name: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("skill")
        .join(name);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("make the scratch directory");
    dir
}

/// The skill's examples, in the order of their names.
fn examples() -> Vec<PathBuf> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../skills/jobscheduler/examples");
    let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
        .expect("read the examples")
        .map(|entry| entry.expect("an entry").path())
        .collect();
    files.sort();
    files
}

/// The run of `js-docs-skill` with `args`: its status and what it wrote to stderr.
fn run(args: &[String]) -> (u8, String) {
    let mut err = Vec::new();
    let status = skill_run(args, &mut err);
    (status, String::from_utf8(err).expect("utf-8"))
}

fn strings(args: &[&str]) -> Vec<String> {
    args.iter().map(|arg| (*arg).to_owned()).collect()
}

/// A step of `words` that prints `stdout` and exits 0.
fn step(line: usize, words: &[&str], stdout: &str) -> Step {
    Step {
        line,
        words: strings(words),
        stdin: String::new(),
        stdout: stdout.to_owned(),
        stderr: String::new(),
        status: 0,
    }
}

/// Asserts that every example of the skill runs against the fake and prints, command by command, what its transcript says:
/// the three transcripts of skills/jobscheduler/examples, each with a fake of its own. Catches a transcript that drifted from
/// what `js` prints, and a fake that no longer answers as the transcripts were written.
#[test]
fn skill_example_runs_against_fake() {
    let files = examples();
    let names: Vec<String> = files
        .iter()
        .map(|file| {
            file.file_name()
                .expect("a name")
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    assert_eq!(
        names,
        ["json-and-call.txt", "mistakes.txt", "submit-and-read.txt"]
    );
    let mut args = strings(&["--scratch", scratch("examples").to_str().expect("utf-8")]);
    args.extend(files.iter().map(|file| file.to_string_lossy().into_owned()));
    assert_eq!(run(&args), (0, String::new()));
}

/// Asserts that a transcript whose command has a flag spelt wrong fails: `--jobid` for `--job-id` in a copy of a real
/// transcript, its output left as written, is exit 1 with a block that names the file, the line and the command, and says
/// that stdout, stderr and the exit status each differ from the transcript. Catches a run that passes whatever a command
/// prints.
#[test]
fn skill_example_wrong_flag_fails() {
    let dir = scratch("wrong-flag");
    let example = dir.join("wrong.txt");
    let text = "$ js job submit --id w-1 --spec.image r.example/a@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 --spec.wall-limit-seconds 90\n\
                job.id: w-1\n\
                job.spec.job_id: w-1\n\
                job.spec.image: r.example/a@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n\
                job.spec.wall_limit_seconds: 90\n\
                job.state: queued\n\
                job.times.queued_at_ms: 1798761600000\n\
                job.client: default\n\
                job.attempt: 1\n\
                $ js job cancel --jobid w-1\n\
                job.id: w-1\n";
    std::fs::write(&example, text).expect("write the transcript");
    let example = example.to_string_lossy().into_owned();
    let args = strings(&[
        "--scratch",
        dir.join("s").to_str().expect("utf-8"),
        &example,
    ]);
    let (status, err) = run(&args);
    assert_eq!(status, 1, "{err}");
    let head = format!(
        "{example}:10: js job cancel --jobid w-1:\n  stdout differs\n  --- transcript\njob.id: w-1\n  --- js\n\n  stderr differs\n  --- transcript\n  --- js\nerror: unexpected argument '--jobid' found\n"
    );
    assert!(err.starts_with(&head), "{err}");
    assert!(
        err.ends_with("\n  exit status 2, the transcript says 0\n"),
        "{err}"
    );
}

/// Asserts that a transcript reads into its steps: comments and blank lines before the first command are skipped; a
/// command's words split at spaces with a quoted word kept whole; `<<< 'TEXT'` is its stdin with a newline; `2> TEXT` and
/// `2>` are lines of stderr; `[exit N]` is its status; every other line, a blank one too, is stdout.
#[test]
fn a_transcript_reads_into_its_steps() {
    let text = "# a comment\n\n$ js job get --job-id 'a b'\nline one\n\n2> warned\n2>\n[exit 3]\n$ js call X/Y --request - <<< '{\"a\": 1}'\n";
    let steps = parse(text).expect("a transcript");
    assert_eq!(
        steps,
        [
            Step {
                line: 3,
                words: strings(&["job", "get", "--job-id", "a b"]),
                stdin: String::new(),
                stdout: "line one\n\n".to_owned(),
                stderr: "warned\n\n".to_owned(),
                status: 3,
            },
            Step {
                line: 9,
                words: strings(&["call", "X/Y", "--request", "-"]),
                stdin: "{\"a\": 1}\n".to_owned(),
                stdout: String::new(),
                stderr: String::new(),
                status: 0,
            },
        ]
    );
}

/// Asserts each fault a transcript is refused for, with the line it names and the message it prints: text before the first
/// command, no command, a command that is not `js`, a quote not closed, stdin not quoted, and an exit status that is not a
/// number from 0 to 255 or not closed. Catches a transcript read as fewer commands than it holds.
#[test]
fn a_transcript_that_is_not_one_is_refused() {
    let cases = [
        ("stray\n$ js a\n", TranscriptError::BeforeFirst(1)),
        ("# only a comment\n", TranscriptError::NoCommand),
        ("$ ls -l\n", TranscriptError::NotJs(1)),
        (
            "$ js 'open\n",
            TranscriptError::Quote(1, "a quote is not closed"),
        ),
        (
            "$ js a <<< open\n",
            TranscriptError::Quote(1, "standard input is `<<< 'TEXT'`"),
        ),
        ("$ js a\n[exit 256]\n", TranscriptError::Exit(2)),
        ("$ js a\n[exit 1\n", TranscriptError::Exit(2)),
    ];
    for (text, error) in cases {
        assert_eq!(parse(text), Err(error), "{text}");
    }
    let messages = [
        TranscriptError::BeforeFirst(4).to_string(),
        TranscriptError::NoCommand.to_string(),
        TranscriptError::NotJs(2).to_string(),
        TranscriptError::Quote(5, "why").to_string(),
        TranscriptError::Exit(6).to_string(),
    ];
    assert_eq!(
        messages,
        [
            "line 4: only comments and blank lines come before the first command",
            "it has no command (a line `$ js ...`)",
            "line 2: a command is `$ js` and its words",
            "line 5: why",
            "line 6: an exit status is `[exit N]`, N from 0 to 255",
        ]
    );
}

/// Asserts that a step whose stderr alone differs names stderr and nothing else, and one whose status alone differs names
/// the status alone: `js --help` of the transcript's stdout. Catches a report that names a stream that matched.
#[test]
fn a_difference_names_only_what_differs() {
    let dir = scratch("differs");
    let token = token_file(&dir).expect("the token file");
    let help = skill_help(&token);
    let mut stderr_only = step(1, &["--help"], &help);
    stderr_only.stderr = "noise\n".to_owned();
    let mut status_only = step(2, &["--help"], &help);
    status_only.status = 7;
    let blocks = check("t.txt", &[stderr_only, status_only], &token);
    assert_eq!(
        blocks,
        [
            "t.txt:1: js --help:\n  stderr differs\n  --- transcript\nnoise\n  --- js\n".to_owned(),
            "t.txt:2: js --help:\n  exit status 0, the transcript says 7".to_owned(),
        ]
    );
}

/// What `js --help` prints, through the fake's run: the stdout a step of it matches.
fn skill_help(token: &Path) -> String {
    let outcome = js_docs::skill::run_js(
        &js_docs::fake::FakeJobs::new(),
        token,
        &strings(&["--help"]),
        "",
    );
    assert_eq!((outcome.status, outcome.stderr.as_str()), (0, ""));
    outcome.stdout
}

/// Asserts that the token file is written mode 0600 under the scratch directory, which is made when it is not there, and
/// holds a token; and that a directory at the token's path is an error.
#[test]
fn the_token_file_is_mode_0600_under_the_scratch_directory() {
    use std::os::unix::fs::PermissionsExt;
    let dir = scratch("token").join("deeper");
    let token = token_file(&dir).expect("the token file");
    assert_eq!(token, dir.join("token"));
    let mode = std::fs::metadata(&token)
        .expect("its metadata")
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o600);
    assert!(
        !std::fs::read_to_string(&token)
            .expect("its text")
            .is_empty()
    );
    let taken = scratch("token-taken");
    std::fs::create_dir(taken.join("token")).expect("a directory where the token goes");
    assert!(token_file(&taken).is_err());
}

/// Asserts the runs that exit 2 and what each prints: no flag, another flag, no transcript, a scratch directory that is a
/// file, a transcript that cannot be read, and one that is not a transcript.
#[test]
fn a_run_that_cannot_start_or_read_a_transcript_exits_2() {
    let dir = scratch("usage");
    let file = dir.join("a-file");
    std::fs::write(&file, "x").expect("write a file");
    let not_transcript = dir.join("stray.txt");
    std::fs::write(&not_transcript, "stray\n").expect("write it");
    let scratch_dir = dir.join("s");
    let s = scratch_dir.to_str().expect("utf-8");
    let usage = "usage: js-docs-skill --scratch DIR EXAMPLE...\n";
    assert_eq!(run(&[]), (2, usage.to_owned()));
    assert_eq!(run(&strings(&["--out", s, "x.txt"])), (2, usage.to_owned()));
    assert_eq!(run(&strings(&["--scratch", s])), (2, usage.to_owned()));
    let (status, err) = run(&strings(&[
        "--scratch",
        file.to_str().expect("utf-8"),
        "x.txt",
    ]));
    assert_eq!(status, 2);
    assert!(
        err.starts_with(&format!(
            "{}: cannot write the token file: ",
            file.display()
        )),
        "{err}"
    );
    let missing = dir.join("missing.txt");
    let (status, err) = run(&strings(&[
        "--scratch",
        s,
        missing.to_str().expect("utf-8"),
    ]));
    assert_eq!(status, 2);
    assert!(
        err.starts_with(&format!("{}: cannot read it: ", missing.display())),
        "{err}"
    );
    let (status, err) = run(&strings(&[
        "--scratch",
        s,
        not_transcript.to_str().expect("utf-8"),
    ]));
    assert_eq!(
        (status, err),
        (
            2,
            format!(
                "{}: line 1: only comments and blank lines come before the first command\n",
                not_transcript.display()
            )
        )
    );
}

/// Asserts that the binary forwards its arguments and its status: with no argument it prints its usage and exits 2.
#[test]
fn the_binary_forwards_its_arguments_and_status() {
    let exe = env!("CARGO_BIN_EXE_js-docs-skill");
    let out = Command::new(exe).output().expect("run js-docs-skill");
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "usage: js-docs-skill --scratch DIR EXAMPLE...\n"
    );
}
