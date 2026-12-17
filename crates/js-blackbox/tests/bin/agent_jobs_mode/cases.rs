//! The cases of the agent's jobs-mode suite, in the order they run, each held to its pass
//! condition in the header of `js_blackbox::jobs_mode`. They share one guest, one agent and the
//! harness of guest/jobs_host.rs, so each names jobs of its own and leaves the stand-ins as it
//! found them: the provider running with no script on a ref another case names, and the FUSE root
//! serving. The ones that make the provider fail run one start at a time, so the provider's pace
//! of one start does not hold back another's.

use std::process::ExitCode;
use std::time::Duration;

use js_blackbox::Seen;
use js_blackbox::fuse::Health;
use js_blackbox::jobs_mode::{
    GAP_FAILURES, JOBS, Want, backoff_problems, backoffs, call_problem, down_then_up, job_fault,
    judge_end, start_failures, tree_line,
};
use js_testkit::mount_provider::{Kind, Seen as Call};
use serde_json::{Value, json};
use tonic::Code;

use crate::agent::{self, HOST_ID};
use crate::jobs_host::{END_WITHIN, JobsHost, WAITED_WITHIN};

/// How long the agent has to tell the stand-in its provider is down, or serves again: a probe
/// of the root every 10 s, and room.
const DOWN_WITHIN: Duration = Duration::from_secs(120);

/// How long the provider's held `Mount` has to arrive.
const PARKED_WITHIN: Duration = Duration::from_secs(120);

