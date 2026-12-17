//! What the agent's jobs-mode suite judges by (`js_blackbox::jobs_mode`), on its own: the
//! wire's job start, the reader and the judge of a job's end, the class of a refusal, and the
//! readers of the agent's findings, on answers and journal lines written out here. Nothing here
//! starts a program, opens a socket or boots a VM.

use js_blackbox::jobs_mode::{
    Backoff, CEILING_MS, End, FIRST_WAIT_MS, GAP_FAILURES, JOBS, PROVIDER_WAIT_SECS, Want,
    backoff_problems, backoffs, call_problem, ceiling_ms, down_then_up, end, job_fault, job_start,
    judge_end, start_failures, tree_line, unstarted,
};
use serde_json::{Value, json};

/// A finding line as the agent's journal prints it.
fn line(run: &str, code: &str, message: &str) -> String {
    format!(
        "job: Finding(Finding {{ run_id: Some({run:?}), code: {code:?}, message: {message:?} }})"
    )
}

/// The message of a `provider-backoff` finding.
fn backoff_message(call: &str, source: u32, in_a_row: u32, wait_ms: u64) -> String {
    format!(
        "the provider tierstore did not serve the {call} of source {source} ({in_a_row} in a \
         row): the \"tree\" is not ready; asked again in {wait_ms} ms; this agent: 1 Prepares \
         not served, 2 calls sent again"
    )
}

/// A [`Backoff`] of the run `run`'s source 0.
fn backoff(run: &str, in_a_row: u32, wait_ms: u64) -> Backoff {
    Backoff {
        run: run.to_owned(),
        call: "Mount".to_owned(),
        source: 0,
        in_a_row,
        wait_ms,
    }
}

/// A result of the allocation `a1` with `outcome` and the fields `more`.
fn result(outcome: &str, more: &Value) -> Value {
    let mut result = json!({"job_id": "j", "allocation_id": "a1", "outcome": outcome});
    for (key, value) in more.as_object().into_iter().flatten() {
        result[key] = value.clone();
    }
    result
}

#[test]
fn the_numbers_of_the_test_are_those_its_header_gives() {
    assert_eq!(JOBS, 4);
    assert_eq!(PROVIDER_WAIT_SECS, 60);
    assert_eq!(GAP_FAILURES, 3);
    assert_eq!((FIRST_WAIT_MS, CEILING_MS), (1_000, 16_000));
}

#[test]
fn the_ceiling_of_a_wait_doubles_with_each_failure_up_to_sixteen_seconds() {
    let ceilings: Vec<u64> = (0..7).map(ceiling_ms).collect();
    assert_eq!(
        ceilings,
        [1_000, 2_000, 4_000, 8_000, 16_000, 16_000, 16_000]
    );
    assert_eq!(ceiling_ms(u32::MAX), 16_000);
}

#[test]
fn a_job_s_tree_line_names_the_job() {
    assert_eq!(tree_line("a1-0"), "the tree of a1-0\n");
}

#[test]
fn a_job_start_names_the_tree_read_only_and_the_put_directory_read_write() {
    let command = ["/hog".to_owned(), "job".to_owned()];
    let start = job_start(
        ("a1-0", "a1-0-1"),
        "reg/img@sha256:ab",
        &command,
        ("t", "p"),
    );
    assert_eq!(
        start,
        json!({
            "type": "job_start",
            "job_id": "a1-0",
            "allocation_id": "a1-0-1",
            "image": "reg/img@sha256:ab",
            "command": ["/hog", "job"],
            "booked": {"cpu_millis": 250, "memory_bytes": 268_435_456},
            "wall_ms": 1_800_000,
            "mounts": [
                {
                    "source": {"type": "provider", "provider": "tierstore", "ref": "t"},
                    "target": "/tree",
                },
                {
                    "source": {"type": "provider", "provider": "tierstore", "ref": "p"},
                    "target": "/out",
                    "mode": "read_write",
                },
            ],
        })
    );
}

