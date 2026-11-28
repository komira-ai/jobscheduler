//! What `GetJob` and `GetResult` show of a record (`read/view.rs`): every field of a job and
//! its spec, every state and start failure, and every way a job ends. Each answer is read
//! over both transports by the rig of `read_tests.rs`.

use std::collections::BTreeMap;
use std::time::Duration;

use js_agent_wire::{HostPort, JobMount, Layer, MountMode, MountSource, PortProtocol, Propagation};
use js_jobs::{
    Constraints, DeclaredPort, Isolation, JobEnd, JobId, JobSpec, JobState, Needs, NetworkPolicy,
    NewJob, Output, StartFailure,
};
use js_proto::v1::{self, ListJobsRequest};
use js_types::{ExecMode, Resources};

use super::read::view;
use super::read_tests::{
    BIG, Rig, Step, clock, id, image, over_fake, over_sqlite, place, queue, run, running, spec,
    start, times_of,
};
use super::tests::scratch;
use crate::job_store::ServerJobs;

/// A spec with every field set: a command of two items, a GPU share with disk, constraints
/// with a capability the message has no field for and host isolation, a port, a file, the
/// allow-list network.
fn full() -> JobSpec {
    let resources = Resources::new(2000, BIG, 2, Some("nvidia-a100".to_owned()))
        .expect("resources")
        .with_disk_bytes(8 << 30);
    JobSpec {
        command: vec!["sh".to_owned(), "-c".to_owned()],
        args: vec!["echo hi".to_owned()],
        needs: Needs::Shape(resources),
        constraints: Constraints {
            os: Some("linux".to_owned()),
            arch: Some("x86_64".to_owned()),
            exec: Some(ExecMode::Container),
            capabilities: BTreeMap::from([
                ("kvm".to_owned(), "yes".to_owned()),
                ("os_version".to_owned(), "26".to_owned()),
                ("xcode".to_owned(), "16C5032a".to_owned()),
            ]),
            isolation: Isolation::Host,
        },
        network: NetworkPolicy::AllowList,
        ports: vec![DeclaredPort {
            host: 8080,
            container: 80,
        }],
        files: js_jobs::JobFiles::Contents(BTreeMap::from([(
            "upload-url".to_owned(),
            b"secret".to_vec(),
        )])),
        layers: vec![
            Layer::Image {
                image: format!("team/base:v2@sha256:{}", "b".repeat(64)),
            },
            Layer::HostPath {
                path: "/opt/layers/tools".to_owned(),
            },
        ],
        mounts: vec![JobMount {
            source: MountSource::HostPath {
                path: "/data/in".to_owned(),
            },
            target: "/in".to_owned(),
            mode: MountMode::ReadOnly,
            sub_path: Some("a/b".to_owned()),
            no_exec: true,
            propagation: Propagation::Private,
        }],
        host_ports: vec![HostPort {
            host_port: 5432,
            container_port: Some(15432),
            protocol: PortProtocol::Tcp,
        }],
        ..spec(&[("team", "ml")])
    }
}

/// `full` as `GetJob` shows it for the job `full-1` with priority 5.
fn full_shown() -> v1::JobSpec {
    v1::JobSpec {
        job_id: "full-1".to_owned(),
        image: image(),
        command: "sh".to_owned(),
        args: vec!["-c".to_owned(), "echo hi".to_owned()],
        env: BTreeMap::from([("MODE".to_owned(), "test".to_owned())]),
        needs: Some(v1::Needs {
            cpu_millis: 2000,
            memory_bytes: BIG,
            disk_bytes: Some(8 << 30),
            gpus: 2,
            gpu_class: "nvidia-a100".to_owned(),
            whole_host: false,
        }),
        constraints: Some(v1::Constraints {
            os: "linux".to_owned(),
            arch: "x86_64".to_owned(),
            exec: v1::ExecMode::Container.into(),
            isa_level: String::new(),
            os_version: "26".to_owned(),
            accelerator: None,
            isolation: v1::Isolation::Host.into(),
            xcode: "16C5032a".to_owned(),
        }),
        wall_limit_seconds: Some(600),
        network: v1::NetworkLevel::AllowList.into(),
        ports: vec![v1::PortForward {
            host_port: 8080,
            container_port: 80,
        }],
        files: vec![v1::JobFile {
            name: "upload-url".to_owned(),
            contents: String::new(),
        }],
        priority: 5,
        labels: BTreeMap::from([("team".to_owned(), "ml".to_owned())]),
        layers: vec![
            v1::Layer {
                source: Some(v1::layer::Source::Image(format!(
                    "team/base:v2@sha256:{}",
                    "b".repeat(64)
                ))),
            },
            v1::Layer {
                source: Some(v1::layer::Source::HostPath("/opt/layers/tools".to_owned())),
            },
        ],
        mounts: vec![v1::Mount {
            source: Some(v1::mount::Source::HostPath("/data/in".to_owned())),
            target: "/in".to_owned(),
            mode: v1::MountMode::ReadOnly.into(),
            sub_path: "a/b".to_owned(),
            no_exec: true,
            propagation: v1::MountPropagation::Private.into(),
        }],
        host_ports: vec![v1::HostPort {
            host_port: 5432,
            container_port: Some(15432),
            protocol: v1::PortProtocol::Tcp.into(),
        }],
        history_key: Default::default(),
        retry: None,
        callback: None,
    }
}

