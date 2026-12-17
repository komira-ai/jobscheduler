//! The scripting of the fake mount provider (`js_testkit::mount_provider::FakeProvider`),
//! asked over its real Unix socket by a tonic client: the code and message a scripted call
//! answers, what a failed call leaves in the fake, when a script runs out or is cleared, which
//! scripts and failures win over which, and the path a `Mount` answers.

#![cfg(feature = "mount-provider")]

use std::collections::BTreeMap;
use std::fmt::Debug;
use std::path::PathBuf;

use hyper_util::rt::TokioIo;
use js_proto::provider::v1::mount_provider_client::MountProviderClient;
use js_proto::provider::v1::{MountRequest, PrepareRequest, ReleaseRequest, Source, SweepRequest};
use js_testkit::dir::TestDir;
use js_testkit::mount_provider::{FakeProvider, Kind, Seen, mount_path};
use tokio::net::UnixStream;
use tonic::codegen::http::Uri;
use tonic::transport::{Channel, Endpoint};
use tonic::{Code, Status};

/// The agent of every source of these tests.
const AGENT: &str = "a1";

/// A fake provider and the directory of its socket, removed when dropped.
struct Rig {
    fake: FakeProvider,
    _dir: TestDir,
}

/// A fake provider in a new directory under the system's temporary directory, which keeps the
/// socket's path short.
fn rig() -> Rig {
    let dir = TestDir::under(std::env::temp_dir(), "mp");
    let fake = FakeProvider::start(dir.path()).unwrap();
    Rig { fake, _dir: dir }
}

/// Runs `future` to its end on a runtime of its own.
fn run<F: Future>(future: F) -> F::Output {
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .build()
        .unwrap()
        .block_on(future)
}

/// A client of the provider at `socket`, which connects when it first asks.
fn client(socket: PathBuf) -> MountProviderClient<Channel> {
    let connector = tower::service_fn(move |_: Uri| {
        let socket = socket.clone();
        async move { UnixStream::connect(socket).await.map(TokioIo::new) }
    });
    MountProviderClient::new(
        Endpoint::from_static("http://provider.invalid").connect_with_connector_lazy(connector),
    )
}

/// The source of run `run` and index `index` of [`AGENT`].
fn source(run: &str, index: u32) -> Option<Source> {
    Some(Source {
        agent: AGENT.to_owned(),
        run: run.to_owned(),
        index,
        ..Source::default()
    })
}

/// The key of that source in [`FakeProvider::prepared`].
fn held(run: &str, index: u32) -> (String, String, u32) {
    (AGENT.to_owned(), run.to_owned(), index)
}

async fn prepare(
    client: &mut MountProviderClient<Channel>,
    run: &str,
    index: u32,
    reference: &str,
) -> Result<(), Status> {
    client
        .prepare(PrepareRequest {
            source: source(run, index),
            r#ref: reference.to_owned(),
            ..PrepareRequest::default()
        })
        .await
        .map(|_| ())
}

async fn mount(
    client: &mut MountProviderClient<Channel>,
    run: &str,
    index: u32,
) -> Result<String, Status> {
    client
        .mount(MountRequest {
            source: source(run, index),
        })
        .await
        .map(|answer| answer.into_inner().path)
}

async fn release(
    client: &mut MountProviderClient<Channel>,
    run: &str,
    index: u32,
) -> Result<(), Status> {
    client
        .release(ReleaseRequest {
            source: source(run, index),
        })
        .await
        .map(|_| ())
}

/// The code and message of a call that failed.
fn failure<T: Debug>(result: Result<T, Status>) -> (Code, String) {
    let status = result.unwrap_err();
    (status.code(), status.message().to_owned())
}

#[test]
fn a_scripted_prepare_fails_the_scripted_times_and_prepares_nothing() {
    let rig = rig();
    rig.fake
        .answer(Kind::Prepare, "r1", Code::Aborted, "the tree is busy", 2);
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        for _ in 0..2 {
            assert_eq!(
                failure(prepare(&mut client, "run1", 0, "r1").await),
                (Code::Aborted, "the tree is busy".to_owned())
            );
            assert_eq!(rig.fake.prepared(), BTreeMap::new());
        }
        // Another ref is not scripted.
        prepare(&mut client, "run1", 1, "r2").await.unwrap();
        assert_eq!(
            rig.fake.prepared(),
            BTreeMap::from([(held("run1", 1), "r2".to_owned())])
        );
    });
    assert_eq!(rig.fake.requests().len(), 3);
    assert!(
        rig.fake
            .requests()
            .iter()
            .all(|seen| matches!(seen, Seen::Prepare(_)))
    );
}

#[test]
fn a_prepare_after_its_script_ran_out_prepares_the_source() {
    let rig = rig();
    rig.fake
        .answer(Kind::Prepare, "r1", Code::Aborted, "the tree is busy", 1);
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        assert_eq!(
            failure(prepare(&mut client, "run1", 0, "r1").await),
            (Code::Aborted, "the tree is busy".to_owned())
        );
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
    });
    assert_eq!(
        rig.fake.prepared(),
        BTreeMap::from([(held("run1", 0), "r1".to_owned())])
    );
}

