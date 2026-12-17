//! The tests of [`LinuxDriver`] that run a command: a guest, a thread on the other end of the
//! vsock socket of the jail, says what the real guest agent would.

use std::sync::mpsc;
use std::thread::JoinHandle;

use js_guest::wire::{Exit, GuestMsg, HostMsg, Refusal, Usage, VERSION, read_frame, write_frame};

use super::*;

/// The guest end of the vsock socket: connects (the driver's listener holds the
/// connection until `wait_ready` accepts it) and hands the stream to `script`.
pub(super) fn spawn_guest(
    r: &Rig,
    script: impl FnOnce(UnixStream) + Send + 'static,
) -> JoinHandle<()> {
    let stream = UnixStream::connect(r.layout().root_file("v.sock_5002")).expect("connect");
    std::thread::spawn(move || script(stream))
}

pub(super) fn recv(stream: &mut UnixStream) -> HostMsg {
    HostMsg::decode(&read_frame(stream).expect("frame")).expect("host message")
}

pub(super) fn send(stream: &mut UnixStream, msg: &GuestMsg) {
    write_frame(stream, &msg.encode()).expect("send");
}

pub(super) fn ready() -> GuestMsg {
    GuestMsg::Ready {
        version: VERSION,
        session: "Test".to_owned(),
    }
}

pub(super) fn exited(end: End) -> GuestMsg {
    GuestMsg::Exited(Exit {
        end,
        usage: Usage::default(),
        outputs: Vec::new(),
        stragglers: false,
    })
}

/// Asserts the guest that dials the socket and sends the token the seed disk holds is ready,
/// and its command's end and the request it received are as asked (the program, the whole
/// environment, the timeout, an empty directory and no outputs). Catches a host that sends
/// another token than the seed's or loses a field of the request.
#[test]
fn a_guest_with_the_seed_token_is_ready_and_runs_the_command() {
    let r = Rig::new();
    r.booted();
    let seed = std::fs::read(r.layout().run_file(SEED)).expect("seed");
    let guest = spawn_guest(&r, move |mut s| {
        let HostMsg::Hello { version, token } = recv(&mut s) else {
            panic!("no hello");
        };
        assert_eq!(version, VERSION);
        assert_eq!(hex::encode(token).as_bytes(), &seed[..64]);
        send(&mut s, &ready());
        assert_eq!(
            recv(&mut s),
            HostMsg::Run(js_guest::wire::RunRequest {
                argv: vec!["/bin/sh".to_owned(), "-c".to_owned(), "exit 3".to_owned()],
                env: vec![("PATH".to_owned(), "/usr/bin:/bin".to_owned())],
                cwd: String::new(),
                timeout_ms: 30_000,
                outputs: vec![],
            })
        );
        send(&mut s, &GuestMsg::Started { pid: 5 });
        send(&mut s, &exited(End::Exited(3)));
    });
    r.driver.wait_ready(&r.vm).expect("ready");
    assert_eq!(
        r.driver.run_command(&r.vm, &shell("exit 3")),
        Ok(ExecEnd::Exited(3))
    );
    guest.join().expect("guest");
    assert!(
        err_of(r.driver.run_command(&r.vm, &shell("exit 3")))
            .contains("the guest agent is not connected")
    );
}

/// Asserts each way the guest reports a command ending reaches the caller as the same
/// [`ExecEnd`]. Catches an end mapped to another.
#[test]
fn each_end_the_guest_reports_is_the_end_exec_returns() {
    for (end, want) in [
        (End::Signaled(9), ExecEnd::Signaled(9)),
        (End::TimedOut, ExecEnd::TimedOut),
        (End::Killed, ExecEnd::Killed),
    ] {
        let r = Rig::new();
        r.booted();
        let guest = spawn_guest(&r, move |mut s| {
            recv(&mut s);
            send(&mut s, &ready());
            recv(&mut s);
            send(&mut s, &GuestMsg::Started { pid: 5 });
            send(&mut s, &exited(end));
        });
        r.driver.wait_ready(&r.vm).expect("ready");
        assert_eq!(r.driver.run_command(&r.vm, &shell("x")), Ok(want));
        guest.join().expect("guest");
    }
}