/// Asserts that `GetJob` shows every field of a job's record and spec: the full spec as
/// [`full_shown`] (the command's first item as the program and the rest before the
/// arguments, a file named with empty contents, the priority); a whole-host job with no
/// command and the sandbox-exec mode on the open network; a job with no disk, GPU class,
/// exec mode, network or isolation as absent or unspecified (a contained job reads back as
/// unspecified, a host job as host); a placed job's host; a running job whose cancel was
/// asked for; and, for a job never retried, no retry policy, callback, callback status or
/// attempt history, attempt 1 and nothing dropped. Catches a field dropped or mapped to the
/// wrong value, and a file's contents shown.
#[tokio::test]
async fn get_job_shows_every_field_of_the_record() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let jobs = &rig.jobs;
    let new = NewJob {
        id: Some(id("full-1")),
        spec: full(),
        priority: 5,
        client: None,
    };
    jobs.insert_queued(new).expect("recorded");
    let shown = v1::Job {
        id: "full-1".to_owned(),
        spec: Some(full_shown()),
        state: v1::JobState::Queued.into(),
        start_failure: v1::StartFailureCode::Unspecified.into(),
        start_failure_detail: String::new(),
        host_id: String::new(),
        times: Some(times_of(jobs, "full-1")),
        host_silent_since_ms: None,
        cancel_requested: false,
        client: None,
        queue_status: None,
        attempts: 0,
        events: Vec::new(),
        dropped_events: 0,
        attempt: 1,
        attempt_history: Vec::new(),
        retry_not_before_ms: None,
        callback_status: None,
        dropped_attempts: 0,
        lost_cause: v1::LostCause::Unspecified.into(),
    };
    assert_eq!(rig.get_job("full-1").await.expect("read"), shown);

    let whole = JobSpec {
        command: Vec::new(),
        args: Vec::new(),
        needs: Needs::WholeHost,
        constraints: Constraints {
            exec: Some(ExecMode::SandboxExec),
            ..Constraints::default()
        },
        network: NetworkPolicy::Open,
        ..spec(&[])
    };
    queue(jobs, "whole-1", whole);
    let shown = rig
        .get_job("whole-1")
        .await
        .expect("read")
        .spec
        .expect("a spec");
    let expected = v1::JobSpec {
        job_id: "whole-1".to_owned(),
        image: image(),
        env: BTreeMap::from([("MODE".to_owned(), "test".to_owned())]),
        needs: Some(v1::Needs {
            whole_host: true,
            ..v1::Needs::default()
        }),
        constraints: Some(v1::Constraints {
            exec: v1::ExecMode::SandboxExec.into(),
            ..v1::Constraints::default()
        }),
        wall_limit_seconds: Some(600),
        network: v1::NetworkLevel::Open.into(),
        ..v1::JobSpec::default()
    };
    assert_eq!(shown, expected);

    let plain = queue(jobs, "plain-1", spec(&[]));
    place(jobs, &plain);
    let job = rig.get_job("plain-1").await.expect("read");
    assert_eq!(job.host_id, "host-a");
    assert_eq!(job.state, i32::from(v1::JobState::Placed));
    let plain = job.spec.expect("a spec");
    assert_eq!(
        (plain.command.as_str(), plain.args, plain.network),
        (
            "run",
            vec!["--fast".to_owned()],
            i32::from(v1::NetworkLevel::None)
        )
    );
    let needs = plain.needs.expect("needs");
    assert_eq!(
        (needs.disk_bytes, needs.gpus, needs.gpu_class.as_str()),
        (None, 0, "")
    );
    let constraints = plain.constraints.expect("constraints");
    assert_eq!(constraints, v1::Constraints::default());

    let asked = running(jobs, "asked-1");
    jobs.request_cancel(&asked).expect("the cancel is recorded");
    let job = rig.get_job("asked-1").await.expect("read");
    assert_eq!(
        (job.state, job.cancel_requested),
        (i32::from(v1::JobState::Running), true)
    );
}

