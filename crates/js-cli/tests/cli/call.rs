//! `js call` and `--request`, against the in-memory job server of `fake_jobs`: a call named
//! in full with its request in proto3 JSON from a file or from standard input, the one JSON
//! object it prints, the exit status of each failure, and `--request` in place of a job
//! command's flags.

use std::ffi::OsString;
use std::io::Cursor;

use js_client::jobs::Dialer;
use js_proto::v1::{
    CancelJobRequest, GetJobRequest, GetJobResponse, Job, JobSpec, JobState, SubmitJobRequest,
};
use prost::Message as _;
use serde_json::{Value, json};
use tonic::Code;

use crate::fake_jobs::{Answer, Fake, Seen, refusing};
use crate::support::{Outcome, Scratch, TOKEN, run, services};

/// A loopback origin over plain http; the in-memory dialer never dials it.
const PLAIN: &str = "http://localhost:7070";

/// `GetJob`, named in full.
const GET_JOB: &str = "jobscheduler.v1.JobService/GetJob";

/// What `js call` says of a name that is not a call of the job service, after the name.
const NOT_A_CALL: &str = " is not a call of the job service: name one as PACKAGE.SERVICE/METHOD, such as jobscheduler.v1.JobService/GetJob";

/// Runs `js --server PLAIN --token-file <token> <words>` through `dialer`, with `stdin` as
/// its standard input.
fn js(scratch: &Scratch, dialer: Dialer, stdin: &[u8], words: &[&str]) -> Outcome {
    let token = scratch.write("token", TOKEN, 0o600);
    let mut args: Vec<OsString> = vec![
        "js".into(),
        "--server".into(),
        PLAIN.into(),
        "--token-file".into(),
    ];
    args.push(token.into());
    args.extend(words.iter().map(OsString::from));
    let stdin = Box::new(Cursor::new(stdin.to_vec()));
    run(args, services().with_dialer(dialer).with_stdin(stdin))
}

/// The answer of `GetJob` for job `j-1`, running.
fn running() -> Vec<u8> {
    GetJobResponse {
        job: Some(Job {
            id: "j-1".to_owned(),
            state: JobState::Running.into(),
            ..Job::default()
        }),
    }
    .encode_to_vec()
}

/// The one request `fake` read.
fn only(fake: &Fake) -> Seen {
    let seen = fake.seen();
    assert_eq!(seen.len(), 1, "{seen:?}");
    seen[0].clone()
}

/// Asserts that `js call jobscheduler.v1.JobService/GetJob --request -` reads its request
/// from standard input, by the field's JSON name or its proto name, and sends exactly that
/// request on the call it names with the token of `--token-file`, exiting 0. It catches a
/// verb that does not read standard input, sends another call, or drops a field.
#[test]
fn call_reads_request_from_stdin() {
    let scratch = Scratch::new("call_stdin");
    for text in [r#"{"jobId": "j-1"}"#, r#"{"job_id": "j-1"}"#] {
        let fake = Fake::new();
        fake.answer("GetJob", vec![Answer::Message(running())]);
        let got = js(
            &scratch,
            fake.dialer(),
            text.as_bytes(),
            &["call", GET_JOB, "--request", "-"],
        );
        assert_eq!((got.code, got.err.as_str()), (0, ""), "{text}");
        let seen = only(&fake);
        assert_eq!(seen.path, "/jobscheduler.v1.JobService/GetJob");
        assert_eq!(
            seen.authorization.as_deref(),
            Some(format!("Bearer {TOKEN}").as_str())
        );
        assert_eq!(
            GetJobRequest::decode(seen.message.as_slice()).unwrap(),
            GetJobRequest {
                job_id: "j-1".to_owned()
            }
        );
    }
}