/// A case: what it checks, and the check.
type Case = (&'static str, fn(&JobsHost) -> Result<(), String>);

/// Every case, in order.
const CASES: &[Case] = &[
    ("J1, a job's exit and output", exit_and_output),
    ("J2, a job's failure", job_failure),
    ("J3, a job's stop", job_stop),
    (
        "A1, one job a slot, each reaching a tree and a put directory of the job's one id",
        per_slot,
    ),
    ("A4, the shapes of a tree's path", path_shapes),
    ("A3, the classes of the provider's answers", answer_classes),
    (
        "A6, a start refused, then placed again on the same host",
        refused_then_placed,
    ),
    (
        "A2, the provider restarts while a job runs and another waits",
        provider_restart,
    ),
    (
        "A5, the root dies while a job runs, then serves again",
        dead_root,
    ),
];

/// Makes the jobs-mode host and runs every case; the test's exit status.
pub fn run(root: &std::path::Path) -> ExitCode {
    let rig = match JobsHost::start(root) {
        Ok(rig) => rig,
        Err(why) => {
            eprintln!("agent-jobs-mode: FAILED: the jobs-mode host: {why}");
            eprintln!(
                "agent-jobs-mode: the agent's journal:\n{}",
                system_journal()
            );
            return ExitCode::FAILURE;
        }
    };
    let mut failed = 0;
    for (name, case) in CASES {
        let mut problems: Vec<String> = case(&rig).err().into_iter().collect();
        // A case that failed may leave a job running, the provider stopped or the root dead:
        // the next case starts from the host as the first found it.
        problems.extend(
            rig.settle()
                .into_iter()
                .map(|why| format!("left behind: {why}")),
        );
        if problems.is_empty() {
            println!("agent-jobs-mode: {name}: passed");
        } else {
            failed += 1;
            eprintln!("agent-jobs-mode: {name}: FAILED: {}", problems.join("; "));
        }
    }
    if failed == 0 {
        println!("agent-jobs-mode: passed");
        return ExitCode::SUCCESS;
    }
    eprintln!(
        "agent-jobs-mode: the agent's journal:\n{}",
        system_journal()
    );
    ExitCode::FAILURE
}

/// The agent's journal, for a failure's message.
fn system_journal() -> String {
    JobsHost::journal()
}

/// How long a finding the agent made before a job's result may take to reach the journal.
const LOGGED_WITHIN: Duration = Duration::from_secs(30);

/// The agent's journal once `logged` holds of it, or as it is after [`LOGGED_WITHIN`]: journald
/// may write a finding after the result the agent sent with it has arrived. The caller's check of
/// the journal is the pass condition, so a finding that never comes still fails it.
fn journal_once(what: &str, logged: &dyn Fn(&str) -> bool) -> String {
    let mut journal = String::new();
    let _late = agent::wait(what, LOGGED_WITHIN, &mut || {
        journal = JobsHost::journal();
        if logged(&journal) {
            Seen::Yes
        } else {
            Seen::No("not yet in the journal".to_owned())
        }
    });
    journal
}

/// `Err` naming `job` and every problem, unless there is none.
fn verdict(job: &str, problems: Vec<String>) -> Result<(), String> {
    if problems.is_empty() {
        Ok(())
    } else {
        Err(format!("{job}: {}", problems.join("; ")))
    }
}

/// `result` judged against `want`, as a list of problems.
fn judged(result: &Value, want: &Want) -> Vec<String> {
    judge_end(result, want).err().into_iter().collect()
}

/// The end every job that ran must have: exit 0, printing its tree's line, and that line
/// written into its put directory.
fn ran(job: &str, result: &Value) -> Vec<String> {
    let line = tree_line(job);
    let mut problems = judged(
        result,
        &Want::Exit {
            stdout: line.clone(),
        },
    );
    let seen = JobsHost::seen(job);
    if seen != line {
        problems.push(format!("its put directory holds {seen:?}, not {line:?}"));
    }
    problems
}

/// [`ran`] of a job's end, or why it has none: a run that did not start or end is one problem
/// of the case, and the case goes on to its other checks.
fn ran_or_why(job: &str, end: Result<Value, String>) -> Vec<String> {
    match end {
        Ok(result) => ran(job, &result),
        Err(why) => vec![why],
    }
}

/// The problems of a start that must end refused as `want`, and be the job's own fault exactly
/// when `fault`; or why it has no end.
fn refused_as(end: Result<Value, String>, want: &Want, fault: bool) -> Vec<String> {
    let result = match end {
        Ok(result) => result,
        Err(why) => return vec![why],
    };
    let mut problems = judged(&result, want);
    let detail = detail(&result);
    match (job_fault(&detail), fault) {
        (true, false) => problems.push(format!("{detail:?} is taken for the job's fault")),
        (false, true) => problems.push(format!("{detail:?} is not taken for the job's fault")),
        _ => {}
    }
    problems
}

/// The detail of a result, empty when it has none.
fn detail(result: &Value) -> String {
    result["detail"].as_str().unwrap_or_default().to_owned()
}

/// The `Prepare`s and `Mount`s of the first source (the tree) of `job` among `calls`.
fn tree_calls(calls: &[Call], job: &str) -> (usize, usize) {
    let run = format!("js.{job}");
    let (mut prepares, mut mounts) = (0, 0);
    for call in calls {
        let (source, prepare) = match call {
            Call::Prepare(request) => (request.source.as_ref(), true),
            Call::Mount(request) => (request.source.as_ref(), false),
            Call::Release(_) | Call::Sweep(_) => continue,
        };
        if source.is_some_and(|s| s.agent == HOST_ID && s.run == run && s.index == 0) {
            if prepare {
                prepares += 1;
            } else {
                mounts += 1;
            }
        }
    }
    (prepares, mounts)
}

/// J1: a job let go reads its tree, prints its line, writes it into its put directory and ends
/// exit 0.
fn exit_and_output(rig: &JobsHost) -> Result<(), String> {
    let job = "j1-exit";
    rig.prepare(job)?;
    verdict(job, ran(job, &rig.run(job, 1)?))
}

/// The file a job of J2 reads, which its tree does not hold.
const ABSENT: &str = "absent";

/// J2: a job whose program fails by itself (the file it reads is not in its tree, which the root
/// serves) ends `failed` with its exit status and no input failure.
fn job_failure(rig: &JobsHost) -> Result<(), String> {
    let job = "j2-failed";
    rig.prepare(job)?;
    rig.place_reading(job, 1, ABSENT);
    rig.wait_started(&[job], 1)?;
    rig.release(job)?;
    let result = rig.wait_end(job, 1, END_WITHIN)?;
    verdict(job, judged(&result, &Want::Failed { exit_code: 1 }))
}

/// J3: a running job the stand-in stops ends `killed`; it is never let go.
fn job_stop(rig: &JobsHost) -> Result<(), String> {
    let job = "j3-stopped";
    rig.prepare(job)?;
    rig.place(job, 1);
    rig.wait_started(&[job], 1)?;
    rig.stop(job);
    let result = rig.wait_end(job, 1, END_WITHIN)?;
    verdict(job, judged(&result, &Want::Killed))
}

/// A1: [`JOBS`] jobs placed together, each in a slot of its own, all running at once before any
/// is let go; each reads its tree and writes its put directory, both owned by the job's one id
/// with mode 0700.
fn per_slot(rig: &JobsHost) -> Result<(), String> {
    let jobs: Vec<String> = (0..JOBS).map(|n| format!("a1-{n}")).collect();
    for job in &jobs {
        rig.prepare(job)?;
    }
    for job in &jobs {
        rig.place(job, 1);
    }
    let names: Vec<&str> = jobs.iter().map(String::as_str).collect();
    if let Err(why) = rig.wait_started(&names, 1) {
        return verdict("A1", vec![why]);
    }
    for job in &jobs {
        rig.release(job)?;
    }
    let mut problems = Vec::new();
    for job in &jobs {
        match rig.wait_end(job, 1, END_WITHIN) {
            Ok(result) => {
                problems.extend(ran(job, &result).into_iter().map(|p| format!("{job}: {p}")))
            }
            Err(why) => problems.push(why),
        }
    }
    verdict("A1", problems)
}

/// A4: the provider answers a tree at the Linux shape (`<root>/<agent>/<run>/<index>`) and at
/// the numbered one (`<root>/<agent>/<run>/a<attempt>/<index>`), and both jobs run; it answers a
/// path beneath no root of the agent's, and one that is not in normal form, and the agent
/// refuses each start `input-not-allowed`, naming why in its finding.
fn path_shapes(rig: &JobsHost) -> Result<(), String> {
    let mut problems = Vec::new();

    let linux = "a4-linux";
    rig.prepare(linux)?;
    problems.extend(ran_or_why(linux, rig.run(linux, 1)));

    let numbered = "a4-numbered";
    let at = format!("{HOST_ID}/js.{numbered}/a1/0");
    rig.prepare_at(numbered, &at)?;
    rig.with_provider(|p| p.mount_at(&JobsHost::tree_ref(numbered), &format!("/trees/{at}")))?;
    problems.extend(ran_or_why(numbered, rig.run(numbered, 1)));

    for (job, path, why) in [
        (
            "a4-outside",
            "/srv/js-blackbox-outside".to_owned(),
            "lies beneath no --mount-root or --mount-root-ro",
        ),
        (
            "a4-unnormal",
            format!("/trees/{HOST_ID}/js.a4-unnormal/../../../etc"),
            "is not an absolute path",
        ),
    ] {
        rig.prepare(job)?;
        rig.with_provider(|p| p.mount_at(&JobsHost::tree_ref(job), &path))?;
        rig.place(job, 1);
        let result = rig.wait_end(job, 1, END_WITHIN)?;
        let mut mine = judged(
            &result,
            &Want::Refused {
                code: "input-not-allowed".to_owned(),
                reason: None,
            },
        );
        let journal = journal_once(&format!("the start-failed finding of {job}"), &|text| {
            !start_failures(text, job).is_empty()
        });
        let said = start_failures(&journal, job);
        if !said.iter().any(|message| message.contains(why)) {
            mine.push(format!(
                "the agent did not say its path {why}: it said {said:?}"
            ));
        }
        problems.extend(mine.into_iter().map(|p| format!("{job}: {p}")));
    }
    verdict("A4", problems)
}

/// A3: each class of the provider's answers, one start at a time.
fn answer_classes(rig: &JobsHost) -> Result<(), String> {
    let mut problems = Vec::new();

    // INVALID_ARGUMENT: the request is wrong in itself, the job's own fault, never asked again.
    let job = "a3-refused";
    let why = "the ref names no tree this provider makes";
    rig.prepare(job)?;
    rig.with_provider(|p| {
        p.answer(
            Kind::Prepare,
            &JobsHost::tree_ref(job),
            Code::InvalidArgument,
            why,
            u32::MAX,
        )
    })?;
    rig.place(job, 1);
    let mut mine = refused_as(
        rig.wait_end(job, 1, END_WITHIN),
        &Want::Refused {
            code: "provider-refused".to_owned(),
            reason: Some(why.to_owned()),
        },
        true,
    );
    let (prepares, _) = rig.with_provider(|p| tree_calls(&p.requests(), job))?;
    if prepares != 1 {
        mine.push(format!(
            "the agent asked {prepares} Prepares of a refused tree, not 1"
        ));
    }
    problems.extend(mine.into_iter().map(|p| format!("{job}: {p}")));

    // FAILED_PRECONDITION to Prepare: the provider cannot serve it in its state, the host's
    // fault; the job placed again runs.
    let job = "a3-failed";
    let why = "the tree list is not readable here";
    rig.prepare(job)?;
    rig.with_provider(|p| {
        p.answer(
            Kind::Prepare,
            &JobsHost::tree_ref(job),
            Code::FailedPrecondition,
            why,
            1,
        )
    })?;
    rig.place(job, 1);
    let mut mine = refused_as(
        rig.wait_end(job, 1, END_WITHIN),
        &Want::Refused {
            code: "provider-failed".to_owned(),
            reason: Some(why.to_owned()),
        },
        false,
    );
    mine.extend(ran_or_why(job, rig.run(job, 2)));
    problems.extend(mine.into_iter().map(|p| format!("{job}: {p}")));

    // A first FAILED_PRECONDITION to Mount: a provider that restarted holds no source, so the
    // source is asked from its Prepare again, and the job runs.
    let job = "a3-mount-once";
    rig.prepare(job)?;
    rig.with_provider(|p| {
        p.answer(
            Kind::Mount,
            &JobsHost::tree_ref(job),
            Code::FailedPrecondition,
            "the source is not prepared here",
            1,
        );
    })?;
    let mut mine = ran_or_why(job, rig.run(job, 1));
    let asked = rig.with_provider(|p| tree_calls(&p.requests(), job))?;
    mine.extend(call_problem(asked, (2, 2)));
    problems.extend(mine.into_iter().map(|p| format!("{job}: {p}")));

    // UNAVAILABLE to Mount, twice: asked again, each time from its Prepare, after a wait that
    // grows with the failures in a row; the job runs.
    let job = "a3-transient";
    rig.prepare(job)?;
    rig.with_provider(|p| {
        p.answer(
            Kind::Mount,
            &JobsHost::tree_ref(job),
            Code::Unavailable,
            "the tree is not ready",
            2,
        )
    })?;
    let mut mine = ran_or_why(job, rig.run(job, 1));
    let asked = rig.with_provider(|p| tree_calls(&p.requests(), job))?;
    mine.extend(call_problem(asked, (3, 3)));
    let journal = journal_once(
        &format!("two provider-backoff findings of {job}"),
        &|text| {
            backoffs(text)
                .iter()
                .any(|b| b.run == job && b.source == 0 && b.in_a_row >= 2)
        },
    );
    mine.extend(backoff_problems(&backoffs(&journal), (job, 0), 2));
    problems.extend(mine.into_iter().map(|p| format!("{job}: {p}")));

    // NOT_FOUND to Mount, for as long as the agent waits: any other code is asked again until
    // the agent's wait ends, the host's fault (the job service places it again).
    let job = "a3-not-found";
    let why = "no tree of that ref is placed here";
    rig.prepare(job)?;
    rig.with_provider(|p| {
        p.answer(
            Kind::Mount,
            &JobsHost::tree_ref(job),
            Code::NotFound,
            why,
            u32::MAX,
        )
    })?;
    rig.place(job, 1);
    let mine = refused_as(
        rig.wait_end(job, 1, WAITED_WITHIN),
        &Want::Refused {
            code: "input-unavailable".to_owned(),
            reason: Some(format!("provider-wait: {why}")),
        },
        false,
    );
    rig.with_provider(|p| {
        p.answer(
            Kind::Mount,
            &JobsHost::tree_ref(job),
            Code::NotFound,
            why,
            0,
        )
    })?;
    problems.extend(mine.into_iter().map(|p| format!("{job}: {p}")));

    verdict("A3", problems)
}

/// A6: a start refused `input-unavailable: provider-wait` (a refusal the job service answers by
/// placing the job on the same host again), acknowledged in one reply and stopped `replaced` in a
/// later one, once the agent has taken the acknowledgement, as the job service answers a
/// heartbeat that still listed it; the same job placed again under a new allocation runs.
fn refused_then_placed(rig: &JobsHost) -> Result<(), String> {
    let job = "a6-replaced";
    let why = "the tree is not ready";
    rig.prepare(job)?;
    rig.with_provider(|p| {
        p.answer(
            Kind::Mount,
            &JobsHost::tree_ref(job),
            Code::Unavailable,
            why,
            u32::MAX,
        )
    })?;
    rig.place(job, 1);
    let result = rig.wait_end(job, 1, WAITED_WITHIN)?;
    let mut problems = judged(
        &result,
        &Want::Refused {
            code: "input-unavailable".to_owned(),
            reason: Some(format!("provider-wait: {why}")),
        },
    );
    // The stand-in acknowledged the result in the reply to the heartbeat that carried it, with
    // no command. The stop goes in a reply of its own once a heartbeat no longer lists the job,
    // so the agent has taken the acknowledgement before the stop comes (the order of the
    // incident; a stop that finds the refused job still held is another order).
    agent::wait(
        "a heartbeat that no longer lists the refused job",
        END_WITHIN,
        &mut || match rig.standin.heard().listed.last() {
            Some(jobs) if !jobs.iter().any(|listed| listed == job) => Seen::Yes,
            _ => Seen::No("the last heartbeat lists it".to_owned()),
        },
    )?;
    rig.standin
        .queue(json!({"type": "job_stop", "job_id": job, "reason": "replaced"}));
    let beats = rig.standin.heard().beats.len();
    agent::wait(
        "the stop's reply, and a heartbeat after it",
        END_WITHIN,
        &mut || {
            let after = rig.standin.heard().beats.len();
            if rig.standin.sent() && after >= beats + 2 {
                Seen::Yes
            } else {
                Seen::No(format!(
                    "{} heartbeats since the stop was queued",
                    after - beats
                ))
            }
        },
    )?;
    rig.with_provider(|p| {
        p.answer(
            Kind::Mount,
            &JobsHost::tree_ref(job),
            Code::Unavailable,
            why,
            0,
        )
    })?;
    match rig.run(job, 2) {
        Ok(result) => problems.extend(ran(job, &result)),
        Err(why) => problems.push(format!("placed again under a new allocation: {why}")),
    }
    verdict(job, problems)
}

/// A2: a job runs and another's `Mount` is out when the provider's socket goes away; while it is
/// gone the agent backs off, counted in its own findings; the provider comes back with nothing
/// prepared, the agent asks it to `Prepare` again, and both jobs run to exit 0. The `Mount` out
/// when the socket went away fails `UNAVAILABLE` on the agent's side, so it is this connection
/// loss that a right agent answers with a `Prepare` (komira-ai/jobscheduler#1275).
fn provider_restart(rig: &JobsHost) -> Result<(), String> {
    let (running, waiting) = ("a2-running", "a2-waiting");
    rig.prepare(running)?;
    rig.place(running, 1);
    rig.wait_started(&[running], 1)?;
    rig.prepare(waiting)?;
    rig.with_provider(|p| p.hold(Kind::Mount))?;
    rig.place(waiting, 1);
    let parked = rig.with_provider(|p| p.wait_parked(1, PARKED_WITHIN))?;
    if !parked {
        return Err(format!(
            "no Mount of {waiting} reached the provider within {PARKED_WITHIN:?}"
        ));
    }
    rig.stop_provider()?;
    let mut counted = Vec::new();
    agent::wait(
        "the agent's backoff while the provider is gone",
        END_WITHIN,
        &mut || {
            counted = backoffs(&JobsHost::journal());
            let most = counted
                .iter()
                .filter(|b| b.run == waiting && b.source == 0)
                .map(|b| b.in_a_row)
                .max()
                .unwrap_or(0);
            if most >= GAP_FAILURES {
                Seen::Yes
            } else {
                Seen::No(format!("{most} failures in a row of the tree of {waiting}"))
            }
        },
    )?;
    let mut problems = backoff_problems(&counted, (waiting, 0), GAP_FAILURES);
    let put = JobsHost::put_dir(waiting).display().to_string();
    let put_running = JobsHost::put_dir(running).display().to_string();
    // It comes back as tierstore does: holding nothing, and answering a `Mount` of what it does
    // not hold `UNAVAILABLE`, so only a `Prepare` asked again starts the waiting job.
    rig.start_provider(|p| {
        p.answer_unprepared(Code::Unavailable, "the source is not prepared here");
        p.mount_at(&JobsHost::put_ref(waiting), &put);
        p.mount_at(&JobsHost::put_ref(running), &put_running);
    })?;
    let started = rig.wait_started(&[waiting], 1);
    let (prepares, _) = rig.with_provider(|p| tree_calls(&p.requests(), waiting))?;
    if prepares == 0 {
        problems.push(format!(
            "the provider that came back was asked no Prepare of {waiting}"
        ));
    }
    let mut ending = vec![running];
    match started {
        Ok(()) => ending.push(waiting),
        Err(why) => problems.push(why),
    }
    for job in ending {
        rig.release(job)?;
        match rig.wait_end(job, 1, END_WITHIN) {
            Ok(result) => {
                problems.extend(ran(job, &result).into_iter().map(|p| format!("{job}: {p}")))
            }
            Err(why) => problems.push(why),
        }
    }
    verdict("A2", problems)
}

/// A5: a job runs when the root starts to answer `EIO`; its read fails and its end says its
/// input stopped answering; a start while the root is dead is refused, the host's fault, and the
/// heartbeats list the provider down; once the root serves, they stop listing it and a new job
/// runs.
fn dead_root(rig: &JobsHost) -> Result<(), String> {
    let (running, refused, after) = ("a5-running", "a5-refused", "a5-after");
    rig.prepare(running)?;
    rig.place(running, 1);
    rig.wait_started(&[running], 1)?;
    rig.root.set_health(Health::Dead);
    let mut problems = Vec::new();
    let checked = (|| {
        rig.release(running)?;
        let result = rig.wait_end(running, 1, END_WITHIN)?;
        problems.extend(
            judged(&result, &Want::InputUnreadable)
                .into_iter()
                .map(|p| format!("{running}: {p}")),
        );
        rig.prepare(refused)?;
        rig.place(refused, 1);
        let result = rig.wait_end(refused, 1, END_WITHIN)?;
        problems.extend(
            judged(
                &result,
                &Want::Refused {
                    code: "input-unavailable".to_owned(),
                    reason: None,
                },
            )
            .into_iter()
            .map(|p| format!("{refused}: {p}")),
        );
        if job_fault(&detail(&result)) {
            problems.push(format!(
                "{refused}: {:?} is taken for the job's fault",
                detail(&result)
            ));
        }
        agent::wait(
            "the provider listed down",
            DOWN_WITHIN,
            &mut || match down_then_up(&rig.standin.heard().providers_down) {
                (true, _) => Seen::Yes,
                _ => Seen::No("no heartbeat lists it".to_owned()),
            },
        )
    })();
    rig.root.set_health(Health::Serves);
    if let Err(why) = checked {
        problems.push(why);
    }
    if let Err(why) = agent::wait(
        "the provider no longer listed down",
        DOWN_WITHIN,
        &mut || match down_then_up(&rig.standin.heard().providers_down) {
            (true, true) => Seen::Yes,
            _ => Seen::No("every heartbeat since lists it".to_owned()),
        },
    ) {
        problems.push(why);
    }
    rig.prepare(after)?;
    problems.extend(
        ran_or_why(after, rig.run(after, 1))
            .into_iter()
            .map(|p| format!("{after}: {p}")),
    );
    verdict("A5", problems)
}
