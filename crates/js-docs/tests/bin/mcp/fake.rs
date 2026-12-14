//! The stand-in job service: `jobscheduler.v1.JobService` over gRPC on the loopback (127.0.0.1, a
//! port the system picks), served by tonic on a runtime of a thread of its own for the whole run.
//! It records every call it is asked (the method, the `authorization` metadata and the request's
//! bytes) and answers `GetJob` of [`JOB_ID`] and `CancelJob` of any job; every other call is refused
//! (`NOT_FOUND` for another job of `GetJob`, `UNIMPLEMENTED` for the rest), so a case that reaches
//! it by mistake fails on what the service was asked.

use std::net::SocketAddr;
use std::sync::{Arc, Mutex, PoisonError};

use js_proto::v1::job_service_server::{JobService, JobServiceServer};
use js_proto::v1::{self, Job, JobState};
use prost::Message as _;
use serde_json::{Value, json};
use tonic::transport::Server;
use tonic::transport::server::TcpIncoming;
use tonic::{Request, Response, Status};

/// The job `GetJob` answers for.
pub const JOB_ID: &str = "j-mcp-1";

/// A job the service does not have: `GetJob` of it is `NOT_FOUND`, which `js` exits 3 on.
pub const MISSING_JOB_ID: &str = "j-mcp-missing";

/// One call the service was asked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seen {
    /// The method, such as `GetJob`.
    pub method: &'static str,
    /// The `authorization` metadata, as sent.
    pub authorization: Option<String>,
    /// The request's bytes, as prost encodes the message the service decoded.
    pub message: Vec<u8>,
}

/// The job [`JOB_ID`], running on a host, as `GetJob` answers it.
pub fn job() -> Job {
    Job {
        id: JOB_ID.to_owned(),
        state: JobState::Running.into(),
        host_id: "h-mcp-1".to_owned(),
        host_silent_since_ms: Some(1700),
        ..Job::default()
    }
}

/// `GetJob`'s answer for [`JOB_ID`] in proto3 JSON, written by hand: JSON names, the enum value's
/// full name, a 64-bit integer as a string, fields left at their default left out.
pub fn get_job_answer() -> Value {
    json!({
        "job": {
            "id": JOB_ID,
            "state": "JOB_STATE_RUNNING",
            "hostId": "h-mcp-1",
            "hostSilentSinceMs": "1700"
        }
    })
}

/// `CancelJob`'s answer for [`JOB_ID`] in proto3 JSON, written by hand: the job with its cancel
/// requested.
pub fn cancel_job_answer() -> Value {
    json!({
        "job": {
            "id": JOB_ID,
            "state": "JOB_STATE_RUNNING",
            "hostId": "h-mcp-1",
            "hostSilentSinceMs": "1700",
            "cancelRequested": true
        }
    })
}

/// The service, running.
pub struct Fake {
    /// The port it listens on, on 127.0.0.1.
    pub port: u16,
    seen: Arc<Mutex<Vec<Seen>>>,
}

