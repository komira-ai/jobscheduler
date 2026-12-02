//! The cases. Each behaviour of the v1 path runs against both stores, and each that a client
//! drives runs through both clients; the case's name says which (`sqlite::cli::...`).

use serde_json::{Value, json};

use crate::agent::Agent;
use crate::node::image;
use crate::rig::{Jobs, Kind, Rig, Spec, Via, text};
use crate::runner::Case;
use crate::server::Server;

/// The heartbeats a case lets pass after a job ended, to see that nothing more happens to
/// it: each is a whole exchange in which the server could hand the job out again.
const QUIET_BEATS: usize = 3;

/// A behaviour run for each store and each client.
type ByClient = fn(Kind, Via);

/// A behaviour run for each store.
type ByStore = fn(Kind);

/// Every case, named `STORE::CLIENT::BEHAVIOUR` or `STORE::BEHAVIOUR`.
pub fn all() -> Vec<Case> {
    let by_client: [(&str, ByClient); 5] = [
        (
            "a_job_runs_once_and_succeeds_with_its_output",
            a_job_runs_once_and_succeeds_with_its_output,
        ),
        (
            "a_job_that_exits_non_zero_fails_with_its_exit_code",
            a_job_that_exits_non_zero_fails_with_its_exit_code,
        ),
        ("a_running_job_is_cancelled", a_running_job_is_cancelled),
        (
            "a_second_whole_host_job_runs_after_the_first_ends",
            a_second_whole_host_job_runs_after_the_first_ends,
        ),
        (
            "a_target_key_id_submitted_twice_runs_once_and_every_caller_reads_one_result",
            a_target_key_id_submitted_twice_runs_once_and_every_caller_reads_one_result,
        ),
    ];
    let by_store: [(&str, ByStore); 6] = [
        (
            "get_job_answers_after_the_server_restarts",
            get_job_answers_after_the_server_restarts,
        ),
        (
            "a_finished_job_has_a_usage_row",
            a_finished_job_has_a_usage_row,
        ),
        (
            "an_agent_with_no_runtime_flag_runs_a_job_through_crun",
            an_agent_with_no_runtime_flag_runs_a_job_through_crun,
        ),
        (
            "a_second_agent_on_the_same_host_id_or_scratch_root_is_refused",
            a_second_agent_on_the_same_host_id_or_scratch_root_is_refused,
        ),
        (
            "sigterm_lets_a_running_job_finish_and_reports_it",
            sigterm_lets_a_running_job_finish_and_reports_it,
        ),
        (
            "an_id_with_a_bad_byte_is_refused_naming_its_offset",
            an_id_with_a_bad_byte_is_refused_naming_its_offset,
        ),
    ];
    let mut cases: Vec<Case> = Vec::new();
    for kind in [Kind::Sqlite, Kind::Postgres] {
        for via in [Via::Cli, Via::Http] {
            for (name, case) in by_client {
                let full = format!("{}::{}::{name}", kind.name(), via.name());
                cases.push((full, Box::new(move || case(kind, via))));
            }
        }
        for (name, case) in by_store {
            let full = format!("{}::{name}", kind.name());
            cases.push((full, Box::new(move || case(kind))));
        }
    }
    cases
}

/// The name of a case's node and files: its behaviour and store, and its client.
fn name(behaviour: &str, kind: Kind, via: Option<Via>) -> String {
    let via = via.map_or("", Via::name);
    format!("{behaviour}-{}{via}", kind.name())
}

