//! The real machine: its health probe against a socket on the loopback, its programs (this test
//! binary), its processes and its clock.

use super::*;

/// A server on the loopback (port 0) that answers each connection with `answer` and closes it.
fn answering(answer: &'static [u8]) -> String {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
    let addr = listener.local_addr().expect("addr").to_string();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let mut stream = stream;
            let mut request = [0u8; 512];
            let _ = std::io::Read::read(&mut stream, &mut request);
            let _ = std::io::Write::write_all(&mut stream, answer);
        }
    });
    addr
}

#[test]
fn the_real_health_probe_passes_only_a_200() {
    // Catches: a health route that refuses (503) or a socket that is not HTTP read as healthy.
    let machine = RealMachine::new();
    assert!(machine.healthy(&answering(b"HTTP/1.1 200 OK\r\n\r\nplaceable\n")));
    assert!(!machine.healthy(&answering(
        b"HTTP/1.1 503 Service Unavailable\r\n\r\nnot placeable\n"
    )));
    assert!(!machine.healthy(&answering(b"SSH-2.0-OpenSSH\r\n")));
    assert!(!machine.healthy(&answering(b"")));
    let closed = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
    let addr = closed.local_addr().expect("addr").to_string();
    drop(closed);
    assert!(!machine.healthy(&addr));
}

#[test]
fn the_real_machine_runs_and_starts_programs_and_reads_its_clock() {
    // Catches: a real program's answer or start lost, a start whose log or program is missing
    // reported without its name, or a clock that runs back.
    let machine = RealMachine::default();
    let me = std::env::current_exe().expect("this test binary");
    let answer = machine
        .run(
            &me,
            &[
                "--list".to_owned(),
                "--format".to_owned(),
                "terse".to_owned(),
            ],
        )
        .expect("runs");
    assert!(
        answer.ok && answer.stdout.contains("smoke::tests::"),
        "{}",
        answer.stdout
    );

    let dir = scratch("real");
    let log = dir.join("run.log");
    let started = machine
        .start(&me, &["--list".to_owned()], &log)
        .expect("starts");
    drop(started);
    assert!(log.exists());
    let Err(Error::Spawn { what, .. }) = machine.start(&dir.join("gone"), &[], &log) else {
        panic!("a missing program");
    };
    assert_eq!(what, dir.join("gone").display().to_string());
    let Err(Error::Spawn { what, .. }) = machine.start(&me, &[], &dir.join("no/such/run.log"))
    else {
        panic!("a log that cannot be opened");
    };
    assert_eq!(
        what,
        format!("open {}", dir.join("no/such/run.log").display())
    );

    let before = machine.now();
    machine.pause(Duration::ZERO);
    assert!(machine.now() >= before);
}
