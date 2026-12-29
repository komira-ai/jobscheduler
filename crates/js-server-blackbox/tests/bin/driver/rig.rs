//! What every scenario works on: the store, the server over it, the job service's client, and
//! the stand-in agents of the hosts the scenario plays, each in a session.

use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;

use js_blackbox::Seen;
use js_client::{Client, HostIdentity};
use js_server_blackbox::profile::JobName;
use js_server_blackbox::recorded::Job;

use crate::host::{put, watch};
use crate::jobs::Gateway;
use crate::pki::{SERVER_NAME, ca, host_identity, server_identity};
use crate::postgres::Postgres;
use crate::server::{Files, Server};
use crate::stand_in::{self, Board, Shape, Workload};

/// How long the server may take to be ready after a start.
pub const READY_WITHIN: Duration = Duration::from_secs(120);

/// How long the stand-ins may take to be welcomed after the server's first readiness.
const WELCOMED_WITHIN: Duration = Duration::from_secs(60);

/// How many threads submit a list of jobs at once.
const SUBMITTERS: usize = 8;

/// How long one request of a client may take.
const REQUEST_LIMIT: Duration = Duration::from_secs(30);

/// The run's pieces. The stand-ins stop first when it is dropped, then the server, then the
/// store.
pub struct Rig {
    stand_ins: Vec<JoinHandle<()>>,
    /// What the stand-ins saw.
    pub board: Arc<Board>,
    /// The job service's client.
    pub gateway: Gateway,
    /// The server under test.
    pub server: Server,
    /// The server's store.
    pub postgres: Postgres,
}

impl Rig {
    /// Starts the store and the server with the programs under `root`, its files under `dir`, and
    /// a stand-in for each of `hosts`, playing `workload`, each welcomed.
    pub fn start(
        root: &std::path::Path,
        dir: &std::path::Path,
        hosts: Vec<Shape>,
        workload: Workload,
    ) -> Rig {
        let postgres = Postgres::start(root, dir);
        let ca = ca();
        let (pem, key) = server_identity();
        let files = Files::write(root, dir, &ca.pem(), (&pem, &key), &postgres.url);
        let mut server = Server::start(files);
        server
            .wait_ready(READY_WITHIN)
            .unwrap_or_else(|e| panic!("{e}\n{}", server.log()));
        let files: &Files = server.files();
        let client = Client::connect(
            &format!("https://127.0.0.1:{}", files.job_port),
            &files.client_token,
            Some(files.pem.as_path()),
            REQUEST_LIMIT,
        )
        .expect("the job service's client");
        let board = Arc::new(Board::new(files.metrics_addr(), workload));
        let mut stand_ins = Vec::new();
        let playing = hosts.len();
        for shape in hosts {
            let host = shape.name.as_str();
            let (cert, key) = host_identity(&ca, host);
            let cert_path = dir.join(format!("{host}/host.crt"));
            let key_path = dir.join(format!("{host}/host.key"));
            put(&cert_path, cert, 0o644);
            put(&key_path, key, 0o600);
            let agent = Client::connect_with_identity(
                &format!("https://{SERVER_NAME}:{}", files.agent_port),
                &HostIdentity::new(cert_path, key_path),
                Some(files.pem.as_path()),
                REQUEST_LIMIT,
            )
            .expect("a stand-in's client");
            let board = Arc::clone(&board);
            stand_ins.push(std::thread::spawn(move || {
                stand_in::run(&shape, &agent, &board)
            }));
        }
        let rig = Rig {
            stand_ins,
            board,
            gateway: Gateway::new(client),
            server,
            postgres,
        };
        watch(|w| {
            w.until(WELCOMED_WITHIN, &mut || {
                let welcomed = rig.board.state().welcomed.len();
                match welcomed == playing {
                    true => Seen::Yes,
                    false => Seen::No(format!("{welcomed} of the stand-in hosts welcomed")),
                }
            })
        })
        .within("every stand-in host in a session", WELCOMED_WITHIN)
        .unwrap_or_else(|e| panic!("{e}\n{}", rig.server.log()));
        rig
    }

    /// Submits every job of `names`, each sized by the server, or booked `needs`.
    /// The submits run on [`SUBMITTERS`] threads, each over its share of `names`.
    pub fn submit(&self, names: &[JobName], needs: Option<(u64, u64)>) -> Result<(), String> {
        let share = names.len().div_ceil(SUBMITTERS).max(1);
        std::thread::scope(|scope| {
            let threads: Vec<_> = names
                .chunks(share)
                .map(|chunk| {
                    let gateway = &self.gateway;
                    scope.spawn(move || {
                        chunk
                            .iter()
                            .try_for_each(|name| gateway.submit(name, needs))
                    })
                })
                .collect();
            threads.into_iter().try_for_each(|thread| {
                thread
                    .join()
                    .unwrap_or_else(|_| Err("a submitter panicked".to_owned()))
            })
        })
    }

    /// Submits every recorded job of `jobs` as its run was submitted, on [`SUBMITTERS`] threads,
    /// each over its share of `jobs`.
    pub fn submit_recorded(&self, jobs: &[Job]) -> Result<(), String> {
        let share = jobs.len().div_ceil(SUBMITTERS).max(1);
        std::thread::scope(|scope| {
            let threads: Vec<_> = jobs
                .chunks(share)
                .map(|chunk| {
                    let gateway = &self.gateway;
                    scope.spawn(move || {
                        chunk
                            .iter()
                            .try_for_each(|job| gateway.submit_recorded(job))
                    })
                })
                .collect();
            threads.into_iter().try_for_each(|thread| {
                thread
                    .join()
                    .unwrap_or_else(|_| Err("a submitter panicked".to_owned()))
            })
        })
    }

    /// Waits up to `limit` for every job of `names` to end (its stand-in's report acknowledged),
    /// failing at once on a breach the stand-ins saw.
    pub fn wait_ended(&self, names: &[JobName], limit: Duration, what: &str) -> Result<(), String> {
        let ids: Vec<String> = names.iter().map(JobName::id).collect();
        self.wait_ids_ended(&ids, limit, what)
    }

    /// Waits up to `limit` for every job of `ids` to end, failing at once on a breach.
    pub fn wait_ids_ended(
        &self,
        ids: &[String],
        limit: Duration,
        what: &str,
    ) -> Result<(), String> {
        watch(|w| {
            w.hold_until(limit, &mut || {
                self.board.breach()?;
                let state = self.board.state();
                Ok(ids.iter().all(|id| state.ended.contains(id)))
            })
        })
        .kept(what)
        .map(|_| ())
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        self.board.stop();
        for stand_in in self.stand_ins.drain(..) {
            let _ = stand_in.join();
        }
    }
}