/// How the jobs of [`every_way_a_job_ends_is_shown`] are taken to their end.
#[derive(Clone, Copy)]
enum Before {
    /// Queued only.
    Queued,
    /// Placed.
    Placed,
    /// Starting.
    Starting,
    /// Running.
    Running,
}

/// The job `text`, taken to `before`.
fn taken(jobs: &ServerJobs, text: &str, before: Before) -> JobId {
    let job = queue(jobs, text, spec(&[]));
    let steps: [Step; 3] = [place, start, run];
    let count = match before {
        Before::Queued => 0,
        Before::Placed => 1,
        Before::Starting => 2,
        Before::Running => 3,
    };
    for step in &steps[..count] {
        step(jobs, &job);
    }
    job
}

/// What the host reported, with nothing written and no usage.
fn quiet() -> Output {
    Output::default()
}

/// Asserts, for every way a job ends, what `GetJob` and `GetResult` show: the state and the
/// start failure of the job, and the result's state, exit code, reason and usage. An exit of
/// 0 succeeds, a wall limit and a memory stop fail with their reasons, a cancel of a running
/// job is cancelled with its exit code; a lost job and each of the four start failures show
/// their state with no exit code, reason, tail or usage, and the record's times. Catches a
/// state, a start failure or a reason mapped to another, and a result invented for a job
/// that ended without one.
#[tokio::test]
async fn every_way_a_job_ends_is_shown() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let jobs = &rig.jobs;
    let cases = [
        (
            "ok-1",
            Before::Running,
            JobEnd::Exited {
                exit_code: 0,
                output: quiet(),
            },
            v1::JobState::Succeeded,
            v1::StartFailureCode::Unspecified,
            Some((Some(0), v1::ResultReason::Exit)),
        ),
        (
            "wall-1",
            Before::Running,
            JobEnd::WallLimit {
                exit_code: None,
                output: quiet(),
            },
            v1::JobState::Failed,
            v1::StartFailureCode::Unspecified,
            Some((None, v1::ResultReason::WallLimit)),
        ),
        (
            "memory-1",
            Before::Running,
            JobEnd::Memory {
                exit_code: Some(137),
                output: quiet(),
            },
            v1::JobState::Failed,
            v1::StartFailureCode::Unspecified,
            Some((Some(137), v1::ResultReason::Memory)),
        ),
        (
            "cancel-1",
            Before::Running,
            JobEnd::Cancelled {
                exit_code: Some(143),
                output: quiet(),
            },
            v1::JobState::Cancelled,
            v1::StartFailureCode::Unspecified,
            Some((Some(143), v1::ResultReason::Cancelled)),
        ),
        (
            "lost-1",
            Before::Running,
            JobEnd::Lost,
            v1::JobState::Lost,
            v1::StartFailureCode::Unspecified,
            None,
        ),
        (
            "capacity-1",
            Before::Queued,
            JobEnd::FailedToStart(StartFailure::NoCapacity),
            v1::JobState::FailedToStart,
            v1::StartFailureCode::NoCapacity,
            None,
        ),
        (
            "timeout-1",
            Before::Placed,
            JobEnd::FailedToStart(StartFailure::StartTimeout),
            v1::JobState::FailedToStart,
            v1::StartFailureCode::StartTimeout,
            None,
        ),
        (
            "exclusive-1",
            Before::Placed,
            JobEnd::FailedToStart(StartFailure::ExclusiveNotReady),
            v1::JobState::FailedToStart,
            v1::StartFailureCode::ExclusiveNotReady,
            None,
        ),
        (
            "refused-1",
            Before::Starting,
            JobEnd::FailedToStart(StartFailure::AgentRefused),
            v1::JobState::FailedToStart,
            v1::StartFailureCode::AgentRefused,
            None,
        ),
    ];
    for (text, before, end, state, failure, reported) in cases {
        let job = taken(jobs, text, before);
        rig.advance(Duration::from_secs(1));
        jobs.end_job(&job, end).expect("the job ends");
        let shown = rig.get_job(text).await.expect("read");
        assert_eq!(
            (shown.state, shown.start_failure),
            (i32::from(state), i32::from(failure)),
            "{text}"
        );
        let result = rig.get_result(text).await.expect("the result");
        let times = shown.times;
        let expected = match reported {
            Some((exit_code, reason)) => v1::JobResult {
                state: state.into(),
                exit_code,
                reason: reason.into(),
                truncated: false,
                times: result.times,
                usage: None,
                attempt: 1,
                ..v1::JobResult::default()
            },
            None => v1::JobResult {
                state: state.into(),
                times,
                attempt: 1,
                ..v1::JobResult::default()
            },
        };
        assert_eq!(result, expected, "{text}");
        assert_eq!(result.times, shown.times, "{text}");
    }
}