#[test]
fn an_end_reads_every_field_of_a_result() {
    let read = end(&result(
        "failed",
        &json!({
            "exit_code": 3,
            "detail": "d",
            "input_failure": "input-unreadable",
            "log_tail": {"stdout": "out", "stderr": "err", "truncated": false},
        }),
    ));
    assert_eq!(
        read,
        Ok(End {
            allocation_id: "a1".to_owned(),
            outcome: "failed".to_owned(),
            exit_code: Some(3),
            detail: Some("d".to_owned()),
            input_failure: Some("input-unreadable".to_owned()),
            stdout: "out".to_owned(),
            stderr: "err".to_owned(),
        })
    );
}

#[test]
fn an_end_leaves_out_what_a_result_leaves_out() {
    let read = end(&result("failed_to_start", &json!({})));
    assert_eq!(
        read,
        Ok(End {
            allocation_id: "a1".to_owned(),
            outcome: "failed_to_start".to_owned(),
            exit_code: None,
            detail: None,
            input_failure: None,
            stdout: String::new(),
            stderr: String::new(),
        })
    );
}

#[test]
fn an_answer_with_no_allocation_or_no_outcome_is_not_a_result() {
    assert_eq!(
        end(&json!({"outcome": "succeeded"})),
        Err(r#"not a job's result: {"outcome":"succeeded"}"#.to_owned())
    );
    assert_eq!(
        end(&json!({"allocation_id": "a1"})),
        Err(r#"not a job's result: {"allocation_id":"a1"}"#.to_owned())
    );
    assert_eq!(
        judge_end(&json!({}), &Want::InputUnreadable),
        Err("not a job's result: {}".to_owned())
    );
}

#[test]
fn a_job_that_exited_0_printing_its_line_is_the_exit_wanted() {
    let ran = result(
        "succeeded",
        &json!({"exit_code": 0, "log_tail": {"stdout": "line\n", "stderr": ""}}),
    );
    let want = Want::Exit {
        stdout: "line\n".to_owned(),
    };
    assert_eq!(judge_end(&ran, &want), Ok(()));
}

#[test]
fn a_job_that_failed_is_not_the_exit_wanted_and_every_difference_is_named() {
    let ran = result(
        "failed",
        &json!({"exit_code": 1, "log_tail": {"stdout": "x\n", "stderr": "boom"}}),
    );
    let want = Want::Exit {
        stdout: "y\n".to_owned(),
    };
    assert_eq!(
        judge_end(&ran, &want),
        Err(r#"outcome failed, not succeeded; exit code Some(1), not 0; standard output "x\n", not "y\n"; standard error "boom""#.to_owned())
    );
}

#[test]
fn a_refusal_with_the_code_and_reason_wanted_is_the_refusal_wanted() {
    let refused = result(
        "failed_to_start",
        &json!({"detail": "input-unavailable: provider-wait: not ready"}),
    );
    let want = Want::Refused {
        code: "input-unavailable".to_owned(),
        reason: Some("provider-wait: not ready".to_owned()),
    };
    assert_eq!(judge_end(&refused, &want), Ok(()));
}

#[test]
fn a_refusal_wanted_with_any_reason_takes_one_with_a_reason_or_with_none() {
    let want = Want::Refused {
        code: "input-not-allowed".to_owned(),
        reason: None,
    };
    for detail in ["input-not-allowed", "input-not-allowed: why"] {
        let refused = result("failed_to_start", &json!({ "detail": detail }));
        assert_eq!(judge_end(&refused, &want), Ok(()), "{detail}");
    }
}

#[test]
fn a_refusal_with_another_code_is_not_the_refusal_wanted() {
    let refused = result(
        "failed_to_start",
        &json!({"detail": "provider-refused: no"}),
    );
    let want = Want::Refused {
        code: "provider-failed".to_owned(),
        reason: Some("no".to_owned()),
    };
    assert_eq!(
        judge_end(&refused, &want),
        Err(
            r#"detail "provider-refused: no", not of the code provider-failed; standard error """#
                .to_owned()
        )
    );
}

#[test]
fn a_refusal_with_another_reason_or_none_is_not_the_refusal_wanted() {
    let want = Want::Refused {
        code: "provider-failed".to_owned(),
        reason: Some("no".to_owned()),
    };
    let other = result(
        "failed_to_start",
        &json!({"detail": "provider-failed: yes"}),
    );
    assert_eq!(
        judge_end(&other, &want),
        Err(
            r#"detail "provider-failed: yes", not "provider-failed: no"; standard error """#
                .to_owned()
        )
    );
    let bare = result("failed_to_start", &json!({"detail": "provider-failed"}));
    assert_eq!(
        judge_end(&bare, &want),
        Err(r#"detail "provider-failed", not "provider-failed: no"; standard error """#.to_owned())
    );
}

#[test]
fn a_job_that_ran_is_not_a_refusal() {
    let ran = result("succeeded", &json!({"exit_code": 0}));
    let want = Want::Refused {
        code: "provider-failed".to_owned(),
        reason: None,
    };
    assert_eq!(
        judge_end(&ran, &want),
        Err(r#"outcome succeeded, not failed_to_start; detail "", not of the code provider-failed; standard error """#.to_owned())
    );
}

#[test]
fn a_failed_job_whose_input_stopped_answering_is_input_unreadable() {
    let failed = result(
        "failed",
        &json!({"exit_code": 1, "input_failure": "input-unreadable"}),
    );
    assert_eq!(judge_end(&failed, &Want::InputUnreadable), Ok(()));
}

#[test]
fn a_job_that_exited_0_or_without_an_input_failure_is_not_input_unreadable() {
    let clean = result("succeeded", &json!({"exit_code": 0}));
    assert_eq!(
        judge_end(&clean, &Want::InputUnreadable),
        Err(r#"outcome succeeded, not failed; exit code Some(0), not a failure; input failure None, not input-unreadable; standard error """#.to_owned())
    );
    let killed = result("failed", &json!({"input_failure": "host-port-lost"}));
    assert_eq!(
        judge_end(&killed, &Want::InputUnreadable),
        Err(r#"exit code None, not a failure; input failure Some("host-port-lost"), not input-unreadable; standard error """#.to_owned())
    );
}

#[test]
fn a_job_that_exited_by_itself_with_the_status_wanted_failed() {
    let failed = result("failed", &json!({"exit_code": 1}));
    assert_eq!(judge_end(&failed, &Want::Failed { exit_code: 1 }), Ok(()));
}

#[test]
fn a_failure_of_another_status_an_input_or_another_outcome_is_not_the_failure_wanted() {
    let other = result("failed", &json!({"exit_code": 3}));
    assert_eq!(
        judge_end(&other, &Want::Failed { exit_code: 1 }),
        Err(r#"exit code Some(3), not 1; standard error """#.to_owned())
    );
    let input = result(
        "failed",
        &json!({"exit_code": 1, "input_failure": "input-unreadable"}),
    );
    assert_eq!(
        judge_end(&input, &Want::Failed { exit_code: 1 }),
        Err(r#"input failure input-unreadable, not none; standard error """#.to_owned())
    );
    let killed = result("killed", &json!({}));
    assert_eq!(
        judge_end(&killed, &Want::Failed { exit_code: 1 }),
        Err(r#"outcome killed, not failed; exit code None, not 1; standard error """#.to_owned())
    );
}

#[test]
fn a_job_stopped_while_it_ran_is_killed_with_no_exit_status() {
    let killed = result("killed", &json!({}));
    assert_eq!(judge_end(&killed, &Want::Killed), Ok(()));
}

#[test]
fn a_job_that_exited_by_itself_is_not_killed() {
    let ran = result("succeeded", &json!({"exit_code": 0}));
    assert_eq!(
        judge_end(&ran, &Want::Killed),
        Err(
            r#"outcome succeeded, not killed; exit code 0, not none; standard error """#.to_owned()
        )
    );
}

#[test]
fn only_a_refusal_wrong_in_itself_is_the_job_s_fault() {
    assert!(job_fault("provider-refused: the ref names no tree"));
    assert!(job_fault("invalid-mount"));
    assert!(!job_fault(
        "provider-failed: the tree list is not readable here"
    ));
    assert!(!job_fault("input-unavailable: provider-wait: no tree"));
    assert!(!job_fault("input-unavailable"));
    assert!(!job_fault("input-not-allowed"));
}

#[test]
fn backoffs_reads_each_backoff_finding_of_the_journal_in_order() {
    let journal = [
        "js-agent: started".to_owned(),
        line(
            "a2",
            "provider-backoff",
            &backoff_message("Mount", 0, 1, 734),
        ),
        line("a3", "start-failed", "the provider refused source 0"),
        line(
            "a2",
            "provider-backoff",
            &backoff_message("Prepare", 1, 2, 1_950),
        ),
    ]
    .join("\n");
    assert_eq!(
        backoffs(&journal),
        [
            Backoff {
                run: "a2".to_owned(),
                call: "Mount".to_owned(),
                source: 0,
                in_a_row: 1,
                wait_ms: 734,
            },
            Backoff {
                run: "a2".to_owned(),
                call: "Prepare".to_owned(),
                source: 1,
                in_a_row: 2,
                wait_ms: 1_950,
            },
        ]
    );
}

#[test]
fn a_line_that_is_not_a_whole_backoff_finding_is_not_read_as_one() {
    let good = backoff_message("Mount", 0, 1, 734);
    let lines = [
        // No code, no run, no message, an unended text, a dangling escape, a text not quoted.
        "job: Finding(Finding { run_id: Some(\"a\"), message: \"m\" })".to_owned(),
        format!(
            "job: Finding(Finding {{ run_id: None, code: \"provider-backoff\", message: {good:?} }})"
        ),
        "job: Finding(Finding { run_id: Some(\"a\"), code: \"provider-backoff\" })".to_owned(),
        "job: Finding(Finding { run_id: Some(\"a\"), code: \"provider-backoff\", message: \"open"
            .to_owned(),
        "job: Finding(Finding { run_id: Some(\"a\"), code: \"provider-backoff\", message: \"x\\"
            .to_owned(),
        "job: Finding(Finding { run_id: Some(\"a\"), code: provider-backoff, message: \"m\" })"
            .to_owned(),
        // Messages missing each part, or with a part that is not a number.
        line("a", "provider-backoff", "the provider did serve"),
        line(
            "a",
            "provider-backoff",
            "x did not serve the Mount source 0",
        ),
        line(
            "a",
            "provider-backoff",
            "x did not serve the Mount of source 0 in a row",
        ),
        line(
            "a",
            "provider-backoff",
            "x did not serve the Mount of source 0 (1 in a sequence)",
        ),
        line(
            "a",
            "provider-backoff",
            "x did not serve the Mount of source 0 (1 in a row): y",
        ),
        line(
            "a",
            "provider-backoff",
            "x did not serve the Mount of source 0 (1 in a row): y; asked again in 5",
        ),
        line(
            "a",
            "provider-backoff",
            &backoff_message("Mount", 0, 1, 734).replace("source 0", "source z"),
        ),
        line(
            "a",
            "provider-backoff",
            &backoff_message("Mount", 0, 1, 734).replace("(1 in", "(z in"),
        ),
        line(
            "a",
            "provider-backoff",
            &backoff_message("Mount", 0, 1, 734).replace("734 ms", "z ms"),
        ),
    ];
    for text in &lines {
        assert!(backoffs(text).is_empty(), "{text}");
    }
}

#[test]
fn an_escaped_quote_in_a_finding_is_read_as_a_quote() {
    let journal = line(
        "a\"b",
        "provider-backoff",
        &backoff_message("Mount", 0, 1, 900),
    );
    assert_eq!(backoffs(&journal)[0].run, "a\"b");
}

#[test]
fn a_backoff_counted_up_to_the_least_with_every_wait_under_its_ceiling_is_the_contract() {
    let found = [
        backoff("a2", 1, 1_000),
        backoff("other", 9, 99_999),
        backoff("a2", 2, 2_000),
        backoff("a2", 3, 3_100),
        Backoff {
            source: 1,
            ..backoff("a2", 1, 99_999)
        },
    ];
    assert_eq!(backoff_problems(&found, ("a2", 0), 3), Vec::<String>::new());
}

#[test]
fn too_few_failures_a_count_that_goes_down_and_a_wait_above_its_ceiling_are_each_named() {
    assert_eq!(
        backoff_problems(&[], ("a2", 0), 3),
        ["the agent counted 0 failures in a row of source 0 of a2, not at least 3"]
    );
    let found = [
        backoff("a2", 2, 2_000),
        backoff("a2", 1, 1_001),
        backoff("a2", 3, 4_000),
    ];
    assert_eq!(
        backoff_problems(&found, ("a2", 0), 3),
        [
            "the failures in a row of source 0 of a2 went from 2 to 1",
            "after 1 failures in a row of source 0 of a2 the agent waits 1001 ms, above the \
             ceiling 1000 ms",
        ]
    );
}

#[test]
fn start_failures_gives_the_run_s_start_failed_messages_alone() {
    let journal = [
        line(
            "a4",
            "start-failed",
            "the provider gave \"/srv\", which lies beneath no root",
        ),
        line("a5", "start-failed", "other"),
        line("a4", "provider-backoff", "not this one"),
        line("a4", "start-failed", "second"),
    ]
    .join("\n");
    assert_eq!(
        start_failures(&journal, "a4"),
        [
            "the provider gave \"/srv\", which lies beneath no root",
            "second",
        ]
    );
}

#[test]
fn down_then_up_says_whether_the_provider_was_listed_down_and_then_no_longer() {
    let beat = |names: &[&str]| -> Vec<String> { names.iter().map(|n| (*n).to_owned()).collect() };
    assert_eq!(down_then_up(&[]), (false, false));
    assert_eq!(down_then_up(&[beat(&[]), beat(&["other"])]), (false, false));
    assert_eq!(
        down_then_up(&[beat(&[]), beat(&["tierstore"])]),
        (true, false)
    );
    assert_eq!(
        down_then_up(&[
            beat(&["tierstore"]),
            beat(&["tierstore", "other"]),
            beat(&[])
        ]),
        (true, true)
    );
}

#[test]
fn the_calls_due_are_no_problem_and_any_other_count_is_named() {
    assert_eq!(call_problem((2, 2), (2, 2)), None);
    assert_eq!(
        call_problem((1, 1), (2, 2)),
        Some("the agent asked 1 Prepares and 1 Mounts of the tree, not 2 and 2".to_owned())
    );
    assert_eq!(
        call_problem((3, 2), (3, 3)),
        Some("the agent asked 3 Prepares and 2 Mounts of the tree, not 3 and 3".to_owned())
    );
}

#[test]
fn a_job_that_ended_before_it_started_is_named_with_its_outcome_and_detail() {
    let refused = result(
        "failed_to_start",
        &json!({"detail": "input-unavailable: the job cannot reach the source of <path>"}),
    );
    assert_eq!(
        unstarted("a1-1", &refused),
        "a1-1 ended failed_to_start before it started: input-unavailable: the job cannot reach the source of <path>"
    );
    let bare = result("failed", &json!({"exit_code": 3}));
    assert_eq!(
        unstarted("a1-2", &bare),
        "a1-2 ended failed before it started: no detail"
    );
    assert_eq!(
        unstarted("a1-3", &json!({})),
        "a1-3 ended before it started: not a job's result: {}"
    );
}

// Each case's judges given the shapes the release before its incident's fix gives, as read in
// the agent's source at that release's tag: each judge names the incident's own wrong.

/// I60 (v0.1.607 and v0.1.608 ran each slot's job as a host id of its own): the agent's check
/// that a job can reach its sources refuses every job outside slot 0, whose id does not own the
/// tree. A1's start wait names it, and the end is judged no run.
#[test]
fn a1_judges_name_a_job_refused_because_its_slot_s_id_cannot_reach_its_tree() {
    let refused = result(
        "failed_to_start",
        &json!({"detail": "input-unavailable: the job cannot reach the source of <path>: Permission denied (os error 13)"}),
    );
    assert_eq!(
        unstarted("a1-1", &refused),
        "a1-1 ended failed_to_start before it started: input-unavailable: the job cannot reach the source of <path>: Permission denied (os error 13)"
    );
    assert_eq!(
        judge_end(&refused, &Want::Exit { stdout: tree_line("a1-1") }),
        Err(r#"outcome failed_to_start, not succeeded; exit code None, not 0; standard output "", not "the tree of a1-1\n"; standard error """#.to_owned())
    );
}

/// I17 (v0.1.474 and before had no backoff and asked only `Mount` of a provider that came back):
/// A2 counts no failure in a row of the waiting tree, and the restarted provider, which answers
/// a `Mount` of a source it does not hold `UNAVAILABLE` as tierstore does, is asked no `Prepare`
/// until the start ends at the agent's wait.
#[test]
fn a2_judges_name_an_agent_that_neither_backs_off_nor_prepares_again_after_a_restart() {
    let journal = line(
        "a2-waiting",
        "start-failed",
        "the provider tierstore did not mount source 0",
    );
    assert_eq!(
        backoff_problems(&backoffs(&journal), ("a2-waiting", 0), GAP_FAILURES),
        ["the agent counted 0 failures in a row of source 0 of a2-waiting, not at least 3"]
    );
    let waited = result("failed_to_start", &json!({"detail": "input-unavailable"}));
    assert_eq!(
        unstarted("a2-waiting", &waited),
        "a2-waiting ended failed_to_start before it started: input-unavailable"
    );
    assert_eq!(
        call_problem((0, 1), (1, 1)),
        Some("the agent asked 0 Prepares and 1 Mounts of the tree, not 1 and 1".to_owned())
    );
}

/// I11 (v0.1.500 took a provider's `FAILED_PRECONDITION` for a refusal of the request, the
/// job's fault): A3's `Prepare` case judges the class, and the job service would never place the
/// job again.
#[test]
fn a3_judges_name_a_failed_precondition_taken_for_the_job_s_fault() {
    let refused = result("failed_to_start", &json!({"detail": "provider-refused"}));
    let want = Want::Refused {
        code: "provider-failed".to_owned(),
        reason: Some("the tree list is not readable here".to_owned()),
    };
    assert_eq!(
        judge_end(&refused, &want),
        Err(
            r#"detail "provider-refused", not of the code provider-failed; standard error """#
                .to_owned()
        )
    );
    assert!(job_fault("provider-refused"));
    // On v0.1.500 a first FAILED_PRECONDITION to Mount ends the start the same way, with one
    // Prepare and one Mount asked.
    assert_eq!(
        call_problem((1, 1), (2, 2)),
        Some("the agent asked 1 Prepares and 1 Mounts of the tree, not 2 and 2".to_owned())
    );
}

/// The release after I11's fix, the class right: A3's `Prepare` case passes on the class and
/// fails only where the reason is missing (the reason came in a later release), named apart.
#[test]
fn a3_names_a_missing_reason_apart_from_a_wrong_class() {
    let bare = result("failed_to_start", &json!({"detail": "provider-failed"}));
    let want = Want::Refused {
        code: "provider-failed".to_owned(),
        reason: Some("the tree list is not readable here".to_owned()),
    };
    assert_eq!(
        judge_end(&bare, &want),
        Err(r#"detail "provider-failed", not "provider-failed: the tree list is not readable here"; standard error """#.to_owned())
    );
    assert!(!job_fault("provider-failed"));
    let right = result(
        "failed_to_start",
        &json!({"detail": "provider-failed: the tree list is not readable here"}),
    );
    assert_eq!(judge_end(&right, &want), Ok(()));
}

/// I43 (v0.1.609 took a root that refuses to be listed for a dead one): after the root served
/// again, every heartbeat still lists the provider down, which A5's second wait does not take
/// for the provider back.
#[test]
fn a5_judges_name_an_agent_that_never_lists_a_root_that_refuses_listing_as_serving() {
    let down = || vec!["tierstore".to_owned()];
    assert_eq!(
        down_then_up(&[vec![], down(), down(), down()]),
        (true, false)
    );
    assert_eq!(
        down_then_up(&[vec![], down(), down(), vec![]]),
        (true, true)
    );
}