/// Asserts the path of one job that exits 0, through `via`: submitted, it is answered queued
/// with no host, then placed on the agent's host by the server's placement poller (no tick, no
/// heartbeat), started through `crun run` of the
/// stand-in, and ends succeeded with exit code 0, reason exit, and the line it printed in both
/// tails of `GetResult` and in the tails of `GetLogs`. The stand-in started it exactly once,
/// and it is not started again in the heartbeats after it ended. It catches a poller
/// that leaves a job queued over a host with room, a server that never hands a placed job to the
/// agent, an agent that never reaches `crun`, a result lost on the way back, output dropped,
/// and a job handed out twice.
fn a_job_runs_once_and_succeeds_with_its_output(kind: Kind, via: Via) {
    let rig = Rig::new(&name("runs", kind, Some(via)), kind, &[]);
    let jobs = rig.client(via);
    let spec = Spec::new("j1");
    let made = rig.submit(via, &spec);
    assert_eq!(made["id"], "j1");
    assert_eq!(made["state"], "JOB_STATE_QUEUED");
    assert!(made["hostId"].is_null() || made["hostId"] == "", "{made}");
    let placed = rig.left_the_queue("j1");
    assert_eq!(placed["state"], "JOB_STATE_PLACED");
    assert_eq!(placed["hostId"], "h1", "{placed}");
    rig.until_state("j1", "JOB_STATE_SUCCEEDED");
    let job = jobs.job("j1");
    assert_eq!(job["hostId"], "h1", "{job}");
    let run = rig
        .node
        .calls()
        .lines()
        .filter(|line| line.contains(" run --bundle ") && line.ends_with("-j1"))
        .count();
    assert_eq!(run, 1, "one `crun run` of j1:\n{}", rig.node.calls());
    let result = jobs.result("j1");
    assert_eq!(result["state"], "JOB_STATE_SUCCEEDED");
    assert_eq!(result["exitCode"], 0, "{result}");
    assert_eq!(result["reason"], "RESULT_REASON_EXIT");
    assert_eq!(text(&result["stdoutTail"]), format!("{}\n", spec.says()));
    assert_eq!(
        text(&result["stderrTail"]),
        format!("{} on stderr\n", spec.says())
    );
    let logs = jobs.logs("j1");
    assert_eq!(logs["state"], "JOB_STATE_SUCCEEDED");
    assert!(text(&logs["stdoutTail"]).contains(&spec.says()), "{logs}");
    let stderr = format!("{} on stderr", spec.says());
    assert!(text(&logs["stderrTail"]).contains(&stderr), "{logs}");
    for _ in 0..QUIET_BEATS {
        rig.agent.beat();
    }
    assert_eq!(rig.starts("j1"), 1, "{:?}", rig.node.events());
    assert_eq!(rig.state("j1"), "JOB_STATE_SUCCEEDED");
}

/// Asserts that a job that exits 3, through `via`, ends failed with exit code 3 and reason
/// exit, its output in the tails, started once. It catches an exit code read as 0 or as
/// another number on any hop (the stand-in, the supervisor, the agent's result, the server's
/// row, the read), and a failed job that is run again.
fn a_job_that_exits_non_zero_fails_with_its_exit_code(kind: Kind, via: Via) {
    let rig = Rig::new(&name("fails", kind, Some(via)), kind, &[]);
    let jobs = rig.client(via);
    let spec = Spec::new("j3").exiting(3);
    rig.submit(via, &spec);
    rig.until_state("j3", "JOB_STATE_FAILED");
    let result = jobs.result("j3");
    assert_eq!(result["state"], "JOB_STATE_FAILED");
    assert_eq!(result["exitCode"], 3, "{result}");
    assert_eq!(result["reason"], "RESULT_REASON_EXIT");
    assert_eq!(text(&result["stdoutTail"]), format!("{}\n", spec.says()));
    assert!(text(&jobs.logs("j3")["stdoutTail"]).contains(&spec.says()));
    for _ in 0..QUIET_BEATS {
        rig.agent.beat();
    }
    assert_eq!(rig.starts("j3"), 1, "{:?}", rig.node.events());
}

/// Asserts the cancel of a running job, through `via`: the job is running in the stand-in;
/// the cancel answers it still running with the cancel requested; the stop rides on a
/// heartbeat reply, the agent kills the container (`crun kill`, the stand-in's TERM), and the
/// job ends cancelled with reason cancelled. The stand-in never let it end by itself. It
/// catches a cancel that is recorded and never delivered, a stop the agent does not act on,
/// and a killed job reported as failed or succeeded.
fn a_running_job_is_cancelled(kind: Kind, via: Via) {
    let rig = Rig::new(&name("cancel", kind, Some(via)), kind, &[]);
    let jobs = rig.client(via);
    rig.submit(via, &Spec::new("c1").held());
    rig.until_up("c1");
    let asked = jobs.cancel("c1");
    assert_eq!(asked["state"], "JOB_STATE_RUNNING", "{asked}");
    assert_eq!(asked["cancelRequested"], true, "{asked}");
    rig.until_state("c1", "JOB_STATE_CANCELLED");
    assert!(
        rig.node.calls().lines().any(|line| line.contains(" kill ")),
        "no `crun kill`:\n{}",
        rig.node.calls()
    );
    let events = rig.node.events();
    assert_eq!(
        events,
        ["start c1", "stop c1"],
        "it was stopped, never ended by itself"
    );
    let result = jobs.result("c1");
    assert_eq!(result["state"], "JOB_STATE_CANCELLED");
    assert_eq!(result["reason"], "RESULT_REASON_CANCELLED", "{result}");
}