#[test]
fn a_script_of_zero_times_clears_the_script() {
    let rig = rig();
    rig.fake
        .answer(Kind::Prepare, "r1", Code::Aborted, "the tree is busy", 3);
    rig.fake
        .answer(Kind::Prepare, "r1", Code::Aborted, "the tree is busy", 0);
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
    });
    assert_eq!(
        rig.fake.prepared(),
        BTreeMap::from([(held("run1", 0), "r1".to_owned())])
    );
}

#[test]
fn a_refused_ref_is_refused_before_its_prepare_script() {
    let rig = rig();
    rig.fake.refuse("r1");
    rig.fake
        .answer(Kind::Prepare, "r1", Code::Aborted, "the tree is busy", 1);
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        assert_eq!(
            failure(prepare(&mut client, "run1", 0, "r1").await),
            (
                Code::InvalidArgument,
                "the fake provider refuses the ref r1".to_owned()
            )
        );
    });
    assert_eq!(rig.fake.prepared(), BTreeMap::new());
}

#[test]
fn a_scripted_mount_fails_the_scripted_times_then_answers_the_path() {
    let rig = rig();
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
        rig.fake
            .answer(Kind::Mount, "r1", Code::DataLoss, "the tree is torn", 1);
        assert_eq!(
            failure(mount(&mut client, "run1", 0).await),
            (Code::DataLoss, "the tree is torn".to_owned())
        );
        assert_eq!(
            mount(&mut client, "run1", 0).await.unwrap(),
            mount_path(AGENT, "run1", 0)
        );
    });
}

#[test]
fn a_mount_of_a_source_the_fake_does_not_hold_is_not_scripted() {
    let rig = rig();
    rig.fake
        .answer(Kind::Mount, "r1", Code::DataLoss, "the tree is torn", 5);
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        assert_eq!(
            failure(mount(&mut client, "run1", 0).await),
            (
                Code::FailedPrecondition,
                "the source was not prepared".to_owned()
            )
        );
    });
}

#[test]
fn failing_mounts_come_before_a_mount_script() {
    let rig = rig();
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
        rig.fake.fail_mount(1);
        rig.fake
            .answer(Kind::Mount, "r1", Code::DataLoss, "the tree is torn", 1);
        assert_eq!(
            failure(mount(&mut client, "run1", 0).await),
            (
                Code::Unavailable,
                "the fake provider is not ready".to_owned()
            )
        );
        assert_eq!(
            failure(mount(&mut client, "run1", 0).await),
            (Code::DataLoss, "the tree is torn".to_owned())
        );
        assert_eq!(
            mount(&mut client, "run1", 0).await.unwrap(),
            mount_path(AGENT, "run1", 0)
        );
    });
}

#[test]
fn a_scripted_release_releases_nothing_until_it_runs_out() {
    let rig = rig();
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
        rig.fake
            .answer(Kind::Release, "r1", Code::Aborted, "try later", 1);
        assert_eq!(
            failure(release(&mut client, "run1", 0).await),
            (Code::Aborted, "try later".to_owned())
        );
        assert_eq!(
            rig.fake.prepared(),
            BTreeMap::from([(held("run1", 0), "r1".to_owned())])
        );
        release(&mut client, "run1", 0).await.unwrap();
        assert_eq!(rig.fake.prepared(), BTreeMap::new());
    });
}

#[test]
fn a_release_of_a_source_the_fake_does_not_hold_succeeds_whatever_is_scripted() {
    let rig = rig();
    rig.fake
        .answer(Kind::Release, "r1", Code::Aborted, "try later", 1);
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        release(&mut client, "run9", 0).await.unwrap();
        // The script was not used up by it.
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
        assert_eq!(
            failure(release(&mut client, "run1", 0).await),
            (Code::Aborted, "try later".to_owned())
        );
    });
}

#[test]
fn a_mount_answers_the_path_chosen_for_its_ref_and_the_usual_one_for_another() {
    let rig = rig();
    rig.fake.mount_at("r1", "/elsewhere/tree");
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
        prepare(&mut client, "run1", 1, "r2").await.unwrap();
        assert_eq!(
            mount(&mut client, "run1", 0).await.unwrap(),
            "/elsewhere/tree"
        );
        assert_eq!(
            mount(&mut client, "run1", 1).await.unwrap(),
            mount_path(AGENT, "run1", 1)
        );
    });
}

#[test]
fn a_sweep_is_never_scripted() {
    let rig = rig();
    rig.fake
        .answer(Kind::Sweep, "r1", Code::Aborted, "try later", 5);
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
        let answer = client
            .sweep(SweepRequest {
                agent: AGENT.to_owned(),
                ..SweepRequest::default()
            })
            .await
            .unwrap();
        assert_eq!(answer.into_inner().released, 1);
    });
    assert_eq!(rig.fake.prepared(), BTreeMap::new());
}

#[test]
fn a_mount_of_a_source_the_fake_does_not_hold_answers_the_code_set_for_it() {
    let rig = rig();
    rig.fake
        .answer_unprepared(Code::Unavailable, "the source is not prepared here");
    run(async {
        let mut client = client(rig.fake.socket().to_path_buf());
        assert_eq!(
            failure(mount(&mut client, "run1", 0).await),
            (
                Code::Unavailable,
                "the source is not prepared here".to_owned()
            )
        );
        // A source it holds is mounted as before.
        prepare(&mut client, "run1", 0, "r1").await.unwrap();
        assert_eq!(
            mount(&mut client, "run1", 0).await.unwrap(),
            mount_path(AGENT, "run1", 0)
        );
    });
}
