//! The job service as the server builds it from its state and serves it on one port.
//!
//! [`from_server`] is the one place a [`JobApi`] is built from the server: it takes the one
//! job store handle the server holds and the server's clock, and then gives each call group
//! the context it needs, one builder call per group. A group task whose calls the server
//! serves adds its `with_<group>` line here when the server handles that group's context
//! needs exist. Today the read group's is (it reads host silence from the registry), the
//! submit group's (the ceiling on a job's wall limit, admission over the registry's hosts, the job store's
//! `node/` rows and the pool's launching providers, and the agent side whose pass places a job with nothing
//! ahead of it in the call), the fleet group's (the server's hosts and their
//! cordons, the status of its pools, the usage sink's ended bookings, none with
//! `--usage-off`, and the job store's records of jobs' allocations), and the logs group's (the log store of the `[logs]` table, built before
//! the configuration is consumed). The cancel group needs nothing but the tables.
//! [`SERVED_CALLS`] names the calls a service so built serves; every other call answers
//! `UNIMPLEMENTED`, and a group task that adds a `with_<group>` line adds its calls there.
//!
//! [`port`] is what the job service's listener serves: one router in front of both
//! transports, which hands a request whose content type is `application/grpc` (with or
//! without a suffix such as `+proto`) to the gRPC service and every other request to the
//! HTTP/JSON gateway. Each of the two is behind the bearer layer of the server's clients, so
//! no request reaches a call without a client's token, whichever way it is routed.

use std::convert::Infallible;
use std::future::{Future, poll_fn};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use axum::Router;
use axum::body::Body;
use axum::http::{Request, Response};
use js_api_gateway::Rpc;
use js_proto::v1::job_service_server::JobServiceServer;
use tower::Service;

use super::auth::is_grpc;
use super::fleet::{self, History, Hosts, Pools, SinkHistory, StoreHistory};
use super::{Bearer, JobApi, gateway, grpc, logs, read, submit};
use crate::admit::JobAdmission;
use crate::api::Shared;
use crate::config::LiveClients;
use crate::status::Status;

/// The calls of the job service that [`from_server`] builds and serves, in the order of the
/// service definition; every other call answers `UNIMPLEMENTED` (over the gateway, 501
/// `unimplemented`). `docs/http-gateway.md` says which calls are served from this list
/// (`cargo xtask gen-gateway-page` writes that text), and a test of this file sends every call
/// to the service `from_server` builds and fails when one answers otherwise than this list
/// says.
pub const SERVED_CALLS: [Rpc; 14] = [
    Rpc::SubmitJob,
    Rpc::GetJob,
    Rpc::ListJobs,
    Rpc::CancelJob,
    Rpc::GetResult,
    Rpc::GetLogs,
    Rpc::ListHosts,
    Rpc::CordonHost,
    Rpc::UncordonHost,
    Rpc::ClearHostTaint,
    Rpc::RetireHost,
    Rpc::ListPools,
    Rpc::ListProviders,
    Rpc::GetUsage,
];

/// The job service over the server's state: its job store and its clock, with each served
/// group's context, a submitted job's wall limit held to `max_job_wall`, the address of a job's
/// completion callback judged by the cluster's address rule, and logs read as `logs` says.
/// `None` when the server holds no job store: the job service is off.
pub(crate) fn from_server(
    state: &Arc<Shared>,
    max_job_wall: Duration,
    logs: logs::Ctx,
) -> Option<JobApi> {
    let agents = state.agents();
    let jobs = agents.jobs.clone()?;
    let silence = read::silence::Silence::of(agents.registry.clone());
    let read = read::Ctx::default().with_silence(silence);
    let admission = JobAdmission::new(
        state.admit().clone(),
        agents.registry.clone(),
        Arc::clone(&jobs),
    );
    let submit = submit::Ctx::served(max_job_wall, Arc::new(admission));
    let submit = submit.poking(Arc::clone(agents));
    let submit = submit.judging_callbacks_by(agents.cluster.clone());
    let shared: Arc<Shared> = Arc::clone(state);
    let hosts: Arc<dyn Hosts> = shared;
    let pools: Arc<dyn Pools> = match state.pools() {
        Some(pools) => Arc::clone(pools) as Arc<dyn Pools>,
        // A state given no status of its pools has no elastic pool: the status of none.
        None => Arc::new(Status::new(None, None, Vec::new(), agents.clock.clone())),
    };
    // The sink's ended bookings are listed from the usage sink, unless it keeps them in the
    // very store the job history below reads, which would list every row twice.
    let history = state
        .usage()
        .filter(|_| !agents.usage_in_job_store)
        .map(|usage| Arc::new(SinkHistory(usage.sink())) as Arc<dyn History>);
    // The job store's records of jobs' allocations, in the state store under its tables.
    let job_history = agents
        .job_state
        .clone()
        .map(|store| Arc::new(StoreHistory(store)) as Arc<dyn History>);
    let fleet = fleet::Ctx::served(hosts, pools, history).with_job_history(job_history);
    let api = JobApi::new(jobs, agents.clock.clone()).with_meter(agents.meter().clone());
    Some(
        api.with_read(read)
            .with_submit(submit)
            .with_fleet(fleet)
            .with_logs(logs),
    )
}

/// The router of the job service's port: gRPC and the gateway over `api`, each behind the
/// bearer layer of `clients`, chosen by the request's content type.
pub(crate) fn port(api: JobApi, clients: LiveClients) -> Router {
    let api = Arc::new(classed(api, &clients));
    let both = Both {
        grpc: grpc(Arc::clone(&api), clients.clone()),
        gateway: gateway(api, clients),
    };
    Router::new().fallback_service(both)
}

/// `api`, its submits recording each job of a client in the class `clients` give that client
/// ([`JobApi::classing`]). A client's class is read at start, as its role is: changing it takes a
/// restart.
fn classed(api: JobApi, clients: &LiveClients) -> JobApi {
    api.classing(clients.now().classes())
}

/// The two transports of the job service, as one service.
#[derive(Clone)]
struct Both {
    grpc: Bearer<JobServiceServer<JobApi>>,
    gateway: Router,
}

/// The answer of [`Both`].
type Answer = Pin<Box<dyn Future<Output = Result<Response<Body>, Infallible>> + Send>>;

impl Service<Request<Body>> for Both {
    type Response = Response<Body>;
    type Error = Infallible;
    type Future = Answer;

    /// Always ready: each request waits, in its answer, for the readiness of the
    /// transport it goes to.
    fn poll_ready(&mut self, _: &mut Context<'_>) -> Poll<Result<(), Infallible>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, request: Request<Body>) -> Answer {
        match is_grpc(request.headers()) {
            true => {
                let grpc = self.grpc.clone();
                Box::pin(async move {
                    let answer = when_ready(grpc, request).await?;
                    Ok::<_, Infallible>(answer.map(Body::new))
                })
            }
            false => Box::pin(when_ready(self.gateway.clone(), request)),
        }
    }
}

/// Calls `service` with `request` once it is ready.
async fn when_ready<S, R>(mut service: S, request: R) -> Result<S::Response, S::Error>
where
    S: Service<R>,
{
    poll_fn(|cx| service.poll_ready(cx)).await?;
    service.call(request).await
}

#[cfg(test)]
#[path = "wiring_tests.rs"]
mod tests;
