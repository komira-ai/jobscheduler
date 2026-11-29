//! `cargo xtask queue-run` run as the built binary in a real git repository (no network), with a
//! stand-in `gh` (a small shell script in the scratch directory that answers the calls the verb
//! makes): which pushes take the merge queue's result and which run every job, the lines
//! appended to the output file and printed, and the exit statuses. The real `gh` is never
//! started.

use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Output};
use std::sync::Mutex;

use js_testkit::dir::TestDir;

/// A script being written is a file open for writing: one test at a time writes and starts its
/// stand-in, or another test's child could hold the descriptor and fail the start ("text file
/// busy").
static SERIAL: Mutex<()> = Mutex::new(());

/// A repository with two commits on `main`: `before` and the pushed `HEAD`.
struct Repo {
    dir: TestDir,
}

impl Repo {
    /// The repository, whose pushed commit writes `changed` (each to a new content).
    fn new(name: &str, changed: &[&str]) -> Repo {
        let repo = Repo {
            dir: TestDir::under(env!("CARGO_TARGET_TMPDIR"), name),
        };
        repo.git(&["init", "--quiet", "-b", "main"]);
        repo.write("Cargo.lock", "before\n");
        repo.write("src/lib.rs", "fn a() {}\n");
        repo.commit("before");
        for file in changed {
            repo.write(file, &format!("pushed {file}\n"));
        }
        repo.commit("pushed");
        repo
    }

    fn write(&self, rel: &str, text: &str) {
        let path = self.dir.join(rel);
        std::fs::create_dir_all(path.parent().expect("parent")).expect("directory");
        std::fs::write(path, text).expect("write");
    }

    fn git(&self, args: &[&str]) -> String {
        let out = Command::new("git")
            .args(["-c", "commit.gpgsign=false", "-c", "user.name=t"])
            .args(["-c", "user.email=t@example.com"])
            .args(args)
            .current_dir(&*self.dir)
            .output()
            .expect("git");
        assert!(out.status.success(), "git {args:?}: {out:?}");
        String::from_utf8(out.stdout)
            .expect("utf-8")
            .trim()
            .to_owned()
    }

    fn commit(&self, message: &str) {
        self.git(&["add", "-A"]);
        self.git(&["commit", "--quiet", "--allow-empty", "-m", message]);
    }

    /// The commit before the push.
    fn before(&self) -> String {
        self.git(&["rev-parse", "HEAD~1"])
    }

    /// The tree of the pushed commit.
    fn tree(&self) -> String {
        self.git(&["rev-parse", "HEAD^{tree}"])
    }

    /// The stand-in `gh`.
    fn gh(&self) -> PathBuf {
        self.dir.join("gh")
    }

    /// The output file.
    fn output_file(&self) -> PathBuf {
        self.dir.join("github_output")
    }
}

/// Runs `queue-run` for `o/r`'s `ci.yml`, jobs `lint` and `test`, key inputs `Cargo.lock` and
/// `rust-toolchain.toml`, in `repo`, with a stand-in `gh` that runs `gh_body`, and `before`,
/// `attempt` and the `git` program.
fn queue_run(repo: &Repo, gh_body: &str, before: &str, attempt: &str, git: &str) -> Output {
    let _serial = SERIAL
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let gh = repo.gh();
    std::fs::write(&gh, format!("#!/bin/sh\n{gh_body}")).expect("script");
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).expect("mode");
    Command::new(env!("CARGO_BIN_EXE_xtask"))
        .args(["queue-run", "--repo", "o/r", "--workflow", "ci.yml"])
        .args(["--job", "lint", "--job", "test"])
        .args([
            "--key-input",
            "Cargo.lock",
            "--key-input",
            "rust-toolchain.toml",
        ])
        .args(["--before", before, "--attempt", attempt, "--git", git])
        .arg("--github-output")
        .arg(repo.output_file())
        .arg("--repo-dir")
        .arg(&*repo.dir)
        .arg("--gh")
        .arg(&gh)
        .output()
        .expect("run xtask")
}