/// Asserts that `js call` prints the answer as exactly one JSON object on one line, in
/// proto3 JSON (JSON names, the enum value's full name, default fields left out), and
/// nothing else on stdout or stderr, with `--json` and without it. It catches text lines in
/// place of JSON, a second line, and anything printed beside the answer.
#[test]
fn call_prints_one_json_object_only() {
    let scratch = Scratch::new("call_one_object");
    let want = "{\"job\":{\"id\":\"j-1\",\"state\":\"JOB_STATE_RUNNING\"}}\n";
    for json_flag in [&[][..], &["--json"][..]] {
        let fake = Fake::new();
        fake.answer("GetJob", vec![Answer::Message(running())]);
        let mut words = json_flag.to_vec();
        words.extend(["call", GET_JOB, "--request", "-"]);
        let got = js(&scratch, fake.dialer(), br#"{"jobId": "j-1"}"#, &words);
        assert_eq!(
            (got.code, got.out.as_str(), got.err.as_str()),
            (0, want, ""),
            "{words:?}"
        );
        assert_eq!(got.out.lines().count(), 1);
        let object: Value = serde_json::from_str(&got.out).unwrap();
        assert_eq!(
            object,
            json!({ "job": { "id": "j-1", "state": "JOB_STATE_RUNNING" } })
        );
    }
}

/// Asserts that a name that is not a call of the job service is exit 2 with nothing on
/// stdout, the name and how a call is named on stderr (as text, and as a `usage` object with
/// `--json`), and no request sent: a call the service lacks, a service the set lacks, the
/// bare method, the gRPC path with its leading slash, a name with a further part, a call of
/// another service of the descriptor set, and the empty name. It catches a name resolved by
/// its method alone, and a request sent before the name was checked.
#[test]
fn call_unknown_method_exit_code() {
    let scratch = Scratch::new("call_unknown");
    let names = [
        "jobscheduler.v1.JobService/NoSuchCall",
        "jobscheduler.v1.NoService/GetJob",
        "GetJob",
        "/jobscheduler.v1.JobService/GetJob",
        "jobscheduler.v1.JobService/GetJob/more",
        "jobscheduler.provider.v1.MountProvider/Mount",
        "",
    ];
    for name in names {
        let fake = Fake::new();
        let got = js(
            &scratch,
            fake.dialer(),
            br#"{"jobId": "j-1"}"#,
            &["call", name, "--request", "-"],
        );
        assert_eq!(
            (got.code, got.out.as_str(), got.err),
            (2, "", format!("js: {name:?}{NOT_A_CALL}\n")),
        );
        assert!(fake.seen().is_empty());
    }
    let fake = Fake::new();
    let got = js(
        &scratch,
        fake.dialer(),
        b"{}",
        &[
            "--json",
            "call",
            "jobscheduler.v1.JobService/NoSuchCall",
            "--request",
            "-",
        ],
    );
    let error: Value = serde_json::from_str(&got.err).unwrap();
    assert_eq!(
        (got.code, got.out.as_str(), error),
        (
            2,
            "",
            json!({
                "error": "usage",
                "message": format!("\"jobscheduler.v1.JobService/NoSuchCall\"{NOT_A_CALL}"),
            })
        )
    );
    assert!(fake.seen().is_empty());
}

/// Asserts that `js call` without its method or without `--request` is clap's usage error,
/// exit 2, with nothing on stdout and nothing sent.
#[test]
fn call_needs_its_method_and_its_request() {
    let scratch = Scratch::new("call_needs");
    for words in [&["call", "--request", "-"][..], &["call", GET_JOB][..]] {
        let fake = Fake::new();
        let got = js(&scratch, fake.dialer(), b"{}", words);
        assert_eq!((got.code, got.out.as_str()), (2, ""), "{words:?}");
        assert!(
            got.err
                .starts_with("error: the following required arguments were not provided:\n"),
            "{words:?}: {}",
            got.err
        );
        assert!(fake.seen().is_empty());
    }
}

/// Asserts that a request that cannot be read, is not JSON, or is not the call's request
/// message is exit 2 with nothing on stdout, nothing sent, and on stderr the source and what
/// is wrong, exactly: an open object, an empty input, a second value after the first, bytes
/// that are not UTF-8, a field the message does not have, a value of the wrong type, and a
/// file that does not exist; and the same as a `usage` object with `--json`. It catches a
/// request sent although it did not parse, and a field dropped in place of a refusal.
#[test]
fn call_bad_json_exit_code_and_stderr_text() {
    let scratch = Scratch::new("call_bad_json");
    let stdin_cases: [(&[u8], &str); 6] = [
        (
            b"{",
            "js: --request: standard input: is not JSON: EOF while parsing an object at line 1 column 1\n",
        ),
        (
            b"",
            "js: --request: standard input: is not JSON: EOF while parsing a value at line 1 column 0\n",
        ),
        (
            br#"{"jobId": "j-1"} {}"#,
            "js: --request: standard input: is not JSON: trailing characters at line 1 column 18\n",
        ),
        (
            b"\xff\xfe",
            "js: --request: standard input: stream did not contain valid UTF-8\n",
        ),
        (
            br#"{"jobIdd": "j-1"}"#,
            "js: --request: standard input: is not a jobscheduler.v1.GetJobRequest: unrecognized field name 'jobIdd'\n",
        ),
        (
            br#"{"jobId": 5}"#,
            "js: --request: standard input: is not a jobscheduler.v1.GetJobRequest: invalid type: integer `5`, expected a string\n",
        ),
    ];
    for (stdin, want) in stdin_cases {
        let fake = Fake::new();
        let got = js(
            &scratch,
            fake.dialer(),
            stdin,
            &["call", GET_JOB, "--request", "-"],
        );
        assert_eq!(
            (got.code, got.out.as_str(), got.err.as_str()),
            (2, "", want)
        );
        assert!(fake.seen().is_empty());
    }
    let missing = scratch.path("missing.json");
    let fake = Fake::new();
    let got = js(
        &scratch,
        fake.dialer(),
        b"",
        &["call", GET_JOB, "--request", missing.to_str().unwrap()],
    );
    assert_eq!(
        (got.code, got.out.as_str(), got.err),
        (
            2,
            "",
            format!(
                "js: --request: {}: No such file or directory (os error 2)\n",
                missing.display()
            )
        )
    );
    assert!(fake.seen().is_empty());
    let got = js(
        &scratch,
        fake.dialer(),
        b"{",
        &["--json", "call", GET_JOB, "--request", "-"],
    );
    let error: Value = serde_json::from_str(&got.err).unwrap();
    assert_eq!(
        (got.code, got.out.as_str(), error),
        (
            2,
            "",
            json!({
                "error": "usage",
                "message": "--request: standard input: is not JSON: EOF while parsing an object at line 1 column 1",
            })
        )
    );
    assert!(fake.seen().is_empty());
}

/// Asserts that a call whose request was sent and whose answer was not read is exit 9
/// (`unconfirmed`) with nothing on stdout, saying the call may have taken effect, as text and
/// as JSON; and that a submit made with `js call` is sent as read, with no id drawn or
/// printed. It catches a lost answer reported as another failure or as success.
#[test]
fn call_unconfirmed_is_exit_9() {
    let scratch = Scratch::new("call_unconfirmed");
    let fake = Fake::new();
    fake.answer("CancelJob", vec![Answer::Status(Code::Unavailable, "busy")]);
    let got = js(
        &scratch,
        fake.dialer(),
        br#"{"jobId": "j-1"}"#,
        &[
            "call",
            "jobscheduler.v1.JobService/CancelJob",
            "--request",
            "-",
        ],
    );
    assert_eq!(
        (got.code, got.out.as_str(), got.err.as_str()),
        (
            9,
            "",
            "js: no answer from http://localhost:7070 after the request was sent: busy; the call may have taken effect\n"
        )
    );
    let seen = only(&fake);
    assert_eq!(seen.path, "/jobscheduler.v1.JobService/CancelJob");
    assert_eq!(
        CancelJobRequest::decode(seen.message.as_slice()).unwrap(),
        CancelJobRequest {
            job_id: "j-1".to_owned()
        }
    );

    let fake = Fake::new();
    fake.answer("SubmitJob", vec![Answer::Hang]);
    let got = js(
        &scratch,
        fake.dialer(),
        br#"{"spec": {"image": "img"}}"#,
        &[
            "--json",
            "call",
            "jobscheduler.v1.JobService/SubmitJob",
            "--request",
            "-",
        ],
    );
    let lines: Vec<Value> = got
        .err
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!((got.code, got.out.as_str(), lines.len()), (9, "", 1));
    assert_eq!(lines[0]["error"], "unconfirmed");
    let message = lines[0]["message"].as_str().unwrap();
    assert!(
        message.ends_with("; the call may have taken effect"),
        "{message}"
    );
    let sent = SubmitJobRequest::decode(only(&fake).message.as_slice()).unwrap();
    assert_eq!(
        sent,
        SubmitJobRequest {
            spec: Some(JobSpec {
                image: "img".to_owned(),
                ..JobSpec::default()
            }),
            ..SubmitJobRequest::default()
        }
    );
}

/// Asserts that a call's other failures exit as a job command's: a refusal is 3, an invalid
/// request 4, a connection that failed before anything was sent 1 (`not-sent`), each with
/// its reason on stderr and nothing on stdout.
#[test]
fn call_failures_exit_as_a_job_commands_do() {
    let scratch = Scratch::new("call_failures");
    let cases = [
        (Code::NotFound, "no job j-1", 3, "js: refused: no job j-1\n"),
        (
            Code::InvalidArgument,
            "job id too long",
            4,
            "js: rejected: job id too long\n",
        ),
    ];
    for (code, reason, status, want) in cases {
        let fake = Fake::new();
        fake.answer("GetJob", vec![Answer::Status(code, reason)]);
        let got = js(
            &scratch,
            fake.dialer(),
            br#"{"jobId": "j-1"}"#,
            &["call", GET_JOB, "--request", "-"],
        );
        assert_eq!(
            (got.code, got.out.as_str(), got.err.as_str()),
            (status, "", want)
        );
    }
    let got = js(
        &scratch,
        refusing(),
        br#"{"jobId": "j-1"}"#,
        &["call", GET_JOB, "--request", "-"],
    );
    assert_eq!(
        (got.code, got.out.as_str(), got.err.as_str()),
        (
            1,
            "",
            "js: cannot reach http://localhost:7070: nothing listens\n"
        )
    );
}

/// Asserts that one request read from a file and read from standard input is one request:
/// for `js call` and for `js job get --request`, the two runs send the same bytes, exit 0
/// and print the same; and that `job get --request` prints what `job get --job-id` prints,
/// its required flag given by the request. It catches a source read differently from the
/// other, and a job command whose required flag refuses `--request`.
#[test]
fn request_file_and_stdin_equal() {
    let scratch = Scratch::new("call_file_stdin");
    let text = r#"{"jobId": "j-1"}"#;
    let file = scratch.write("request.json", text, 0o600);
    let file = file.to_str().unwrap();
    let flags = {
        let fake = Fake::new();
        fake.answer("GetJob", vec![Answer::Message(running())]);
        let got = js(
            &scratch,
            fake.dialer(),
            b"",
            &["job", "get", "--job-id", "j-1"],
        );
        (got.out, only(&fake).message)
    };
    for words in [&["call", GET_JOB][..], &["job", "get"][..]] {
        let mut runs = Vec::new();
        for (stdin, source) in [(&b""[..], file), (text.as_bytes(), "-")] {
            let fake = Fake::new();
            fake.answer("GetJob", vec![Answer::Message(running())]);
            let mut args = words.to_vec();
            args.extend(["--request", source]);
            let got = js(&scratch, fake.dialer(), stdin, &args);
            assert_eq!((got.code, got.err.as_str()), (0, ""), "{args:?}");
            runs.push((got.out, only(&fake).message));
        }
        assert_eq!(runs[0], runs[1], "{words:?}");
        assert_eq!(runs[0].1, flags.1, "{words:?}");
    }
    let fake = Fake::new();
    fake.answer("GetJob", vec![Answer::Message(running())]);
    let got = js(
        &scratch,
        fake.dialer(),
        b"",
        &["job", "get", "--request", file],
    );
    assert_eq!(got.out, flags.0);
}

/// The id `js` printed on stderr before it sent a submit.
fn drawn(err: &str) -> String {
    let id = err
        .lines()
        .next()
        .and_then(|line| line.strip_prefix("js: job id "))
        .unwrap_or_else(|| panic!("no drawn id in {err:?}"));
    assert_eq!(id.len(), 32, "{id}");
    assert!(id.chars().all(|c| c.is_ascii_hexdigit()), "{id}");
    id.to_owned()
}

/// Asserts how `--request` stands in for the flags of `job submit`: an id in the request is
/// kept and nothing is drawn; a request with no id, or an empty one, gets one drawn and
/// printed first; a lost answer names the command again with `--id`, and that command (the
/// same file and `--id`) sends that id in place of the request's; and any other flag of the
/// command given with `--request` is clap's usage error, nothing sent. It catches an id
/// drawn over the request's own, a request sent with no id after a lost answer could not be
/// repeated, and a flag silently merged into the request.
#[test]
fn request_flag_stands_in_for_a_commands_flags() {
    let scratch = Scratch::new("call_request_flag");
    let submitted = |fake: &Fake| {
        let sent = SubmitJobRequest::decode(only(fake).message.as_slice()).unwrap();
        let spec = sent.spec.unwrap_or_default();
        (spec.image, spec.job_id)
    };
    let keyed = scratch.write(
        "keyed.json",
        r#"{"spec": {"image": "img", "jobId": "mine-1"}}"#,
        0o600,
    );
    let fake = Fake::new();
    let got = js(
        &scratch,
        fake.dialer(),
        b"",
        &["job", "submit", "--request", keyed.to_str().unwrap()],
    );
    assert_eq!((got.code, got.err.as_str()), (0, ""));
    assert_eq!(submitted(&fake), ("img".to_owned(), "mine-1".to_owned()));

    for stdin in [
        &br#"{"spec": {"image": "img"}}"#[..],
        &br#"{"spec": {"image": "img", "jobId": ""}}"#[..],
    ] {
        let fake = Fake::new();
        let got = js(
            &scratch,
            fake.dialer(),
            stdin,
            &["job", "submit", "--request", "-"],
        );
        let id = drawn(&got.err);
        assert_eq!(
            (got.code, got.err.clone()),
            (0, format!("js: job id {id}\n"))
        );
        assert_eq!(submitted(&fake), ("img".to_owned(), id));
    }

    let bare = scratch.write("bare.json", r#"{"spec": {"image": "img"}}"#, 0o600);
    let bare = bare.to_str().unwrap();
    let fake = Fake::new();
    fake.answer("SubmitJob", vec![Answer::Hang]);
    let got = js(
        &scratch,
        fake.dialer(),
        b"",
        &["job", "submit", "--request", bare],
    );
    let id = drawn(&got.err);
    assert_eq!(
        (got.code, got.err.clone()),
        (
            9,
            format!(
                "js: job id {id}\njs: the job may exist; run the same command again with --id {id}\n"
            )
        )
    );
    let fake = Fake::new();
    let got = js(
        &scratch,
        fake.dialer(),
        b"",
        &["job", "submit", "--request", bare, "--id", &id],
    );
    assert_eq!((got.code, got.err.as_str()), (0, ""));
    assert_eq!(submitted(&fake), ("img".to_owned(), id.clone()));
    let fake = Fake::new();
    let got = js(
        &scratch,
        fake.dialer(),
        b"",
        &[
            "job",
            "submit",
            "--request",
            keyed.to_str().unwrap(),
            "--id",
            "mine-2",
        ],
    );
    assert_eq!((got.code, got.err.as_str()), (0, ""));
    assert_eq!(submitted(&fake), ("img".to_owned(), "mine-2".to_owned()));

    for words in [
        &["job", "get", "--request", bare, "--job-id", "j-1"][..],
        &["job", "submit", "--spec.image", "other", "--request", bare][..],
    ] {
        let fake = Fake::new();
        let got = js(&scratch, fake.dialer(), b"", words);
        assert_eq!((got.code, got.out.as_str()), (2, ""), "{words:?}");
        assert!(
            got.err.starts_with("error: the argument '--"),
            "{words:?}: {}",
            got.err
        );
        assert!(got.err.contains("' cannot be used with '--"), "{}", got.err);
        assert!(fake.seen().is_empty());
    }
}
