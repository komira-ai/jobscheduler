//! The comparison of two programs' outcomes: what passes as the same, what the refusal-code
//! allowance lets through, and what it does not.

use super::{Outcome, Verdict, compare};

fn outcome(code: i32, stdout: &str, stderr: &str) -> Outcome {
    Outcome {
        code,
        stdout: stdout.to_owned(),
        stderr: stderr.to_owned(),
    }
}

/// The verdict's word, and the differences it names.
fn verdict(reference: &Outcome, candidate: &Outcome) -> (&'static str, Vec<String>) {
    let verdict = compare(reference, candidate);
    let word = verdict.word();
    match verdict {
        Verdict::Differs(differences) => (word, differences),
        Verdict::Same | Verdict::SameButCode => (word, Vec::new()),
    }
}

/// Identical outcomes are the same.
#[test]
fn identical_outcomes_are_the_same() {
    let a = outcome(0, "id: client-case-1\nstate: queued\n", "");
    assert_eq!(verdict(&a, &outcome(0, &a.stdout, "")), ("same", vec![]));
}

/// Another exit status differs, and the difference names both statuses.
#[test]
fn another_exit_status_differs() {
    let (word, differences) = verdict(&outcome(3, "", ""), &outcome(1, "", ""));
    assert_eq!(word, "DIFFERS");
    assert_eq!(differences, ["exit status: reference 3, under test 1"]);
}

/// Another output line differs, and so does another number of lines.
#[test]
fn another_output_differs() {
    let (word, differences) = verdict(
        &outcome(0, "state: queued\n", ""),
        &outcome(0, "state: running\n", ""),
    );
    assert_eq!(word, "DIFFERS");
    assert_eq!(
        differences,
        [
            "stdout (the line \"state: queued\" against \"state: running\"): reference \"state: queued\\n\", under test \"state: running\\n\""
        ]
    );
    let (word, differences) = verdict(&outcome(0, "a\nb\n", ""), &outcome(0, "a\n", ""));
    assert_eq!(word, "DIFFERS");
    assert_eq!(
        differences,
        ["stdout (2 lines against 1): reference \"a\\nb\\n\", under test \"a\\n\""]
    );
}

/// JSON lines compare as values: the order of keys does not matter, every `*Ms` key is left out
/// at any depth, and any other value still counts.
#[test]
fn json_lines_compare_as_values_without_their_times() {
    let reference = outcome(
        0,
        "{\"job\":{\"id\":\"j\",\"queuedAtMs\":\"1\",\"events\":[{\"atMs\":\"5\"}]}}\n",
        "",
    );
    let same = outcome(
        0,
        "{\"job\":{\"events\":[{\"atMs\":\"9\"}],\"queuedAtMs\":\"2\",\"id\":\"j\"}}\n",
        "",
    );
    assert_eq!(verdict(&reference, &same).0, "same");
    let other = outcome(
        0,
        "{\"job\":{\"events\":[{\"atMs\":\"9\"}],\"queuedAtMs\":\"2\",\"id\":\"k\"}}\n",
        "",
    );
    assert_eq!(verdict(&reference, &other).0, "DIFFERS");
}

/// A text line whose path ends in `_ms` is left out of the comparison by its value alone.
#[test]
fn text_times_are_left_out_by_their_value() {
    let reference = outcome(0, "job.queued_at_ms: 1\nid: j\n", "");
    assert_eq!(
        verdict(&reference, &outcome(0, "job.queued_at_ms: 7\nid: j\n", "")).0,
        "same"
    );
    assert_eq!(
        verdict(&reference, &outcome(0, "job.queued_at: 7\nid: j\n", "")).0,
        "DIFFERS"
    );
}

/// The refusal code the Mojo `js` cannot read may be left out of a refusal or rejection line on
/// standard error, in text and in JSON, with a code of letters, digits and dashes, and the
/// verdict says so.
#[test]
fn the_refusal_code_may_be_left_out_on_standard_error() {
    let text = outcome(
        3,
        "",
        "js: refused: job-id-conflict: the id has another spec\n",
    );
    assert_eq!(
        verdict(
            &text,
            &outcome(3, "", "js: refused: the id has another spec\n")
        ),
        ("same but the refusal code", vec![])
    );
    let rejected = outcome(
        4,
        "",
        "js: rejected: wall-time: the wall limit is not positive\n",
    );
    assert_eq!(
        verdict(
            &rejected,
            &outcome(4, "", "js: rejected: the wall limit is not positive\n")
        )
        .0,
        "same but the refusal code"
    );
    let json = outcome(
        3,
        "",
        "{\"error\":\"refused\",\"message\":\"no-capable-host: no host\"}\n",
    );
    assert_eq!(
        verdict(
            &json,
            &outcome(3, "", "{\"message\":\"no host\",\"error\":\"refused\"}\n")
        )
        .0,
        "same but the refusal code"
    );
    let digits = outcome(1, "", "js: refused: http2-reset: the stream was reset\n");
    assert_eq!(
        verdict(
            &digits,
            &outcome(1, "", "js: refused: the stream was reset\n")
        )
        .0,
        "same but the refusal code"
    );
}

