//! The job service built from the server's state, and the router of its port, with no
//! socket: a server state over an agent side in a directory of the test's own, and requests
//! sent to the router as a `tower::Service`.

use std::sync::Arc;

use axum::body::{Body, to_bytes};
use axum::http::{Request, StatusCode, header};
use js_api_gateway::Rpc;
use js_jobs::{JobId, NewJob};
use js_proto::v1::ListPoolsRequest;
use js_registry::{PoolConfig, Registry, SequentialSessions};
use js_testkit::dir::TestDir;
use js_types::{Clock, ManualClock, Timestamp};
use js_types::{ProviderId, ResourceClass, Resources, Shape};
use tonic::Code;
use tower::ServiceExt;

use super::super::tests::{call, connect, methods, send_all, value};
use super::super::{gateway, grpc};
use super::{SERVED_CALLS, classed, from_server, logs, port};
use crate::agent_api::job_rig::{spec, tables};
use crate::agents::Agents;
use crate::api::Shared;
use crate::clock::SharedClock;
use crate::config::{Token, parse_token};
use crate::job_api::fleet;
use crate::status::Status;

/// The time the server's clock reads, in milliseconds since the Unix epoch.
const NOW_MS: u64 = 1_700_000_000_000;

/// The client token of the server under test.
const TOKEN: [u8; 40] = [b'c'; 40];

fn token() -> Token {
    parse_token(&TOKEN).unwrap()
}

/// A server state in `dir` whose agent side holds `jobs` (when given).
fn state(dir: &TestDir, jobs: Option<Arc<crate::job_store::ServerJobs>>) -> Arc<Shared> {
    Arc::new(bare_state(dir, jobs))
}

/// The state of [`state`], not yet shared, for a test that gives it more.
fn bare_state(dir: &TestDir, jobs: Option<Arc<crate::job_store::ServerJobs>>) -> Shared {
    let clock = SharedClock::new(ManualClock::new(Timestamp::from_millis(NOW_MS)));
    let resources = Resources::new(4000, 8 << 30, 0, None).unwrap();
    let pool = PoolConfig::new(
        ProviderId::new("builders").unwrap(),
        ResourceClass::gpu_host(),
        Shape::new(
            resources,
            std::collections::BTreeMap::from([("arch".to_string(), "x86_64".to_string())]),
        ),
        2,
    );
    let registry = Registry::with_sessions(
        pool,
        clock.clone(),
        SequentialSessions::new(),
        Arc::new(js_sched_placer::place::SchedPlacer::default()),
    );
    let side = Agents::over(registry, &clock, dir.path());
    let side = match jobs {
        Some(jobs) => side.with_jobs(jobs),
        None => side,
    };
    Shared::new(token(), Arc::new(side))
}

/// The ceiling the service is built with: one hour, so that it differs from the default.
const WALL: std::time::Duration = std::time::Duration::from_secs(3600);

fn scratch(name: &str) -> TestDir {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/job_wiring");
    TestDir::under(root, name)
}

/// Asserts that the job service built from the server's state holds the very job store
/// handle the state holds (the same allocation, not a second store over the same data),
/// that a job recorded through the state's handle is read back through the service's, and
/// that the service reads the server's clock. It catches a service that opens or is given
/// a job store of its own, which the heartbeat path would not see.
#[test]
fn the_job_store_is_one_handle_shared_by_the_service() {
    let dir = scratch("one_handle");
    let (_, jobs) = tables();
    let state = state(&dir, Some(Arc::new(jobs)));
    let logs = logs::Ctx::default();
    let api = from_server(&state, WALL, logs).expect("the server holds a job store");
    let held = state.agents().jobs.as_ref().unwrap();
    assert!(Arc::ptr_eq(&api.jobs, held));

    let id = JobId::parse("job-through-the-state").unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: spec(),
        priority: 0,
        client: None,
    };
    assert!(held.insert_queued(new).unwrap().created);
    let seen = api
        .jobs
        .get_job(&id)
        .unwrap()
        .expect("the service sees the job");
    assert_eq!(seen.id, id);
    assert_eq!(api.clock.now(), Timestamp::from_millis(NOW_MS));
    assert!(
        api.read.silence.is_some(),
        "GetJob would show no host silence"
    );
    assert_ne!(
        api.submit,
        super::submit::Ctx::default(),
        "SubmitJob is not served"
    );
    assert_eq!(api.submit.ceiling(), Some(WALL));
}

/// Asserts that no job service is built from a server that holds no job store (its agent
/// side has none: the job service is off). It catches a service built over a store of its
/// own when the server has none.
#[test]
fn without_a_job_store_the_server_builds_no_job_service() {
    let dir = scratch("no_store");
    assert!(from_server(&state(&dir, None), WALL, logs::Ctx::default()).is_none());
}