/// Asserts that two whole-host jobs on one host run one after the other, through `via`: the
/// first is placed, prepared and runs; while it runs the second stays queued for heartbeat
/// after heartbeat and the stand-in never starts it; once the first ends the second is placed
/// and runs, and the stand-in's record is the first's start and end, then the second's. It
/// catches a whole-host booking that lets a second job onto the busy host, and a second job
/// never placed after the first freed the host.
fn a_second_whole_host_job_runs_after_the_first_ends(kind: Kind, via: Via) {
    let rig = Rig::new(&name("whole", kind, Some(via)), kind, &[]);
    rig.submit(via, &Spec::new("w1").whole_host().held());
    rig.until_up("w1");
    rig.submit(via, &Spec::new("w2").whole_host());
    for _ in 0..QUIET_BEATS {
        rig.agent.beat();
        assert_eq!(rig.state("w2"), "JOB_STATE_QUEUED");
        assert_eq!(rig.state("w1"), "JOB_STATE_RUNNING");
    }
    assert_eq!(rig.starts("w2"), 0, "{:?}", rig.node.events());
    rig.node.release("w1");
    rig.until_state("w1", "JOB_STATE_SUCCEEDED");
    rig.until_state("w2", "JOB_STATE_SUCCEEDED");
    assert_eq!(
        rig.node.events(),
        ["start w1", "end w1", "start w2", "end w2"],
        "the second ran after the first ended, never beside it"
    );
}

/// Asserts the path of a job whose id is a build target's key (64 hex digits and a platform
/// suffix, 77 bytes, past the 63 bytes a live log allows), submitted twice at once, through
/// `via` and through the other client: both answers name the one id; the job runs and ends
/// succeeded, and the stand-in's record is one start and one end of it. A third submit after
/// it ended answers the ended job, succeeded, and starts nothing; `GetResult` through the
/// command line and through the gateway is the same answer (exit code 0 and the line it
/// printed), the one read before the third submit, and in the heartbeats after it there is
/// still one start. It catches an id of more than 63 bytes refused or failing its start, a
/// repeated submit that makes a second job or runs the job twice, a submit after the end that
/// runs the job again, and a result that differs between callers.
fn a_target_key_id_submitted_twice_runs_once_and_every_caller_reads_one_result(
    kind: Kind,
    via: Via,
) {
    let rig = Rig::new(&name("target", kind, Some(via)), kind, &[]);
    let id = format!("{}-linux-x86_64", "0123456789abcdef".repeat(4));
    assert_eq!(
        id.len(),
        77,
        "a key and a suffix: past 63 bytes, within 100"
    );
    let spec = Spec::new(&id);
    let (first, second) = std::thread::scope(|scope| {
        let (http, js, spec) = (&rig.http, &rig.js, &spec);
        let other = scope.spawn(move || match via {
            Via::Cli => Jobs::submit(http, spec),
            Via::Http => Jobs::submit(js, spec),
        });
        let first = rig.client(via).submit(spec);
        (first, other.join().expect("the second submit"))
    });
    assert_eq!(first["id"], id.as_str(), "{first}");
    assert_eq!(second["id"], id.as_str(), "{second}");
    rig.until_state(&id, "JOB_STATE_SUCCEEDED");
    assert_eq!(
        rig.node.events(),
        [format!("start {id}"), format!("end {id}")],
        "one run of the job, however many submits made it"
    );
    let result = rig.client(via).result(&id);
    assert_eq!(result["state"], "JOB_STATE_SUCCEEDED");
    assert_eq!(result["exitCode"], 0, "{result}");
    assert_eq!(text(&result["stdoutTail"]), format!("{}\n", spec.says()));
    let third = rig.submit(via, &spec);
    assert_eq!(third["id"], id.as_str(), "{third}");
    assert_eq!(third["state"], "JOB_STATE_SUCCEEDED", "{third}");
    for other in [Via::Cli, Via::Http] {
        assert_eq!(
            rig.client(other).result(&id),
            result,
            "GetResult through {}",
            other.name()
        );
    }
    for _ in 0..QUIET_BEATS {
        rig.agent.beat();
    }
    assert_eq!(rig.starts(&id), 1, "{:?}", rig.node.events());
    assert_eq!(rig.state(&id), "JOB_STATE_SUCCEEDED");
}

