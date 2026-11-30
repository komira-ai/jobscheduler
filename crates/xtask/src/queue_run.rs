//! `queue-run --repo <owner/name> --workflow <file> --job <name>... --key-input <path>...
//! --before <commit> --attempt <n> --github-output <file> [--branch <name>] [--repo-dir <dir>]
//! [--git <program>] [--gh <program>]`: whether a push to main takes the result of the merge
//! queue's run of the same tree instead of running the jobs `--job` names again (the job
//! `queue-run` of `.github/workflows/ci.yml` and of `.github/workflows/release.yml`).
//!
//! The merge queue tests a pull request on a branch `gh-readonly-queue/<branch>/pr-<n>-<sha>`
//! and squash-merges it onto exactly that tree: the commit it pushes to main has the tree of the
//! head commit of the merge group's run (docs/ci.md, "The merge queue"). Running the same jobs
//! on the same tree again tests nothing new.
//!
//! The push takes the queue's result (`reused=true`) only when all of these hold:
//!
//! 1. this is the run's first attempt (`--attempt 1`): a re-run runs every job, as asked;
//! 2. no `--key-input` differs between `--before` (the commit main was at before the push, a
//!    full commit id) and `HEAD`: these are the files the jobs' caches are keyed on, and only a
//!    push to main saves those caches, so a push that moves a key runs its jobs and saves them;
//! 3. among the newest `PER_PAGE` runs of `--workflow` that passed from a merge group, one has
//!    `HEAD`'s tree as the tree of its head commit, its head branch is the merge queue's of
//!    `--branch`, it completed with the conclusion `success`, and in its latest attempt every
//!    job `--job` names is present and every leg of it (a matrix job's legs are named
//!    `<name> (<leg>)`) completed with the conclusion `success`.
//!
//! Otherwise the answer is `reused=false` and every job runs as before. Nothing is taken as a
//! pass that does not show one: a run that failed, was cancelled or has not ended, a job that is
//! missing, skipped or did not succeed, an answer of `gh` that fails or is not the JSON asked
//! for, and a `git` that fails all give `reused=false`, with the reason. `gh` reads its token
//! from the environment; this verb reads none.
//!
//! Appends `reused=<bool>` (and with a reused run `run=<id>`) to `--github-output`, and prints
//! the reason: which run and tree were reused, or why none was. The verb fails only when the
//! output file cannot be written.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::Value;

#[cfg(test)]
mod tests;

/// The entries of the one page read of each list (`per_page`).
const PER_PAGE: usize = 100;

/// The arguments of `queue-run`.
#[derive(clap::Args)]
pub struct Args {
    /// `owner/name` of the repository.
    #[arg(long)]
    pub repo: String,
    /// The file name of the workflow whose merge group runs are read, `ci.yml`.
    #[arg(long)]
    pub workflow: String,
    /// The branch the merge queue merges into.
    #[arg(long, default_value = "main")]
    pub branch: String,
    /// A job the push would run, which the queue's run must have passed (repeatable).
    #[arg(long = "job", required = true)]
    pub jobs: Vec<String>,
    /// A file the jobs' caches are keyed on (repeatable).
    #[arg(long = "key-input", required = true)]
    pub key_inputs: Vec<String>,
    /// The commit the branch was at before the push (`github.event.before`).
    #[arg(long)]
    pub before: String,
    /// The attempt of this run (`github.run_attempt`).
    #[arg(long)]
    pub attempt: u64,
    /// The file the answer is appended to (on Actions, `GITHUB_OUTPUT`).
    #[arg(long)]
    pub github_output: PathBuf,
    /// The checkout of the pushed commit.
    #[arg(long, default_value = ".")]
    pub repo_dir: PathBuf,
    /// The `git` program.
    #[arg(long, default_value = "git")]
    pub git: PathBuf,
    /// The GitHub CLI.
    #[arg(long, default_value = "gh")]
    pub gh: PathBuf,
}

/// Why the answer could not be written.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// The output file could not be appended to.
    #[error("cannot write {}: {source}", path.display())]
    Write {
        /// The output file.
        path: PathBuf,
        /// Why it could not be written.
        #[source]
        source: std::io::Error,
    },
}

