//! What the tests put in place of the guest's `mount`, `pivot_root` and `/sbin/init`: it appends
//! one line to `<the path it was run by>.ran`, its working directory and its arguments, and exits
//! 0 when the line was written and 1 when it was not. It is a `[[bin]]` (Cargo.toml), not shipped.

use std::io::Write as _;

fn main() {
    let mut args = std::env::args();
    let program = args.next().unwrap_or_default();
    let rest: Vec<String> = args.collect();
    let cwd = std::env::current_dir().unwrap_or_default();
    let written = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(format!("{program}.ran"))
        .and_then(|mut f| writeln!(f, "{} {}", cwd.display(), rest.join(" ")));
    std::process::exit(i32::from(written.is_err()));
}
