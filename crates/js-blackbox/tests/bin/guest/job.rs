//! The program of a jobs-mode host's jobs (guest/jobs_host.rs): the driver itself, in the image as
//! [`crate::image::HOG`], run in its `job` mode. A driver whose jobs are these forwards its
//! arguments `job TREE OUT` to [`main`].
//!
//! The job opens the FIFO `go` in its put directory `OUT` (the driver holds it open to write, so
//! the open does not wait), writes `started` beside it, and waits until the driver writes to the
//! FIFO or closes it. Then it reads the file `TREE`, writes what it read to `seen` in `OUT`, and
//! prints it. A read of `TREE` that fails ends it 1; a step on `OUT` that fails ends it 3.

use std::io::Read as _;
use std::path::Path;
use std::process::ExitCode;

/// The first argument that runs the program as a job.
pub const MODE: &str = "job";

/// The command of a job that reads `tree` (a path in its container) and writes its put
/// directory at `out`. (Linux alone: the image, guest/image.rs, is made in a Linux guest.)
#[cfg(target_os = "linux")]
pub fn command(tree: &str, out: &str) -> Vec<String> {
    vec![
        crate::image::HOG.to_owned(),
        MODE.to_owned(),
        tree.to_owned(),
        out.to_owned(),
    ]
}

/// The job: see the module's header.
pub fn main(tree: &str, out: &Path) -> ExitCode {
    let step = |what: &str, result: std::io::Result<()>| {
        result.map_err(|e| eprintln!("job: {what} in {}: {e}", out.display()))
    };
    let mut go = None;
    let opened = std::fs::File::open(out.join("go")).map(|file| go = Some(file));
    if step("open go", opened)
        .and_then(|()| {
            step(
                "write started",
                std::fs::write(out.join("started"), "started\n"),
            )
        })
        .is_err()
    {
        return ExitCode::from(3);
    }
    let mut byte = [0_u8; 1];
    if let Some(mut go) = go {
        // Returns once the driver writes a byte, or closes the FIFO (end of file).
        let _ = go.read(&mut byte);
    }
    let text = match std::fs::read_to_string(tree) {
        Ok(text) => text,
        Err(e) => {
            eprintln!("job: read {tree}: {e}");
            return ExitCode::FAILURE;
        }
    };
    if step("write seen", std::fs::write(out.join("seen"), &text)).is_err() {
        return ExitCode::from(3);
    }
    print!("{text}");
    ExitCode::SUCCESS
}
