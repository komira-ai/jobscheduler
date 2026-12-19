//! What the black-box contract tests of the released js-lease-server's placement judge by.
//!
//! The tests are the Buck2 targets `//crates/js-server-blackbox:placer` and
//! `//crates/js-server-blackbox:restart`, `blackbox_test`s of buildrules (its `rules/blackbox`):
//! the released server's tarball and a Postgres, each repacked as a Debian package ([`repack`]),
//! are unpacked onto the build farm's base image, and the target's driver (tests/bin/placer.rs or
//! tests/bin/restart.rs, sharing tests/bin/driver/) starts the server as a child process with the
//! control host's command line (js-blackbox's `SERVER_ARGS`, with the farm's pool files) over that
//! Postgres. The driver plays three
//! stand-in agents over the real agent wire, each a host of fixed cores and memory
//! ([`profile::HOSTS`]) that runs no job: told to start one, it holds it for as long as the job's
//! run lasts and then reports the CPU and memory that run measured, from the replay profile
//! ([`profile`]). It submits the jobs over the job service's gateway. No other program of this
//! repository runs: the server is the one component under test, and everything it talks to is
//! the driver.
//!
//! This crate is the part of it that decides: the profile and the bounds it gives, the ledger
//! that judges each placement as the stand-in agents see it ([`Ledger`]), the reader of the
//! server's metrics ([`scrape`]), what a failed run says of the host's memory under it
//! ([`stall`]), and the packer. Its tests (tests/judge.rs and tests/stall.rs) run everywhere.
//!
//! # The pass conditions
//!
//! `placer` teaches the server four classes through ended runs (a heavy-tail CPU class, a bimodal
//! memory class in chunks, a young class of a few runs, and small jobs), then submits three
//! bursts, each more than the hosts hold at once, and judges every placement of a burst's jobs
//! when its start reaches the stand-in agent:
//!
//! | burst | each placement passes when |
//! |---|---|
//! | 42 heavy-tail jobs and 10 small ones | the job is booked at most [`profile::compile_cpu_ceiling`] of CPU (its class's runs' means, not its peaks), and its host's jobs are expected to use at most its cores times the slack and one peak, second by second for [`ledger::AHEAD_SECS`]; the largest total of the server's own CPU sum of each host is within its cores times the slack |
//! | 30 bimodal jobs and 10 small ones | the job is booked at least the heavy runs' peak ([`profile::link_memory_floor`]) and at most that peak with its margin ([`profile::link_memory_ceiling`]); the peaks of its host's jobs fit the host's bookable memory |
//! | 15 young jobs of one class and 10 small ones | its host holds at most [`profile::young_per_host`] of the young jobs; the peaks of its host's jobs fit the host's bookable memory |
//!
//! and when every job of each burst ended successfully, with at least one reading of the
//! server's queue during the burst showing jobs waiting.
//!
//! `restart` ends six classes of 12 runs each and then 10,500 filler runs, more than the 10,000
//! newest a server before komira-ai/jobscheduler#1327 read at its start, and reads `js_curve_classes{state="curve"}` and the booking of a probe
//! of one class, stops the server with SIGTERM and starts it again over the same store while
//! jobs keep being submitted. It passes when the same reading at the restarted server's first
//! readiness equals the one before ([`kept_across`]), and every job submitted across the restart
//! ended successfully.

pub mod deb;
pub mod ledger;
pub mod profile;
pub mod scrape;
pub mod stall;

pub use deb::repack;
pub use ledger::{Booked, Ledger, Reading, kept_across};
