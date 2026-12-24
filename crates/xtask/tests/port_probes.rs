//! The port-probe check (`xtask::port_probes`): no Rust file under `crates/` binds a socket to
//! port 0 only to read its port and let it go; and the check finds each shape of such a probe,
//! and passes the binds that are not one, on sources and small trees made here. Nothing in the
//! repository is edited.

use std::path::{Path, PathBuf};

use js_testkit::dir::TestDir;
use xtask::port_probes::{Error, Probe, check, probes_in};

/// The repository root.
const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");

/// The lines of the probes in `source`, which must parse.
fn lines(source: &str) -> Vec<usize> {
    probes_in(source).unwrap_or_else(|e| panic!("the source does not parse: {e}\n{source}"))
}

/// Writes `contents` to `path` under `dir`, making its directory.
fn put(dir: &Path, path: &str, contents: impl AsRef<[u8]>) {
    let path = dir.join(path);
    std::fs::create_dir_all(path.parent().expect("a parent")).expect("make the directory");
    std::fs::write(&path, contents).expect("write the file");
}

/// The repository as it is: no test or program binds a socket to port 0 only to read its port
/// and let it go. Catches a test that picks a port number for a program it starts later to
/// bind, the race that failed the install smoke with "Address already in use".
#[test]
fn no_file_of_the_repository_binds_port_zero_only_for_the_number() {
    let probes = check(Path::new(ROOT)).unwrap_or_else(|e| panic!("{e}"));
    let named: Vec<String> = probes.iter().map(ToString::to_string).collect();
    assert!(
        probes.is_empty(),
        "let the program bind port 0 and read where it listens, hold the socket, or take \
         js_testkit::port::dead_addr:\n{}",
        named.join("\n")
    );
}

/// The read of the port of a socket that is a temporary: gone at the end of the statement.
/// Catches the one-line probe, through every wrapper the check sees through, and with each way
/// of naming port 0.
#[test]
fn a_read_of_a_temporary_socket_bound_to_port_zero_is_a_probe() {
    let source = r#"
fn probes() {
    let a = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let b = std::net::TcpListener::bind(("127.0.0.1", 0)).expect("bind").local_addr();
    let c = TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0))).map_err(io)?.local_addr();
    let d = TcpListener::bind(&("::1", 0))?.local_addr();
    let e = (TcpListener::bind("127.0.0.1:0").unwrap()).local_addr();
    let f = TcpListener::bind("127.0.0.1:0").and_then(|l| l.local_addr());
    let g = socket.bind("127.0.0.1:0").map(|s| s.local_addr().unwrap());
}
async fn probe() {
    let h = tokio::net::TcpListener::bind("127.0.0.1:0").await?.local_addr();
}
"#;
    assert_eq!(lines(source), vec![3, 4, 5, 6, 7, 8, 9, 12]);
}

/// Reads of addresses that are not of a temporary socket bound to port 0, and binds to port 0
/// that keep the socket. Catches a check that fails a listener a test serves on, a fixed port,
/// or a bind under another name.
#[test]
fn a_read_of_a_kept_socket_or_of_another_port_is_no_probe() {
    let source = r#"
fn kept() {
    let a = listener.local_addr();
    let b = TcpListener::bind("127.0.0.1:8080")?.local_addr();
    let c = TcpListener::bind(8080)?.local_addr();
    let d = TcpListener::bind(true)?.local_addr();
    let e = TcpListener::bind(addr)?.local_addr();
    let f = TcpStream::connect("127.0.0.1:0")?.local_addr();
    let g = (bind)("127.0.0.1:0")?.local_addr();
    let h = TcpListener::bind()?.local_addr();
    let i = socket.connect("127.0.0.1:0")?.local_addr();
    let j = socket.bind()?.local_addr();
    let k = TcpListener::bind("127.0.0.1:0").map(|l| l.accept());
    let l = TcpListener::bind("127.0.0.1:0").map(|l| l);
    let m = TcpListener::bind("127.0.0.1:0").and_then(accept);
    let n = TcpListener::bind("127.0.0.1:0")?.peer_addr();
}
"#;
    assert_eq!(lines(source), Vec::<usize>::new());
}

/// A variable that holds a socket bound to port 0, used only to read its address and let go:
/// dropped, or read in the block's last expression (a helper that returns the number). Catches
/// a helper that hands on a picked port, and the bind-read-drop of a test body.
#[test]
fn a_variable_read_and_let_go_is_a_probe() {
    let source = r#"
fn dropped() -> io::Result<()> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    drop(listener);
    start(port)
}
fn pick_port() -> u16 {
    let listener = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("bind");
    listener.local_addr().unwrap().port()
}
fn formatted() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("https://{}", listener.local_addr().unwrap());
    drop(listener);
    url
}
fn dropped_in_a_macro() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let _ = vec![port; 2];
    println!("{:?}", drop(listener));
    port
}
"#;
    assert_eq!(lines(source), vec![3, 9, 13, 19]);
}