/// The stand-in `gh` that lists one passed run of the merge queue with `tree` (id 41) and
/// answers its jobs, every one passed. Any other call exits 9.
fn gh_body(tree: &str) -> String {
    let runs = format!(
        "{{\"total_count\":1,\"workflow_runs\":[{{\"id\":41,\"event\":\"merge_group\",\
         \"head_branch\":\"gh-readonly-queue/main/pr-7-0123\",\"status\":\"completed\",\
         \"conclusion\":\"success\",\"html_url\":\"https://github.com/o/r/actions/runs/41\",\
         \"head_commit\":{{\"tree_id\":\"{tree}\"}}}}]}}"
    );
    let jobs = "{\"total_count\":3,\"jobs\":[\
        {\"name\":\"lint\",\"status\":\"completed\",\"conclusion\":\"success\"},\
        {\"name\":\"test (1)\",\"status\":\"completed\",\"conclusion\":\"success\"},\
        {\"name\":\"test (2)\",\"status\":\"completed\",\"conclusion\":\"success\"}]}";
    format!(
        "case \"$1 $2\" in\n\
         'api repos/o/r/actions/workflows/ci.yml/runs?event=merge_group&status=success&per_page=100') echo '{runs}';;\n\
         'api repos/o/r/actions/runs/41/jobs?per_page=100&filter=latest') echo '{jobs}';;\n\
         *) exit 9;;\nesac\n"
    )
}

/// Asserts the exit status 0, stdout and the output file of a run.
fn assert_answer(repo: &Repo, out: &Output, stdout: &str, lines: &str) {
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&out.stdout), stdout);
    assert_eq!(String::from_utf8_lossy(&out.stderr), "");
    assert_eq!(
        std::fs::read_to_string(repo.output_file()).expect("output"),
        lines
    );
}

/// Asserts that a first attempt whose key inputs did not change, with a passed queue run of its
/// tree, takes that run's result: `reused=true` and the run's id in the output file, and a line
/// naming the run, the jobs and the tree.
#[test]
fn a_push_of_a_tree_the_queue_passed_reuses_its_run() {
    let repo = Repo::new("queue-run-reused", &["src/lib.rs"]);
    let tree = repo.tree();
    let gh = gh_body(&tree);
    let out = queue_run(&repo, &gh, &repo.before(), "1", "git");
    assert_answer(
        &repo,
        &out,
        &format!(
            "merge group run 41 (https://github.com/o/r/actions/runs/41) passed every job this \
             push runs (lint, test) on tree {tree}: they are not run again\nreused=true\nrun=41\n"
        ),
        "reused=true\nrun=41\n",
    );
}

/// Asserts that a push of a tree no passed queue run has runs every job.
#[test]
fn a_push_of_another_tree_runs_every_job() {
    let repo = Repo::new("queue-run-other-tree", &["src/lib.rs"]);
    let other = "8f00cfc3d1c53ba2d9094f28a1ee4bf2212be8e7";
    let gh = gh_body(other);
    let out = queue_run(&repo, &gh, &repo.before(), "1", "git");
    assert_answer(
        &repo,
        &out,
        &format!(
            "none of the newest 1 runs of ci.yml that passed from a merge group has tree {}: \
             every job runs\nreused=false\n",
            repo.tree()
        ),
        "reused=false\n",
    );
}

/// Asserts that a push that changes a key input runs every job, naming the file, and asks `gh`
/// nothing.
#[test]
fn a_push_that_changes_a_cache_key_runs_every_job() {
    let repo = Repo::new("queue-run-key", &["Cargo.lock", "src/lib.rs"]);
    let gh = "exit 9\n".to_owned();
    let out = queue_run(&repo, &gh, &repo.before(), "1", "git");
    assert_answer(
        &repo,
        &out,
        "this push changes Cargo.lock, which the caches are keyed on, and only a push to main \
         saves them: every job runs\nreused=false\n",
        "reused=false\n",
    );
}

/// Asserts that a re-run (attempt 2) runs every job, whatever the queue's record.
#[test]
fn a_re_run_runs_every_job() {
    let repo = Repo::new("queue-run-attempt", &["src/lib.rs"]);
    let gh = gh_body(&repo.tree());
    let out = queue_run(&repo, &gh, &repo.before(), "2", "git");
    assert_answer(
        &repo,
        &out,
        "this is attempt 2 of the run, and a re-run runs every job\nreused=false\n",
        "reused=false\n",
    );
}