/// One job of [`cancel_requested_is_shown_until_the_end_and_on_a_lost_job`]: its id, how far
/// it is taken, whether its cancel is asked for there, how it then ends (if it does), and the
/// state and `cancel_requested` that every read shows.
type CancelCase = (
    &'static str,
    Before,
    bool,
    Option<JobEnd>,
    v1::JobState,
    bool,
);

/// The jobs of [`cancel_requested_is_shown_until_the_end_and_on_a_lost_job`]: every state a
/// job is asked to cancel in, every way such a job then ends, and a job never asked beside
/// each state that can show the flag.
fn cancel_cases() -> Vec<CancelCase> {
    let exited = |exit_code| JobEnd::Exited {
        exit_code,
        output: quiet(),
    };
    vec![
        (
            "q-plain",
            Before::Queued,
            false,
            None,
            v1::JobState::Queued,
            false,
        ),
        (
            "q-asked",
            Before::Queued,
            true,
            None,
            v1::JobState::Cancelled,
            false,
        ),
        (
            "p-asked",
            Before::Placed,
            true,
            None,
            v1::JobState::Placed,
            true,
        ),
        (
            "s-asked",
            Before::Starting,
            true,
            None,
            v1::JobState::Starting,
            true,
        ),
        (
            "r-plain",
            Before::Running,
            false,
            None,
            v1::JobState::Running,
            false,
        ),
        (
            "r-asked",
            Before::Running,
            true,
            None,
            v1::JobState::Running,
            true,
        ),
        (
            "r-cancelled",
            Before::Running,
            true,
            Some(JobEnd::Cancelled {
                exit_code: Some(143),
                output: quiet(),
            }),
            v1::JobState::Cancelled,
            false,
        ),
        (
            "r-exited",
            Before::Running,
            true,
            Some(exited(0)),
            v1::JobState::Succeeded,
            false,
        ),
        (
            "r-failed",
            Before::Running,
            true,
            Some(exited(2)),
            v1::JobState::Failed,
            false,
        ),
        (
            "r-wall",
            Before::Running,
            true,
            Some(JobEnd::WallLimit {
                exit_code: None,
                output: quiet(),
            }),
            v1::JobState::Failed,
            false,
        ),
        (
            "r-memory",
            Before::Running,
            true,
            Some(JobEnd::Memory {
                exit_code: Some(137),
                output: quiet(),
            }),
            v1::JobState::Failed,
            false,
        ),
        (
            "p-timeout",
            Before::Placed,
            true,
            Some(JobEnd::FailedToStart(StartFailure::StartTimeout)),
            v1::JobState::FailedToStart,
            false,
        ),
        (
            "p-lost",
            Before::Placed,
            true,
            Some(JobEnd::Lost),
            v1::JobState::Lost,
            true,
        ),
        (
            "r-lost",
            Before::Running,
            true,
            Some(JobEnd::Lost),
            v1::JobState::Lost,
            true,
        ),
        (
            "r-lost-plain",
            Before::Running,
            false,
            Some(JobEnd::Lost),
            v1::JobState::Lost,
            false,
        ),
    ]
}

