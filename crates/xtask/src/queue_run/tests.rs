//! `queue-run`'s lookup ([`find`]) over canned answers of the GitHub API: which run of the merge
//! queue a push takes, and every record that is not taken as a pass. No program is started.

use serde_json::{Value, json};

use super::*;

const TREE: &str = "355605268396ed9db84b7dbf962028f61642244b";
const OTHER_TREE: &str = "8f00cfc3d1c53ba2d9094f28a1ee4bf2212be8e7";
const RUNS: &str =
    "repos/o/r/actions/workflows/ci.yml/runs?event=merge_group&status=success&per_page=100";

fn jobs_wanted() -> Vec<String> {
    vec!["lint".to_owned(), "test".to_owned()]
}

/// A run of the merge queue that passed, with `tree` as its head commit's tree.
fn run(id: u64, tree: &str) -> Value {
    json!({
        "id": id,
        "event": "merge_group",
        "head_branch": "gh-readonly-queue/main/pr-7-0123",
        "status": "completed",
        "conclusion": "success",
        "html_url": format!("https://github.com/o/r/actions/runs/{id}"),
        "head_commit": {"id": "c0ffee", "tree_id": tree},
    })
}

/// A job that ended with `conclusion`.
fn job(name: &str, conclusion: &str) -> Value {
    json!({"name": name, "status": "completed", "conclusion": conclusion})
}

/// The answer of a list of jobs that GitHub counts in full.
fn jobs_page(jobs: &[Value]) -> Value {
    json!({"total_count": jobs.len(), "jobs": jobs})
}

/// Every job `jobs_wanted` names, passed: `lint` and the two legs of `test`, and one more.
fn all_passed() -> Vec<Value> {
    vec![
        job("lint", "success"),
        job("test (1)", "success"),
        job("test (2)", "success"),
        job("all-passed", "success"),
    ]
}

/// [`find`] for the pushed tree [`TREE`] over `answers` (each a path and its answer, `None` for
/// a call that fails); a call not among them fails the test. Also returns the paths read.
fn find_over(answers: &[(String, Option<Value>)]) -> (Answer, Vec<String>) {
    let jobs = jobs_wanted();
    let query = Query {
        repo: "o/r",
        workflow: "ci.yml",
        branch: "main",
        jobs: &jobs,
        tree: TREE,
    };
    let mut read_paths = Vec::new();
    let answer = find(&query, &mut |path| {
        read_paths.push(path.to_owned());
        match answers.iter().find(|(p, _)| p == path) {
            Some((_, Some(value))) => Ok(value.clone()),
            Some((_, None)) => Err("HTTP 502".to_owned()),
            None => panic!("unexpected read of {path}"),
        }
    });
    (answer, read_paths)
}

fn jobs_path(id: u64) -> String {
    format!("repos/o/r/actions/runs/{id}/jobs?per_page=100&filter=latest")
}

fn runs_answer(runs: &[Value]) -> (String, Option<Value>) {
    (
        RUNS.to_owned(),
        Some(json!({"total_count": runs.len(), "workflow_runs": runs})),
    )
}

/// The answer for one run of the pushed tree, `listed`, whose jobs are `jobs`.
fn one_run(listed: Value, jobs: &[Value]) -> Answer {
    let id = listed["id"].as_u64().unwrap_or(0);
    find_over(&[
        runs_answer(&[listed]),
        (jobs_path(id), Some(jobs_page(jobs))),
    ])
    .0
}

fn refused(why: &str) -> Answer {
    Answer::Run(format!(
        "no run of the merge queue is taken (run 41 of tree {TREE}: {why}): every job runs"
    ))
}