/// Asserts that a `--before` that is not a full commit id (a new branch's zero id is one, and
/// git does not know it) runs every job and is never read as a revision.
#[test]
fn a_push_without_a_commit_before_it_runs_every_job() {
    let repo = Repo::new("queue-run-before", &["src/lib.rs"]);
    let gh = gh_body(&repo.tree());
    let out = queue_run(&repo, &gh, "HEAD~1", "1", "git");
    assert_answer(
        &repo,
        &out,
        "the commit before the push, \"HEAD~1\", is not a full commit id: every job runs\n\
         reused=false\n",
        "reused=false\n",
    );
    std::fs::remove_file(repo.output_file()).expect("remove the output");
    let zero = "0".repeat(40);
    let out = queue_run(&repo, &gh, &zero, "1", "git");
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert_eq!(out.status.code(), Some(0));
    assert!(
        stdout.starts_with(&format!("git diff --name-only {zero} HEAD -- Cargo.lock")),
        "{stdout}"
    );
    assert!(
        stdout.ends_with(": every job runs\nreused=false\n"),
        "{stdout}"
    );
}

/// Asserts that a `git` that does not start runs every job, saying so.
#[test]
fn a_git_that_does_not_start_runs_every_job() {
    let repo = Repo::new("queue-run-no-git", &["src/lib.rs"]);
    let gh = gh_body(&repo.tree());
    let missing = repo.dir.join("no-such-git");
    let out = queue_run(
        &repo,
        &gh,
        &repo.before(),
        "1",
        missing.to_str().expect("utf-8"),
    );
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert_eq!(out.status.code(), Some(0));
    assert!(
        stdout.starts_with(&format!("{} did not start: ", missing.display())),
        "{stdout}"
    );
    assert!(
        stdout.ends_with(": every job runs\nreused=false\n"),
        "{stdout}"
    );
}

/// Asserts that a `gh` that fails, or prints what is not JSON, runs every job: an unread record
/// is never a pass.
#[test]
fn a_gh_that_fails_or_answers_no_json_runs_every_job() {
    let repo = Repo::new("queue-run-gh-fails", &["src/lib.rs"]);
    let gh = "echo 'gh: HTTP 502' >&2\nexit 1\n".to_owned();
    let out = queue_run(&repo, &gh, &repo.before(), "1", "git");
    assert_answer(
        &repo,
        &out,
        &format!(
            "the merge queue's runs could not be read ({} api \
             repos/o/r/actions/workflows/ci.yml/runs?event=merge_group&status=success&per_page=100 \
             failed (exit status: 1): gh: HTTP 502): every job runs\nreused=false\n",
            repo.gh().display()
        ),
        "reused=false\n",
    );
    std::fs::remove_file(repo.output_file()).expect("remove the output");
    let gh = "echo 'not json'\n".to_owned();
    let out = queue_run(&repo, &gh, &repo.before(), "1", "git");
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert_eq!(out.status.code(), Some(0));
    assert!(
        stdout.starts_with(
            "the merge queue's runs could not be read (gh api \
             repos/o/r/actions/workflows/ci.yml/runs?event=merge_group&status=success&per_page=100 \
             did not print JSON: "
        ),
        "{stdout}"
    );
    assert!(
        stdout.ends_with("): every job runs\nreused=false\n"),
        "{stdout}"
    );
}

/// Asserts that an output file that cannot be written is a failure, status 1, naming the file.
#[test]
fn an_output_file_that_cannot_be_written_exits_one() {
    let repo = Repo::new("queue-run-unwritable", &["src/lib.rs"]);
    std::fs::create_dir(repo.output_file()).expect("a directory in the output's place");
    let gh = gh_body(&repo.tree());
    let out = queue_run(&repo, &gh, &repo.before(), "1", "git");
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "");
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        stderr.starts_with(&format!(
            "xtask: cannot write {}: ",
            repo.output_file().display()
        )),
        "{stderr}"
    );
}