/// Variables bound to port 0 that are held, served on, named in a macro, never read, dropped
/// only once the block has used the port (its last statement), or let go in a way the check
/// does not take for a drop. Catches a check that fails a socket a test
/// holds for as long as the port must stay its own.
#[test]
fn a_variable_held_or_used_is_no_probe() {
    let source = r#"
fn held() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let other = server.local_addr();
    let qualified = <T>::LISTENER.local_addr();
    <u16>::default();
    (f)(port);
    drop(other);
    drop(<T>::LISTENER);
    serve(port);
}
fn served() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    listener.accept()?;
    drop(listener);
    done();
}
fn in_a_macro() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    println!("{}", (addr + 1));
    assert!(listener.ttl().is_ok());
    drop(listener);
    done();
}
fn captured() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    println!("{listener}");
    drop(listener);
    done();
}
fn captured_with_a_format() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    println!("{listener:?}");
    drop(listener);
    done();
}
fn in_a_macro_that_is_not_arguments() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    let all = vec![listener; 2];
    drop(listener);
    done();
}
fn dropped_at_the_end() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    serve(port);
    drop(listener);
}
fn bound_last() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
}
fn never_read() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    drop(listener);
    done();
}
fn not_a_drop() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    drop(listener, 1);
    done();
}
fn not_the_drop() {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    std::mem::drop(listener);
    done();
}
fn other_lets() {
    let (a, b) = TcpListener::bind("127.0.0.1:0")?;
    let c;
    let d = TcpListener::bind(addr)?;
    let e = d.local_addr()?;
    drop(d);
    done();
}
"#;
    assert_eq!(lines(source), Vec::<usize>::new());
}

/// A source that is not Rust is refused with `syn`'s reason.
#[test]
fn a_source_that_does_not_parse_is_refused() {
    assert!(probes_in("fn (").is_err());
}

/// The check of a tree: each probe named by its file from the root and its line; files under a
/// `target` directory, and files that are not Rust, are not read. Catches a check that misses a
/// crate's tests, or reads build output.
#[test]
fn the_check_names_each_probe_by_file_and_line() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "port-probes-tree");
    let probe = "fn f() {\n    let p = TcpListener::bind(\"127.0.0.1:0\")?.local_addr();\n}\n";
    put(&dir, "crates/a/src/lib.rs", "fn clean() {}\n");
    put(&dir, "crates/a/tests/t.rs", probe);
    put(&dir, "crates/a/target/debug/build.rs", probe);
    put(&dir, "crates/a/notes.txt", probe);
    let probes = check(&dir).unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(
        probes,
        vec![Probe {
            file: PathBuf::from("crates/a/tests/t.rs"),
            line: 2,
        }]
    );
    assert_eq!(
        probes[0].to_string(),
        "crates/a/tests/t.rs:2: a socket bound to port 0 only for its port number"
    );
}

/// A file that does not parse fails the check, named, with the line of `syn`'s reason. Catches
/// a check that passes a file it could not read.
#[test]
fn a_file_that_does_not_parse_fails_the_check() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "port-probes-parse");
    put(&dir, "crates/b/src/lib.rs", "fn ok() {}\nfn (\n");
    match check(&dir) {
        Err(error @ Error::Parse { .. }) => {
            let text = error.to_string();
            assert!(
                text.starts_with("crates/b/src/lib.rs: does not parse: line 2: "),
                "{text}"
            );
        }
        other => panic!("not refused as unparsed: {other:?}"),
    }
}

/// A tree without `crates/`, and a file that is not text, fail the check naming the path.
#[test]
fn a_tree_that_cannot_be_read_fails_the_check() {
    let empty = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "port-probes-empty");
    match check(&empty) {
        Err(Error::Read { path, .. }) => assert_eq!(path, PathBuf::from("crates")),
        other => panic!("not refused as unread: {other:?}"),
    }
    let binary = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "port-probes-binary");
    put(&binary, "crates/c/src/lib.rs", [0xff, 0xfe, 0x00]);
    match check(&binary) {
        Err(error @ Error::Read { .. }) => assert!(
            error.to_string().starts_with("crates/c/src/lib.rs: "),
            "{error}"
        ),
        other => panic!("not refused as unread: {other:?}"),
    }
}