/// Asserts that the fleet group of the job service built from the server's state is served
/// over the server's own handles: its hosts are the state itself, its pools the very status
/// the state holds, and it has no usage history when the state has no usage side. A state
/// given no status of its pools is served all the same, over the status of no pool:
/// `ListPools` answers an empty list, not `UNIMPLEMENTED`. It catches a service built
/// without its fleet group, or over a copy of the server's state or of its pools' status.
#[tokio::test]
async fn the_fleet_group_is_served_over_the_servers_own_handles() {
    let dir = scratch("fleet_handles");
    let (_, jobs) = tables();
    let clock = SharedClock::new(ManualClock::new(Timestamp::from_millis(NOW_MS)));
    let pools = Arc::new(Status::new(None, None, Vec::new(), clock));
    let given = bare_state(&dir, Some(Arc::new(jobs))).with_pools(Arc::clone(&pools));
    let served = Arc::new(given);
    let api =
        from_server(&served, WALL, logs::Ctx::default()).expect("the server holds a job store");
    let hosts: Arc<dyn fleet::Hosts> = served.clone();
    assert_eq!(api.fleet, fleet::Ctx::served(hosts, pools, None));

    let other = scratch("fleet_no_status");
    let (_, jobs) = tables();
    let bare = state(&other, Some(Arc::new(jobs)));
    assert!(bare.pools().is_none());
    let api = from_server(&bare, WALL, logs::Ctx::default()).expect("the server holds a job store");
    assert_ne!(api.fleet, fleet::Ctx::default());
    let listed = fleet::list_pools(&api, tonic::Request::new(ListPoolsRequest::default())).await;
    let listed = listed.expect("ListPools is served").into_inner();
    assert!(listed.pools.is_empty(), "{listed:?}");
}