/// Asserts that a run of the merge queue with the pushed tree, which passed every job asked for
/// (a matrix job in each of its legs), is taken, and the line names the run, its link, the jobs
/// and the tree.
#[test]
fn a_passed_queue_run_of_the_same_tree_is_reused() {
    let (answer, read) = find_over(&[
        runs_answer(&[run(40, OTHER_TREE), run(41, TREE)]),
        (jobs_path(41), Some(jobs_page(&all_passed()))),
    ]);
    assert_eq!(
        answer,
        Answer::Reused {
            run: "41".to_owned(),
            why: format!(
                "merge group run 41 (https://github.com/o/r/actions/runs/41) passed every job \
                 this push runs (lint, test) on tree {TREE}: they are not run again"
            ),
        }
    );
    // The run of the other tree is never looked into.
    assert_eq!(read, [RUNS.to_owned(), jobs_path(41)]);
}

/// Asserts that when no listed run has the pushed tree every job runs, and no run's jobs are
/// read; also with no run at all.
#[test]
fn no_queue_run_of_the_same_tree_runs_every_job() {
    let (answer, read) = find_over(&[runs_answer(&[run(40, OTHER_TREE), run(39, OTHER_TREE)])]);
    assert_eq!(
        answer,
        Answer::Run(format!(
            "none of the newest 2 runs of ci.yml that passed from a merge group has tree \
             {TREE}: every job runs"
        ))
    );
    assert_eq!(read, [RUNS.to_owned()]);
    let (answer, _) = find_over(&[runs_answer(&[])]);
    assert_eq!(
        answer,
        Answer::Run(format!(
            "none of the newest 0 runs of ci.yml that passed from a merge group has tree \
             {TREE}: every job runs"
        ))
    );
}

/// Asserts that a run of the same tree that failed, was cancelled or has not ended is never
/// taken, even when its jobs would pass, and its jobs are not read.
#[test]
fn a_queue_run_that_did_not_pass_is_not_reused() {
    for (status, conclusion) in [
        ("completed", "failure"),
        ("completed", "cancelled"),
        ("in_progress", "success"),
    ] {
        let mut listed = run(41, TREE);
        listed["status"] = json!(status);
        listed["conclusion"] = json!(conclusion);
        let (answer, read) = find_over(&[runs_answer(&[listed])]);
        assert_eq!(
            answer,
            refused("it did not complete with success"),
            "{status} {conclusion}"
        );
        assert_eq!(read, [RUNS.to_owned()]);
    }
}

/// Asserts that a run of the same tree is not taken when it is not the merge queue's: another
/// event, a branch that is not the queue's of main, or no id.
#[test]
fn a_run_that_is_not_the_merge_queues_is_not_reused() {
    let mut push = run(41, TREE);
    push["event"] = json!("push");
    assert_eq!(
        one_run(push, &all_passed()),
        refused("it is not from a merge group")
    );
    for branch in [
        "main",
        "gh-readonly-queue/release/pr-7-0123",
        "gh-readonly-queue/mainline/pr-7",
    ] {
        let mut other = run(41, TREE);
        other["head_branch"] = json!(branch);
        assert_eq!(
            one_run(other, &all_passed()),
            refused("its branch is not the merge queue's"),
            "{branch}"
        );
    }
    let mut no_id = run(41, TREE);
    no_id["id"] = json!("41");
    assert_eq!(
        find_over(&[runs_answer(&[no_id])]).0,
        Answer::Run(format!(
            "no run of the merge queue is taken (run \"41\" of tree {TREE}: it has no id): \
             every job runs"
        ))
    );
}

