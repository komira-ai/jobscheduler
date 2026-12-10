//! Tools the test runs as root and reads: `launchctl print` and the bounded run of any tool
//! whose output is a view of the machine.

use std::process::{Command, Stdio};

use super::look::{self, Outcome};

/// Root's `launchctl print` of `target` (`user/<uid>` or `gui/<uid>`), as the three answers.
pub fn print_domain(target: &str) -> Outcome {
    match run_bounded("/bin/launchctl", &["print", target]) {
        Ok((code, stdout, stderr)) => {
            look::classify_launchctl_print(code, &String::from_utf8_lossy(&stdout), &stderr)
        }
        Err(why) => Outcome::CouldNotLook(format!("launchctl: {why}")),
    }
}

/// A tool run as root whose exit status matters: its output, or why the look failed.
pub fn view(program: &str, args: &[&str]) -> Result<String, String> {
    let (code, stdout, stderr) = run_bounded(program, args)?;
    look::view_output(program, code, &String::from_utf8_lossy(&stdout), &stderr)
}

/// Like [`view`], with the output as raw bytes (a path need not be UTF-8).
pub fn view_bytes(program: &str, args: &[&str]) -> Result<Vec<u8>, String> {
    let (code, stdout, stderr) = run_bounded(program, args)?;
    look::view_output(program, code, "", &stderr)?;
    Ok(stdout)
}

/// The most bytes of a view's output that are read; more is a failed look (and the tool is
/// stopped), never a truncated view.
const OUTPUT_CAP: u64 = 64 << 20;

/// A tool run to the end with its output read up to [`OUTPUT_CAP`]: exit status, standard
/// output, standard error (cut at 1 MiB).
pub fn run_bounded(program: &str, args: &[&str]) -> Result<(Option<i32>, Vec<u8>, String), String> {
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|why| format!("{program}: {why}"))?;
    let stderr = child.stderr.take();
    let errors = std::thread::spawn(move || {
        let mut text = Vec::new();
        if let Some(mut stream) = stderr {
            if let Ok((bytes, _)) = look::read_bounded(&mut stream, 1 << 20) {
                text = bytes;
            }
            // Keep reading so the tool never blocks on a full pipe.
            let _ = std::io::copy(&mut stream, &mut std::io::sink());
        }
        String::from_utf8_lossy(&text).into_owned()
    });
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| format!("{program}: no output pipe"))?;
    let (bytes, more) =
        look::read_bounded(stdout, OUTPUT_CAP).map_err(|why| format!("{program}: {why}"))?;
    if more {
        let _ = child.kill();
        let _ = child.wait();
        return Err(format!("{program}: more than {OUTPUT_CAP} bytes of output"));
    }
    let status = child.wait().map_err(|why| format!("{program}: {why}"))?;
    let errors = errors.join().unwrap_or_default();
    Ok((status.code(), bytes, errors))
}