/// Asserts, over the fake store and the SQLite one, that `GetJob` and `ListJobs` (each over
/// both transports) show `cancel_requested` as `job.proto` defines it: true while a job asked
/// to cancel has not ended (placed, starting or running) and on a job that ended lost after
/// the ask; false on a queued job cancelled at once, on a job asked to cancel that then ended
/// any other way (cancelled by its host, exited 0 or not, at its wall limit, out of memory,
/// failed to start), and on any job never asked. Catches a cancelled job that still shows
/// the flag its record keeps, and a lost job or a job mid-cancel that drops it.
#[tokio::test]
async fn cancel_requested_is_shown_until_the_end_and_on_a_lost_job() {
    let dir = scratch("read_cancel_requested");
    for name in ["fake", "sqlite"] {
        let clock = clock();
        let jobs = match name {
            "fake" => over_fake(&clock),
            _ => over_sqlite(&dir, &clock),
        };
        let rig = Rig::over(jobs, clock).await;
        let cases = cancel_cases();
        for (text, before, asked, end, _, _) in &cases {
            let job = taken(&rig.jobs, text, *before);
            if *asked {
                rig.jobs
                    .request_cancel(&job)
                    .expect("the cancel is recorded");
            }
            if let Some(end) = end {
                rig.advance(Duration::from_secs(1));
                rig.jobs.end_job(&job, end.clone()).expect("the job ends");
            }
        }
        let request = ListJobsRequest {
            page_size: 1000,
            ..ListJobsRequest::default()
        };
        let listed = rig.list(request).await.expect("a list").jobs;
        let mut want = Vec::new();
        for (text, _, _, _, state, flag) in &cases {
            let shown = rig.get_job(text).await.expect("read");
            assert_eq!(
                (shown.state, shown.cancel_requested),
                (i32::from(*state), *flag),
                "{name} {text}"
            );
            want.push(shown);
        }
        want.sort_by(|a, b| a.id.cmp(&b.id));
        assert_eq!(listed, want, "{name}");
    }
}

/// Asserts, for a record in each state with the cancel flag set and with it clear, what the
/// job's `cancel_requested` shows: the flag in each state that has not ended and in lost,
/// false in every other ended state. A record a store wrote before this rule (a cancelled job
/// with the flag set, say) shows the same. Catches an ended state that shows the flag, and a
/// live or lost state that drops it.
#[test]
fn cancel_requested_is_the_flag_only_before_the_end_and_when_lost() {
    let clock = clock();
    let jobs = over_fake(&clock);
    let base = jobs
        .get_job(&queue(&jobs, "base-1", spec(&[])))
        .expect("read")
        .expect("recorded");
    let states = [
        (JobState::Queued, true),
        (JobState::Placed, true),
        (JobState::Starting, true),
        (JobState::Running, true),
        (JobState::Lost, true),
        (JobState::Succeeded, false),
        (JobState::Failed, false),
        (JobState::Cancelled, false),
        (JobState::FailedToStart(StartFailure::NoCapacity), false),
        (JobState::FailedToStart(StartFailure::StartTimeout), false),
        (
            JobState::FailedToStart(StartFailure::ExclusiveNotReady),
            false,
        ),
        (JobState::FailedToStart(StartFailure::AgentRefused), false),
        (
            JobState::FailedToStart(StartFailure::InputUnavailable),
            false,
        ),
    ];
    for (state, shows) in states {
        for flag in [false, true] {
            let mut record = base.clone();
            record.state = state;
            record.cancel_requested = flag;
            assert_eq!(
                view::job(&record).cancel_requested,
                flag & shows,
                "{state:?} {flag}"
            );
        }
    }
}

