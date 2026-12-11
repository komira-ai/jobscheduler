//! The program `js-protoc-gen-mojo` as protoc runs it: a request on standard input, the response
//! on standard output, with an empty environment (but for the coverage run's profile file).

use std::io::Write as _;
use std::process::{Command, Stdio};

/// Asserts that the program answers what it reads on standard input with the library's response,
/// on standard output, and exits 0 with nothing on standard error. It catches a `main` that does
/// not forward to the library or that writes something other than the response.
#[test]
fn the_program_answers_standard_input_on_standard_output() {
    let request = [0xff_u8];
    let mut child = Command::new(env!("CARGO_BIN_EXE_js-protoc-gen-mojo"))
        .env_clear()
        // The coverage run's profile file, read by the instrumented binary's runtime and not by
        // the program, so that the run counts toward the crate's coverage.
        .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|profile| ("LLVM_PROFILE_FILE", profile)))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("the program starts");
    child
        .stdin
        .take()
        .expect("its standard input")
        .write_all(&request)
        .expect("the request is written");
    let output = child.wait_with_output().expect("the program ends");
    assert_eq!(
        (output.status.code(), output.stderr, output.stdout),
        (Some(0), Vec::new(), js_mojo_protoc::respond(&request))
    );
}