/// What the push does.
#[derive(Debug, PartialEq, Eq)]
pub enum Answer {
    /// Take the result of the merge queue's run `run`; `why` names the run and the tree.
    Reused {
        /// The id of the merge group's run.
        run: String,
        /// The line that says which run and tree were reused.
        why: String,
    },
    /// Run every job; the reason.
    Run(String),
}

/// What [`find`] looks for.
pub struct Query<'a> {
    /// `owner/name` of the repository.
    pub repo: &'a str,
    /// The file name of the workflow.
    pub workflow: &'a str,
    /// The branch the merge queue merges into.
    pub branch: &'a str,
    /// The jobs the queue's run must have passed.
    pub jobs: &'a [String],
    /// The tree of the pushed commit.
    pub tree: &'a str,
}

/// The string at `value[key]`, empty when there is none.
fn text<'a>(value: &'a Value, key: &str) -> &'a str {
    value[key].as_str().unwrap_or("")
}

/// Whether `value` (a run or a job) completed with the conclusion `success`.
fn succeeded(value: &Value) -> bool {
    value["status"] == "completed" && value["conclusion"] == "success"
}

/// Why `jobs` (the latest attempt's) do not pass the job `want`: it has no leg, or a leg did
/// not succeed. `None` when every leg succeeded.
fn job_refusal(jobs: &[Value], want: &str) -> Option<String> {
    let leg = format!("{want} (");
    let legs: Vec<&Value> = jobs
        .iter()
        .filter(|job| text(job, "name") == want || text(job, "name").starts_with(&leg))
        .collect();
    if legs.is_empty() {
        return Some(format!("it has no job {want}"));
    }
    legs.into_iter().find(|job| !succeeded(job)).map(|job| {
        format!(
            "its job {} did not pass (status {}, conclusion {})",
            text(job, "name"),
            job["status"],
            job["conclusion"]
        )
    })
}

/// Why the run `run`, listed with the pushed tree, is not taken; `None` when it passed every
/// job of `query`. Its jobs are read through `read`.
fn run_refusal(
    query: &Query<'_>,
    run: &Value,
    read: &mut dyn FnMut(&str) -> Result<Value, String>,
) -> Option<String> {
    let queue = format!("gh-readonly-queue/{}/", query.branch);
    let checks = [
        (run["id"].is_u64(), "it has no id"),
        (
            run["event"] == "merge_group",
            "it is not from a merge group",
        ),
        (
            text(run, "head_branch").starts_with(&queue),
            "its branch is not the merge queue's",
        ),
        (succeeded(run), "it did not complete with success"),
    ];
    if let Some((_, why)) = checks.iter().find(|(ok, _)| !ok) {
        return Some((*why).to_owned());
    }
    let path = format!(
        "repos/{}/actions/runs/{}/jobs?per_page={PER_PAGE}&filter=latest",
        query.repo, run["id"]
    );
    let found = match read(&path) {
        Ok(found) => found,
        Err(why) => return Some(format!("its jobs could not be read: {why}")),
    };
    let jobs = found["jobs"].as_array().map_or(&[][..], Vec::as_slice);
    if found["total_count"].as_u64() != Some(jobs.len() as u64) {
        return Some(format!(
            "{} of its jobs are listed and {} counted",
            jobs.len(),
            found["total_count"]
        ));
    }
    query.jobs.iter().find_map(|want| job_refusal(jobs, want))
}

/// The run of the merge queue whose result the push takes, if any: the newest of the runs of
/// `query.workflow` from a merge group that passed, read through `read` (one page), that has the
/// pushed tree and passed every job of `query`.
pub fn find(query: &Query<'_>, read: &mut dyn FnMut(&str) -> Result<Value, String>) -> Answer {
    let path = format!(
        "repos/{}/actions/workflows/{}/runs?event=merge_group&status=success&per_page={PER_PAGE}",
        query.repo, query.workflow
    );
    let found = match read(&path) {
        Ok(found) => found,
        Err(why) => {
            return Answer::Run(format!(
                "the merge queue's runs could not be read ({why}): every job runs"
            ));
        }
    };
    let Some(runs) = found["workflow_runs"].as_array() else {
        return Answer::Run(format!(
            "gh api {path} gave no list of runs: every job runs"
        ));
    };
    let mut refused = Vec::new();
    for run in runs {
        if run["head_commit"]["tree_id"] != query.tree {
            continue;
        }
        match run_refusal(query, run, read) {
            Some(why) => refused.push(format!("run {} of tree {}: {why}", run["id"], query.tree)),
            None => {
                return Answer::Reused {
                    run: run["id"].to_string(),
                    why: format!(
                        "merge group run {} ({}) passed every job this push runs ({}) on tree {}: \
                         they are not run again",
                        run["id"],
                        text(run, "html_url"),
                        query.jobs.join(", "),
                        query.tree
                    ),
                };
            }
        }
    }
    if refused.is_empty() {
        return Answer::Run(format!(
            "none of the newest {} runs of {} that passed from a merge group has tree {}: \
             every job runs",
            runs.len(),
            query.workflow,
            query.tree
        ));
    }
    Answer::Run(format!(
        "no run of the merge queue is taken ({}): every job runs",
        refused.join("; ")
    ))
}