/// Asserts a refused request and a connection that breaks mid-run are errors of the exec
/// step. Catches an error swallowed as an end.
#[test]
fn a_refused_request_and_a_broken_connection_are_exec_errors() {
    let r = Rig::new();
    r.booted();
    let guest = spawn_guest(&r, |mut s| {
        recv(&mut s);
        send(&mut s, &ready());
        recv(&mut s);
        send(
            &mut s,
            &GuestMsg::Refused {
                reason: Refusal::AlreadyRan,
                detail: "again".to_owned(),
            },
        );
    });
    r.driver.wait_ready(&r.vm).expect("ready");
    let err = err_of(r.driver.run_command(&r.vm, &shell("x")));
    assert!(err.starts_with("VM run-1: exec failed: "), "{err}");
    guest.join().expect("guest");

    let r = Rig::new();
    r.booted();
    let guest = spawn_guest(&r, |mut s| {
        recv(&mut s);
        send(&mut s, &ready());
        recv(&mut s);
    });
    r.driver.wait_ready(&r.vm).expect("ready");
    let err = err_of(r.driver.run_command(&r.vm, &shell("x")));
    assert!(err.starts_with("VM run-1: exec failed: "), "{err}");
    guest.join().expect("guest");
}

/// Asserts a guest that says the command started and then hangs up, which is a guest that
/// died while the command ran, is an error of the exec step, not an end. Catches a lost
/// connection after the start taken for the command's exit.
#[test]
fn a_connection_that_breaks_after_the_command_started_is_an_exec_error() {
    let r = Rig::new();
    r.booted();
    let guest = spawn_guest(&r, |mut s| {
        recv(&mut s);
        send(&mut s, &ready());
        recv(&mut s);
        send(&mut s, &GuestMsg::Started { pid: 5 });
    });
    r.driver.wait_ready(&r.vm).expect("ready");
    let err = err_of(r.driver.run_command(&r.vm, &shell("x")));
    assert!(err.starts_with("VM run-1: exec failed: "), "{err}");
    guest.join().expect("guest");
}

/// Asserts a kill sent while the command runs reaches the guest as `Kill`, and a kill before
/// the command runs makes it return `Killed` and run nothing. Catches a kill that waits for
/// the command it is meant to end.
#[test]
fn kill_ends_the_running_command_and_marks_the_vm() {
    let r = Rig::new();
    r.booted();
    let (tx, started) = mpsc::channel();
    let guest = spawn_guest(&r, move |mut s| {
        recv(&mut s);
        send(&mut s, &ready());
        recv(&mut s);
        send(&mut s, &GuestMsg::Started { pid: 5 });
        tx.send(()).expect("signal");
        assert_eq!(recv(&mut s), HostMsg::Kill);
        send(&mut s, &exited(End::Killed));
    });
    r.driver.wait_ready(&r.vm).expect("ready");
    std::thread::scope(|scope| {
        let run = scope.spawn(|| r.driver.run_command(&r.vm, &shell("sleep 99")));
        started.recv().expect("started");
        r.driver.kill(&r.vm);
        assert_eq!(run.join().expect("run"), Ok(ExecEnd::Killed));
    });
    guest.join().expect("guest");

    let r = Rig::new();
    r.booted();
    r.driver.kill(&r.vm);
    assert_eq!(
        r.driver.run_command(&r.vm, &shell("x")),
        Ok(ExecEnd::Killed)
    );
    r.driver.kill(&VmName::new("unknown").expect("name"));
}

/// Asserts a kill that lands after the driver looked at the kill mark but before the guest
/// started the command, which the guest ignores, is sent again once the guest says the
/// command started: the guest receives `Kill` twice and the command ends `Killed`. Catches
/// a kill lost in the gap before the command starts, which would let it run to its timeout.
#[test]
fn a_kill_before_the_command_started_is_repeated_when_it_has() {
    let r = Rig::new();
    r.booted();
    let stream = UnixStream::connect(r.layout().root_file("v.sock_5002")).expect("connect");
    std::thread::scope(|scope| {
        let guest = scope.spawn(|| {
            let mut s = stream;
            recv(&mut s);
            send(&mut s, &ready());
            recv(&mut s);
            // The kill arrives while the guest has not yet answered the request.
            r.driver.kill(&r.vm);
            send(&mut s, &GuestMsg::Started { pid: 5 });
            assert_eq!(recv(&mut s), HostMsg::Kill);
            assert_eq!(recv(&mut s), HostMsg::Kill);
            send(&mut s, &exited(End::Killed));
        });
        r.driver.wait_ready(&r.vm).expect("ready");
        assert_eq!(
            r.driver.run_command(&r.vm, &shell("sleep 99")),
            Ok(ExecEnd::Killed)
        );
        guest.join().expect("guest");
    });
}

