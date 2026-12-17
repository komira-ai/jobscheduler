//! The server's one third-party neighbour, its store: a Postgres (the theseus-rs build of
//! PostgreSQL 16, repacked under `opt/js-server-blackbox/postgres` by the target's packer), a
//! cluster of its own in the driver's scratch directory, listening on a free loopback port and on
//! no socket file, every connection from the loopback trusted. The server never makes its
//! schema: on a host the installer does, and here the driver stands in for it, applying the
//! migrations js-state embeds ([`install_schema`]).

use std::fs::File;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

use js_blackbox::Seen;
use js_server_blackbox::stall::tail;
use js_state::postgres::{PostgresConfig, schema};
use js_testkit::reaped::{Reaped, spawn};

use crate::host::{free_port, watch};

/// Where the Postgres package puts its programs, below the root.
const BIN: &str = "opt/js-server-blackbox/postgres/bin";

/// How long the cluster may take to take connections.
const UP_WITHIN: Duration = Duration::from_secs(120);

/// How many of the cluster's last log lines a failure message shows.
const LOG_LINES: usize = 40;

/// The cluster, running until it is dropped.
pub struct Postgres {
    _child: Reaped,
    /// The store file's line: the cluster's `postgres` database, as `postgres`.
    pub url: String,
    log: std::path::PathBuf,
}

impl Postgres {
    /// Makes the cluster under `dir` with the programs under `root`, starts it, and waits until it
    /// takes connections.
    pub fn start(root: &Path, dir: &Path) -> Postgres {
        let bin = root.join(BIN);
        let data = dir.join("postgres-data");
        let made = Command::new(bin.join("initdb"))
            .arg("-D")
            .arg(&data)
            .args([
                "-U",
                "postgres",
                "--auth=trust",
                "--no-locale",
                "--encoding=UTF8",
                "--no-sync",
            ])
            .output()
            .unwrap_or_else(|e| panic!("start {}: {e}", bin.join("initdb").display()));
        assert!(
            made.status.success(),
            "initdb: {}\n{}",
            made.status,
            String::from_utf8_lossy(&made.stderr)
        );
        let port = free_port();
        let port_text = port.to_string();
        let log = dir.join("postgres.log");
        let stderr = File::create(&log).unwrap_or_else(|e| panic!("create {}: {e}", log.display()));
        let child = spawn(
            Command::new(bin.join("postgres"))
                .arg("-D")
                .arg(&data)
                .args(["-p", port_text.as_str()])
                .args(["-c", "listen_addresses=127.0.0.1"])
                .args(["-c", "unix_socket_directories="])
                .args(["-c", "dynamic_shared_memory_type=mmap"])
                .args(["-c", "max_connections=200"])
                .args(["-c", "fsync=off"])
                // A failure's message shows the log's tail (`Postgres::log`): a session that
                // waited a second for a lock, and a statement that took a second, are in it.
                .args(["-c", "log_lock_waits=on"])
                .args(["-c", "log_min_duration_statement=1000"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(stderr),
            3,
        )
        .unwrap_or_else(|e| panic!("start {}: {e}", bin.join("postgres").display()));
        let ready = bin.join("pg_isready");
        watch(|w| {
            w.until(UP_WITHIN, &mut || {
                let asked = Command::new(&ready)
                    .args([
                        "-h",
                        "127.0.0.1",
                        "-p",
                        port_text.as_str(),
                        "-U",
                        "postgres",
                        "-d",
                        "postgres",
                    ])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
                match asked {
                    Ok(status) if status.success() => Seen::Yes,
                    other => Seen::No(format!("pg_isready: {other:?}")),
                }
            })
        })
        .within("the store taking connections", UP_WITHIN)
        .unwrap_or_else(|e| panic!("{e}\n{}", std::fs::read_to_string(&log).unwrap_or_default()));
        let url = format!("postgres://postgres@127.0.0.1:{port}/postgres?sslmode=disable");
        install_schema(&url);
        Postgres {
            _child: child,
            url,
            log,
        }
    }

    /// The last lines of the cluster's log, for a failure message.
    pub fn log(&self) -> String {
        let text = std::fs::read_to_string(&self.log).unwrap_or_default();
        format!("the store's last lines:\n{}", tail(&text, LOG_LINES))
    }
}

/// Makes the store's schema in the database `url` names, as the installer's `setup` does: every
/// migration js-state embeds, applied in order.
fn install_schema(url: &str) {
    let config = PostgresConfig::parse(url).unwrap_or_else(|e| panic!("the store's URL: {e}"));
    schema::apply(&config, &schema::embedded(), schema::latest())
        .unwrap_or_else(|e| panic!("the store's schema: {e}"));
}