/// What `program args` printed in `dir`, or why it did not run or failed.
fn output(program: &Path, args: &[&str], dir: &Path) -> Result<String, String> {
    let out = Command::new(program)
        .args(args)
        .current_dir(dir)
        .output()
        .map_err(|e| format!("{} did not start: {e}", program.display()))?;
    if !out.status.success() {
        return Err(format!(
            "{} {} failed ({}): {}",
            program.display(),
            args.join(" "),
            out.status,
            String::from_utf8_lossy(&out.stderr).trim_end()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

/// What `gh api <path>` answered, as JSON.
fn gh_api(gh: &Path, dir: &Path, path: &str) -> Result<Value, String> {
    let text = output(gh, &["api", path], dir)?;
    serde_json::from_str(&text).map_err(|e| format!("gh api {path} did not print JSON: {e}"))
}

/// Whether `text` is a full commit id: 40 (SHA-1) or 64 (SHA-256) lowercase hex digits.
fn is_commit_id(text: &str) -> bool {
    matches!(text.len(), 40 | 64) && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// The answer for `args`: the rules of the module docs, in order.
#[must_use]
pub fn answer(args: &Args) -> Answer {
    if args.attempt != 1 {
        return Answer::Run(format!(
            "this is attempt {} of the run, and a re-run runs every job",
            args.attempt
        ));
    }
    if !is_commit_id(&args.before) {
        return Answer::Run(format!(
            "the commit before the push, {:?}, is not a full commit id: every job runs",
            args.before
        ));
    }
    let tree = match output(
        &args.git,
        &["rev-parse", "--verify", "HEAD^{tree}"],
        &args.repo_dir,
    ) {
        Ok(tree) => tree,
        Err(why) => return Answer::Run(format!("{why}: every job runs")),
    };
    let mut diff = vec!["diff", "--name-only", args.before.as_str(), "HEAD", "--"];
    diff.extend(args.key_inputs.iter().map(String::as_str));
    match output(&args.git, &diff, &args.repo_dir) {
        Err(why) => return Answer::Run(format!("{why}: every job runs")),
        Ok(changed) if !changed.is_empty() => {
            return Answer::Run(format!(
                "this push changes {}, which the caches are keyed on, and only a push to main \
                 saves them: every job runs",
                changed.lines().collect::<Vec<_>>().join(", ")
            ));
        }
        Ok(_) => {}
    }
    let query = Query {
        repo: &args.repo,
        workflow: &args.workflow,
        branch: &args.branch,
        jobs: &args.jobs,
        tree: &tree,
    };
    find(&query, &mut |path| gh_api(&args.gh, &args.repo_dir, path))
}

/// Takes the answer for `args`, appends it to `--github-output` and returns the reason.
///
/// # Errors
/// [`Error::Write`] when the output file cannot be appended to.
pub fn run(args: &Args) -> Result<String, Error> {
    let (lines, why) = match answer(args) {
        Answer::Reused { run, why } => (format!("reused=true\nrun={run}\n"), why),
        Answer::Run(why) => ("reused=false\n".to_owned(), why),
    };
    let write = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&args.github_output)
        .and_then(|mut file| file.write_all(lines.as_bytes()));
    write.map_err(|source| Error::Write {
        path: args.github_output.clone(),
        source,
    })?;
    Ok(format!("{why}\n{}", lines.trim_end()))
}
