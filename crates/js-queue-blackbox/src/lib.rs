//! What the black-box tests of the released js-lease-server judge by.
//!
//! The test is the Buck2 target `//crates/js-queue-blackbox:released_blackbox`, a
//! `blackbox_test` of buildrules (its `rules/blackbox`): the released server, read out of the
//! release's archive, and a Postgres (buildrules' pinned one, `rules/postgres`, with its
//! `pg_run`) are unpacked onto the build farm's base image as Debian packages ([`deb`]), and the
//! driver (tests/bin/driver.rs) runs under `pg_run`, which gives it a private Postgres server.
//! For each scenario the driver makes a database, puts the state schema into it as the
//! installer does, and starts the server as a process of its own with the farm's command line
//! (js-blackbox's `farm/js-server.args`, the store a URL of that database). It drives the
//! server only from outside: scripted stand-in hosts on the agents' wire (HTTPS with a host
//! certificate, `hello` and `heartbeat`), the job service's HTTP gateway (submit, list), and
//! `/metrics`. No other program of this repository runs: the stand-ins are wire fixtures of the
//! driver's, not the agent.
//!
//! This crate is the part that decides: the pass conditions of each scenario ([`order`],
//! [`backfill`], [`cost`]), the reader of `/metrics` ([`metrics`]), the configuration file the
//! farm's flags become where a scenario needs one ([`config`]), and the packages ([`deb`]). The
//! server binds each of its listeners on port 0 and the driver reads where they are from what it
//! writes (js-blackbox's `server_listens`), so no port is picked for it.
//!
//! # The scenarios
//!
//! | scenario | the server under | passes when |
//! |---|---|---|
//! | Q1, queue order by class | the farm's flags as a configuration file, with two more clients: one of class `release`, one of class `pr-check`; one stand-in host with room for one job at a time, held by a job of the farm's client | after [`Q1_CHECKS`] pr-check jobs and then one release job are submitted, and the host's job ends each time the next is placed, the order the job service shows them placed in breaks nothing [`order::order_breaks`] checks: the release job before every check submitted less than 30 min earlier, and the checks in the order they were submitted |
//! | Q2, backfill under load | the farm's flags; [`Q2_HOSTS`] stand-in hosts each holding a job of [`Q2_FILL_CPU`] of its [`Q2_HOST_CPU`], so none has room for the big job ([`Q2_BIG_CPU`]) | with the big job and then [`Q2_SMALLS`] small jobs ([`Q2_SMALL_CPU`] each) queued, every pass read ([`Q2_PASSES`] of them) shows the big job queued and small jobs placed on every host but the one it holds ([`backfill::held_host`]); then, once that host's job ends, the big job is placed there within [`backfill::BOUND_PASSES`] passes and no small job takes the host first ([`backfill::bound_kept`]) |
//! | Q3, the store's cost | the farm's flags over Postgres; [`Q3_HOSTS`] stand-in hosts, each full, sending a load reading in every heartbeat | over [`Q3_SHORT`] and then [`Q3_LONG`] queued jobs, [`Q3_ROUNDS`] rounds of heartbeats that change nothing and [`Q3_SUBMITS`] SubmitJob calls show no store thread and fewer thread ids taken than [`cost::IDS_PER_HEARTBEAT`] a heartbeat, no queue status written, and no more statements a heartbeat or a submit over the long queue than over the short one ([`cost::window_breaks`], [`cost::submit_breaks`]) |
//!
//! Nothing is judged by how long anything takes. A wait is bounded by a count of heartbeats or
//! reads, which only stops a test that would otherwise hang; the passes are the server's own
//! count (`js_placement_pass_duration_seconds_count`).

pub mod backfill;
pub mod config;
pub mod cost;
pub mod deb;
pub mod metrics;
pub mod order;

/// Q1: how many pr-check jobs are submitted before the release job.
pub const Q1_CHECKS: usize = 20;

/// Q1: the stand-in host's CPU, in millicores; each job asks for all of it.
pub const Q1_HOST_CPU: u64 = 2000;

/// Q2: how many stand-in hosts there are.
pub const Q2_HOSTS: usize = 3;

/// Q2: each stand-in host's CPU, in millicores.
pub const Q2_HOST_CPU: u64 = 8000;

/// Q2: the CPU of the job that keeps each host busy, in millicores.
pub const Q2_FILL_CPU: u64 = 6000;

/// Q2: the big job's CPU: it fits an empty host, and no busy one.
pub const Q2_BIG_CPU: u64 = 4000;

/// Q2: how many small jobs are queued behind the big one.
pub const Q2_SMALLS: usize = 120;

/// Q2: each small job's CPU, in millicores.
pub const Q2_SMALL_CPU: u64 = 100;

/// Q2: how many passes are read while every host is busy.
pub const Q2_PASSES: usize = 4;

/// Q3: how many stand-in hosts there are.
pub const Q3_HOSTS: usize = 16;

/// Q3: each stand-in host's CPU, in millicores, all of it held by one job.
pub const Q3_HOST_CPU: u64 = 4000;

/// Q3: the short queue.
pub const Q3_SHORT: u64 = 20;

/// Q3: the long queue.
pub const Q3_LONG: u64 = 2000;

/// Q3: how many rounds of heartbeats (one from every host) a window holds.
pub const Q3_ROUNDS: u64 = 5;

/// Q3: how many SubmitJob calls are measured at each length of the queue.
pub const Q3_SUBMITS: u64 = 5;