/// The allowance takes away the code and nothing else: another rest, another kind, a code that
/// is not a code word, a line that is not a refusal, the same omission on standard output, and a
/// JSON line with another field are all differences.
#[test]
fn the_allowance_takes_away_the_code_and_nothing_else() {
    let refused = outcome(
        3,
        "",
        "js: refused: job-id-conflict: the id has another spec\n",
    );
    for candidate in [
        "js: refused: the id has another job\n",
        "js: rejected: the id has another spec\n",
        "js: refused: job-id-conflict the id has another spec\n",
        "js: refused:\n",
    ] {
        assert_eq!(
            verdict(&refused, &outcome(3, "", candidate)).0,
            "DIFFERS",
            "{candidate}"
        );
    }
    let not_a_code = outcome(3, "", "js: refused: Not A Code: the id has another spec\n");
    assert_eq!(
        verdict(
            &not_a_code,
            &outcome(3, "", "js: refused: the id has another spec\n")
        )
        .0,
        "DIFFERS"
    );
    let empty_code = outcome(3, "", "js: refused: : the id has another spec\n");
    assert_eq!(
        verdict(
            &empty_code,
            &outcome(3, "", "js: refused: the id has another spec\n")
        )
        .0,
        "DIFFERS"
    );
    let other_kind = outcome(1, "", "js: failed: unavailable: the server is down\n");
    assert_eq!(
        verdict(
            &other_kind,
            &outcome(1, "", "js: failed: the server is down\n")
        )
        .0,
        "DIFFERS"
    );
    let no_kind = outcome(1, "", "js: the server is down\n");
    assert_eq!(
        verdict(&no_kind, &outcome(1, "", "js: down\n")).0,
        "DIFFERS"
    );
    let not_js = outcome(1, "", "error: refused: x-y: z\n");
    assert_eq!(
        verdict(&not_js, &outcome(1, "", "error: refused: z\n")).0,
        "DIFFERS"
    );
    let on_stdout = outcome(3, "js: refused: job-id-conflict: the id\n", "");
    assert_eq!(
        verdict(&on_stdout, &outcome(3, "js: refused: the id\n", "")).0,
        "DIFFERS"
    );
    let json = outcome(
        3,
        "",
        "{\"error\":\"refused\",\"message\":\"no-capable-host: no host\",\"x\":1}\n",
    );
    assert_eq!(
        verdict(
            &json,
            &outcome(
                3,
                "",
                "{\"error\":\"refused\",\"message\":\"no host\",\"x\":2}\n"
            )
        )
        .0,
        "DIFFERS"
    );
    let json_other_kind = outcome(
        1,
        "",
        "{\"error\":\"failed\",\"message\":\"unavailable: down\"}\n",
    );
    assert_eq!(
        verdict(
            &json_other_kind,
            &outcome(1, "", "{\"error\":\"failed\",\"message\":\"down\"}\n")
        )
        .0,
        "DIFFERS"
    );
    let json_no_message = outcome(1, "", "{\"error\":\"refused\"}\n");
    assert_eq!(
        verdict(
            &json_no_message,
            &outcome(1, "", "{\"error\":\"refused\",\"m\":1}\n")
        )
        .0,
        "DIFFERS"
    );
    let json_no_code = outcome(1, "", "{\"error\":\"refused\",\"message\":\"no host\"}\n");
    assert_eq!(
        verdict(
            &json_no_code,
            &outcome(1, "", "{\"error\":\"refused\",\"message\":\"host\"}\n")
        )
        .0,
        "DIFFERS"
    );
    let mixed = outcome(3, "", "js: refused: job-id-conflict: x\n");
    assert_eq!(
        verdict(&mixed, &outcome(3, "", "{\"error\":\"refused\"}\n")).0,
        "DIFFERS"
    );
}

/// A JSON array line compares as a value too, and a line that is JSON but neither an object nor
/// an array (a bare number) compares as text.
#[test]
fn arrays_compare_as_values_and_bare_json_as_text() {
    let reference = outcome(0, "[{\"atMs\":\"1\"}]\n42\n", "");
    assert_eq!(
        verdict(&reference, &outcome(0, "[ {\"atMs\":\"2\"} ]\n42\n", "")).0,
        "same"
    );
    assert_eq!(
        verdict(&reference, &outcome(0, "[{\"atMs\":\"2\"}]\n42.0\n", "")).0,
        "DIFFERS"
    );
}