impl Fake {
    /// Starts the service on a thread of its own, and returns once it listens.
    pub fn start() -> Result<Fake, String> {
        let seen: Arc<Mutex<Vec<Seen>>> = Arc::default();
        let service = Recording {
            seen: Arc::clone(&seen),
        };
        let (listening, port) = std::sync::mpsc::channel::<Result<u16, String>>();
        std::thread::spawn(move || {
            let runtime = match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(runtime) => runtime,
                Err(e) => {
                    let _ = listening.send(Err(format!("no runtime for the job service: {e}")));
                    return;
                }
            };
            runtime.block_on(async move {
                let incoming = match TcpIncoming::bind(SocketAddr::from(([127, 0, 0, 1], 0))) {
                    Ok(incoming) => incoming,
                    Err(e) => {
                        let _ = listening.send(Err(format!("the job service cannot listen: {e}")));
                        return;
                    }
                };
                let port = incoming
                    .local_addr()
                    .map(|address| address.port())
                    .map_err(|e| format!("the job service's address: {e}"));
                let failed = port.is_err();
                let _ = listening.send(port);
                if failed {
                    return;
                }
                let _ = Server::builder()
                    .serve_with_incoming(JobServiceServer::new(service), incoming)
                    .await;
            });
        });
        let port = port
            .recv()
            .map_err(|e| format!("the job service's thread ended before it listened: {e}"))??;
        Ok(Fake { port, seen })
    }

    /// The address `js --server` takes: plain HTTP, which `js` allows on the loopback alone.
    pub fn url(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }

    /// The calls asked since the last `take`, in the order they came, and forgets them.
    pub fn take(&self) -> Vec<Seen> {
        std::mem::take(&mut *self.seen.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

/// The service's handler: records each call, then answers it.
struct Recording {
    seen: Arc<Mutex<Vec<Seen>>>,
}

impl Recording {
    /// Records `request` as a call of `method`, and gives back its message.
    fn record<M: prost::Message + Clone>(&self, method: &'static str, request: &Request<M>) -> M {
        let authorization = request
            .metadata()
            .get("authorization")
            .and_then(|value| value.to_str().ok())
            .map(str::to_owned);
        let message = request.get_ref().clone();
        self.seen
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(Seen {
                method,
                authorization,
                message: message.encode_to_vec(),
            });
        message
    }
}

/// The service: `GetJob` and `CancelJob` answered, and each call listed recorded and then refused as
/// `UNIMPLEMENTED`.
macro_rules! job_service {
    ($($name:ident, $method:literal: $request:ident -> $response:ident;)*) => {
        #[tonic::async_trait]
        impl JobService for Recording {
            async fn get_job(
                &self,
                request: Request<v1::GetJobRequest>,
            ) -> Result<Response<v1::GetJobResponse>, Status> {
                let asked = self.record("GetJob", &request);
                if asked.job_id == JOB_ID {
                    Ok(Response::new(v1::GetJobResponse { job: Some(job()) }))
                } else {
                    Err(Status::not_found(format!("no job {}", asked.job_id)))
                }
            }

            async fn cancel_job(
                &self,
                request: Request<v1::CancelJobRequest>,
            ) -> Result<Response<v1::CancelJobResponse>, Status> {
                let asked = self.record("CancelJob", &request);
                Ok(Response::new(v1::CancelJobResponse {
                    job: Some(Job {
                        id: asked.job_id,
                        cancel_requested: true,
                        ..job()
                    }),
                }))
            }

            $(
                async fn $name(
                    &self,
                    request: Request<v1::$request>,
                ) -> Result<Response<v1::$response>, Status> {
                    self.record($method, &request);
                    Err(Status::unimplemented(concat!($method, " is not served by this stand-in")))
                }
            )*
        }
    };
}

job_service! {
    submit_job, "SubmitJob": SubmitJobRequest -> SubmitJobResponse;
    list_jobs, "ListJobs": ListJobsRequest -> ListJobsResponse;
    get_result, "GetResult": GetResultRequest -> GetResultResponse;
    get_logs, "GetLogs": GetLogsRequest -> GetLogsResponse;
    list_hosts, "ListHosts": ListHostsRequest -> ListHostsResponse;
    cordon_host, "CordonHost": CordonHostRequest -> CordonHostResponse;
    uncordon_host, "UncordonHost": UncordonHostRequest -> UncordonHostResponse;
    clear_host_taint, "ClearHostTaint": ClearHostTaintRequest -> ClearHostTaintResponse;
    retire_host, "RetireHost": RetireHostRequest -> RetireHostResponse;
    list_pools, "ListPools": ListPoolsRequest -> ListPoolsResponse;
    list_providers, "ListProviders": ListProvidersRequest -> ListProvidersResponse;
    get_usage, "GetUsage": GetUsageRequest -> GetUsageResponse;
}