/// Asserts that `GetJob` shows the mounts and host ports of a record in explicit form: every
/// mount mode as its own value, an absent `sub_path` as empty and a present one as it is,
/// `no_exec` as kept, the propagation private, a host port's job port always present (the
/// host port when the record holds none) and its protocol TCP; and that the layers keep their
/// order and kinds. Catches a mode mapped to another, a `sub_path` or `no_exec` dropped, a
/// job port left absent and a layer list reordered.
#[tokio::test]
async fn get_job_shows_mounts_and_host_ports_in_explicit_form() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let mount = |target: &str, mode, sub_path: Option<&str>, no_exec| JobMount {
        source: MountSource::HostPath {
            path: "/data".to_owned(),
        },
        target: target.to_owned(),
        mode,
        sub_path: sub_path.map(str::to_owned),
        no_exec,
        propagation: Propagation::Private,
    };
    let shown = |target: &str, mode: v1::MountMode, sub_path: &str, no_exec| v1::Mount {
        source: Some(v1::mount::Source::HostPath("/data".to_owned())),
        target: target.to_owned(),
        mode: mode.into(),
        sub_path: sub_path.to_owned(),
        no_exec,
        propagation: v1::MountPropagation::Private.into(),
    };
    let port = |host_port, container_port| HostPort {
        host_port,
        container_port,
        protocol: PortProtocol::Tcp,
    };
    let shown_port = |host_port, container_port| v1::HostPort {
        host_port,
        container_port: Some(container_port),
        protocol: v1::PortProtocol::Tcp.into(),
    };
    let given = JobSpec {
        mounts: vec![
            mount("/ro", MountMode::ReadOnly, None, false),
            mount("/rw", MountMode::ReadWrite, Some("sub"), false),
            mount("/cow", MountMode::CopyOnWrite, None, true),
        ],
        host_ports: vec![port(8080, None), port(9090, Some(80))],
        layers: vec![
            Layer::HostPath {
                path: "/l/one".to_owned(),
            },
            Layer::HostPath {
                path: "/l/two".to_owned(),
            },
        ],
        ..spec(&[])
    };
    queue(&rig.jobs, "rootfs-1", given);
    let job = rig.get_job("rootfs-1").await.expect("read").spec.unwrap();
    assert_eq!(
        job.mounts,
        vec![
            shown("/ro", v1::MountMode::ReadOnly, "", false),
            shown("/rw", v1::MountMode::ReadWrite, "sub", false),
            shown("/cow", v1::MountMode::CopyOnWrite, "", true),
        ]
    );
    assert_eq!(
        job.host_ports,
        vec![shown_port(8080, 8080), shown_port(9090, 80)]
    );
    let host_path = |text: &str| v1::Layer {
        source: Some(v1::layer::Source::HostPath(text.to_owned())),
    };
    assert_eq!(job.layers, vec![host_path("/l/one"), host_path("/l/two")]);
}

/// Asserts that a record with no image (a root of layers alone) shows an empty image, and
/// one with an image shows it as name and digest. Catches an absent image that is an error
/// or a made-up reference.
#[tokio::test]
async fn a_job_with_no_image_shows_an_empty_image() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let bare = JobSpec {
        image: None,
        layers: vec![Layer::HostPath {
            path: "/l/root".to_owned(),
        }],
        ..spec(&[])
    };
    queue(&rig.jobs, "bare-1", bare);
    queue(&rig.jobs, "imaged-1", spec(&[]));
    let bare = rig.get_job("bare-1").await.expect("read").spec.unwrap();
    assert_eq!(bare.image, "");
    let imaged = rig.get_job("imaged-1").await.expect("read").spec.unwrap();
    assert_eq!(imaged.image, image());
}