/// Asserts that a job id with a byte outside the id alphabet (`ab/c`: the slash is at offset
/// 2) is refused. Through the command line the server's refusal is `INVALID_ARGUMENT` (exit
/// 4, `rejected`) naming `spec.jobId` and the offset; through the gateway it is a 400
/// `invalid-argument` whose field names `spec.jobId` and the offset; neither repeats the id
/// (both texts are asserted whole). It catches an id with a bad
/// byte accepted, a refusal that says nothing of where the byte is, and an answer that echoes
/// the id the caller sent.
fn an_id_with_a_bad_byte_is_refused_naming_its_offset(kind: Kind) {
    const REFUSAL: &str =
        "field: spec.jobId: has a byte other than a letter, a digit, '.', '_' or '-' at offset 2";
    let rig = Rig::new(&name("badid", kind, None), kind, &[]);
    let bad = "ab/c";
    let image = image();
    let cli = rig.js.run(&[
        "job",
        "submit",
        "--id",
        bad,
        "--spec.image",
        &image,
        "--spec.command",
        "/bin/tool",
        "--spec.wall-limit-seconds",
        "600",
        "--spec.needs.cpu-millis",
        "1000",
        "--spec.needs.memory-bytes",
        "268435456",
    ]);
    assert_eq!(cli.status, 4, "{cli:?}");
    let refused: Value = serde_json::from_str(&cli.err).expect("the refusal as JSON");
    assert_eq!(refused["error"], "rejected", "{refused}");
    assert_eq!(
        refused["message"],
        format!("rejected: {REFUSAL}"),
        "{refused}"
    );
    assert!(!cli.err.contains(bad), "{cli:?}");
    let body = json!({ "spec": {
        "jobId": bad,
        "image": image,
        "command": "/bin/tool",
        "needs": { "cpuMillis": "1000", "memoryBytes": "268435456" },
        "wallLimitSeconds": "600",
    }});
    let http = rig.http.post("/v1/jobs", &body);
    assert_eq!(http.status, 400, "{http:?}");
    assert_eq!(http.body["error"], "invalid-argument", "{http:?}");
    assert_eq!(http.body["field"], &REFUSAL["field: ".len()..], "{http:?}");
    assert!(!http.body.to_string().contains(bad), "{http:?}");
}

/// Asserts that the server's job state outlives the process: a job ends succeeded, the agent
/// and then the server stop (SIGTERM, status 0), and a new server process over the same files
/// and the same store, started with `--boot resume`, answers `GetJob` and `GetResult` of the
/// job as the first did, through both clients. It catches a job store that is not reopened, or
/// not the same, after a restart.
fn get_job_answers_after_the_server_restarts(kind: Kind) {
    let rig = Rig::new(&name("restart", kind, None), kind, &[]);
    rig.submit(Via::Http, &Spec::new("r1"));
    rig.until_state("r1", "JOB_STATE_SUCCEEDED");
    let before = rig.http.job("r1");
    let result_before = crate::rig::Jobs::result(&rig.http, "r1");
    assert_eq!(text(&result_before["stdoutTail"]), "hello from r1\n");
    let Rig {
        node: _node,
        files,
        server,
        agent,
        ..
    } = rig;
    assert_eq!(agent.stop().status, "ExitCode(unix_exit_status(0))");
    assert!(server.stop().success());
    let server = Server::start(&files, "resume");
    let http = crate::http::Gateway::new(server.job, &files.server_cert_file());
    let js = crate::cli::Js::new(server.job, &files.token_file(), &files.server_cert_file());
    for jobs in [&http as &dyn crate::rig::Jobs, &js] {
        let after = jobs.job("r1");
        assert_eq!(after, before, "GetJob after the restart");
        assert_eq!(
            jobs.result("r1"),
            result_before,
            "GetResult after the restart"
        );
    }
}

/// Asserts that a finished job's usage is where an operator looks for it: once the agent no
/// longer lists the job, the server has freed its allocation and written its usage record in
/// the same commit, and `GetUsage` of the job lists that one record, through both clients:
/// the job's id, the agent's host, the CPU and memory it booked, the end the record is keyed
/// by, and no further page. A new server process over the same files, started with
/// `--boot resume`, lists the same record. It catches a job's record left out of `GetUsage`
/// (read from the usage store alone), and one that does not outlive the server.
fn a_finished_job_has_a_usage_row(kind: Kind) {
    let rig = Rig::new(&name("usage", kind, None), kind, &[]);
    rig.submit(Via::Http, &Spec::new("u1"));
    rig.until_state("u1", "JOB_STATE_SUCCEEDED");
    rig.until_freed();
    let before = usage_of(&rig.http, &rig.js, "u1");
    let record = &before["records"][0];
    assert_eq!(record["jobId"], "u1", "{before}");
    assert_eq!(record["hostId"], "h1", "{before}");
    let booked = json!({ "jobId": "u1", "cpuMillis": "1000", "memoryBytes": "268435456" });
    assert_eq!(record["booked"], booked, "{before}");
    assert!(
        record["endedAtMs"].as_str().is_some_and(|ms| ms != "0"),
        "{before}"
    );
    assert_eq!(
        before["records"].as_array().map(Vec::len),
        Some(1),
        "{before}"
    );
    assert_eq!(before.get("nextPageToken"), None, "{before}");
    let Rig {
        node: _node,
        files,
        server,
        agent,
        ..
    } = rig;
    agent.stop();
    assert!(server.stop().success());
    let server = Server::start(&files, "resume");
    let http = crate::http::Gateway::new(server.job, &files.server_cert_file());
    let js = crate::cli::Js::new(server.job, &files.token_file(), &files.server_cert_file());
    assert_eq!(
        usage_of(&http, &js, "u1"),
        before,
        "GetUsage after the restart"
    );
}