/// Asserts that a run is not taken when a job asked for is missing from it (a job whose name
/// only starts like it does not stand in), or when any leg of a job did not succeed.
#[test]
fn a_queue_run_missing_or_failing_a_job_is_not_reused() {
    let no_lint = [
        job("lint-site", "success"),
        job("linter (1)", "success"),
        job("test (1)", "success"),
    ];
    assert_eq!(
        one_run(run(41, TREE), &no_lint),
        refused("it has no job lint")
    );
    let no_test = [job("lint", "success"), job("tests", "success")];
    assert_eq!(
        one_run(run(41, TREE), &no_test),
        refused("it has no job test")
    );
    for (conclusion, why) in [
        ("failure", "status \"completed\", conclusion \"failure\""),
        ("skipped", "status \"completed\", conclusion \"skipped\""),
        (
            "cancelled",
            "status \"completed\", conclusion \"cancelled\"",
        ),
    ] {
        let jobs = [
            job("lint", "success"),
            job("test (1)", "success"),
            job("test (2)", conclusion),
        ];
        assert_eq!(
            one_run(run(41, TREE), &jobs),
            refused(&format!("its job test (2) did not pass ({why})"))
        );
    }
    let running = [
        job("lint", "success"),
        json!({"name": "test (1)", "status": "in_progress", "conclusion": null}),
    ];
    assert_eq!(
        one_run(run(41, TREE), &running),
        refused("its job test (1) did not pass (status \"in_progress\", conclusion null)")
    );
    let lint_failed = [job("lint", "failure"), job("test (1)", "success")];
    assert_eq!(
        one_run(run(41, TREE), &lint_failed),
        refused("its job lint did not pass (status \"completed\", conclusion \"failure\")")
    );
}

/// Asserts that a run whose jobs cannot be read, or are not all on the page read, is not taken.
#[test]
fn a_queue_run_whose_jobs_are_not_all_read_is_not_reused() {
    assert_eq!(
        find_over(&[runs_answer(&[run(41, TREE)]), (jobs_path(41), None)]).0,
        refused("its jobs could not be read: HTTP 502")
    );
    let short = json!({"total_count": 120, "jobs": all_passed()});
    assert_eq!(
        find_over(&[runs_answer(&[run(41, TREE)]), (jobs_path(41), Some(short))]).0,
        refused("4 of its jobs are listed and 120 counted")
    );
    let no_list = json!({"message": "Not Found"});
    assert_eq!(
        find_over(&[
            runs_answer(&[run(41, TREE)]),
            (jobs_path(41), Some(no_list))
        ])
        .0,
        refused("0 of its jobs are listed and null counted")
    );
}

/// Asserts that when one run of the tree is refused and a later one in the list passed, the
/// passed one is taken.
#[test]
fn a_passed_run_is_taken_after_a_refused_one_of_the_same_tree() {
    let failed_jobs = [job("lint", "failure"), job("test (1)", "success")];
    let (answer, read) = find_over(&[
        runs_answer(&[run(42, TREE), run(41, TREE)]),
        (jobs_path(42), Some(jobs_page(&failed_jobs))),
        (jobs_path(41), Some(jobs_page(&all_passed()))),
    ]);
    assert!(
        matches!(&answer, Answer::Reused { run, .. } if run == "41"),
        "{answer:?}"
    );
    assert_eq!(read, [RUNS.to_owned(), jobs_path(42), jobs_path(41)]);
}

/// Asserts that a list of runs that cannot be read, or is not a list, runs every job.
#[test]
fn runs_that_cannot_be_read_run_every_job() {
    assert_eq!(
        find_over(&[(RUNS.to_owned(), None)]).0,
        Answer::Run(
            "the merge queue's runs could not be read (HTTP 502): every job runs".to_owned()
        )
    );
    assert_eq!(
        find_over(&[(RUNS.to_owned(), Some(json!({"message": "Bad credentials"})))]).0,
        Answer::Run(format!(
            "gh api {RUNS} gave no list of runs: every job runs"
        ))
    );
}

/// Asserts that only full lowercase commit ids of SHA-1 or SHA-256 length are commit ids.
#[test]
fn only_a_full_lowercase_commit_id_is_one() {
    let sha1 = "0123456789abcdef0123456789abcdef01234567";
    let sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    assert!(is_commit_id(sha1));
    assert!(is_commit_id(sha256));
    for bad in [
        "",
        "HEAD",
        &sha1[..39],
        &format!("{sha1}0"),
        &sha1.to_uppercase(),
        &sha1.replace('a', "g"),
        "--output=0123456789abcdef0123456789abcdef0123",
    ] {
        assert!(!is_commit_id(bad), "{bad}");
    }
}
