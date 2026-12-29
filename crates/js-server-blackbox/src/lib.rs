//! What the black-box contract tests of the released js-lease-server's placement judge by.
//!
//! The tests are the Buck2 targets `//crates/js-server-blackbox:placer`,
//! `//crates/js-server-blackbox:recorded` and `//crates/js-server-blackbox:restart`,
//! `blackbox_test`s of buildrules (its `rules/blackbox`): the released server's tarball and a
//! Postgres, each repacked as a Debian package ([`repack`]), are unpacked onto the build farm's
//! base image, and the target's driver (tests/bin/placer.rs, tests/bin/recorded.rs or
//! tests/bin/restart.rs, sharing tests/bin/driver/) starts the server as a child process with the
//! control host's command line (js-blackbox's `SERVER_ARGS`, with the farm's pool files) over that
//! Postgres. The driver plays stand-in agents over the real agent wire, each a host of the cores
//! and memory its test gives it that runs no job: told to start one, it holds it for as long as
//! the job's run lasts and then reports the CPU and memory that run measured ([`measured`]).
//! `placer` and `restart` play three hosts of fixed cores and memory ([`profile::HOSTS`]) and
//! jobs of the replay profile ([`profile`]); `recorded` plays the hosts and runs of a part of the
//! farm's recorded runs ([`recorded`]), each run reporting while it runs the memory its recorded
//! series says it holds at its age. The driver submits the jobs over the job service's gateway.
//! No other program of this repository runs: the server is the one component under test, and
//! everything it talks to is the driver.
//!
//! This crate is the part of it that decides: the profile and the bounds it gives, the ledger
//! that judges each placement as the stand-in agents see it ([`Ledger`]), the plan of the
//! recorded part and the judge of what its hosts held ([`held`]), the reader of the server's
//! metrics ([`scrape`]), what a failed run says of the host's memory under it ([`stall`]), and
//! the packer. Its tests (tests/judge.rs, tests/recorded.rs and tests/stall.rs) run everywhere.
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
//! | 18 young jobs of one class and 10 small ones | its host holds at most [`profile::young_per_host`] of the young jobs; the peaks of its host's jobs fit the host's bookable memory |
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
//!
//! `recorded` teaches the server the classes of the farm's evening burst through their recorded
//! runs ([`recorded::EVENING_BURST`]), then submits every run that arrived in the burst at its
//! recorded time after the opening, and plays each on whichever host the server starts it on,
//! holding the memory its recorded series says it holds at its age. At the close it passes when
//! no host held more than its memory and swap together at any second, none held more than its
//! memory for more than [`held::LIMITS`]'s seconds in all, and the server had started nine in ten
//! of the runs the farm had started by then ([`held::judge`]).

pub mod deb;
pub mod held;
pub mod ledger;
pub mod measured;
pub mod profile;
pub mod recorded;
pub mod scrape;
pub mod stall;

pub use deb::repack;
pub use ledger::{Booked, Ledger, Reading, kept_across};
