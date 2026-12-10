//! The agent's working directory apart from the inputs share, and the step the agent is
//! given to run between the checks of a request and the resolving of its working directory
//! (the Linux guest makes the run's mounts there).

mod common;

use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread::JoinHandle;

use common::{Served, Shares, TOKEN, act};
use js_guest::client::{Client, ClientError};
use js_guest::server::{Agent, Config};
use js_guest::wire::{End, Refusal, RunRequest};

/// The refusal text of a working directory that is not inside the command's base directory.
fn outside(cwd: &str) -> String {
    format!("cwd {cwd:?} is not a directory inside the command's base directory")
}

/// The refusal a bad request gets, as the client reports it.
fn bad_request(err: ClientError) -> String {
    match err {
        ClientError::Refused {
            reason: Refusal::BadRequest,
            detail,
        } => detail,
        other => panic!("not refused as a bad request: {other}"),
    }
}

/// A `pwd` in `cwd`.
fn pwd_in(cwd: &str) -> RunRequest {
    RunRequest {
        cwd: cwd.to_owned(),
        ..act("pwd", &[])
    }
}

/// Proves that with a working directory apart from the inputs share, an empty `cwd` is that
/// directory and a relative one lies below it, and the inputs share is not looked at (it
/// has no such directory). Catches a command that runs in the inputs share when a working
/// directory was given.
#[test]
fn an_empty_cwd_is_the_workdir_and_a_relative_cwd_lies_below_it() {
    for cwd in ["", "sub"] {
        let shares = Shares::new("workdir");
        let work = shares.inputs.with_file_name("work");
        std::fs::create_dir_all(work.join("sub")).expect("work");
        let config = Config {
            workdir: Some(work.clone()),
            ..shares.config()
        };
        let served = Served::start(config);
        let mut client = served.connect();
        client.run(&pwd_in(cwd)).expect("started");
        assert_eq!(client.wait().expect("exited").end, End::Exited(0));
        let want = work.join(cwd).canonicalize().expect("canonical");
        let said = String::from_utf8(shares.out("stdout")).expect("utf-8");
        assert_eq!(said, format!("{}\n", want.display()), "cwd {cwd:?}");
    }
}

/// Proves a working directory that is absent, and a `cwd` that reaches out of the working
/// directory through a link (into the inputs share, which is not its base), are refused as
/// bad requests and do not use the boot's run. Catches a base that is the inputs share
/// after all, and a link that leaves the directory.
#[test]
fn a_cwd_outside_the_workdir_is_refused_without_using_the_run() {
    let shares = Shares::new("workdir-out");
    let work = shares.inputs.with_file_name("work");
    std::fs::create_dir_all(&work).expect("work");
    std::os::unix::fs::symlink(&shares.inputs, work.join("out")).expect("link");
    let config = Config {
        workdir: Some(work),
        ..shares.config()
    };
    let served = Served::start(config);
    let mut client = served.connect();
    let err = client.run(&pwd_in("out")).expect_err("refused");
    assert_eq!(bad_request(err), outside("out"));
    drop(client);
    assert!(!served.join().has_run());

    let missing = Config {
        workdir: Some(shares.inputs.with_file_name("absent")),
        ..shares.config()
    };
    let served = Served::start(missing);
    let mut client = served.connect();
    let err = client.run(&pwd_in("")).expect_err("refused");
    assert_eq!(bad_request(err), outside(""));
    drop(client);
    assert!(!served.join().has_run());
}

/// An agent serving one connection with `prepare`, and the host's client on it.
fn serve_preparing(
    config: Config,
    prepare: impl FnMut() -> Result<(), String> + Send + 'static,
) -> (Client<UnixStream>, JoinHandle<Agent>) {
    let (host, guest) = UnixStream::pair().expect("socket pair");
    let served = std::thread::spawn(move || {
        let mut agent = Agent::new(config);
        let mut prepare = prepare;
        agent
            .serve_connection_preparing(guest, &mut prepare)
            .expect("served");
        agent
    });
    (Client::connect(host, TOKEN).expect("handshake"), served)
}

/// Proves the step runs for a request that passed its own checks, after them and before the
/// working directory is resolved: a request with no program is refused without the step, and
/// the next one finds the working directory the step made, where there was none. Catches a
/// step that runs for a request that is refused anyway (mounts made for nothing) and one
/// that runs after the directory was looked for.
#[test]
fn the_prepare_step_runs_between_the_request_checks_and_the_cwd() {
    let shares = Shares::new("prepare");
    let work = shares.inputs.with_file_name("work");
    let config = Config {
        workdir: Some(work.clone()),
        ..shares.config()
    };
    let calls = Arc::new(AtomicUsize::new(0));
    let (counted, made) = (Arc::clone(&calls), work.clone());
    let (mut client, served) = serve_preparing(config, move || {
        counted.fetch_add(1, Ordering::SeqCst);
        std::fs::create_dir_all(&made).map_err(|e| e.to_string())
    });

    let mut no_program = pwd_in("");
    no_program.argv.clear();
    let err = client.run(&no_program).expect_err("refused");
    assert_eq!(bad_request(err), "argv is empty");
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert!(!work.exists());

    client.run(&pwd_in("")).expect("started");
    assert_eq!(client.wait().expect("exited").end, End::Exited(0));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let want = work.canonicalize().expect("canonical");
    let said = String::from_utf8(shares.out("stdout")).expect("utf-8");
    assert_eq!(said, format!("{}\n", want.display()));
    drop(client);
    assert!(served.join().expect("agent").has_run());
}

/// Proves a step that fails refuses the request as a bad request with the step's own words,
/// starts nothing, leaves the boot's run unused, and is asked again for the next request.
/// Catches a failed step that lets the command start, and one whose reason is lost.
#[test]
fn a_prepare_step_that_fails_refuses_the_request_and_is_asked_again() {
    let shares = Shares::new("prepare-fails");
    let calls = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&calls);
    let (mut client, served) = serve_preparing(shares.config(), move || {
        counted.fetch_add(1, Ordering::SeqCst);
        Err("no disk".to_owned())
    });
    for asked in 1..=2 {
        let err = client.run(&pwd_in("")).expect_err("refused");
        assert_eq!(bad_request(err), "no disk");
        assert_eq!(calls.load(Ordering::SeqCst), asked);
    }
    drop(client);
    assert!(!served.join().expect("agent").has_run());
    assert!(!shares.outputs.join("stdout").exists());
}