/// The status, the `grpc-status` header (absent for a plain HTTP answer) and the body of
/// the port's answer to `GET /v1/jobs/job-1` sent with `content_type` (none when `None`)
/// and, when `authorized`, the server's token.
async fn answer(
    content_type: Option<&str>,
    authorized: bool,
) -> (StatusCode, Option<String>, String) {
    let dir = scratch("port");
    let (_, jobs) = tables();
    let state = state(&dir, Some(Arc::new(jobs)));
    let clients = crate::config::Clients::only(&token(), "--token-file");
    let clients = crate::config::LiveClients::new(clients);
    let router = port(
        from_server(&state, WALL, logs::Ctx::default()).unwrap(),
        clients,
    );
    let mut request = Request::get("/v1/jobs/job-1");
    if let Some(content_type) = content_type {
        request = request.header(header::CONTENT_TYPE, content_type);
    }
    if authorized {
        let bearer = format!("Bearer {}", String::from_utf8(TOKEN.to_vec()).unwrap());
        request = request.header(header::AUTHORIZATION, bearer);
    }
    let response = router
        .oneshot(request.body(Body::empty()).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let grpc = response
        .headers()
        .get("grpc-status")
        .map(|value| value.to_str().unwrap().to_owned());
    let body = to_bytes(response.into_body(), 1 << 16).await.unwrap();
    (status, grpc, String::from_utf8(body.to_vec()).unwrap())
}

/// Asserts that the port hands a request to the transport its content type names: with
/// `application/grpc` (alone or with a suffix) to the gRPC service, which answers
/// `UNIMPLEMENTED` (12: no method has the gateway's path) to a caller with the token and
/// `UNAUTHENTICATED` (16) to one without, as a gRPC status in an HTTP 200; with any other
/// content type, or none, to the gateway, which answers 404 `unknown-job` (no job is stored)
/// with the token and 401 with an empty body without it.
/// It catches a port that sends every request one way, or that reads the content type
/// another way than the bearer layer does.
#[tokio::test]
async fn the_port_routes_by_content_type() {
    for grpc in ["application/grpc", "application/grpc+proto"] {
        let (status, code, _) = answer(Some(grpc), true).await;
        assert_eq!(
            (status, code.as_deref()),
            (StatusCode::OK, Some("12")),
            "{grpc}"
        );
        let (status, code, _) = answer(Some(grpc), false).await;
        assert_eq!(
            (status, code.as_deref()),
            (StatusCode::OK, Some("16")),
            "{grpc}"
        );
    }
    for other in [Some("application/json"), Some("text/plain"), None] {
        let (status, code, body) = answer(other, true).await;
        assert_eq!(
            (status, code, body.as_str()),
            (StatusCode::NOT_FOUND, None, r#"{"error":"unknown-job"}"#),
            "{other:?}"
        );
        let (status, code, body) = answer(other, false).await;
        assert_eq!(
            (status, code, body.as_str()),
            (StatusCode::UNAUTHORIZED, None, ""),
            "{other:?}"
        );
    }
}

/// Asserts that the service the server builds serves exactly the calls of [`SERVED_CALLS`],
/// over both transports: each of them answers neither `UNIMPLEMENTED` nor 501, and every
/// other call of the service definition answers `UNIMPLEMENTED` over gRPC and 501
/// `unimplemented` over the gateway. It catches a list that names a call the server does not
/// serve yet, or leaves out one it serves.
#[tokio::test]
async fn the_served_calls_are_the_ones_the_server_serves() {
    let dir = scratch("served");
    let (_, jobs) = tables();
    let state = state(&dir, Some(Arc::new(jobs)));
    let api = Arc::new(from_server(&state, WALL, logs::Ctx::default()).unwrap());
    let clients = crate::config::Clients::only(&token(), "--token-file");
    let clients = crate::config::LiveClients::new(clients);
    let authorization = format!("Bearer {}", String::from_utf8(TOKEN.to_vec()).unwrap());
    let served = |name: &str| SERVED_CALLS.iter().any(|rpc| rpc.name() == name);

    let channel = connect(grpc(Arc::clone(&api), clients.clone())).await;
    let methods = methods();
    for method in &methods {
        let code = call(&channel, method, Some(&authorization))
            .await
            .map_or_else(|status| status.code(), |()| Code::Ok);
        assert_eq!(
            code == Code::Unimplemented,
            !served(method),
            "{method}: {code:?}"
        );
    }
    for rpc in SERVED_CALLS {
        assert!(
            methods.iter().any(|method| method == rpc.name()),
            "{}",
            rpc.name()
        );
    }

    let router = gateway(api, clients);
    let answers = send_all(&router, Some(value(&authorization))).await;
    assert_eq!(answers.len(), js_api_gateway::ROUTES.len());
    for (route, (status, _)) in js_api_gateway::ROUTES.iter().zip(answers) {
        assert_eq!(
            status == StatusCode::NOT_IMPLEMENTED,
            !served(route.rpc.name()),
            "{}: {status}",
            route.template
        );
    }
}

/// The calls of `routes` that `served` leaves out, in the order of the routes.
fn unserved(routes: &[js_api_gateway::Route], served: &[Rpc]) -> Vec<&'static str> {
    routes
        .iter()
        .map(|route| route.rpc.name())
        .filter(|name| !served.iter().any(|rpc| rpc.name() == *name))
        .collect()
}

/// Asserts that [`SERVED_CALLS`] holds the call of every route of the gateway, which is what
/// `docs/http-gateway.md` says by hand ("The server serves every call of the service"), so a
/// call dropped from the list fails here until the page is changed with it. On fixtures: a
/// copy of the list without `GetUsage` is refused naming `GetUsage` and only it, and an empty
/// list naming every call.
#[test]
fn every_call_of_the_service_is_served() {
    let routes = js_api_gateway::ROUTES;
    assert_eq!(unserved(routes, &SERVED_CALLS), Vec::<&str>::new());
    let without: Vec<Rpc> = SERVED_CALLS
        .into_iter()
        .filter(|rpc| *rpc != Rpc::GetUsage)
        .collect();
    assert_eq!(unserved(routes, &without), ["GetUsage"]);
    let every: Vec<&str> = routes.iter().map(|route| route.rpc.name()).collect();
    assert_eq!(unserved(routes, &[]), every);
}

/// The 400 body the gateway answers for a refused `field`.
fn invalid(field: &str) -> serde_json::Value {
    serde_json::json!({
        "error": "invalid-argument",
        "field": field,
        "reason": "the service refused an argument of the request",
    })
}

/// The 422 body of a job no host and no catalog could ever serve: what a job that passed every
/// check meets in a state with no host, so its check is shown passed.
fn no_capable_host() -> (StatusCode, serde_json::Value) {
    let body = serde_json::json!({ "error": "no-capable-host" });
    (StatusCode::UNPROCESSABLE_ENTITY, body)
}

/// Asserts that the job service the server builds takes a job's callback over the gateway and
/// judges it by the server's own address rule: a URL naming an address the agent side learned
/// as the cluster's own is refused `spec.callback.url: refused-address`, and one naming another
/// private address, which the rule admits, passes every check and reaches admission (which,
/// with no host in this state, answers `no-capable-host`). It catches a service that refuses
/// every callback, and one that judges them by a rule of its own, blind to the addresses the
/// server learns.
#[tokio::test]
async fn the_service_judges_a_callback_by_the_clusters_address_rule() {
    use super::super::writes_rig::{to_json, wire};
    use js_proto::v1::{Callback, JobSpec, SubmitJobRequest};
    let dir = scratch("callbacks");
    let (_, jobs) = tables();
    let state = state(&dir, Some(Arc::new(jobs)));
    state
        .agents()
        .cluster
        .add_cluster_address([10, 9, 9, 9].into());
    let refused = (
        StatusCode::BAD_REQUEST,
        invalid("spec.callback.url: refused-address"),
    );
    let cases = [
        ("https://10.9.9.9/done", refused),
        ("https://10.0.0.5/done", no_capable_host()),
    ];
    for (index, (url, answer)) in cases.into_iter().enumerate() {
        let spec = JobSpec {
            callback: Some(Callback {
                url: url.to_owned(),
                signing_key: vec![1; 32],
                deadline_seconds: None,
            }),
            ..wire(&format!("wired-callback-{index}"))
        };
        let request = SubmitJobRequest { spec: Some(spec) };
        let said = posted(&state, &to_json("SubmitJobRequest", &request).to_string()).await;
        assert_eq!(said, answer, "{url}");
    }
}

/// Asserts that the job service the server builds takes a job's retry policy over the gateway
/// and reads it: one whose longest wait is below its first wait is refused at that field
/// (`spec.retry.maxBackoffSeconds`), and one whose waits fit passes every check and reaches
/// admission (`no-capable-host` in this state with no host). It catches a service that refuses
/// every policy, and one that takes a policy without reading it.
#[tokio::test]
async fn the_service_takes_and_reads_a_retry_policy() {
    use super::super::writes_rig::{to_json, wire};
    use js_proto::v1::{JobSpec, RetryPolicy, SubmitJobRequest};
    let dir = scratch("retry");
    let (_, jobs) = tables();
    let state = state(&dir, Some(Arc::new(jobs)));
    let refused = (
        StatusCode::BAD_REQUEST,
        invalid("spec.retry.maxBackoffSeconds"),
    );
    for (index, (max, answer)) in [(1, refused), (5, no_capable_host())]
        .into_iter()
        .enumerate()
    {
        let spec = JobSpec {
            retry: Some(RetryPolicy {
                max_attempts: 3,
                initial_backoff_seconds: Some(5),
                max_backoff_seconds: Some(max),
            }),
            ..wire(&format!("wired-retry-{index}"))
        };
        let request = SubmitJobRequest { spec: Some(spec) };
        let said = posted(&state, &to_json("SubmitJobRequest", &request).to_string()).await;
        assert_eq!(said, answer, "{max}");
    }
}

/// `body` posted to `/v1/jobs` of the job service the server builds over `state`, with the
/// client token: the answer's status and its JSON body.
async fn posted(state: &Arc<Shared>, body: &str) -> (StatusCode, serde_json::Value) {
    let clients = crate::config::Clients::only(&token(), "--token-file");
    let clients = crate::config::LiveClients::new(clients);
    let api = from_server(state, WALL, logs::Ctx::default()).unwrap();
    let bearer = format!("Bearer {}", String::from_utf8(TOKEN.to_vec()).unwrap());
    let request = Request::post("/v1/jobs")
        .header(header::AUTHORIZATION, bearer)
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(body.to_owned()))
        .unwrap();
    let response = port(api, clients).oneshot(request).await.unwrap();
    let status = response.status();
    let body = to_bytes(response.into_body(), 1 << 16).await.unwrap();
    (status, serde_json::from_slice(&body).unwrap())
}

/// Asserts that the service the port serves records each client's jobs in the class the
/// configuration gives that client: its submit context is the server's with the clients'
/// classes, and differs from the one without them. Catches a port that serves the service
/// without the classes, so that every job would be recorded in the default class.
#[test]
fn the_port_serves_the_service_with_the_clients_classes() {
    let dir = scratch("classes");
    let (_, jobs) = tables();
    let state = state(&dir, Some(Arc::new(jobs)));
    let api = from_server(&state, WALL, logs::Ctx::default()).expect("a job store");
    let release = js_jobs::ClientName::parse("release").expect("a client name");
    let classes = std::collections::BTreeMap::from([(release.clone(), js_jobs::JobClass::Release)]);
    let mut clients = crate::config::Clients::only(&token(), "--token-file");
    clients.classify(release, js_jobs::JobClass::Release);
    let clients = crate::config::LiveClients::new(clients);
    let plain = api.submit.clone();
    let wants = plain.clone().classing(classes);
    let got = classed(api, &clients).submit;
    assert_eq!(got, wants);
    assert_ne!(got, plain, "the classes were not given");
}