/// Asserts that a job refused at its start shows the agent's code as `start_failure_detail`
/// beside its failure code: `input-unavailable` as `START_FAILURE_CODE_INPUT_UNAVAILABLE`,
/// another code (`input-not-allowed`) as `AGENT_REFUSED`; and that a job that failed to start
/// with no detail, and one that did not fail to start, show it empty. The result of a refused
/// job carries its state and times and no reason. Catches a detail dropped, one shown for a
/// job that has none, and the new code mapped to another.
#[tokio::test]
async fn a_refused_start_shows_its_code_and_detail() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let jobs = &rig.jobs;
    let cases = [
        (
            "unavailable-1",
            JobEnd::Refused {
                failure: StartFailure::InputUnavailable,
                detail: "input-unavailable".to_owned(),
            },
            v1::StartFailureCode::InputUnavailable,
            "input-unavailable",
        ),
        (
            "not-allowed-1",
            JobEnd::Refused {
                failure: StartFailure::AgentRefused,
                detail: "input-not-allowed".to_owned(),
            },
            v1::StartFailureCode::AgentRefused,
            "input-not-allowed",
        ),
        (
            "plain-1",
            JobEnd::FailedToStart(StartFailure::AgentRefused),
            v1::StartFailureCode::AgentRefused,
            "",
        ),
        (
            "unavailable-2",
            JobEnd::FailedToStart(StartFailure::InputUnavailable),
            v1::StartFailureCode::InputUnavailable,
            "",
        ),
    ];
    for (text, end, failure, detail) in cases {
        let job = taken(jobs, text, Before::Starting);
        rig.advance(Duration::from_secs(1));
        jobs.end_job(&job, end).expect("the job ends");
        let shown = rig.get_job(text).await.expect("read");
        assert_eq!(
            (
                shown.state,
                shown.start_failure,
                shown.start_failure_detail.as_str()
            ),
            (
                i32::from(v1::JobState::FailedToStart),
                i32::from(failure),
                detail
            ),
            "{text}"
        );
        let result = rig.get_result(text).await.expect("the result");
        let expected = v1::JobResult {
            state: v1::JobState::FailedToStart.into(),
            times: shown.times,
            attempt: 1,
            ..v1::JobResult::default()
        };
        assert_eq!(result, expected, "{text}");
    }
    let exited = taken(jobs, "exited-1", Before::Running);
    let end = JobEnd::Exited {
        exit_code: 0,
        output: quiet(),
    };
    jobs.end_job(&exited, end).expect("the job ends");
    let shown = rig.get_job("exited-1").await.expect("read");
    assert_eq!(shown.start_failure_detail, "");
}

/// Asserts that a job that ran and whose input failed shows state FAILED, no start failure
/// and no detail, and a result with reason `RESULT_REASON_INPUT_FAILED`, the raw exit code
/// (also when absent) and the agent's code as `input_failure`, over `GetResult` and
/// `view::result`; and that a job that exited by itself shows no `input_failure`. Catches an
/// input failure shown as a plain exit, the code dropped, and one shown on another end.
#[tokio::test]
async fn an_input_failure_shows_its_reason_and_code() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let jobs = &rig.jobs;
    let cases = [
        ("input-1", Some(3), Some("input-unreadable")),
        ("input-2", None, Some("host-port-lost")),
        ("exit-1", Some(3), None),
    ];
    for (text, exit_code, code) in cases {
        let job = taken(jobs, text, Before::Running);
        rig.advance(Duration::from_secs(1));
        let end = match code {
            Some(code) => JobEnd::InputFailed {
                exit_code,
                input_failure: code.to_owned(),
                output: quiet(),
            },
            None => JobEnd::Exited {
                exit_code: 3,
                output: quiet(),
            },
        };
        jobs.end_job(&job, end).expect("the job ends");
        let shown = rig.get_job(text).await.expect("read");
        assert_eq!(
            (
                shown.state,
                shown.start_failure,
                shown.start_failure_detail.as_str()
            ),
            (
                i32::from(v1::JobState::Failed),
                i32::from(v1::StartFailureCode::Unspecified),
                ""
            ),
            "{text}"
        );
        let reason = match code {
            Some(_) => v1::ResultReason::InputFailed,
            None => v1::ResultReason::Exit,
        };
        let result = rig.get_result(text).await.expect("the result");
        let expected = v1::JobResult {
            state: v1::JobState::Failed.into(),
            exit_code,
            reason: reason.into(),
            times: result.times,
            input_failure: code.map(str::to_owned),
            attempt: 1,
            ..v1::JobResult::default()
        };
        assert_eq!(result, expected, "{text}");
        let record = jobs.get_job(&id(text)).expect("read").expect("recorded");
        assert_eq!(view::result(&record), result, "{text}");
    }
}