/// The answer of `GetUsage` of the job `id`, which the gateway and the command line give
/// alike.
fn usage_of(http: &crate::http::Gateway, js: &crate::cli::Js, id: &str) -> Value {
    let got = http.get(&format!("/v1/usage?jobId={id}"));
    assert_eq!(got.status, 200, "GetUsage {id}: {:?}", got.body);
    let listed = js.run(&["usage", "--job-id", id]).json();
    assert_eq!(listed, got.body, "the command line and the gateway");
    got.body
}

/// Asserts the Linux build's runtime (ported from the lease path of the agent's crun tests): an
/// agent given no runtime flag registers, runs a job through crun's stand-in and reports it
/// succeeded. It catches a Linux agent whose runtime is not crun, or a crun agent that runs no
/// job.
fn an_agent_with_no_runtime_flag_runs_a_job_through_crun(kind: Kind) {
    let rig = Rig::with_agent(&name("default", kind, None), kind, |node, server, host| {
        Agent::start_defaulted(node, server, host, "h1")
    });
    rig.submit(Via::Http, &Spec::new("d1"));
    rig.until_state("d1", "JOB_STATE_SUCCEEDED");
    assert_eq!(rig.starts("d1"), 1);
}

/// Asserts the agent's claims (ported from the lease path of the agent's crun tests): while an
/// agent runs a job, a second agent with the same host id, and one with another host id on the
/// same scratch root, each exit 2 naming what they share, and the first's job still ends
/// succeeded. It catches two agents that would sweep each other's jobs.
fn a_second_agent_on_the_same_host_id_or_scratch_root_is_refused(kind: Kind) {
    let rig = Rig::new(&name("claims", kind, None), kind, &[]);
    rig.submit(Via::Http, &Spec::new("k1").held());
    rig.until_up("k1");
    let url = rig.server.url();
    let same_host = Agent::refused(&rig.node, &url, &rig.files.host_files("h1"), "h1", &[]);
    assert_eq!(same_host.status, "ExitCode(unix_exit_status(2))");
    assert!(
        same_host.err.contains("--host-id h1: another crun agent"),
        "{}",
        same_host.err
    );
    let same_scratch = Agent::refused(&rig.node, &url, &rig.files.host_files("h2"), "h2", &[]);
    assert_eq!(same_scratch.status, "ExitCode(unix_exit_status(2))");
    let scratch = rig.node.scratch.display().to_string();
    assert!(
        same_scratch.err.contains("--scratch-root ")
            && same_scratch.err.contains("another crun agent")
            && same_scratch.err.contains(&scratch),
        "{}",
        same_scratch.err
    );
    rig.node.release("k1");
    rig.until_state("k1", "JOB_STATE_SUCCEEDED");
}

/// Asserts the drain (ported from the agent's lease end-to-end tests): after SIGTERM while a
/// job runs, the agent goes on beating and the job runs on, heartbeat after heartbeat; once it
/// ends by itself the agent reports it, the server records it succeeded, and the agent exits
/// 0, never having stopped it. It catches a drain that kills the job, or an agent that leaves
/// before its last result reached the server.
fn sigterm_lets_a_running_job_finish_and_reports_it(kind: Kind) {
    let rig = Rig::new(&name("drain", kind, None), kind, &["--drain-wait", "3600"]);
    rig.submit(Via::Http, &Spec::new("s1").held());
    rig.until_up("s1");
    rig.agent.signal();
    for _ in 0..QUIET_BEATS {
        rig.agent.beat();
        assert_eq!(rig.state("s1"), "JOB_STATE_RUNNING");
    }
    rig.node.release("s1");
    rig.until_state("s1", "JOB_STATE_SUCCEEDED");
    let Rig { node, agent, .. } = rig;
    let ran = agent.finish();
    assert_eq!(ran.status, "ExitCode(unix_exit_status(0))", "{}", ran.err);
    assert_eq!(node.events(), ["start s1", "end s1"], "never stopped");
}
