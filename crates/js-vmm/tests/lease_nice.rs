//! `js-vmm lease` as a process on a Mac: the nice it serves at. The macOS agent runs at nice -10
//! (its plist's `Nice`) and a child inherits its parent's nice, so `lease`, which the agent
//! starts for VM jobs, puts a nice below 0 back at 0 before it serves: it and the `vm-run`
//! helpers it starts, which inherit from it, run their VM's job behind the agent. A nice at or
//! above 0 is left as it is.
//!
//! Each test starts the real binary through `/usr/bin/nice`, which executes it in its own
//! place, waits for one answer on the line protocol (a line that is not a request is refused),
//! so `lease` has passed its reset and serves, and reads its nice with `ps`. Only root may start
//! a process below 0: that test is `#[ignore]` and beta's step "Run js-vmm lease's root test as
//! root" runs it.
#![cfg(target_os = "macos")]

use std::io::{BufRead as _, BufReader, Write as _};
use std::path::Path;
use std::process::{Command, Stdio};

use js_testkit::dir::TestDir;

const BIN: &str = env!("CARGO_BIN_EXE_js-vmm");

/// The nice `lease` serves at when it is started at `nice`, in the store directory `name`;
/// `lease` then ends with status 0 once its input is closed.
fn serving_nice(nice: i32, name: &str) -> i32 {
    let store = TestDir::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")).join("lease-nice"),
        name,
    );
    let mut child = Command::new("/usr/bin/nice")
        .args(["-n", &nice.to_string(), BIN, "lease", "--store"])
        .arg(store.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("start js-vmm lease");
    let mut input = child.stdin.take().expect("its input");
    writeln!(input, "not a request").expect("write a line");
    let mut reply = String::new();
    BufReader::new(child.stdout.take().expect("its output"))
        .read_line(&mut reply)
        .expect("read its answer");
    assert!(reply.contains("\"reply\":\"refused\""), "{reply:?}");
    let ps = Command::new("/bin/ps")
        .args(["-o", "nice=", "-p", &child.id().to_string()])
        .output()
        .expect("run ps");
    drop(input);
    let status = child.wait().expect("wait for lease");
    assert!(status.success(), "{status:?}");
    let shown = String::from_utf8_lossy(&ps.stdout);
    shown
        .trim()
        .parse()
        .unwrap_or_else(|e| panic!("{shown:?}: {e}"))
}

/// Started at nice 5 (an agent an operator ran behind other work), `lease` serves at 5. Catches
/// a `lease` that sets 0 whatever it inherited: as any user but root it would then refuse to
/// start, and every VM job of such an agent would fail.
#[test]
fn a_lease_started_at_or_above_zero_keeps_its_nice() {
    assert_eq!(serving_nice(5, "five"), 5);
}

/// Started at nice -10, the agent's, `lease` serves at 0. Catches a `lease` that passes the
/// agent's nice on to its VM's job, which would then run as far ahead of other jobs as the
/// agent.
#[test]
#[ignore = "needs root: only root may start a process below nice 0"]
fn a_lease_started_at_the_agents_nice_serves_at_zero() {
    assert!(
        rustix::process::geteuid().is_root(),
        "run this test as root"
    );
    assert_eq!(serving_nice(-10, "minus-ten"), 0);
}
