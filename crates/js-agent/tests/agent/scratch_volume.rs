//! The scratch volume flags (`--scratch-image` with `--scratch-image-gib`, `--scratch-device`):
//! the agent takes them and does nothing with them (`js-agent crun-scratch` reads them from the
//! flags file), and an agent that runs no job refuses each by name, as every runtime flag.
//! (Linux only: only the Linux build has them.)

use crate::support::{CountingSleeper, Lowest, Script, ScriptConnector, code, flags, linux_host};
use crate::support::{run_defaulted, welcome};

/// Runs an agent with `--no-jobs` and `given`, and returns its exit status, what it wrote on
/// standard error, and how many requests it sent.
fn no_jobs_with(given: &[&str]) -> (String, String, usize) {
    let (script, sent) = Script::new(vec![welcome(1)]);
    let mut sleeper = CountingSleeper::stopping_at(1);
    let mut args = vec!["--no-jobs"];
    args.extend(given);
    let ran = run_defaulted(
        &flags(&args),
        &linux_host(),
        &ScriptConnector::of(script),
        &mut sleeper,
        &mut Lowest,
    );
    let sent = sent.borrow().len();
    (ran.status(), ran.err, sent)
}

/// Proves an agent that runs no job refuses a scratch device by name, with exit status 2,
/// before it registers or sends anything. Catches a scratch setting accepted and ignored on a
/// host that runs no job.
#[test]
fn an_agent_with_no_jobs_refuses_a_scratch_device() {
    let (status, err, sent) = no_jobs_with(&["--scratch-device", "/dev/disk/by-label/scratch"]);
    assert_eq!(status, code(2), "{err}");
    assert!(
        err.contains("js-agent: --scratch-device: not with --no-jobs (an agent that runs no job)"),
        "{err}"
    );
    assert_eq!(sent, 0, "nothing is sent, no registration");
}

/// Proves an agent that runs no job refuses a whole scratch image setting (the image with its
/// size) by name, with exit status 2, before it registers or sends anything.
#[test]
fn an_agent_with_no_jobs_refuses_a_scratch_image_with_its_size() {
    let (status, err, sent) = no_jobs_with(&[
        "--scratch-image",
        "/var/lib/js-agent-scratch.img",
        "--scratch-image-gib",
        "100",
    ]);
    assert_eq!(status, code(2), "{err}");
    assert!(
        err.contains("js-agent: --scratch-image: not with --no-jobs (an agent that runs no job)"),
        "{err}"
    );
    assert_eq!(sent, 0, "nothing is sent, no registration");
}