/// Asserts that the `layered-rootfs` capability a job with layers records is shown in no
/// field of the spec: its constraints read back as the defaults. Catches a requirement the
/// server adds for itself that leaks into the constraints a client reads.
/// Asserts that a result whose reason is its host's memory shows
/// `RESULT_REASON_HOST_MEMORY`, its exit code kept, and that the same result with the job's own
/// memory as its reason shows `RESULT_REASON_MEMORY`. Catches the host's memory shown as the
/// job's own, as an exit, or as no reason.
#[tokio::test]
async fn a_result_ended_for_its_hosts_memory_shows_that_reason() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let jobs = &rig.jobs;
    let job = taken(jobs, "host-memory-1", Before::Running);
    let end = JobEnd::Exited {
        exit_code: 137,
        output: quiet(),
    };
    jobs.end_job(&job, end).expect("the job ends");
    let mut record = jobs.get_job(&job).expect("read").expect("recorded");
    let cases = [
        (
            js_jobs::ResultReason::HostMemory,
            v1::ResultReason::HostMemory,
        ),
        (js_jobs::ResultReason::Memory, v1::ResultReason::Memory),
    ];
    for (stored, shown) in cases {
        record.result.as_mut().expect("a result").reason = stored;
        let result = view::result(&record);
        assert_eq!(
            (result.reason, result.exit_code),
            (i32::from(shown), Some(137)),
            "{stored:?}"
        );
    }
}

#[tokio::test]
async fn the_layered_rootfs_capability_is_not_shown() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let layered = JobSpec {
        constraints: Constraints {
            capabilities: BTreeMap::from([("layered-rootfs".to_owned(), "true".to_owned())]),
            ..Constraints::default()
        },
        layers: vec![Layer::HostPath {
            path: "/l/root".to_owned(),
        }],
        ..spec(&[])
    };
    queue(&rig.jobs, "layered-1", layered);
    let shown = rig.get_job("layered-1").await.expect("read").spec.unwrap();
    assert_eq!(shown.constraints, Some(v1::Constraints::default()));
    assert!(!format!("{shown:?}").contains("layered-rootfs"));
}

/// Asserts that a record whose layer and mount come from providers is shown with each
/// source's provider and ref as recorded, the mount's other fields explicit, and the
/// `mount-provider.<name>` capability the submit recorded shown in no field. Catches a provider
/// source dropped or shown as another kind of source on the way out of the record, and a
/// requirement the server adds for itself that leaks into the constraints a client reads.
#[tokio::test]
async fn a_provider_source_is_shown_as_recorded_and_its_capability_is_not() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let provided = JobSpec {
        constraints: Constraints {
            capabilities: BTreeMap::from([
                ("layered-rootfs".to_owned(), "true".to_owned()),
                ("mount-provider.tierstore".to_owned(), "true".to_owned()),
            ]),
            ..Constraints::default()
        },
        layers: vec![Layer::Provider {
            provider: "tierstore".to_owned(),
            reference: "trees/0123".to_owned(),
        }],
        mounts: vec![JobMount {
            source: MountSource::Provider {
                provider: "tierstore".to_owned(),
                reference: "trees/4567".to_owned(),
            },
            target: "/in".to_owned(),
            mode: MountMode::ReadWrite,
            sub_path: Some("sub".to_owned()),
            no_exec: true,
            propagation: Propagation::Private,
        }],
        ..spec(&[])
    };
    queue(&rig.jobs, "provided-1", provided);
    let shown = rig.get_job("provided-1").await.expect("read").spec.unwrap();
    let source = |reference: &str| v1::ProviderSource {
        provider: "tierstore".to_owned(),
        r#ref: reference.to_owned(),
    };
    let layer = v1::Layer {
        source: Some(v1::layer::Source::Provider(source("trees/0123"))),
    };
    assert_eq!(shown.layers, vec![layer]);
    let mount = v1::Mount {
        source: Some(v1::mount::Source::Provider(source("trees/4567"))),
        target: "/in".to_owned(),
        mode: v1::MountMode::ReadWrite.into(),
        sub_path: "sub".to_owned(),
        no_exec: true,
        propagation: v1::MountPropagation::Private.into(),
    };
    assert_eq!(shown.mounts, vec![mount]);
    assert_eq!(shown.constraints, Some(v1::Constraints::default()));
    assert!(!format!("{shown:?}").contains("mount-provider"));
}
