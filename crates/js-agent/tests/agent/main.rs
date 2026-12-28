//! Behaviour of the host agent: what it detects, what it says to the server, how it
//! answers each refusal, and the whole path against a lease server started in the test
//! process. Time, randomness, signals, programs and files are all injected, so no test
//! waits for a clock or sends a signal to its own process. The two exceptions are real
//! children: the binary test, and the tests of the probe runner's bounds, which start a
//! process that never exits, let the runner give up on it and assert on the outcome (the
//! error, and that the process is gone), never on how long it took. Every wait of a test
//! on another thread or process has a hang guard that fails the test with a message, and
//! every loop a test sleeper ends has a bound (`bounds`): a sleeper is woken at most so
//! many times, a scripted transport and a captured log hold at most so much, and the binary
//! has a limit on its address space and its running time.

mod backoff;
mod beat_note;
mod bell;
mod binary;
mod bounds;
mod bundle;
#[cfg(target_os = "linux")]
mod clear_taint;
mod cli_runtime;
mod container;
mod cordon;
#[cfg(target_os = "linux")]
mod cpu_ceiling;
#[cfg(target_os = "linux")]
mod cpu_series;
#[cfg(target_os = "linux")]
mod crun_default;
#[cfg(target_os = "linux")]
mod crun_gpu;
#[cfg(target_os = "linux")]
mod crun_host;
#[cfg(target_os = "linux")]
mod crun_roots;
mod disk;
mod drive;
mod e2e;
mod exclusive;
mod facts;
mod flags;
mod flags_file;
mod health_flag;
mod hello_fixtures;
#[cfg(target_os = "linux")]
mod helper_modes;
mod hold_cordon;
mod host_certs;
mod host_id_facts;
mod host_login;
mod identity;
#[cfg(target_os = "linux")]
mod image_budget;
mod integrity;
mod jobs;
mod lifecycle;
mod mac_allow;
mod mac_supervisor;
#[cfg(target_os = "linux")]
mod memory_series;
mod metal_gpus;
#[cfg(target_os = "macos")]
mod native;
mod provider_client;
mod provider_wire;
mod quota;
mod readiness;
mod retired;
mod run_again;
mod running;
mod runtime_conformance;
#[path = "../runtime_suite/mod.rs"]
mod runtime_suite;
#[cfg(target_os = "linux")]
mod scratch_volume;
mod server;
mod session;
mod session_seq;
mod skew;
#[cfg(target_os = "linux")]
mod supervisor_memory_min;
mod support;
mod swap;
#[cfg(target_os = "linux")]
mod update_hook;
mod usage;
mod vm;
mod xcode_survey;
mod xcodes;