/// Asserts a guest that refuses the token and one that hangs up are not ready. Catches a
/// handshake failure reported as ready.
#[test]
fn a_guest_that_refuses_the_token_or_hangs_up_is_not_ready() {
    let r = Rig::new();
    r.booted();
    let guest = spawn_guest(&r, |mut s| {
        recv(&mut s);
        send(
            &mut s,
            &GuestMsg::Refused {
                reason: Refusal::Token,
                detail: "no".to_owned(),
            },
        );
    });
    let err = err_of(r.driver.wait_ready(&r.vm));
    assert!(
        err.starts_with("VM run-1: wait for the guest failed: "),
        "{err}"
    );
    guest.join().expect("guest");

    let r = Rig::new();
    r.booted();
    drop(spawn_guest(&r, drop));
    assert!(err_of(r.driver.wait_ready(&r.vm)).contains("wait for the guest failed"));
}

/// Asserts a Firecracker that ended before the guest dialled fails the wait, naming what
/// the jailer's log said. Catches a wait that runs to the deadline on a VM that is gone.
#[test]
fn wait_ready_fails_when_firecracker_ended() {
    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().run_file(JAILER_LOG), "kvm: no access\n").expect("log");
    lock(&r.host().script).alive_polls = Some(0);
    assert_eq!(
        err_of(r.driver.wait_ready(&r.vm)),
        "VM run-1: wait for the guest failed: Firecracker ended before the guest agent connected; jailer log: kvm: no access"
    );
}

/// Asserts a guest that never dials fails the wait at the ready timeout, on the host's own
/// clock (here the fake one, which only moves when the driver pauses). Catches a wait with
/// no end.
#[test]
fn wait_ready_gives_up_when_nobody_dials() {
    let r = Rig::new();
    r.booted();
    assert_eq!(
        err_of(r.driver.wait_ready(&r.vm)),
        "VM run-1: wait for the guest failed: the guest agent did not connect within 1s"
    );
}

/// Asserts a wait that fails names the end of the guest's console after what it already said:
/// the last 4096 bytes of `console.log`, its first line cut off, for a guest that never dials,
/// and after the jailer's log for a Firecracker that ended; a console of blanks adds nothing.
/// Catches a failed boot whose console is dropped, so a farm failure cannot be read without
/// booting the image again elsewhere, and one that carries a whole console of any size.
#[test]
fn a_failed_wait_names_the_end_of_the_guest_console() {
    let r = Rig::new();
    r.booted();
    let console = r.layout().run_file(CONSOLE_LOG);
    let early = "x".repeat(100);
    let last = "Kernel panic - not syncing: VFS: Unable to mount root fs";
    let filler = "y".repeat(4096 - last.len() - 2);
    std::fs::write(&console, format!("{early}\n{filler}\n{last}\n")).expect("console");
    assert_eq!(
        err_of(r.driver.wait_ready(&r.vm)),
        format!(
            "VM run-1: wait for the guest failed: the guest agent did not connect within 1s; \
             guest console: {filler}\n{last}"
        )
    );

    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().run_file(JAILER_LOG), "kvm: no access\n").expect("log");
    std::fs::write(r.layout().run_file(CONSOLE_LOG), "init: no /dev/vdc\n").expect("console");
    lock(&r.host().script).alive_polls = Some(0);
    assert_eq!(
        err_of(r.driver.wait_ready(&r.vm)),
        "VM run-1: wait for the guest failed: Firecracker ended before the guest agent \
         connected; jailer log: kvm: no access; guest console: init: no /dev/vdc"
    );

    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().run_file(CONSOLE_LOG), " \n\t\n").expect("console");
    assert_eq!(
        err_of(r.driver.wait_ready(&r.vm)),
        "VM run-1: wait for the guest failed: the guest agent did not connect within 1s"
    );
}
